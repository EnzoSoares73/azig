const std = @import("std");
const mem = std.mem;
const uv = @import("uv");
const http_request = @import("../http/request.zig");
const Request = http_request.Request;
const http_response = @import("../http/response.zig");
const Response = http_response.Response;
const suggested_buffer_size = @import("../constants.zig").suggested_buffer_size;
const read_chunk_size = @import("../constants.zig").read_chunk_size;
const reuse_pool = @import("../pools/reuse_pool.zig");
const ReusePool = reuse_pool.ReusePool;
const Fields = @import("../http/fields.zig").Fields;
const failure = @import("../http/failure.zig");
const HttpError = @import("../http/http_error.zig").HttpError;
const toHttpError = @import("../http/http_error.zig").toHttpError;
const routing = @import("../routing/router.zig");
const Dispatch = @import("../routing/dispatch.zig").Dispatch;
const util = @import("../util.zig");
const Libuv = @import("../io/libuv.zig").Libuv;
const Task = @import("../io/libuv.zig").Task;
const Deadline = @import("deadlines.zig").Deadline;
const Deadlines = @import("deadlines.zig").Deadlines;
const DeadlineKind = @import("deadlines.zig").Kind;
const WebSocketSession = @import("../websocket/session.zig").Session;
const Upgrade = @import("../websocket/session.zig").Upgrade;
const Inbox = @import("../websocket/topics.zig").Inbox;
const logger = std.log.scoped(.server);

const max_head_size: usize = suggested_buffer_size;
/// Larger buffers are freed once empty.
const max_retained_buffer_size: usize = suggested_buffer_size;
/// Handlers' bodies from this size on are not copied.
const min_borrowed_body_size: usize = 16 * 1024;
/// Limits what declaring a large `Content-Length` costs the server.
const max_body_reserve: usize = 1024 * 1024;
const linger_timeout_ms: u64 = 2000;

const RequestPool = ReusePool(http_request.Slot, http_request);
const ResponsePool = ReusePool(http_response.Slot, http_response);

const Phase = enum {
    reading,
    processing,
    writing,
    /// A WebSocket.
    upgraded,
    draining,
    closing,
};

const AfterWrite = enum {
    read_next,
    close,
    linger,
};

const Upgraded = struct {
    session: WebSocketSession,
    /// Milliseconds.
    ping_interval: u64,
    /// Milliseconds.
    send_timeout: u64,
    /// Milliseconds. Starts once the connection is over.
    handler_timeout: u64,
    stage: enum { open, closing, ended } = .open,
    paused: bool = false,
    awaiting_pong: bool = false,
    /// Bytes, when the send deadline was last armed.
    unsent: usize = 0,
};

const BodyMode = enum {
    none,
    copy,
    borrow,
};

const DispatchResult = enum {
    dispatched,
    need_more,
    failed,
};

const ReadError = HttpError || error{ NeedMore, OutOfMemory, WriteFailed };

pub const TaskOwner = union(enum) {
    connection: *anyopaque,
    job: []const u8,
};

/// A client that disconnects is routine.
fn logStreamError(comptime operation: []const u8, status: c_int) void {
    switch (status) {
        uv.UV_ECONNRESET, uv.UV_ECONNABORTED, uv.UV_EPIPE => logger.debug(operation ++ " error: {s}", .{uv.uv_strerror(status)}),
        else => logger.err(operation ++ " error: {s}", .{uv.uv_strerror(status)}),
    }
}

// Invariants:
// - Reading runs only in `.reading`, `.upgraded` and `.draining`; the handler task owns the request
//   and its buffer, so `.upgraded` reads into another one.
// - The state goes back to the pool only once its stream is closed and no task or write is pending.
pub fn Connection(comptime RequestContext: type) type {
    return struct {
        context: *Context,
        client: uv.uv_tcp_t,
        /// The current request, which points into it, maybe followed by a pipelined one.
        read_buf: std.ArrayList(u8),
        phase: Phase,
        after_write: AfterWrite,
        head_len: usize,
        /// Bytes of `read_buf` already searched for the end of a head, while there is none.
        head_searched: usize,
        /// 0 unless the request has a `Content-Length`.
        expected_len: usize,
        request_len: usize,
        request: ?*Request,
        request_context: RequestContext,
        response: ?*Response,
        /// Non-null from dispatch until afterProcess, even after a timeout.
        task: ?Task,
        /// Untouchable while `write_in_flight`.
        write_buf: std.ArrayList(u8),
        write_in_flight: bool,
        write_req: uv.uv_write_t,
        /// The response whose body the write in flight reads.
        borrowed_response: ?*Response,
        max_payload_size: u64,
        /// A `100 Continue` is being written; the state must outlive it.
        continue_in_flight: bool,
        continue_req: uv.uv_write_t,
        shutdown_req: uv.uv_shutdown_t,
        stream_open: bool,
        deadline: Deadline,
        task_owner: TaskOwner,
        websocket: ?*Upgraded,
        send_deadline: Deadline,

        const State = @This();
        const StatePool = ReusePool(State, reuse_pool.Plain(State));

        /// One per event loop.
        pub const Context = struct {
            allocator: mem.Allocator,
            request_allocator: RequestPool,
            response_allocator: ResponsePool,
            state_allocator: StatePool,
            pool_size: u16,
            /// The `Injected` the routes were compiled with.
            injected: *const anyopaque,
            routes: routing.Table,
            lio: *Libuv,
            /// Milliseconds.
            idle_timeout: u64,
            /// Milliseconds.
            handler_timeout: u64,
            max_connections: u32,
            /// Includes rejected ones, until their state is freed.
            connections: u32,
            deadlines: Deadlines,
            max_payload_size: u64,
            /// Shared by every WebSocket: libuv fills it right before `onRead`.
            websocket_buffer: [suggested_buffer_size]u8,
            inbox: Inbox,

            pub fn initPools(ctx: *Context) mem.Allocator.Error!void {
                ctx.request_allocator = try .initPreheated(ctx.allocator, ctx.pool_size);
                errdefer ctx.request_allocator.deinit();
                ctx.response_allocator = try .initPreheated(ctx.allocator, ctx.pool_size);
                errdefer ctx.response_allocator.deinit();
                ctx.state_allocator = try .initPreheated(ctx.allocator, ctx.pool_size);
            }

            pub fn deinitPools(ctx: *Context) void {
                ctx.request_allocator.deinit();
                ctx.response_allocator.deinit();
                ctx.state_allocator.deinit();
            }

            pub fn prunePools(ctx: *Context) void {
                const floor = ctx.pool_size;
                const freed = ctx.request_allocator.prune(floor) +
                    ctx.response_allocator.prune(floor) +
                    ctx.state_allocator.prune(floor);
                if (freed > 0) logger.debug("Pruned {d} pooled objects", .{freed});
            }
        };

        fn stream(state: *State) *uv.uv_stream_t {
            return @ptrCast(&state.client);
        }

        /// For `uv_walk`: with the listener closing, any other open TCP handle is a connection.
        pub fn closeHandle(handle: [*c]uv.uv_handle_t, _: ?*anyopaque) callconv(.c) void {
            if (uv.uv_is_closing(handle) != 0) return;

            if (uv.uv_handle_get_type(handle) == @as(uv.uv_handle_type, uv.UV_TCP)) {
                const state: *State = @ptrCast(@alignCast(handle.*.data));
                if (state.phase == .upgraded) stopWebSocket(state) else closeConnection(state);
            }
        }

        pub fn onConnection(server: [*c]uv.uv_stream_t, status: c_int) callconv(.c) void {
            if (status < 0) return;
            acceptConnection(@ptrCast(@alignCast(server.*.data)), server);
        }

        fn acceptConnection(ctx: *Context, listener: [*c]uv.uv_stream_t) void {
            const over_limit = ctx.connections >= ctx.max_connections;

            const state = ctx.state_allocator.acquire() catch {
                logger.err("Failed to allocate state", .{});
                return;
            };

            state.* = .{
                .context = ctx,
                .client = undefined,
                .read_buf = .empty,
                .phase = .reading,
                .after_write = .close,
                .head_len = 0,
                .head_searched = 0,
                .expected_len = 0,
                .request_len = 0,
                .request = null,
                .request_context = undefined,
                .response = null,
                .task = null,
                .write_buf = .empty,
                .write_in_flight = false,
                .write_req = undefined,
                .borrowed_response = null,
                .max_payload_size = ctx.max_payload_size,
                .continue_in_flight = false,
                .continue_req = undefined,
                .shutdown_req = undefined,
                .stream_open = false,
                .deadline = .{},
                .task_owner = .{ .connection = state },
                .websocket = null,
                .send_deadline = .{},
            };

            if (uv.uv_tcp_init(listener.*.loop, &state.client) != 0) {
                logger.err("Failed to initialize client handle", .{});
                ctx.state_allocator.release(state);
                return;
            }
            state.client.data = state;
            state.stream_open = true;
            ctx.connections += 1;

            if (uv.uv_accept(listener, state.stream()) != 0) {
                logger.debug("Connection refused", .{});
                closeConnection(state);
            } else if (over_limit) {
                logger.debug("Connection rejected: max_connections reached", .{});
                _ = uv.uv_tcp_nodelay(&state.client, 1);
                setResponseAndSend(state, HttpError.ServiceUnavailable, .linger);
            } else {
                logger.debug("Connection accepted", .{});
                _ = uv.uv_tcp_nodelay(&state.client, 1);
                armDeadline(state, .idle);
                startReading(state);
            }
        }

        fn startReading(state: *State) void {
            std.debug.assert(state.phase == .reading or state.phase == .upgraded or state.phase == .draining);
            _ = uv.uv_read_start(state.stream(), allocBuffer, onRead);
        }

        fn stopReading(state: *State) void {
            _ = uv.uv_read_stop(state.stream());
        }

        /// Unless its body was borrowed, the response can be destroyed once this returns.
        fn sendResponse(state: *State, response: *Response, mode: BodyMode) void {
            const ctx = state.context;
            const allocator = ctx.allocator;

            std.debug.assert(!state.write_in_flight);

            var borrowed: ?[]const u8 = if (mode == .borrow) response.body else null;
            if (borrowed) |body| {
                if (body.len < min_borrowed_body_size) borrowed = null;
            }

            http_response.serializeInto(response, allocator, &state.write_buf, mode != .none and borrowed == null) catch |err| {
                // Out of memory: a plain 500 is smaller.
                logger.warn("Failed to serialize response: {}", .{err});
                http_response.clearHeaders(response);
                http_response.setResponseError(response, .internal_server_error);
                borrowed = null;
                http_response.serializeInto(response, allocator, &state.write_buf, mode != .none) catch {
                    closeConnection(state);
                    return;
                };
            };

            const head = state.write_buf.items;
            const body = borrowed orelse "";
            const bufs = [_]uv.uv_buf_t{
                uv.uv_buf_init(head.ptr, @intCast(head.len)),
                uv.uv_buf_init(@constCast(body.ptr), @intCast(body.len)),
            };
            const result = uv.uv_write(&state.write_req, state.stream(), &bufs, if (borrowed == null) 1 else 2, onWriteComplete);
            if (result != 0) {
                logStreamError("Write", result);
                closeConnection(state);
                return;
            }
            state.write_in_flight = true;
            if (borrowed != null) state.borrowed_response = response;
            state.phase = .writing;
        }

        fn resetWriteBuf(state: *State) void {
            util.shrinkOrClear(&state.write_buf, state.context.allocator, max_retained_buffer_size);
        }

        /// Runs on the loop's own context.
        fn afterProcess(arg: *anyopaque) void {
            const state: *State = @ptrCast(@alignCast(arg));
            state.task = null;
            const response = state.response;
            state.response = null;

            // Otherwise the handler timed out and a 408 was sent, or the connection is closing.
            if (state.phase == .processing) {
                disarmDeadline(state);
                if (response) |r| {
                    // HEAD keeps the GET response's headers.
                    sendResponse(state, r, if (state.request.?.method == .HEAD) .none else .borrow);
                    if (state.borrowed_response != null) return;
                } else {
                    setResponseAndSend(state, HttpError.InternalServerError, .close);
                }
            }

            finishRequest(state, response);

            switch (state.phase) {
                .closing => tryFreeState(state),
                .upgraded => serviceWebSocket(state),
                else => {},
            }
        }

        fn finishRequest(state: *State, response: ?*Response) void {
            if (response) |r| destroyResponse(state.context, r);
            releaseRequest(state);
            consumeRequestBytes(state);
        }

        /// Runs as a fiber on the loop thread.
        fn process(arg: *anyopaque) void {
            const state: *State = @ptrCast(@alignCast(arg));
            const ctx = state.context;

            const request = state.request.?;

            const response = createResponse(ctx) catch |err| {
                logger.err("Error creating response: {}", .{err});
                return;
            };

            state.response = response;

            logger.debug("{t} {s}", .{ request.method, request.path });

            if (RequestContext != void) state.request_context = .{};
            const request_context: *anyopaque = if (RequestContext == void) undefined else &state.request_context;
            var upgrade: Upgrade = .{ .context = state, .startFn = startWebSocket };
            var dispatch: Dispatch = .init(ctx.routes, ctx.lio.io(), ctx.injected, request_context, request, response);
            dispatch.state.chain.upgrade = &upgrade;
            dispatch.state.chain.inbox = &ctx.inbox;
            // Any other phase means the request has already timed out or been dropped.
            if (state.phase == .processing) {
                if (dispatch.handler_timeout) |timeout| ctx.deadlines.arm(&state.deadline, .handler, timeout);
            }
            _ = dispatch.run();
        }

        fn onRead(handle: [*c]uv.uv_stream_t, nread: isize, buf: [*c]const uv.uv_buf_t) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(handle.*.data));
            if (state.phase == .upgraded) return onWebSocketRead(state, nread);

            if (buf.*.base == null) {
                logger.debug("Closing connection", .{});
                closeConnection(state);
                return;
            }

            // EAGAIN.
            if (nread == 0) {
                return;
            }

            // While `.draining`, input is dropped without renewing the deadline.
            if (nread > 0 and state.phase != .reading) {
                return;
            }

            if (nread < 0) {
                if (nread != uv.UV_EOF) {
                    // A client that gives up on a rejected request may reset the connection.
                    if (state.phase == .draining) {
                        logger.debug("Read error while draining: {s}", .{uv.uv_strerror(@intCast(nread))});
                    } else {
                        logStreamError("Read", @intCast(nread));
                    }
                }
                closeConnection(state);
                return;
            }

            armDeadline(state, .idle);

            const new_read: usize = @intCast(nread);
            std.debug.assert(buf.*.base == state.read_buf.unusedCapacitySlice().ptr);
            std.debug.assert(new_read <= state.read_buf.unusedCapacitySlice().len);
            state.read_buf.items.len += new_read;

            _ = tryDispatch(state);
        }

        /// Pipelined bytes stay in the buffer until the response has been written.
        fn tryDispatch(state: *State) DispatchResult {
            readRequest(state) catch |err| switch (err) {
                error.NeedMore => return .need_more,
                error.OutOfMemory, error.WriteFailed => {
                    closeConnection(state);
                    return .failed;
                },
                else => |http_error| {
                    handleErrorAndStopReading(state, http_error);
                    return .failed;
                },
            };
            return spawnHandler(state);
        }

        fn readRequest(state: *State) ReadError!void {
            if (state.request == null) try readHead(state);
            try readBody(state);
        }

        fn readHead(state: *State) ReadError!void {
            const ctx = state.context;
            const data = state.read_buf.items;

            const head_len = http_request.headLength(data, state.head_searched) orelse {
                state.head_searched = data.len;
                return if (data.len > max_head_size) HttpError.RequestHeaderFieldsTooLarge else error.NeedMore;
            };
            state.head_searched = 0;
            if (head_len > max_head_size) return HttpError.RequestHeaderFieldsTooLarge;

            const request = &(ctx.request_allocator.acquire() catch |err| {
                logger.err("There was an error initializing the request: {}", .{err});
                return err;
            }).request;
            state.request = request;
            state.head_len = head_len;

            http_request.parseRequest(request, data[0..head_len]) catch |err| {
                logger.debug("{}", .{err});
                return toHttpError(err, HttpError.BadRequest);
            };
            state.after_write = if (http_request.isKeepAlive(request)) .read_next else .close;

            state.max_payload_size = if (declaresBody(request)) ctx.routes.payloadLimit(request, ctx.max_payload_size) else ctx.max_payload_size;

            if (request.headers.get("Content-Length")) |header| {
                const content_length = std.fmt.parseInt(usize, header, 10) catch 0;
                if (content_length > state.max_payload_size) return HttpError.PayloadTooLarge;
                state.expected_len = head_len +| content_length;
            }

            if (request.headers.get("Expect")) |expect| {
                if (!std.ascii.eqlIgnoreCase(mem.trim(u8, expect, " \t"), "100-continue")) return HttpError.ExpectationFailed;
                if (declaresBody(request) and data.len == head_len) {
                    try sendContinue(state);
                }
            }
        }

        fn sendContinue(state: *State) error{WriteFailed}!void {
            var buf = uv.uv_buf_init(@constCast(continue_response.ptr), continue_response.len);
            const result = uv.uv_write(&state.continue_req, state.stream(), &buf, 1, onContinueWritten);
            if (result != 0) {
                logStreamError("Write", result);
                return error.WriteFailed;
            }
            state.continue_in_flight = true;
        }

        fn onContinueWritten(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(req.*.handle.*.data));
            state.continue_in_flight = false;
            if (state.phase == .closing) {
                tryFreeState(state);
                return;
            }
            if (status < 0) {
                logger.debug("Write error: {s}", .{uv.uv_strerror(status)});
                closeConnection(state);
            }
        }

        fn readBody(state: *State) ReadError!void {
            const max_payload_size = state.max_payload_size;
            const request = state.request.?;
            const body_data = state.read_buf.items[state.head_len..];

            const body_len = (http_request.bodyLength(request, body_data) catch return HttpError.BadRequest) orelse
                return if (body_data.len > max_payload_size) HttpError.PayloadTooLarge else error.NeedMore;
            if (body_len > max_payload_size) return HttpError.PayloadTooLarge;

            state.request_len = state.head_len + body_len;
            request.body = if (body_len > 0) body_data[0..body_len] else null;

            if (request.headers.get("Transfer-Encoding") != null) {
                // In place, so pipelined bytes after it are untouched.
                http_request.parseChunkedBody(request) catch return HttpError.BadRequest;
            }
        }

        fn spawnHandler(state: *State) DispatchResult {
            const ctx = state.context;

            stopReading(state);

            state.task = ctx.lio.spawnDetached(process, afterProcess, state, &state.task_owner) catch {
                logger.err("Failed to start a handler task", .{});
                discardRequest(state);
                setResponseAndSend(state, HttpError.ServiceUnavailable, .close);
                return .failed;
            };
            state.phase = .processing;
            armDeadline(state, .handler);

            // Deferring to the next idle phase cost ~25% throughput. This may free `state`.
            ctx.lio.drain();
            return .dispatched;
        }

        fn onWriteComplete(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(req.*.handle.*.data));

            state.write_in_flight = false;
            resetWriteBuf(state);
            if (state.borrowed_response) |response| {
                state.borrowed_response = null;
                finishRequest(state, response);
            }

            if (state.phase == .closing) {
                tryFreeState(state);
                return;
            }

            if (status < 0) {
                logStreamError("Write", status);
                closeConnection(state);
                return;
            }

            switch (state.after_write) {
                .close => {
                    closeConnection(state);
                    return;
                },
                .linger => {
                    lingeringClose(state);
                    return;
                },
                .read_next => {},
            }

            std.debug.assert(state.task == null);
            state.phase = .reading;
            armDeadline(state, .idle);

            // A buffered pipelined request gets no read event.
            if (state.read_buf.items.len > 0) {
                switch (tryDispatch(state)) {
                    .dispatched, .failed => return,
                    .need_more => {},
                }
            }

            startReading(state);
        }

        /// Runs in the handler's task, which keeps the state alive.
        fn startWebSocket(arg: *anyopaque, args: Upgrade.Start) anyerror!*WebSocketSession {
            const state: *State = @ptrCast(@alignCast(arg));
            const ctx = state.context;
            // The request has timed out or been dropped.
            if (state.phase != .processing) return error.Canceled;

            const upgraded = try ctx.allocator.create(Upgraded);
            errdefer ctx.allocator.destroy(upgraded);
            upgraded.* = .{
                .session = .init(ctx.lio.io(), ctx.allocator, .{ .max_message_size = args.max_message_size, .max_backlog = args.config.websocket.max_backlog }, .{ .context = state, .func = onWebSocketChange }),
                .ping_interval = util.milliseconds(args.config.websocket.ping_interval),
                .send_timeout = util.milliseconds(args.config.websocket.send_timeout),
                .handler_timeout = args.config.handler_timeout orelse ctx.handler_timeout,
            };
            const session = &upgraded.session;
            errdefer session.deinit();
            try http_response.appendHead(args.response, ctx.allocator, &session.output);
            try session.output.appendSlice(ctx.allocator, "\r\n");

            state.websocket = upgraded;
            state.phase = .upgraded;
            session.feed(state.read_buf.items[state.request_len..]);
            state.read_buf.items.len = state.request_len;

            armDeadline(state, .ping);
            startReading(state);
            serviceWebSocket(state);
            return session;
        }

        fn onWebSocketChange(arg: *anyopaque) void {
            serviceWebSocket(@ptrCast(@alignCast(arg)));
        }

        fn onWebSocketRead(state: *State, nread: isize) void {
            if (nread == 0) return;
            const ctx = state.context;
            const upgraded = state.websocket.?;
            if (nread < 0) {
                if (nread != uv.UV_EOF) logStreamError("Read", @intCast(nread));
                loseWebSocket(state);
            } else {
                upgraded.awaiting_pong = false;
                if (upgraded.stage == .open) armDeadline(state, .ping);
                upgraded.session.feed(ctx.websocket_buffer[0..@intCast(nread)]);
                serviceWebSocket(state);
            }
            ctx.lio.drain();
        }

        fn loseWebSocket(state: *State) void {
            state.websocket.?.session.lose();
            serviceWebSocket(state);
        }

        /// Acts on what changed in the session.
        fn serviceWebSocket(state: *State) void {
            if (state.phase != .upgraded) return;
            const upgraded = state.websocket.?;
            writeWebSocket(state);

            const status = upgraded.session.status();
            if (upgraded.stage != .ended and upgraded.paused != status.is_full) {
                upgraded.paused = status.is_full;
                if (status.is_full) stopReading(state) else startReading(state);
            }

            const flushed = !status.has_output and !state.write_in_flight;
            if (status.lost or (status.closed and flushed)) {
                endWebSocket(state, status.lost);
            } else if (status.close_queued and flushed and upgraded.stage == .open) {
                upgraded.stage = .closing;
                armDeadline(state, .linger);
                if (status.failed) _ = uv.uv_shutdown(&state.shutdown_req, state.stream(), onShutdown);
            }
        }

        /// The handle stays open while the handler runs, so that stopping the server finds it.
        fn endWebSocket(state: *State, lost: bool) void {
            const upgraded = state.websocket.?;
            if (state.task == null) return closeConnection(state);
            if (upgraded.stage == .ended) return;
            upgraded.stage = .ended;
            stopReading(state);
            state.context.deadlines.disarm(&state.send_deadline);
            if (!lost) _ = uv.uv_shutdown(&state.shutdown_req, state.stream(), onShutdown);
            armDeadline(state, .handler);
        }

        fn writeWebSocket(state: *State) void {
            const upgraded = state.websocket.?;
            if (state.write_in_flight or upgraded.stage == .ended) return;
            upgraded.session.takeOutput(&state.write_buf);
            const bytes = state.write_buf.items;
            if (bytes.len == 0) return;

            var buf = uv.uv_buf_init(bytes.ptr, @intCast(bytes.len));
            const result = uv.uv_write(&state.write_req, state.stream(), &buf, 1, onWebSocketWritten);
            if (result != 0) {
                logStreamError("Write", result);
                resetWriteBuf(state);
                upgraded.session.lose();
                return;
            }
            state.write_in_flight = true;
            armSendDeadline(state);
        }

        fn armSendDeadline(state: *State) void {
            const upgraded = state.websocket.?;
            upgraded.unsent = uv.uv_stream_get_write_queue_size(state.stream());
            state.context.deadlines.arm(&state.send_deadline, .send, upgraded.send_timeout);
        }

        fn onWebSocketWritten(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(req.*.handle.*.data));
            state.write_in_flight = false;
            resetWriteBuf(state);
            if (state.phase == .closing) return tryFreeState(state);

            const ctx = state.context;
            ctx.deadlines.disarm(&state.send_deadline);
            if (status < 0) {
                logStreamError("Write", status);
                state.websocket.?.session.lose();
            }
            serviceWebSocket(state);
            ctx.lio.drain();
        }

        fn onPingDue(state: *State) void {
            const upgraded = state.websocket.?;
            // While paused, a pong could not be seen.
            if (!upgraded.paused) {
                if (upgraded.awaiting_pong) {
                    logger.debug("WebSocket closing: the client did not answer a ping", .{});
                    return loseWebSocket(state);
                }
                upgraded.awaiting_pong = true;
                upgraded.session.ping();
            }
            armDeadline(state, .ping);
            serviceWebSocket(state);
        }

        fn onSendTimeout(state: *State) void {
            const is_progressing = uv.uv_stream_get_write_queue_size(state.stream()) < state.websocket.?.unsent;
            if (is_progressing) return armSendDeadline(state);
            logger.debug("WebSocket closing: the client stopped reading", .{});
            loseWebSocket(state);
        }

        fn stopWebSocket(state: *State) void {
            const upgraded = state.websocket.?;
            if (state.task) |task| state.context.lio.cancelTask(task);
            if (upgraded.stage == .ended) return;
            // Armed now, as the close frame may be stuck behind a slow client.
            upgraded.stage = .closing;
            armDeadline(state, .linger);
            upgraded.session.close(.going_away, "");
        }

        fn createResponse(ctx: *Context) !*Response {
            return &(try ctx.response_allocator.acquire()).response;
        }

        fn destroyResponse(ctx: *Context, response: *Response) void {
            ctx.response_allocator.release(http_response.slotOf(response));
        }

        fn releaseRequest(state: *State) void {
            const ctx = state.context;

            if (state.request) |request| {
                ctx.request_allocator.release(http_request.slotOf(request));
                state.request = null;
            }
            state.head_len = 0;
            state.expected_len = 0;
        }

        fn consumeRequestBytes(state: *State) void {
            const ctx = state.context;
            const items = state.read_buf.items;

            const remaining = items.len - state.request_len;
            mem.copyForwards(u8, items[0..remaining], items[state.request_len..]);
            state.read_buf.shrinkRetainingCapacity(remaining);
            state.request_len = 0;

            if (remaining == 0) util.shrinkOrClear(&state.read_buf, ctx.allocator, max_retained_buffer_size);
        }

        fn discardRequest(state: *State) void {
            const ctx = state.context;

            releaseRequest(state);
            state.read_buf.clearAndFree(ctx.allocator);
            state.head_searched = 0;
            state.request_len = 0;
        }

        fn setResponseAndSend(state: *State, http_error: HttpError, after_write: AfterWrite) void {
            std.debug.assert(after_write != .read_next);
            const ctx = state.context;

            disarmDeadline(state);
            state.after_write = after_write;

            const response = createResponse(ctx) catch |err| {
                logger.err("Error creating response: {}", .{err});
                closeConnection(state);
                return;
            };
            defer destroyResponse(ctx, response);

            failure.respond(ctx.routes.on_error, .{ .status = failure.statusOf(http_error), .err = http_error }, null, response);
            sendResponse(state, response, .copy);
        }

        /// The client may still be sending, so the connection lingers.
        fn handleErrorAndStopReading(state: *State, err: HttpError) void {
            stopReading(state);
            discardRequest(state);
            setResponseAndSend(state, err, .linger);
        }

        /// Closing with unread input sends a RST, which can destroy the error response. So
        /// half-close and discard input until the client closes or the deadline passes (RFC 9112
        /// §9.6).
        fn lingeringClose(state: *State) void {
            state.phase = .draining;
            if (uv.uv_shutdown(&state.shutdown_req, state.stream(), onShutdown) != 0) {
                closeConnection(state);
                return;
            }
            armDeadline(state, .linger);
            startReading(state);
        }

        fn onShutdown(_: [*c]uv.uv_shutdown_t, _: c_int) callconv(.c) void {}

        fn armDeadline(state: *State, kind: DeadlineKind) void {
            const ctx = state.context;
            ctx.deadlines.arm(&state.deadline, kind, switch (kind) {
                .idle => ctx.idle_timeout,
                .handler => if (state.websocket) |upgraded| upgraded.handler_timeout else ctx.handler_timeout,
                .linger => linger_timeout_ms,
                .ping => state.websocket.?.ping_interval,
                .send => unreachable, // `armSendDeadline`
            });
        }

        fn disarmDeadline(state: *State) void {
            state.context.deadlines.disarm(&state.deadline);
        }

        pub fn onDeadline(deadline: *Deadline, kind: DeadlineKind) void {
            const state: *State = if (kind == .send) @fieldParentPtr("send_deadline", deadline) else @fieldParentPtr("deadline", deadline);
            switch (kind) {
                .idle => onIdleTimeout(state),
                .handler => onHandlerTimeout(state),
                .linger => if (state.websocket != null) loseWebSocket(state) else closeConnection(state),
                .ping => onPingDue(state),
                .send => onSendTimeout(state),
            }
        }

        /// The task still owns the request until its next cancelation point ends it.
        fn onHandlerTimeout(state: *State) void {
            if (state.phase == .upgraded) return state.context.lio.cancelTask(state.task.?);
            std.debug.assert(state.phase == .processing);
            logger.debug("Request handler exceeded the timeout", .{});
            state.context.lio.cancelTask(state.task.?);
            setResponseAndSend(state, HttpError.RequestTimeout, .close);
        }

        fn onIdleTimeout(state: *State) void {
            std.debug.assert(state.phase == .reading);
            logger.debug("Connection closing due to inactivity", .{});
            stopReading(state);
            discardRequest(state);
            setResponseAndSend(state, HttpError.RequestTimeout, .close);
        }

        /// The state is freed once the close callback has run and no task or write is pending.
        fn closeConnection(state: *State) void {
            if (state.phase == .closing) return;
            state.phase = .closing;

            if (state.task) |task| {
                const ctx = state.context;
                ctx.lio.cancelTask(task);
            }

            disarmDeadline(state);
            state.context.deadlines.disarm(&state.send_deadline);
            uv.uv_close(@ptrCast(&state.client), onHandleClosed);
        }

        fn onHandleClosed(handle: [*c]uv.uv_handle_t) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(handle.*.data));
            state.stream_open = false;
            tryFreeState(state);
        }

        fn tryFreeState(state: *State) void {
            if (state.stream_open or state.task != null or state.write_in_flight or state.continue_in_flight) {
                return;
            }

            const ctx = state.context;
            const allocator = ctx.allocator;

            discardRequest(state);
            state.write_buf.deinit(allocator);
            if (state.websocket) |upgraded| {
                upgraded.session.deinit();
                allocator.destroy(upgraded);
            }

            logger.debug("Connection closed", .{});
            ctx.state_allocator.release(state);
            ctx.connections -= 1;
        }

        fn allocBuffer(handle: [*c]uv.uv_handle_t, _: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(handle.*.data));
            const ctx = state.context;
            if (state.phase == .upgraded) {
                buf.* = uv.uv_buf_init(&ctx.websocket_buffer, ctx.websocket_buffer.len);
                return;
            }

            const old_items = state.read_buf.items;
            const missing = state.expected_len -| old_items.len;
            const wanted = if (missing > 0) @min(missing, max_body_reserve) else read_chunk_size;
            state.read_buf.ensureUnusedCapacity(ctx.allocator, wanted) catch |err| {
                logger.err("Error growing the read buffer: {}", .{err});
                buf.* = uv.uv_buf_init(null, 0);
                return;
            };

            // Growing may have moved the buffer under a parsed head.
            if (state.request) |request| {
                if (state.read_buf.items.ptr != old_items.ptr) {
                    transferBufferSlices(request, old_items, state.read_buf.items);
                }
            }

            const spare = state.read_buf.unusedCapacitySlice();
            const len: c_uint = @intCast(@min(spare.len, std.math.maxInt(c_uint)));
            buf.* = uv.uv_buf_init(spare.ptr, len);
        }
    };
}

fn declaresBody(request: *Request) bool {
    if (request.headers.get("Transfer-Encoding") != null) return true;
    const content_length = request.headers.get("Content-Length") orelse return false;
    return !mem.eql(u8, content_length, "0");
}

const continue_response = "HTTP/1.1 100 Continue\r\n\r\n";

fn transferBufferSlice(old_buffer: []u8, old_slice: []u8, new_buffer: []u8) []u8 {
    const old_buffer_pointer = @intFromPtr(old_buffer.ptr);
    const old_slice_pointer = @intFromPtr(old_slice.ptr);
    const offset = old_slice_pointer - old_buffer_pointer;
    return new_buffer[offset .. offset + old_slice.len];
}

// The old buffer is already freed: only its addresses are used.
fn transferBufferSlices(request: *Request, old_buffer: []u8, new_buffer: []u8) void {
    request.path = transferBufferSlice(old_buffer, @constCast(request.path), new_buffer);
    request.version = transferBufferSlice(old_buffer, @constCast(request.version), new_buffer);
    std.debug.assert(request.body == null);

    const slot = http_request.slotOf(request);
    transferFields(&slot.headers, old_buffer, new_buffer);
    transferFields(&slot.query_params, old_buffer, new_buffer);
    http_request.syncFields(request);
}

fn transferFields(fields: *Fields, old_buffer: []u8, new_buffer: []u8) void {
    for (fields.list.items) |*field| {
        field.name = transferBufferSlice(old_buffer, @constCast(field.name), new_buffer);
        field.value = transferBufferSlice(old_buffer, @constCast(field.value), new_buffer);
    }
}

const testing = std.testing;

test "initPools frees what it allocated when it runs out of memory" {
    const TestConnection = Connection(void);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(allocator: mem.Allocator) !void {
            var ctx: TestConnection.Context = undefined;
            ctx.allocator = allocator;
            ctx.pool_size = 2;
            try ctx.initPools();
            ctx.deinitPools();
        }
    }.f, .{});
}

test "prunePools trims every pool down to the window's peak, never below pool_size" {
    const TestConnection = Connection(void);
    var ctx: TestConnection.Context = undefined;
    ctx.pool_size = 2;
    ctx.allocator = testing.allocator;
    try ctx.initPools();
    defer ctx.deinitPools();

    var states: [5]*TestConnection = undefined;
    for (&states) |*state| state.* = try ctx.state_allocator.acquire();
    for (states) |state| ctx.state_allocator.release(state);

    ctx.prunePools();
    try testing.expectEqual(@as(usize, 5), ctx.state_allocator.all.len());
    ctx.prunePools();
    try testing.expectEqual(@as(usize, 2), ctx.state_allocator.all.len());
    try testing.expectEqual(@as(usize, 2), ctx.request_allocator.all.len());
}
