const std = @import("std");
const uv = @import("uv");
const util = @import("../util.zig");
const sockets = @import("sockets.zig");
const Libuv = @import("../io/libuv.zig").Libuv;
const Scheduler = @import("../jobs/scheduler.zig").Scheduler;
const Role = @import("../jobs/scheduler.zig").Role;
const logger = std.log.scoped(.server);

/// One event loop with its own Io, pools and handles, accepting on one listening socket. The
/// first worker of a process runs on the thread that called `start()`, the others on their own.
pub fn Worker(comptime internals: anytype) type {
    const Server = internals.Server;
    return struct {
        const Self = @This();

        pub const Source = union(enum) {
            /// Already listening; the worker owns it.
            socket: uv.uv_os_sock_t,
            /// IPC channel fd the supervisor sends the socket on. Its closing means stop.
            supervisor: c_int,
        };

        server: *Server,
        index: usize,
        /// The supervisor's slot of this worker's process; 0 without a supervisor.
        slot: usize,
        thread: ?std.Thread = null,
        /// Read only after the worker has finished.
        start_error: ?internals.Error = null,
        /// Guarded by `server.mutex`. Non-null while the worker runs.
        stop_signal: ?*uv.uv_async_t = null,
        listener: ?*uv.uv_tcp_t = null,
        scheduler: ?*Scheduler = null,
        channel: ?*uv.uv_pipe_t = null,
        interrupt_signal: ?*uv.uv_signal_t = null,
        terminate_signal: ?*uv.uv_signal_t = null,
        /// The listener until the supervisor's socket is received into it.
        pending_listener: ?*uv.uv_tcp_t = null,
        channel_buffer: [16]u8 = undefined,

        /// The libuv handles of a running worker. They live on `run`'s stack.
        const Handles = struct {
            server: uv.uv_tcp_t,
            channel: uv.uv_pipe_t,
            stop_signal: uv.uv_async_t,
            interrupt_signal: uv.uv_signal_t,
            terminate_signal: uv.uv_signal_t,
        };

        pub fn run(worker: *Self, source: Source) internals.Error!void {
            var owned_socket: ?uv.uv_os_sock_t = if (source == .socket) source.socket else null;
            defer if (owned_socket) |socket| sockets.close(socket);

            const self = worker.server;
            const allocator = self.allocator;
            const config = self.config;

            const ctx = try allocator.create(internals.Context);
            defer allocator.destroy(ctx);
            initContext(ctx, self);

            const cleanup = try internals.initPools(allocator, ctx, config.workers.pool_size);
            defer cleanup(allocator, ctx);
            logger.debug("Pools allocated", .{});

            var loop: uv.uv_loop_t = undefined;
            try util.initLoop(&loop);
            // Runs before the pools' cleanup: closes what is still open and lets close callbacks
            // and in-flight requests finish.
            defer util.closeLoop(&loop);

            // Never keeps the loop alive: it is stopped whenever no connection has a deadline.
            try util.uvCheck(uv.uv_timer_init(&loop, &ctx.deadline_timer), "initialize the deadline timer", error.LoopInitFailed);
            ctx.deadline_timer.data = ctx;

            // Deinit runs before closeLoop, once uv_run returned, i.e. every handler task finished.
            var lio: Libuv = undefined;
            lio.init(allocator, &loop, .{
                .stack_size = config.handlers.stack_size,
                .stall_threshold_ns = util.milliseconds(config.handlers.stall_threshold orelse .zero) *| std.time.ns_per_ms,
                .on_stall = internals.onStall,
                .offload_pool = self.offload_pool,
            }) catch |err| {
                logger.warn("Failed to initialize the Io: {}", .{err});
                return error.IoInitFailed;
            };
            defer lio.deinit();
            ctx.lio = &lio;

            // Lives on this stack like the loop's other handles; stopped before the Io's deinit.
            const jobs = try internals.serverJobs(allocator, ctx, self.job_runs);
            defer allocator.free(jobs);
            var scheduler: Scheduler = undefined;
            // Worker 0 exists in every mode and is restarted with its process, in the same slot.
            const role: Role = if (worker.index != 0) .loop else if (worker.slot != 0) .process_first else .server_first;
            scheduler.start(&loop, &lio, jobs, role) catch return error.LoopInitFailed;
            defer scheduler.stop();
            worker.scheduler = &scheduler;

            var handles: Handles = undefined;
            try worker.openSource(&loop, &handles, ctx, source, &owned_socket);
            try util.uvCheck(uv.uv_async_init(&loop, &handles.stop_signal, onStopSignal), "initialize the stop signal", error.StopSignalInitFailed);
            handles.stop_signal.data = worker;
            try worker.watchSignals(&loop, &handles, source);

            internals.publishStopSignal(self, &worker.stop_signal, &handles.stop_signal);
            defer worker.retire();

            switch (source) {
                .socket => if (worker.index == 0) {
                    logger.info("Server listening on {s}:{d} with {d} threads", .{ config.listen.address, self.bound_port, self.workers.len });
                    internals.logRoutes(allocator, self.routes.list);
                },
                .supervisor => _ = uv.uv_read_start(@ptrCast(&handles.channel), allocChannelBuffer, onChannelRead),
            }
            _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
        }

        fn initContext(ctx: *internals.Context, server: *Server) void {
            const config = server.config;
            ctx.* = .{
                .allocator = server.allocator,
                .request_allocator = undefined,
                .response_allocator = undefined,
                .client_allocator = undefined,
                .write_req_allocator = undefined,
                .state_allocator = undefined,
                .pool_size = config.workers.pool_size,
                .injected = &server.injected,
                .routes = server.routes,
                .lio = undefined,
                .idle_timeout = util.milliseconds(config.limits.idle_timeout),
                .handler_timeout = util.milliseconds(config.limits.handler_timeout),
                .max_connections = config.limits.max_connections,
                .connections = 0,
                .deadline_timer = undefined,
                .deadline_timer_due = null,
                .idle_list = .{},
                .handler_list = .{},
                .linger_list = .{},
                .max_payload_size = config.limits.max_payload_size,
                .allowed_methods = config.limits.allowed_methods,
            };
        }

        /// Listens on the socket, or opens the channel the supervisor sends it on.
        fn openSource(worker: *Self, loop: *uv.uv_loop_t, handles: *Handles, ctx: *internals.Context, source: Source, owned_socket: *?uv.uv_os_sock_t) internals.Error!void {
            const server = &handles.server;
            try util.uvCheck(uv.uv_tcp_init(loop, server), "initialize the server handle", error.ServerInitFailed);
            server.data = ctx;
            switch (source) {
                .socket => |socket| {
                    worker.listener = server;
                    try util.uvCheck(uv.uv_tcp_open(server, socket), "open the listening socket", error.ServerInitFailed);
                    owned_socket.* = null;
                    try util.uvCheck(uv.uv_listen(@ptrCast(server), worker.server.config.listen.backlog, internals.onConnection), "listen", error.ListenFailed);
                },
                .supervisor => |fd| {
                    const channel = &handles.channel;
                    worker.pending_listener = server;
                    try util.uvCheck(uv.uv_pipe_init(loop, channel, 1), "initialize the worker channel", error.WorkerChannelFailed);
                    channel.data = worker;
                    worker.channel = channel;
                    try util.uvCheck(uv.uv_pipe_open(channel, fd), "open the supervisor channel", error.WorkerChannelFailed);
                },
            }
        }

        /// One watcher per process: stop() reaches every worker. A worker process gets the
        /// terminal's Ctrl+C too, and stops quietly (the supervisor reports it).
        fn watchSignals(worker: *Self, loop: *uv.uv_loop_t, handles: *Handles, source: Source) internals.Error!void {
            if (worker.index != 0) return;
            const self = worker.server;
            const interrupt = &handles.interrupt_signal;
            worker.terminate_signal = try internals.watchStopSignals(self, loop, interrupt, &handles.terminate_signal, switch (source) {
                .socket => internals.onInterrupt,
                .supervisor => internals.onTerminate,
            });
            worker.interrupt_signal = interrupt;
        }

        /// Forgets the handles once the loop has stopped.
        fn retire(worker: *Self) void {
            internals.unpublishStopSignal(worker.server, &worker.stop_signal);
            worker.listener = null;
            worker.scheduler = null;
            worker.channel = null;
            worker.interrupt_signal = null;
            worker.terminate_signal = null;
            worker.pending_listener = null;
        }

        pub fn threadMain(worker: *Self, source: Source) void {
            worker.run(source) catch |err| worker.fail(err);
        }

        /// Takes the whole server down: it must not run short-handed.
        pub fn fail(worker: *Self, err: internals.Error) void {
            worker.start_error = err;
            worker.server.stop();
        }

        // Loop thread, on stop(): closes the listener and every connection, canceling running
        // handlers. uv_run returns once all close callbacks and handler tasks have finished.
        fn onStopSignal(handle: [*c]uv.uv_async_t) callconv(.c) void {
            const worker: *Self = @ptrCast(@alignCast(handle.*.data));
            const self = worker.server;

            internals.unpublishStopSignal(self, &worker.stop_signal);
            uv.uv_close(@ptrCast(handle), null);

            if (worker.scheduler) |scheduler| scheduler.stop();
            if (worker.listener) |listener| uv.uv_close(@ptrCast(listener), null);
            if (worker.pending_listener) |pending| uv.uv_close(@ptrCast(pending), null);
            if (worker.channel) |channel| util.closeIfOpen(@ptrCast(channel), null);
            // Also restores default signal handling once nothing else in the process watches it.
            if (worker.interrupt_signal) |signal| util.closeIfOpen(@ptrCast(signal), null);
            if (worker.terminate_signal) |signal| util.closeIfOpen(@ptrCast(signal), null);

            uv.uv_walk(handle.*.loop, internals.closeConnectionHandle, null);
            if (worker.interrupt_signal != null and worker.channel == null) logger.info("Server stopping", .{});
        }

        fn onChannelRead(stream: [*c]uv.uv_stream_t, nread: isize, _: [*c]const uv.uv_buf_t) callconv(.c) void {
            const worker: *Self = @ptrCast(@alignCast(stream.*.data));
            if (nread < 0) {
                _ = uv.uv_read_stop(stream);
                return worker.server.stop();
            }
            if (uv.uv_pipe_pending_count(@ptrCast(stream)) == 0) return;
            const listener = worker.pending_listener orelse return;
            worker.pending_listener = null;
            worker.listener = listener;
            if (uv.uv_accept(stream, @ptrCast(listener)) != 0) {
                logger.err("Failed to receive the listener from the supervisor", .{});
                return worker.fail(error.WorkerChannelFailed);
            }
            util.uvCheck(uv.uv_listen(@ptrCast(listener), worker.server.config.listen.backlog, internals.onConnection), "listen", error.ListenFailed) catch |err| return worker.fail(err);
            internals.setBoundPort(worker.server, listener);
        }

        fn allocChannelBuffer(handle: [*c]uv.uv_handle_t, _: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
            const worker: *Self = @ptrCast(@alignCast(handle.*.data));
            buf.* = uv.uv_buf_init(&worker.channel_buffer, worker.channel_buffer.len);
        }
    };
}
