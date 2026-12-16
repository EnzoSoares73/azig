const std = @import("std");
const constants = @import("constants.zig");

pub const Config = struct {
    listen: Listen = .{},
    workers: Workers = .{},
    limits: Limits = .{},
    handlers: Handlers = .{},

    pub const Listen = struct {
        address: []const u8 = constants.default_listen_address,
        port: u16 = constants.default_port,
        backlog: u16 = constants.default_backlog_size,
        /// Linux only: each event loop gets its own listener on the port (SO_REUSEPORT).
        reuse_port: bool = true,
    };

    pub const Workers = struct {
        /// 0 runs the event loops in the process calling `start()`. Otherwise that process only
        /// supervises this many worker processes, restarting those that crash. Each re-runs the
        /// program from `main`, so they share no memory, injected values included. null is the
        /// number of CPU cores. Linux, Windows, macOS and FreeBSD only; elsewhere workers are
        /// threads.
        processes: ?u16 = 0,
        /// Event loops per process. A crash in one takes down the others. null divides the CPU
        /// cores among the processes.
        threads: ?u16 = null,
        /// Per process, for offloaded handlers and `offload` calls, started as work arrives. null
        /// is the number of CPU cores.
        offload_threads: ?u16 = null,
        /// Objects preallocated per pool of each event loop; the pools grow as needed and
        /// shrink back to this size once idle.
        pool_size: u16 = constants.default_pool_size,
    };

    pub const Limits = struct {
        /// How long a connection may go without sending anything, between requests or during one.
        idle_timeout: std.Io.Duration = constants.default_idle_timeout,
        /// How long a handler and its middlewares may run; routes can override it. `.max` for no
        /// limit.
        handler_timeout: std.Io.Duration = constants.default_handler_timeout,
        /// Per event loop.
        max_connections: u32 = constants.default_max_connections,
        max_payload_size: u64 = constants.default_max_payload_size,
        allowed_methods: []const std.http.Method = constants.default_allowed_methods,
    };

    pub const Handlers = struct {
        stack_size: usize = constants.default_task_stack_size,
        /// How long a handler may run without waiting through its Io before a warning names it.
        /// null disables the check.
        stall_threshold: ?std.Io.Duration = constants.default_stall_threshold,
    };
};
