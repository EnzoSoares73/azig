//! One client connection: reading requests, running their handlers and writing responses, on a
//! libuv loop.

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
const logger = std.log.scoped(.server);

/// Largest accepted request head (request line + headers). Larger heads get a 431.
const max_head_size: usize = suggested_buffer_size;
/// Read/write buffers that grew past this are freed once empty, so one large message does not
/// pin memory for the whole connection.
const max_retained_buffer_size: usize = suggested_buffer_size;
/// Handlers' bodies from this size on are written from their own memory instead of being copied
/// after the head. Below it, not copying gains nothing measurable and holds them for longer.
const min_borrowed_body_size: usize = 16 * 1024;
/// Most buffer space reserved ahead for a body whose `Content-Length` is known, so that declaring a
/// large body does not cost the server more than this until the body arrives.
const max_body_reserve: usize = 1024 * 1024;
/// How long a connection rejected mid-request keeps draining input (see lingeringClose).
const linger_timeout_ms: u64 = 2000;

// Requests are created and released only on the loop's own context, never by handler tasks.
const RequestPool = ReusePool(http_request.Slot, http_request);
const ResponsePool = ReusePool(http_response.Slot, http_response);

const Phase = enum {
    reading,
    processing,
    writing,
    draining,
    closing,
};

const AfterWrite = enum {
    read_next,
    close,
    linger,
};

const BodyMode = enum {
    none,
    copy,
    borrow,
};

const DispatchResult = enum {
    /// A complete request was handed to a handler task.
    dispatched,
    /// The buffered bytes don't hold a complete request yet.
    need_more,
    /// The request was rejected (an error response is being sent) or the connection closed.
    failed,
};

const ReadError = HttpError || error{ NeedMore, OutOfMemory, WriteFailed };

/// What a task's stall is reported as.
pub const TaskOwner = union(enum) {
    connection: *anyopaque,
    job: []const u8,
};

/// A client that disconnects is routine; only other failures are logged as errors.
fn logStreamError(comptime operation: []const u8, status: c_int) void {
    switch (status) {
        uv.UV_ECONNRESET, uv.UV_ECONNABORTED, uv.UV_EPIPE => logger.debug(operation ++ " error: {s}", .{uv.uv_strerror(status)}),
        else => logger.err(operation ++ " error: {s}", .{uv.uv_strerror(status)}),
    }
}

// Connection invariants:
// - Reading runs only in `.reading` and `.draining`; while processing, the handler task
//   owns the request and its buffer.
// - `after_write` (set on parse or error response) decides where `.writing` goes.
// - The state goes back to the pool only once its TCP stream (its only handle) is closed
//   and no task or write is pending. Timeouts are deadline-list entries, not handles.
pub fn Connection(comptime RequestContext: type) type {
    return struct {
        context: *Context,
        client: uv.uv_tcp_t,
        /// Unconsumed bytes: the current request, maybe followed by a pipelined one. The parsed
        /// request points into it; libuv reads into its spare capacity (see allocBuffer). Kept
        /// across keep-alive requests.
        read_buf: std.ArrayList(u8),
        phase: Phase,
        after_write: AfterWrite,
        /// Length of the current request's head; valid while `request` is set.
        head_len: usize,
        /// Bytes of `read_buf` already searched for the end of a head, while there is none.
        head_searched: usize,
        /// Head + declared body length while reading a request with a `Content-Length`, else 0.
        expected_len: usize,
        /// Head + body length of the request being processed.
        request_len: usize,
        request: ?*Request,
        /// The current request's context, for its middlewares and handler. Each request starts with
        /// a fresh `.{}`, so a handler never reads a context no middleware set.
        request_context: RequestContext,
        /// Set by the handler task in `process`, consumed in `afterProcess`.
        response: ?*Response,
        /// The handler task; non-null from dispatch until afterProcess, whatever the phase
        /// (a timed-out task keeps running until its next cancelation point).
        task: ?Task,
        /// Serialized response. Untouchable while `write_in_flight`; then cleared, capacity kept.
        write_buf: std.ArrayList(u8),
        /// True from uv_write until onWriteComplete. Not implied by the phase: a write can
        /// still be in flight once the connection is `.closing`.
        write_in_flight: bool,
        /// The response write's; in use while `write_in_flight`.
        write_req: uv.uv_write_t,
        /// The response whose body the write in flight reads. It and `request`, which the body
        /// may point into, are released once the write completes.
        borrowed_response: ?*Response,
        /// The current request's body limit: its route's `max_payload_size`, or the server's.
        max_payload_size: u64,
        /// A `100 Continue` is being written; the state must outlive it.
        continue_in_flight: bool,
        continue_req: uv.uv_write_t,
        shutdown_req: uv.uv_shutdown_t,
        /// False once the stream's close callback has run.
        stream_open: bool,
        deadline: Deadline,
        task_owner: TaskOwner,

        const State = @This();
        const StatePool = ReusePool(State, reuse_pool.Plain(State));

        /// What the connections of one event loop share. One per worker.
        pub const Context = struct {
            allocator: mem.Allocator,
            request_allocator: RequestPool,
            response_allocator: ResponsePool,
            state_allocator: StatePool,
            /// The fewest objects `prunePools` leaves in each pool.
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
            /// Connections whose state has not been freed yet, rejected ones included.
            connections: u32,
            /// Every connection's.
            deadlines: Deadlines,
            max_payload_size: u64,

            /// Preallocates `ctx.pool_size` objects per pool, from `ctx.allocator`.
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

            /// Frees the pooled objects the loop's busiest moment since the last call didn't need.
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

        /// For `uv_walk`, once the listener is closing: any other open TCP handle is a connection.
        pub fn closeHandle(handle: [*c]uv.uv_handle_t, _: ?*anyopaque) callconv(.c) void {
            if (uv.uv_is_closing(handle) != 0) return;

            if (uv.uv_handle_get_type(handle) == @as(uv.uv_handle_type, uv.UV_TCP)) {
                const state: *State = @ptrCast(@alignCast(handle.*.data));
                closeConnection(state);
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
                // Responses are written in one go, so there is nothing to gain from Nagle's algorithm.
                _ = uv.uv_tcp_nodelay(&state.client, 1);
                armDeadline(state, .idle);
                startReading(state);
            }
        }

        fn startReading(state: *State) void {
            std.debug.assert(state.phase == .reading or state.phase == .draining);
            _ = uv.uv_read_start(state.stream(), allocBuffer, onRead);
        }

        fn stopReading(state: *State) void {
            _ = uv.uv_read_stop(state.stream());
        }

        /// Serializes the response into the connection's write buffer and starts writing it.
        /// Unless its body was borrowed, the response can be destroyed as soon as this returns.
        fn sendResponse(state: *State, response: *Response, mode: BodyMode) void {
            const ctx = state.context;
            const allocator = ctx.allocator;

            std.debug.assert(!state.write_in_flight);

            var borrowed: ?[]const u8 = if (mode == .borrow) response.body else null;
            if (borrowed) |body| {
                if (body.len < min_borrowed_body_size) borrowed = null;
            }

            http_response.serializeInto(response, allocator, &state.write_buf, mode != .none and borrowed == null) catch |err| {
                // Out of memory: send a plain 500 instead, which is smaller.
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

        /// Runs on the loop's own context once the handler task has finished.
        fn afterProcess(arg: *anyopaque) void {
            const state: *State = @ptrCast(@alignCast(arg));
            state.task = null;
            const response = state.response;
            state.response = null;

            // Any other phase means the response slot is no longer ours: the handler timed out
            // and a 408 was sent instead (`.writing`), or the connection is `.closing`.
            if (state.phase == .processing) {
                // No timeout while writing; onWriteComplete re-arms it for keep-alive.
                disarmDeadline(state);
                if (response) |r| {
                    // HEAD: the GET response's headers (Content-Length included), no body.
                    sendResponse(state, r, if (state.request.?.method == .HEAD) .none else .borrow);
                    if (state.borrowed_response != null) return;
                } else {
                    setResponseAndSend(state, HttpError.InternalServerError, .close);
                }
            }

            finishRequest(state, response);

            if (state.phase == .closing) {
                tryFreeState(state);
            }
        }

        /// Releases the request and its response once nothing reads them anymore.
        fn finishRequest(state: *State, response: ?*Response) void {
            if (response) |r| destroyResponse(state.context, r);
            releaseRequest(state);
            consumeRequestBytes(state);
        }

        /// The handler task. Runs as a fiber on the loop thread, so it can wait (through the Io
        /// it passes to the handler) without blocking the loop.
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
            const dispatch: Dispatch = .init(ctx.routes, ctx.lio.io(), ctx.injected, request_context, request, response);
            // Any other phase means the request has already timed out or been dropped.
            if (state.phase == .processing) {
                if (dispatch.handler_timeout) |timeout| ctx.deadlines.arm(&state.deadline, .handler, timeout);
            }
            _ = dispatch.run();
        }

        fn onRead(handle: [*c]uv.uv_stream_t, nread: isize, buf: [*c]const uv.uv_buf_t) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(handle.*.data));

            if (buf.*.base == null) {
                logger.debug("Closing connection", .{});
                closeConnection(state);
                return;
            }

            // libuv's EAGAIN: nothing read, connection fine.
            if (nread == 0) {
                return;
            }

            // Only `.reading` keeps the bytes. While `.draining` they are dropped (the spare
            // capacity is reused) and the linger deadline is left alone. Elsewhere reading is
            // stopped; libuv (1.53) never reports a read after uv_read_stop, but if it did, the
            // bytes are dropped rather than appended to a possibly cleared buffer.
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

            // libuv read into read_buf's spare capacity (see allocBuffer).
            const new_read: usize = @intCast(nread);
            std.debug.assert(buf.*.base == state.read_buf.unusedCapacitySlice().ptr);
            std.debug.assert(new_read <= state.read_buf.unusedCapacitySlice().len);
            state.read_buf.items.len += new_read;

            _ = tryDispatch(state);
        }

        /// Looks at the buffered bytes and, once they hold a complete request, parses it and
        /// starts a handler task for it. Bytes after the request (a pipelined request) stay in
        /// the buffer and are looked at once the response has been written.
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

        /// Parses the request head, once it is complete, into a new `state.request`.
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

            // Reject an oversized body up front instead of buffering it first.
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

        /// Sets the body of the parsed request once all of it has been buffered.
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
                // bodyLength only accepts chunked. Decoding happens in place, within this
                // request's bytes, so any pipelined bytes after it are untouched.
                http_request.parseChunkedBody(request) catch return HttpError.BadRequest;
            }
        }

        fn spawnHandler(state: *State) DispatchResult {
            const ctx = state.context;

            // The task now owns the request: no reading until the response is written
            // (onWriteComplete).
            stopReading(state);

            state.task = ctx.lio.spawnDetached(process, afterProcess, state, &state.task_owner) catch {
                logger.err("Failed to start a handler task", .{});
                discardRequest(state);
                setResponseAndSend(state, HttpError.ServiceUnavailable, .close);
                return .failed;
            };
            state.phase = .processing;
            // The route's own timeout, if it has one, replaces it (see process).
            armDeadline(state, .handler);

            // Run the handler now, not in the next idle phase: deferring cost ~25% throughput
            // under load. afterProcess may free `state` here, so callers must not touch it after.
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

            // A keep-alive response is only sent after the handler finished.
            std.debug.assert(state.task == null);
            state.phase = .reading;
            armDeadline(state, .idle);

            // A fully buffered pipelined request gets no read event: handle it now.
            if (state.read_buf.items.len > 0) {
                switch (tryDispatch(state)) {
                    .dispatched, .failed => return,
                    .need_more => {},
                }
            }

            startReading(state);
        }

        fn createResponse(ctx: *Context) !*Response {
            return &(try ctx.response_allocator.acquire()).response;
        }

        fn destroyResponse(ctx: *Context, response: *Response) void {
            ctx.response_allocator.release(http_response.slotOf(response));
        }

        /// Releases the parsed request (if any). Its bytes stay in the read buffer.
        fn releaseRequest(state: *State) void {
            const ctx = state.context;

            if (state.request) |request| {
                ctx.request_allocator.release(http_request.slotOf(request));
                state.request = null;
            }
            state.head_len = 0;
            state.expected_len = 0;
        }

        /// Drops the bytes of the request that was just processed, keeping anything after it
        /// (the start of a pipelined request).
        fn consumeRequestBytes(state: *State) void {
            const ctx = state.context;
            const items = state.read_buf.items;

            const remaining = items.len - state.request_len;
            mem.copyForwards(u8, items[0..remaining], items[state.request_len..]);
            state.read_buf.shrinkRetainingCapacity(remaining);
            state.request_len = 0;

            if (remaining == 0) util.shrinkOrClear(&state.read_buf, ctx.allocator, max_retained_buffer_size);
        }

        /// Releases the request and every buffered byte.
        fn discardRequest(state: *State) void {
            const ctx = state.context;

            releaseRequest(state);
            state.read_buf.clearAndFree(ctx.allocator);
            state.head_searched = 0;
            state.request_len = 0;
        }

        /// Sends an error response; once it has been written, the connection is closed the way
        /// `after_write` says (`.close` or `.linger`).
        fn setResponseAndSend(state: *State, http_error: HttpError, after_write: AfterWrite) void {
            std.debug.assert(after_write != .read_next);
            const ctx = state.context;

            // No timeout: the connection closes once the write completes.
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

        /// Rejects the request being read. The client may still be sending it (e.g. the body
        /// of a 413), so the connection is closed with lingeringClose once the response is out.
        fn handleErrorAndStopReading(state: *State, err: HttpError) void {
            stopReading(state);
            discardRequest(state);
            setResponseAndSend(state, err, .linger);
        }

        /// Closing a socket with unread input sends a RST, which can destroy the error response
        /// before the client reads it. So (RFC 9112 §9.6) half-close, sending a FIN after the
        /// response, and discard input until the client closes or linger_timeout_ms passes.
        fn lingeringClose(state: *State) void {
            state.phase = .draining;
            if (uv.uv_shutdown(&state.shutdown_req, state.stream(), onShutdown) != 0) {
                closeConnection(state);
                return;
            }
            armDeadline(state, .linger);
            startReading(state);
        }

        fn onShutdown(_: [*c]uv.uv_shutdown_t, _: c_int) callconv(.c) void {
            // The connection closes on EOF, a read error or the linger deadline. shutdown_req
            // lives in State, freed only after the close callback, which libuv runs after the
            // shutdown completes or is canceled.
        }

        fn armDeadline(state: *State, kind: DeadlineKind) void {
            const ctx = state.context;
            ctx.deadlines.arm(&state.deadline, kind, switch (kind) {
                .idle => ctx.idle_timeout,
                .handler => ctx.handler_timeout,
                .linger => linger_timeout_ms,
            });
        }

        fn disarmDeadline(state: *State) void {
            state.context.deadlines.disarm(&state.deadline);
        }

        pub fn onDeadline(deadline: *Deadline, kind: DeadlineKind) void {
            const state: *State = @fieldParentPtr("deadline", deadline);
            switch (kind) {
                .idle => onIdleTimeout(state),
                .handler => onHandlerTimeout(state),
                .linger => closeConnection(state),
            }
        }

        // Both deadlines are disarmed while writing, so neither races a write.

        /// Answers 408 and cancels the handler (its current or next cancelation point returns
        /// error.Canceled). The task still owns the request; the phase becomes `.writing`, so
        /// afterProcess drops its response and only releases the request.
        fn onHandlerTimeout(state: *State) void {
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

        /// Starts closing the connection's stream. The state is freed once its close callback
        /// has run and no handler task or write is pending.
        fn closeConnection(state: *State) void {
            if (state.phase == .closing) return;
            state.phase = .closing;

            // Nobody is left to receive the response.
            if (state.task) |task| {
                const ctx = state.context;
                ctx.lio.cancelTask(task);
            }

            disarmDeadline(state);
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

            logger.debug("Connection closed", .{});
            ctx.state_allocator.release(state);
            ctx.connections -= 1;
        }

        fn allocBuffer(handle: [*c]uv.uv_handle_t, _: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(handle.*.data));
            const ctx = state.context;

            const old_items = state.read_buf.items;
            const missing = state.expected_len -| old_items.len;
            const wanted = if (missing > 0) @min(missing, max_body_reserve) else read_chunk_size;
            state.read_buf.ensureUnusedCapacity(ctx.allocator, wanted) catch |err| {
                logger.err("Error growing the read buffer: {}", .{err});
                buf.* = uv.uv_buf_init(null, 0);
                return;
            };

            // Growing may have moved the buffer under an already parsed head (body still arriving).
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

// Rebases a parsed head's slices after the read buffer moved. The old buffer is already
// freed: only its addresses are used.
fn transferBufferSlices(request: *Request, old_buffer: []u8, new_buffer: []u8) void {
    request.path = transferBufferSlice(old_buffer, @constCast(request.path), new_buffer);
    request.version = transferBufferSlice(old_buffer, @constCast(request.version), new_buffer);
    std.debug.assert(request.body == null); // Only set once no more is read.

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
