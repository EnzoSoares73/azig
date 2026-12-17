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
        /// Linux only: one listener per event loop (SO_REUSEPORT).
        reuse_port: bool = true,
    };

    pub const Workers = struct {
        /// 0 runs the event loops in the calling process. Otherwise it supervises this many worker
        /// processes, which re-run `main` and share no memory. null is the number of CPU cores.
        processes: ?u16 = 0,
        /// Event loops per process. null divides the CPU cores among the processes.
        threads: ?u16 = null,
        /// Per process. null is the number of CPU cores.
        offload_threads: ?u16 = null,
        /// Objects preallocated per pool of each event loop.
        pool_size: u16 = constants.default_pool_size,
    };

    pub const Limits = struct {
        idle_timeout: std.Io.Duration = constants.default_idle_timeout,
        /// `.max` for no limit.
        handler_timeout: std.Io.Duration = constants.default_handler_timeout,
        /// Per event loop.
        max_connections: u32 = constants.default_max_connections,
        max_payload_size: u64 = constants.default_max_payload_size,
    };

    pub const Handlers = struct {
        stack_size: usize = constants.default_task_stack_size,
        /// How long a handler may block its event loop before a warning. null disables the check.
        stall_threshold: ?std.Io.Duration = constants.default_stall_threshold,
    };
};
