//! The HTTP server: connections, request dispatch and deadlines, on libuv loops.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const uv = @import("uv");
const Config = @import("../config.zig").Config;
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
const Router = routing.Router;
const Dispatch = @import("../routing/dispatch.zig").Dispatch;
const checkRequestContext = @import("../routing/dispatch.zig").checkRequestContext;
const util = @import("../util.zig");

const sync = @import("../io/sync.zig");
const Libuv = @import("../io/libuv.zig").Libuv;
const OffloadPool = @import("../io/offload_pool.zig").OffloadPool;
const Task = @import("../io/libuv.zig").Task;
const GenericWorker = @import("worker.zig").Worker;
const scheduler = @import("../jobs/scheduler.zig");
const job_mod = @import("../jobs/job.zig");
const supervisor = @import("supervisor.zig");
const sockets = @import("sockets.zig");
const logger = std.log.scoped(.server);

const ClientPool = ReusePool(uv.uv_tcp_t, reuse_pool.Plain(uv.uv_tcp_t));
const WriteReqPool = ReusePool(uv.uv_write_t, reuse_pool.Plain(uv.uv_write_t));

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
/// Pooled objects a traffic peak left behind are freed one to two intervals after it.
const pool_prune_interval_ms: u64 = 60_000;

pub fn Server(comptime Injected: type, comptime RequestContext: type) type {
    comptime checkRequestContext(RequestContext);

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

    // What a task's stall is reported as (see onStall).
    const TaskOwner = union(enum) {
        connection: *anyopaque,
        job: []const u8,
    };

    const DeadlineKind = enum {
        none,
        /// `Context.idle_timeout`: nothing received while reading.
        idle,
        /// `Context.handler_timeout`, or the route's: a handler taking too long.
        handler,
        /// `linger_timeout_ms`.
        linger,
    };

    return struct {
        allocator: mem.Allocator,
        config: Config = .{},
        injected: Injected,
        routes: routing.Table,

        // `stop()` may run on any thread, so it only wakes loops through each `stop_signal`
        // (uv_async_send is libuv's only thread-safe call). `mutex` guards the fields below and
        // every `stop_signal`, so stop() never sends on a closing or freed handle.
        mutex: std.Io.Mutex = .init,
        stop_requested: bool = false,
        workers: []Worker = &.{},
        /// Set in the supervisor process while `start()` runs.
        supervisor: ?*Supervisor = null,
        /// The bound port while listening (resolves port 0).
        bound_port: u16 = 0,
        /// Where offloaded handlers and `offload` calls run, while `start()` runs.
        offload_pool: ?*OffloadPool = null,
        /// Must outlive the server.
        jobs: []const Job = &.{},
        /// One per job of `jobs`, while `start()` runs.
        job_runs: []JobRun = &.{},

        const Self = @This();

        const State = struct {
            context: *Context,
            stream: [*c]uv.uv_stream_t,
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
            /// The current request's context, for its middlewares and handler.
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
            /// The deadline list the connection is in (see armDeadline).
            deadline_kind: DeadlineKind,
            /// Loop time (uv_now) of expiry; valid unless `deadline_kind` is `.none`.
            deadline: u64,
            deadline_node: std.DoublyLinkedList.Node,
            task_owner: TaskOwner,
        };

        const StatePool = ReusePool(State, reuse_pool.Plain(State));

        /// One per worker.
        const Context = struct {
            allocator: mem.Allocator,
            request_allocator: *RequestPool,
            response_allocator: *ResponsePool,
            client_allocator: *ClientPool,
            write_req_allocator: *WriteReqPool,
            state_allocator: *StatePool,
            /// The fewest objects `prunePools` leaves in each pool.
            pool_size: u16,
            injected: *const Injected,
            routes: routing.Table,
            lio: *Libuv,
            /// Milliseconds.
            idle_timeout: u64,
            /// Milliseconds.
            handler_timeout: u64,
            max_connections: u32,
            /// Connections whose state has not been freed yet, rejected ones included.
            connections: u32,
            /// Drives every connection's deadline. One sorted list per kind; re-arming moves a
            /// connection to the tail, which is O(1) without libuv (except past handlers with a
            /// longer timeout), and the timer only tracks the earliest head. See armDeadline and onDeadlineTimer.
            deadline_timer: uv.uv_timer_t,
            /// Loop time `deadline_timer` is due, null if stopped. May precede every deadline (its
            /// connection was disarmed); it then just reschedules.
            deadline_timer_due: ?u64,
            idle_list: std.DoublyLinkedList,
            handler_list: std.DoublyLinkedList,
            linger_list: std.DoublyLinkedList,
            max_payload_size: u64,
        };

        pub const StartError = error{
            InvalidJobInterval,
            LoopInitFailed,
            ServerInitFailed,
            InvalidListenAddress,
            BindFailed,
            ListenFailed,
            StopSignalInitFailed,
            InterruptSignalInitFailed,
            IoInitFailed,
            WorkerSpawnFailed,
            WorkerChannelFailed,
        };

        const WorkerError = StartError || mem.Allocator.Error;

        const internals = .{
            .Server = Self,
            .Context = Context,
            .Error = WorkerError,
            .initPools = initPools,
            .serverJobs = serverJobs,
            .watchStopSignals = watchStopSignals,
            .publishStopSignal = publishStopSignal,
            .unpublishStopSignal = unpublishStopSignal,
            .onInterrupt = onInterrupt,
            .onTerminate = onTerminate,
            .setBoundPort = setBoundPort,
            .logRoutes = logRoutes,
            .closeConnectionHandle = closeConnectionHandle,
            .onConnection = onConnection,
            .onStall = onStall,
            .isStopping = isStopping,
            .lock = lock,
            .unlock = unlock,
        };
        const Worker = GenericWorker(internals);
        const Supervisor = supervisor.Supervisor(internals);
        const Source = Worker.Source;

        const Mode = enum { threads, processes, worker_process };
        const Plan = struct {
            mode: Mode,
            processes: usize,
            threads: usize,
            /// The supervisor's slot of this worker process; 0 without a supervisor.
            slot: usize = 0,
        };

        /// A user-defined job: `.every(name, interval, f, .{})`. See `Job.every`.
        pub const Job = job_mod.Job(Injected);

        /// A job of `jobs` as the event loops run it: the server's, with its stall owner.
        const JobRun = struct {
            server: *Self,
            job: *const Job,
            owner: TaskOwner,
        };

        pub const Options = if (@typeInfo(Injected).@"struct".field_types.len == 0) struct {
            config: Config = .{},
            inject: Injected = .{},
            /// Must outlive the server.
            jobs: []const Job = &.{},
        } else struct {
            config: Config = .{},
            inject: Injected,
            /// Must outlive the server.
            jobs: []const Job = &.{},
        };

        /// Call `deinit` after `start()` has returned. `router` is compiled at comptime; invalid
        /// route trees fail to compile.
        pub fn init(allocator: mem.Allocator, comptime router: Router, options: Options) Self {
            return .{
                .allocator = allocator,
                .config = options.config,
                .injected = options.inject,
                .jobs = options.jobs,
                .routes = routing.Compiled(Injected, RequestContext, router).table,
            };
        }

        /// `init`, `start` and `deinit`.
        pub fn run(allocator: mem.Allocator, comptime router: Router, options: Options) WorkerError!void {
            var server = init(allocator, router, options);
            defer server.deinit();
            try server.start();
        }

        pub fn deinit(self: *Self) void {
            self.* = undefined;
        }

        /// Runs the server (see `Config.workers`). Blocks until `stop()` is called (from any
        /// thread) and every connection and in-flight request has wound down. Fails if a loop
        /// cannot be set up or the address cannot be bound.
        pub fn start(self: *Self) WorkerError!void {
            const plan = planFor(self.config);
            if (plan.mode != .worker_process) logger.info("Starting server", .{});

            for (self.jobs) |job| {
                if (job.interval.nanoseconds <= 0) {
                    logger.warn("Job '{s}' has an interval of {f}; it must be positive", .{ job.name, job.interval });
                    return error.InvalidJobInterval;
                }
            }
            const job_runs = try self.allocator.alloc(JobRun, self.jobs.len);
            defer self.allocator.free(job_runs);
            for (job_runs, self.jobs) |*job_run, *job| job_run.* = .{ .server = self, .job = job, .owner = .{ .job = job.name } };
            self.job_runs = job_runs;
            defer self.job_runs = &.{};

            // The supervisor's workers are processes.
            const workers = try self.allocator.alloc(Worker, if (plan.mode == .processes) 0 else plan.threads);
            defer self.allocator.free(workers);
            for (workers, 0..) |*worker, index| worker.* = .{ .server = self, .index = index, .slot = plan.slot };

            var process_supervisor: Supervisor = .{ .server = self, .processes = plan.processes, .threads = plan.threads };
            {
                self.lock();
                defer self.unlock();
                self.workers = workers;
                if (plan.mode == .processes) self.supervisor = &process_supervisor;
            }
            defer {
                self.lock();
                self.workers = &.{};
                self.supervisor = null;
                self.bound_port = 0;
                self.stop_requested = false;
                self.unlock();
            }

            // Shared by this process's workers; its threads start lazily.
            var offload_pool: OffloadPool = .init(self.allocator, self.config.workers.offload_threads orelse cpuCount());
            defer offload_pool.deinit();
            self.offload_pool = &offload_pool;
            defer self.offload_pool = null;

            const result = switch (plan.mode) {
                .processes => if (comptime supervisor.supported) process_supervisor.run() else unreachable,
                .threads, .worker_process => self.runWorkers(workers, plan.mode),
            };
            for (workers) |*worker| {
                if (worker.thread) |thread| thread.join();
            }
            try result;
            for (workers) |*worker| {
                if (worker.start_error) |err| return err;
            }
            if (plan.mode != .worker_process) logger.info("Server stopped", .{});
        }

        /// Runs the first worker on this thread and the others on their own.
        fn runWorkers(self: *Self, workers: []Worker, mode: Mode) WorkerError!void {
            var listeners: []sockets.Socket = &.{};
            defer self.allocator.free(listeners);
            if (mode == .threads) {
                listeners = try self.allocator.alloc(sockets.Socket, workers.len);
                const port = sockets.listen(self.allocator, self.config, listeners, sockets.usesReusePort(self.config)) catch |err| {
                    self.allocator.free(listeners);
                    listeners = &.{};
                    return err;
                };
                self.lock();
                self.bound_port = port;
                self.unlock();
            }
            const Sources = struct {
                sockets: []sockets.Socket,
                fn get(sources: @This(), index: usize) Source {
                    if (sources.sockets.len > 0) return .{ .socket = sources.sockets[index] };
                    return .{ .supervisor = @intCast(supervisor.first_channel_fd + index) };
                }
            };
            const sources: Sources = .{ .sockets = listeners };

            for (workers[1..], 1..) |*worker, index| {
                worker.thread = std.Thread.spawn(.{}, Worker.threadMain, .{ worker, sources.get(index) }) catch |err| {
                    logger.warn("Failed to spawn a worker thread: {}", .{err});
                    if (listeners.len > 0) for (listeners[index..]) |socket| sockets.close(socket);
                    worker.fail(error.WorkerSpawnFailed);
                    break;
                };
            }
            try workers[0].run(sources.get(0));
        }

        fn lock(self: *Self) void {
            self.mutex.lockUncancelable(sync.io());
        }

        fn unlock(self: *Self) void {
            self.mutex.unlock(sync.io());
        }

        fn isStopping(self: *Self) bool {
            self.lock();
            defer self.unlock();
            return self.stop_requested;
        }

        fn planFor(config: Config) Plan {
            const processes = config.workers.processes orelse cpuCount();
            const threads = @max(1, config.workers.threads orelse cpuCount() / @max(1, processes));
            if (processes == 0) return .{ .mode = .threads, .processes = 0, .threads = threads };
            if (!supervisor.supported) {
                logger.warn("Worker processes are not supported on this platform, running every worker as a thread", .{});
                return .{ .mode = .threads, .processes = 0, .threads = processes * threads };
            }
            if (supervisor.workerSlot()) |slot| return .{ .mode = .worker_process, .processes = 1, .threads = threads, .slot = slot };
            return .{ .mode = .processes, .processes = processes, .threads = threads };
        }

        fn cpuCount() usize {
            return std.Thread.getCpuCount() catch |err| {
                logger.warn("Failed to get the CPU count, using 1: {}", .{err});
                return 1;
            };
        }

        /// For a worker process, once it has received its listener.
        fn setBoundPort(self: *Self, server: *uv.uv_tcp_t) void {
            const port = sockets.boundPort(server) orelse return;
            self.lock();
            defer self.unlock();
            self.bound_port = port;
        }

        /// Watches SIGINT and, except on Windows, SIGTERM. Returns the SIGTERM watcher, if any.
        fn watchStopSignals(self: *Self, loop: *uv.uv_loop_t, interrupt: *uv.uv_signal_t, terminate: *uv.uv_signal_t, callback: uv.uv_signal_cb) StartError!?*uv.uv_signal_t {
            try watchSignal(self, loop, interrupt, uv.SIGINT, callback);
            if (builtin.os.tag == .windows) return null;
            try watchSignal(self, loop, terminate, uv.SIGTERM, callback);
            return terminate;
        }

        /// Makes `signal` reachable from stop() through `slot`. If stop() already ran, sends it
        /// now so the loop shuts down as soon as it runs.
        fn publishStopSignal(self: *Self, slot: *?*uv.uv_async_t, signal: *uv.uv_async_t) void {
            self.lock();
            defer self.unlock();
            slot.* = signal;
            if (self.stop_requested) _ = uv.uv_async_send(signal);
        }

        /// From then on stop() won't touch the signal, so it can be closed.
        fn unpublishStopSignal(self: *Self, slot: *?*uv.uv_async_t) void {
            self.lock();
            defer self.unlock();
            slot.* = null;
        }

        /// SIGINT is a console Ctrl+C event on Windows. One-shot: a second Ctrl+C gets the default
        /// behaviour and kills the process.
        fn watchSignal(self: *Self, loop: *uv.uv_loop_t, signal: *uv.uv_signal_t, signum: c_int, callback: uv.uv_signal_cb) StartError!void {
            try util.uvCheck(uv.uv_signal_init(loop, signal), "initialize the interrupt signal", error.InterruptSignalInitFailed);
            signal.data = self;
            try util.uvCheck(uv.uv_signal_start_oneshot(signal, callback, signum), "watch for interrupts", error.InterruptSignalInitFailed);
        }

        /// The port the server is listening on, or null if it is not (yet) ready to serve.
        /// Safe to call from any thread.
        pub fn listeningPort(self: *Self) ?u16 {
            self.lock();
            defer self.unlock();
            if (self.supervisor) |active| return if (active.stop_signal != null) self.bound_port else null;
            if (self.workers.len == 0 or self.bound_port == 0) return null;
            for (self.workers) |*worker| {
                if (worker.stop_signal == null) return null;
            }
            return self.bound_port;
        }

        /// Asks the server to shut down, from any thread, before or during `start()`. Returns
        /// immediately; `start()` returns once shutdown is complete.
        pub fn stop(self: *Self) void {
            self.lock();
            defer self.unlock();

            self.stop_requested = true;
            if (self.supervisor) |active| {
                if (active.stop_signal) |signal| _ = uv.uv_async_send(signal);
            }
            for (self.workers) |*worker| {
                if (worker.stop_signal) |signal| _ = uv.uv_async_send(signal);
            }
        }

        fn onInterrupt(handle: [*c]uv.uv_signal_t, _: c_int) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(handle.*.data));
            logger.info("Interrupt received", .{});
            self.stop();
        }

        fn onTerminate(handle: [*c]uv.uv_signal_t, _: c_int) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(handle.*.data));
            self.stop();
        }

        fn closeConnectionHandle(handle: [*c]uv.uv_handle_t, _: ?*anyopaque) callconv(.c) void {
            if (uv.uv_is_closing(handle) != 0) return;

            // The listener is already closing, so any remaining TCP handle is a connection.
            if (uv.uv_handle_get_type(handle) == @as(uv.uv_handle_type, uv.UV_TCP)) {
                const state: *State = @ptrCast(@alignCast(handle.*.data));
                closeConnection(state);
            }
        }

        // Connection invariants:
        // - Reading runs only in `.reading` and `.draining`; while processing, the handler task
        //   owns the request and its buffer.
        // - `after_write` (set on parse or error response) decides where `.writing` goes.
        // - The state goes back to the pool only once its TCP stream (its only handle) is closed
        //   and no task or write is pending. Timeouts are deadline-list entries, not handles.
        fn onConnection(server: [*c]uv.uv_stream_t, status: c_int) callconv(.c) void {
            if (status < 0) return;
            _ = acceptConnection(@ptrCast(@alignCast(server.*.data)), server);
        }

        /// Accepts a connection from `source`: a listener, or a worker's channel with a pending
        /// handle. Returns false if nothing could be accepted.
        fn acceptConnection(ctx: *Context, source: [*c]uv.uv_stream_t) bool {
            const client_pool = ctx.client_allocator;
            const state_pool = ctx.state_allocator;
            const over_limit = ctx.connections >= ctx.max_connections;

            const client = client_pool.acquire() catch {
                logger.err("Failed to allocate client", .{});
                return false;
            };

            const state = state_pool.acquire() catch {
                logger.err("Failed to allocate state", .{});
                client_pool.release(client);
                return false;
            };

            const stream: [*c]uv.uv_stream_t = @ptrCast(client);

            state.* = .{
                .context = ctx,
                .stream = stream,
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
                .borrowed_response = null,
                .max_payload_size = ctx.max_payload_size,
                .continue_in_flight = false,
                .continue_req = undefined,
                .shutdown_req = undefined,
                .stream_open = false,
                .deadline_kind = .none,
                .deadline = 0,
                .deadline_node = .{},
                .task_owner = .{ .connection = state },
            };

            if (uv.uv_tcp_init(source.*.loop, client) != 0) {
                logger.err("Failed to initialize client handle", .{});
                state_pool.release(state);
                client_pool.release(client);
                return false;
            }
            client.data = state;
            state.stream_open = true;
            ctx.connections += 1;

            if (uv.uv_accept(source, stream) != 0) {
                logger.debug("Connection refused", .{});
                closeConnection(state);
            } else if (over_limit) {
                logger.debug("Connection rejected: max_connections reached", .{});
                _ = uv.uv_tcp_nodelay(client, 1);
                setResponseAndSend(state, HttpError.ServiceUnavailable, .linger);
            } else {
                logger.debug("Connection accepted", .{});
                // Responses are written in one go, so there is nothing to gain from Nagle's algorithm.
                _ = uv.uv_tcp_nodelay(client, 1);
                armDeadline(state, .idle);
                startReading(state);
            }
            return true;
        }

        fn startReading(state: *State) void {
            std.debug.assert(state.phase == .reading or state.phase == .draining);
            _ = uv.uv_read_start(state.stream, allocBuffer, onRead);
        }

        fn stopReading(state: *State) void {
            _ = uv.uv_read_stop(state.stream);
        }

        const BodyMode = enum {
            none,
            copy,
            borrow,
        };

        /// Serializes the response into the connection's write buffer and starts writing it.
        /// Unless its body was borrowed, the response can be destroyed as soon as this returns.
        fn sendResponse(state: *State, response: *Response, mode: BodyMode) void {
            const ctx = state.context;
            const allocator = ctx.allocator;
            const write_req_pool = ctx.write_req_allocator;

            std.debug.assert(!state.write_in_flight);

            var borrowed: ?[]const u8 = if (mode == .borrow) response.body else null;
            if (borrowed) |body| {
                if (body.len < min_borrowed_body_size) borrowed = null;
            }

            http_response.serializeInto(response, allocator, &state.write_buf, mode != .none and borrowed == null) catch |err| {
                // Out of memory: send a plain 500 instead, which is smaller.
                logger.warn("Failed to serialize response: {}", .{err});
                http_response.clearHeaders(response);
                http_response.setResponseError(response, 500);
                borrowed = null;
                http_response.serializeInto(response, allocator, &state.write_buf, mode != .none) catch {
                    closeConnection(state);
                    return;
                };
            };

            const write_req = write_req_pool.acquire() catch {
                logger.err("Failed to allocate write_req", .{});
                closeConnection(state);
                return;
            };

            const head = state.write_buf.items;
            const body = borrowed orelse "";
            const bufs = [_]uv.uv_buf_t{
                uv.uv_buf_init(head.ptr, @intCast(head.len)),
                uv.uv_buf_init(@constCast(body.ptr), @intCast(body.len)),
            };
            const result = uv.uv_write(write_req, state.stream, &bufs, if (borrowed == null) 1 else 2, onWriteComplete);
            if (result != 0) {
                logger.err("Write error: {s}", .{uv.uv_strerror(result)});
                write_req_pool.release(write_req);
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
            handleCallback(state, request, response);
        }

        fn onStall(owner: ?*anyopaque, duration_ns: u64) void {
            const ms = duration_ns / std.time.ns_per_ms;
            if (owner) |arg| switch (@as(*const TaskOwner, @ptrCast(@alignCast(arg))).*) {
                .connection => |opaque_state| {
                    const state: *State = @ptrCast(@alignCast(opaque_state));
                    if (state.request) |request| {
                        logger.warn("{t} {s} blocked the event loop for {d}ms without waiting through its Io (every other request of this worker waited); consider azig.yield, azig.offload or `.offload = true`", .{ request.method, request.path, ms });
                        return;
                    }
                },
                .job => |name| {
                    logger.warn("Job '{s}' blocked the event loop for {d}ms without waiting through its Io; consider azig.yield or azig.offload", .{ name, ms });
                    return;
                },
            };
            logger.warn("A task blocked the event loop for {d}ms without waiting through its Io", .{ms});
        }

        fn logRoutes(allocator: mem.Allocator, list: []const routing.RouteInfo) void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(allocator);
            formatRoutes(allocator, &buf, list) catch {
                logger.warn("Could not list the routes: out of memory", .{});
                return;
            };
            logger.info("{s}", .{buf.items});
        }

        fn formatRoutes(allocator: mem.Allocator, buf: *std.ArrayList(u8), list: []const routing.RouteInfo) !void {
            try buf.appendSlice(allocator, "\n\tRoutes:");
            for (list) |route| {
                const method = if (route.method) |m| @tagName(m) else "ANY";
                try buf.print(allocator, "\n\t\t{s: <7} {s}", .{ method, route.path });
            }
        }

        fn handleCallback(connection: *State, request: *Request, response: *Response) void {
            const ctx = connection.context;
            const request_context: *anyopaque = if (RequestContext == void) undefined else &connection.request_context;
            const dispatch: Dispatch = .init(ctx.routes, ctx.lio.io(), ctx.injected, request_context, request, response);
            // Any other phase means the request has already timed out or been dropped.
            if (connection.phase == .processing) {
                if (dispatch.handler_timeout) |timeout| armDeadlineIn(connection, .handler, timeout);
            }
            _ = dispatch.run();
        }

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
            if (request.body) |body| {
                request.body = transferBufferSlice(old_buffer, @constCast(body), new_buffer);
            }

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

        fn onRead(stream: [*c]uv.uv_stream_t, nread: isize, buf: [*c]const uv.uv_buf_t) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(stream.*.data));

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
                switch (nread) {
                    uv.UV_EOF => {},
                    else => {
                        // A client that gives up on a rejected request may reset the connection.
                        if (state.phase == .draining) {
                            logger.debug("Read error while draining: {s}", .{uv.uv_strerror(@intCast(nread))});
                        } else {
                            logger.err("Read error: {s}", .{uv.uv_strerror(@intCast(nread))});
                        }
                    },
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

        const DispatchResult = enum {
            /// A complete request was handed to a handler task.
            dispatched,
            /// The buffered bytes don't hold a complete request yet.
            need_more,
            /// The request was rejected (an error response is being sent) or the connection closed.
            failed,
        };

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

        const ReadError = HttpError || error{ NeedMore, OutOfMemory, WriteFailed };

        fn readRequest(state: *State) ReadError!void {
            if (state.request == null) try readHead(state);
            try readBody(state);
        }

        /// Parses the request head, once it is complete, into a new `state.request`.
        fn readHead(state: *State) ReadError!void {
            const ctx = state.context;
            const data = state.read_buf.items;

            const head_len = http_request.headLengthFrom(data, state.head_searched) orelse {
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

        fn declaresBody(request: *Request) bool {
            if (request.headers.get("Transfer-Encoding") != null) return true;
            const content_length = request.headers.get("Content-Length") orelse return false;
            return !mem.eql(u8, content_length, "0");
        }

        const continue_response = "HTTP/1.1 100 Continue\r\n\r\n";

        fn sendContinue(state: *State) error{WriteFailed}!void {
            var buf = uv.uv_buf_init(@constCast(continue_response.ptr), continue_response.len);
            const result = uv.uv_write(&state.continue_req, state.stream, &buf, 1, onContinueWritten);
            if (result != 0) {
                logger.err("Write error: {s}", .{uv.uv_strerror(result)});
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
            // The route's own timeout, if it has one, replaces it (see handleCallback).
            armDeadline(state, .handler);

            // Run the handler now, not in the next idle phase: deferring cost ~25% throughput
            // under load. afterProcess may free `state` here, so callers must not touch it after.
            ctx.lio.drain();
            return .dispatched;
        }

        fn onWriteComplete(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
            const state: *State = @ptrCast(@alignCast(req.*.handle.*.data));
            const ctx = state.context;

            ctx.write_req_allocator.release(req);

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
                logger.err("Write error: {s}", .{uv.uv_strerror(status)});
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
            if (uv.uv_shutdown(&state.shutdown_req, state.stream, onShutdown) != 0) {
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

        fn listFor(ctx: *Context, kind: DeadlineKind) *std.DoublyLinkedList {
            return switch (kind) {
                .idle => &ctx.idle_list,
                .handler => &ctx.handler_list,
                .linger => &ctx.linger_list,
                .none => unreachable,
            };
        }

        /// Sets the deadline to now + the kind's duration, replacing any previous one. Hot path
        /// (every read): libuv is called only when the timer is idle or due later.
        fn armDeadline(state: *State, kind: DeadlineKind) void {
            const ctx = state.context;
            armDeadlineIn(state, kind, switch (kind) {
                .idle => ctx.idle_timeout,
                .handler => ctx.handler_timeout,
                .linger => linger_timeout_ms,
                .none => unreachable,
            });
        }

        fn armDeadlineIn(state: *State, kind: DeadlineKind, duration: u64) void {
            const ctx = state.context;

            disarmDeadline(state);

            const now = uv.uv_now(ctx.deadline_timer.loop);
            state.deadline = now + duration;
            state.deadline_kind = kind;
            // Keeps the list sorted by deadline. uv_now never goes back, so only routes with their
            // own handler_timeout can make this look past the tail.
            const list = listFor(ctx, kind);
            var previous = list.last;
            while (previous) |node| : (previous = node.prev) {
                const other: *State = @fieldParentPtr("deadline_node", node);
                if (other.deadline <= state.deadline) break;
            }
            if (previous) |node| list.insertAfter(node, &state.deadline_node) else list.prepend(&state.deadline_node);

            if (ctx.deadline_timer_due == null or state.deadline < ctx.deadline_timer_due.?) {
                scheduleDeadlineTimer(ctx, now, state.deadline);
            }
        }

        fn disarmDeadline(state: *State) void {
            if (state.deadline_kind == .none) return;
            const ctx = state.context;

            listFor(ctx, state.deadline_kind).remove(&state.deadline_node);
            state.deadline_kind = .none;
            state.deadline_node = .{};

            // Don't let a timer with nothing to do keep the loop alive (e.g. during shutdown).
            if (ctx.idle_list.first == null and ctx.handler_list.first == null and ctx.linger_list.first == null and ctx.deadline_timer_due != null) {
                _ = uv.uv_timer_stop(&ctx.deadline_timer);
                ctx.deadline_timer_due = null;
            }
        }

        fn scheduleDeadlineTimer(ctx: *Context, now: u64, due: u64) void {
            ctx.deadline_timer_due = due;
            _ = uv.uv_timer_start(&ctx.deadline_timer, onDeadlineTimer, due -| now, 0);
        }

        fn onDeadlineTimer(timer: [*c]uv.uv_timer_t) callconv(.c) void {
            const ctx: *Context = @ptrCast(@alignCast(timer.*.data));
            ctx.deadline_timer_due = null;
            const now = uv.uv_now(timer.*.loop);

            expireDeadlines(ctx, .idle, now);
            expireDeadlines(ctx, .handler, now);
            expireDeadlines(ctx, .linger, now);

            // The handlers above may have armed deadlines, never earlier than the remaining heads.
            var next: ?u64 = null;
            for ([_]DeadlineKind{ .idle, .handler, .linger }) |kind| {
                if (listFor(ctx, kind).first) |node| {
                    const state: *State = @fieldParentPtr("deadline_node", node);
                    if (next == null or state.deadline < next.?) next = state.deadline;
                }
            }
            if (next) |due| {
                if (ctx.deadline_timer_due != due) scheduleDeadlineTimer(ctx, now, due);
            } else if (ctx.deadline_timer_due != null) {
                _ = uv.uv_timer_stop(&ctx.deadline_timer);
                ctx.deadline_timer_due = null;
            }
        }

        fn expireDeadlines(ctx: *Context, kind: DeadlineKind, now: u64) void {
            const list = listFor(ctx, kind);
            while (list.first) |node| {
                const state: *State = @fieldParentPtr("deadline_node", node);
                if (state.deadline > now) break;
                // Removed before the handler runs: it may close the connection.
                disarmDeadline(state);
                switch (kind) {
                    .idle => onIdleTimeout(state),
                    .handler => onHandlerTimeout(state),
                    .linger => closeConnection(state),
                    .none => unreachable,
                }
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
            uv.uv_close(@ptrCast(@alignCast(state.stream)), onHandleClosed);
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
            ctx.client_allocator.release(@ptrCast(@alignCast(state.stream)));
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

        /// Every event loop's jobs, internal and user-defined; each loop runs those its role covers
        /// (see `Scheduler.start`). Each job's `owner` must point to a `TaskOwner`.
        fn serverJobs(allocator: mem.Allocator, ctx: *Context, job_runs: []JobRun) mem.Allocator.Error![]scheduler.Job {
            const internal = internalJobs(ctx);
            const jobs = try allocator.alloc(scheduler.Job, internal.len + job_runs.len);
            @memcpy(jobs[0..internal.len], &internal);
            for (jobs[internal.len..], job_runs) |*job, *job_run| job.* = .{
                .name = job_run.job.name,
                .scope = job_run.job.scope,
                .interval = util.milliseconds(job_run.job.interval),
                .run = runUserJob,
                .arg = job_run,
                .owner = &job_run.owner,
            };
            return jobs;
        }

        fn runUserJob(io: std.Io, arg: ?*anyopaque) anyerror!void {
            const job_run: *JobRun = @ptrCast(@alignCast(arg.?));
            var arena: std.heap.ArenaAllocator = .init(job_run.server.allocator);
            defer arena.deinit();
            return job_run.job.run(io, &job_run.server.injected, arena.allocator());
        }

        fn internalJobs(ctx: *Context) [1]scheduler.Job {
            return .{
                .{
                    .name = prune_pools_owner.job,
                    .scope = .per_loop,
                    .interval = pool_prune_interval_ms,
                    .run = runPrunePools,
                    .arg = ctx,
                    .owner = @constCast(&prune_pools_owner),
                },
            };
        }

        const prune_pools_owner: TaskOwner = .{ .job = "prune pools" };

        fn runPrunePools(_: std.Io, arg: ?*anyopaque) anyerror!void {
            const ctx: *Context = @ptrCast(@alignCast(arg.?));
            prunePools(ctx);
            const freed = ctx.lio.pruneIdle(ctx.pool_size);
            if (freed > 0) logger.debug("Freed {d} idle task stacks", .{freed});
        }

        /// Frees the pooled objects the loop's busiest moment since the last call didn't need.
        fn prunePools(ctx: *Context) void {
            const floor = ctx.pool_size;
            const freed = ctx.request_allocator.prune(floor) +
                ctx.response_allocator.prune(floor) +
                ctx.client_allocator.prune(floor) +
                ctx.write_req_allocator.prune(floor) +
                ctx.state_allocator.prune(floor);
            if (freed > 0) logger.debug("Pruned {d} pooled objects", .{freed});
        }

        fn initPools(allocator: mem.Allocator, ctx: *Context, pool_size: u16) !*const fn (allocator: mem.Allocator, ctx: *Context) void {
            ctx.request_allocator = try allocator.create(RequestPool);
            ctx.request_allocator.* = try RequestPool.initPreheated(allocator, pool_size);

            ctx.response_allocator = try allocator.create(ResponsePool);
            ctx.response_allocator.* = try ResponsePool.initPreheated(allocator, pool_size);

            ctx.client_allocator = try allocator.create(ClientPool);
            ctx.client_allocator.* = try ClientPool.initPreheated(allocator, pool_size);

            ctx.write_req_allocator = try allocator.create(WriteReqPool);
            ctx.write_req_allocator.* = try WriteReqPool.initPreheated(allocator, pool_size);

            ctx.state_allocator = try allocator.create(StatePool);
            ctx.state_allocator.* = try StatePool.initPreheated(allocator, pool_size);

            return struct {
                fn clean(allocator_inner: mem.Allocator, ctx_inner: *Context) void {
                    ctx_inner.request_allocator.deinit();
                    allocator_inner.destroy(ctx_inner.request_allocator);

                    ctx_inner.response_allocator.deinit();
                    allocator_inner.destroy(ctx_inner.response_allocator);

                    ctx_inner.client_allocator.deinit();
                    allocator_inner.destroy(ctx_inner.client_allocator);

                    ctx_inner.write_req_allocator.deinit();
                    allocator_inner.destroy(ctx_inner.write_req_allocator);

                    ctx_inner.state_allocator.deinit();
                    allocator_inner.destroy(ctx_inner.state_allocator);
                }
            }.clean;
        }
    };
}

/// Each request starts with a fresh `.{}`, so a handler never reads a context no middleware set.
const testing = std.testing;

fn routeListHandler(_: std.Io, _: *Request, _: *Response) !void {}

test "routes are formatted as one message, without a trailing newline" {
    const router: Router = comptime .{
        .routes = &.{
            .on(.GET, "/users", routeListHandler, .{}),
            .on(.POST, "/users", routeListHandler, .{}),
            .on(.GET, "/users/:id", routeListHandler, .{}),
        },
        .routers = &.{.{
            .path = "/jobs",
            .routes = &.{ .on(.POST, "", routeListHandler, .{}), .on(.PUT, "", routeListHandler, .{}) },
        }},
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try Server(@Tuple(&.{}), void).formatRoutes(testing.allocator, &buf, routing.Compiled(@Tuple(&.{}), void, router).list ++ &[_]routing.RouteInfo{
        .{ .method = null, .path = "/any" },
    });
    try testing.expectEqualStrings(
        "\n\tRoutes:\n\t\tGET     /users\n\t\tPOST    /users\n\t\tGET     /users/:id\n\t\tPOST    /jobs\n\t\tPUT     /jobs\n\t\tANY     /any",
        buf.items,
    );
}

test "workers.processes and workers.threads select the mode" {
    const TestServer = Server(@Tuple(&.{}), void);
    const Plan = TestServer.Plan;
    const cpus = try std.Thread.getCpuCount();
    try testing.expectEqual(Plan{ .mode = .threads, .processes = 0, .threads = 1 }, TestServer.planFor(.{ .workers = .{ .threads = 1 } }));
    try testing.expectEqual(Plan{ .mode = .threads, .processes = 0, .threads = 1 }, TestServer.planFor(.{ .workers = .{ .processes = 0, .threads = 0 } }));
    try testing.expectEqual(Plan{ .mode = .threads, .processes = 0, .threads = cpus }, TestServer.planFor(.{}));
    try testing.expectEqual(Plan{ .mode = .processes, .processes = 4, .threads = 2 }, TestServer.planFor(.{ .workers = .{ .processes = 4, .threads = 2 } }));
    try testing.expectEqual(Plan{ .mode = .processes, .processes = cpus, .threads = 1 }, TestServer.planFor(.{ .workers = .{ .processes = null } }));
    try testing.expectEqual(Plan{ .mode = .processes, .processes = 2, .threads = @max(1, cpus / 2) }, TestServer.planFor(.{ .workers = .{ .processes = 2 } }));
}

test "prunePools trims every pool down to the window's peak, never below pool_size" {
    const TestServer = Server(@Tuple(&.{}), void);
    var ctx: TestServer.Context = undefined;
    ctx.pool_size = 2;
    const cleanup = try TestServer.initPools(testing.allocator, &ctx, ctx.pool_size);
    defer cleanup(testing.allocator, &ctx);

    var clients: [5]*uv.uv_tcp_t = undefined;
    for (&clients) |*client| client.* = try ctx.client_allocator.acquire();
    for (clients) |client| ctx.client_allocator.release(client);

    TestServer.prunePools(&ctx);
    try testing.expectEqual(@as(usize, 5), ctx.client_allocator.all.len());
    TestServer.prunePools(&ctx);
    try testing.expectEqual(@as(usize, 2), ctx.client_allocator.all.len());
    try testing.expectEqual(@as(usize, 2), ctx.state_allocator.all.len());
    try testing.expectEqual(@as(usize, 2), ctx.request_allocator.all.len());
}

test "the loop's prune job trims the pools and the idle task stacks" {
    const TestServer = Server(@Tuple(&.{}), void);
    var ctx: TestServer.Context = undefined;
    ctx.pool_size = 1;
    const cleanup = try TestServer.initPools(testing.allocator, &ctx, ctx.pool_size);
    defer cleanup(testing.allocator, &ctx);

    var clients: [3]*uv.uv_tcp_t = undefined;
    for (&clients) |*client| client.* = try ctx.client_allocator.acquire();
    for (clients) |client| ctx.client_allocator.release(client);

    var loop: uv.uv_loop_t = undefined;
    try util.initLoop(&loop);
    defer util.closeLoop(&loop);
    var lio: Libuv = undefined;
    try lio.init(testing.allocator, &loop, .{ .stack_size = 256 * 1024 });
    defer lio.deinit();
    ctx.lio = &lio;
    const noop = struct {
        fn f(_: *anyopaque) void {}
    }.f;
    for (0..3) |_| _ = try lio.spawnDetached(noop, noop, &ctx, null);
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
    try testing.expectEqual(3, lio.idle_count);

    const jobs = TestServer.internalJobs(&ctx);
    for (0..2) |_| try jobs[0].run(testing.io, jobs[0].arg);
    try testing.expectEqual(@as(usize, 1), ctx.client_allocator.all.len());
    try testing.expectEqual(1, lio.idle_count);
}
