const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const sync = @import("pools/sync.zig");
const Libuv = @import("libuv_io.zig").Libuv;
const logger = std.log.scoped(.server);

/// One event loop with its own Io, pools and handles, accepting on one listening socket. The
/// first worker of a process runs on the thread that called `start()`, the others on their own.
pub fn Worker(comptime internals: anytype) type {
    const Server = internals.Server;
    return struct {
        const Self = @This();

        /// Where a worker gets its listening socket from.
        pub const Source = union(enum) {
            /// Already listening; the worker owns it.
            socket: uv.uv_os_sock_t,
            /// Sent by the supervisor over the IPC channel open on this file descriptor. The
            /// channel closing means stop.
            supervisor: c_int,
        };

        server: *Server,
        index: usize,
        thread: ?std.Thread = null,
        /// Read only after the worker has finished.
        start_error: ?internals.Error = null,
        /// Guarded by `server.mutex`. Non-null while the worker runs.
        stop_signal: ?*uv.uv_async_t = null,
        listener: ?*uv.uv_tcp_t = null,
        channel: ?*uv.uv_pipe_t = null,
        interrupt_signal: ?*uv.uv_signal_t = null,
        terminate_signal: ?*uv.uv_signal_t = null,
        /// The listener until the supervisor's socket is received into it.
        pending_listener: ?*uv.uv_tcp_t = null,
        channel_buffer: [16]u8 = undefined,

        pub fn run(worker: *Self, source: Source) internals.Error!void {
            var owned_socket: ?uv.uv_os_sock_t = if (source == .socket) source.socket else null;
            defer if (owned_socket) |socket| internals.closeSocket(socket);

            const self = worker.server;
            const allocator = self.allocator;
            const config = self.config;
            const app_context = if (@TypeOf(self.app_context) == void) undefined else self.app_context;
            const routes = self.routes;

            const ctx: *internals.Context = try allocator.create(internals.Context);
            defer allocator.destroy(ctx);

            ctx.*.allocator = allocator;
            ctx.*.app_context = app_context;
            ctx.*.routes = routes;
            ctx.*.timeout = config.timeout;
            ctx.*.max_payload_size = config.max_payload_size;
            ctx.*.allowed_methods = config.allowed_methods;
            ctx.*.max_connections = config.max_connections;
            ctx.*.connections = 0;

            const cleanup = try internals.initPools(allocator, ctx, config.pool_size);
            defer cleanup(allocator, ctx);
            logger.debug("Pools allocated", .{});

            var loop: uv.uv_loop_t = undefined;
            try internals.uvCheck(uv.uv_loop_init(&loop), "initialize the event loop", error.LoopInitFailed);
            // Runs before the pools are cleaned up: closes whatever is still open (e.g. on a
            // listen error), lets every close callback and in-flight request finish, then
            // closes the loop.
            defer internals.closeLoop(&loop);

            // Closed by closeLoop like any other handle left open; it never keeps the loop
            // running by itself, since it is stopped whenever no connection has a deadline.
            try internals.uvCheck(uv.uv_timer_init(&loop, &ctx.*.deadline_timer), "initialize the deadline timer", error.LoopInitFailed);
            ctx.*.deadline_timer.data = ctx;
            ctx.*.deadline_timer_due = null;
            ctx.*.timeout_list = .{};
            ctx.*.linger_list = .{};

            // The Io the handlers run on. Its deinit runs before closeLoop (defers run in
            // reverse), once uv_run has returned, i.e. once every handler task has finished.
            var lio: Libuv = undefined;
            lio.init(allocator, &loop, .{ .stack_size = config.task_stack_size }) catch |err| {
                logger.warn("Failed to initialize the Io: {}", .{err});
                return error.IoInitFailed;
            };
            defer lio.deinit();
            ctx.*.lio = &lio;

            var server: uv.uv_tcp_t = undefined;
            try internals.uvCheck(uv.uv_tcp_init(&loop, &server), "initialize the server handle", error.ServerInitFailed);
            server.data = @constCast(ctx);
            var channel: uv.uv_pipe_t = undefined;
            switch (source) {
                .socket => |socket| {
                    worker.listener = &server;
                    try internals.uvCheck(uv.uv_tcp_open(&server, socket), "open the listening socket", error.ServerInitFailed);
                    owned_socket = null;
                    try internals.uvCheck(uv.uv_listen(@ptrCast(&server), config.backlog_size, internals.onConnection), "listen", error.ListenFailed);
                },
                .supervisor => |fd| {
                    worker.pending_listener = &server;
                    try internals.uvCheck(uv.uv_pipe_init(&loop, &channel, 1), "initialize the worker channel", error.WorkerChannelFailed);
                    channel.data = worker;
                    worker.channel = &channel;
                    try internals.uvCheck(uv.uv_pipe_open(&channel, fd), "open the supervisor channel", error.WorkerChannelFailed);
                },
            }

            var stop_signal: uv.uv_async_t = undefined;
            try internals.uvCheck(uv.uv_async_init(&loop, &stop_signal, onStopSignal), "initialize the stop signal", error.StopSignalInitFailed);
            stop_signal.data = worker;

            // One watcher per process is enough: stop() reaches every worker. A worker process
            // gets the terminal's Ctrl+C too, and stops quietly: the supervisor reports it.
            var interrupt_signal: uv.uv_signal_t = undefined;
            var terminate_signal: uv.uv_signal_t = undefined;
            if (worker.index == 0) switch (source) {
                .socket => {
                    try internals.watchSignal(self, &loop, &interrupt_signal, uv.SIGINT, internals.onInterrupt);
                    worker.interrupt_signal = &interrupt_signal;
                },
                .supervisor => {
                    try internals.watchSignal(self, &loop, &interrupt_signal, uv.SIGINT, internals.onTerminate);
                    worker.interrupt_signal = &interrupt_signal;
                    if (builtin.os.tag != .windows) {
                        try internals.watchSignal(self, &loop, &terminate_signal, uv.SIGTERM, internals.onTerminate);
                        worker.terminate_signal = &terminate_signal;
                    }
                },
            };

            // Publish the stop signal. If stop() was already called (before the signal
            // existed), send it now so the loop shuts down as soon as it starts running.
            {
                self.mutex.lockUncancelable(sync.io());
                defer self.mutex.unlock(sync.io());
                worker.stop_signal = &stop_signal;
                if (self.stop_requested) {
                    _ = uv.uv_async_send(&stop_signal);
                }
            }
            defer {
                self.mutex.lockUncancelable(sync.io());
                worker.stop_signal = null;
                self.mutex.unlock(sync.io());
                worker.listener = null;
                worker.channel = null;
                worker.interrupt_signal = null;
                worker.terminate_signal = null;
                worker.pending_listener = null;
            }

            switch (source) {
                .socket => if (worker.index == 0) {
                    logger.info("Server listening on {s}:{d} with {d} threads", .{ config.listen_address, self.bound_port, self.workers.len });
                    internals.logRoutes(allocator, routes.list);
                },
                .supervisor => _ = uv.uv_read_start(@ptrCast(&channel), allocChannelBuffer, onChannelRead),
            }
            _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
        }

        pub fn threadMain(worker: *Self, source: Source) void {
            worker.run(source) catch |err| worker.fail(err);
        }

        /// Takes the whole server down: it must not run short-handed.
        pub fn fail(worker: *Self, err: internals.Error) void {
            worker.start_error = err;
            worker.server.stop();
        }

        // Runs on a worker's loop thread when stop() is called. Stops accepting connections and
        // closes every open connection, which cancels the handlers still running. uv_run then
        // returns once all close callbacks have run and every handler task has finished
        // (afterProcess frees their state).
        fn onStopSignal(handle: [*c]uv.uv_async_t) callconv(.c) void {
            const worker: *Self = @ptrCast(@alignCast(handle.*.data));
            const self = worker.server;

            {
                self.mutex.lockUncancelable(sync.io());
                defer self.mutex.unlock(sync.io());
                // From now on stop() won't touch the handle, so it can be closed.
                worker.stop_signal = null;
            }
            uv.uv_close(@ptrCast(handle), null);

            if (worker.listener) |listener| uv.uv_close(@ptrCast(listener), null);
            if (worker.pending_listener) |pending| uv.uv_close(@ptrCast(pending), null);
            if (worker.channel) |channel| closeIfOpen(@ptrCast(channel));
            // Closing it also restores the default SIGINT behaviour once no other server or
            // loop in the process watches it.
            if (worker.interrupt_signal) |signal| closeIfOpen(@ptrCast(signal));
            if (worker.terminate_signal) |signal| closeIfOpen(@ptrCast(signal));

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
            internals.uvCheck(uv.uv_listen(@ptrCast(listener), worker.server.config.backlog_size, internals.onConnection), "listen", error.ListenFailed) catch |err| return worker.fail(err);
            internals.setBoundPort(worker.server, listener);
        }

        fn allocChannelBuffer(handle: [*c]uv.uv_handle_t, _: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
            const worker: *Self = @ptrCast(@alignCast(handle.*.data));
            buf.* = uv.uv_buf_init(&worker.channel_buffer, worker.channel_buffer.len);
        }

        fn closeIfOpen(handle: [*c]uv.uv_handle_t) void {
            if (uv.uv_is_closing(handle) == 0) uv.uv_close(handle, null);
        }
    };
}
