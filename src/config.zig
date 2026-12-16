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
        /// Supervised (restarted on crash) by the process calling `start()`. null is the number of
        /// CPU cores; 0 runs the event loops in-process, unsupervised (tests, debugging).
        /// Linux, Windows, macOS and FreeBSD only; elsewhere workers are threads.
        processes: ?u16 = null,
        /// Event loops per process. A crash in one takes down the others. null is the number of
        /// CPU cores.
        threads: ?u16 = 1,
        /// Per process, for offloaded handlers and `offload` calls, started as work arrives. null
        /// is the number of CPU cores.
        offload_threads: ?u16 = null,
        /// Objects preallocated per pool of each event loop; the pools grow as needed and
        /// shrink back to this size once idle.
        pool_size: u16 = constants.default_pool_size,
    };

    pub const Limits = struct {
        /// Milliseconds a connection may stay idle, or a handler may run.
        timeout: u64 = constants.default_inactivity_timeout,
        /// Per event loop.
        max_connections: u32 = constants.default_max_connections,
        max_payload_size: u64 = constants.default_max_payload_size,
        allowed_methods: []const std.http.Method = constants.default_allowed_methods,
    };

    pub const Handlers = struct {
        stack_size: usize = constants.default_task_stack_size,
        /// Milliseconds a handler may run without waiting through its Io before a warning names
        /// it. null disables the check.
        stall_threshold: ?u64 = constants.default_stall_threshold,
    };
};
