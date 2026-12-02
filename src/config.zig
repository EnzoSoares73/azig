const constants = @import("constants.zig");

pub const Config = struct {
    port: u16 = constants.default_port,
    pool_size: u16 = constants.default_pool_size,
    timeout: u64 = constants.default_inactivity_timeout,
    backlog_size: u16 = constants.default_backlog_size,
    listen_address: []const u8 = constants.default_listen_address,
    max_payload_size: u64 = constants.default_max_payload_size,
    allowed_methods: []const []const u8 = constants.default_allowed_methods,
    /// Stack size of each request handler. Handlers run as fibers on the event loop
    task_stack_size: usize = constants.default_task_stack_size,
    /// Milliseconds a handler may run without waiting (through its Io) before a warning names
    /// it: meanwhile every other request of its worker waits. null turns the check off.
    stall_threshold: ?u64 = constants.default_stall_threshold,
    /// Threads, per process, that run offloaded handlers (`RouteConfig.offload`) and
    /// `offload` calls. They start as work arrives. null is the number of CPU cores.
    offload_threads: ?u16 = null,
    /// Per worker. Connections accepted past it are closed right away.
    max_connections: u32 = constants.default_max_connections,
    /// Linux only: each worker thread gets its own listener on the port (SO_REUSEPORT)
    reuse_port: bool = true,
    /// Worker processes, supervised by the process that calls `start()`, null is the number of CPU cores; 0 runs the
    /// threads in the calling process, unsupervised (for tests and debugging).
    /// Supported on Linux, Windows, macOS and FreeBSD; elsewhere workers are threads.
    num_workers: ?u16 = null,
    /// Event loops (threads) per worker process. They share memory, so a crash in one takes
    /// down the others. null is the number of CPU cores.
    threads: ?u16 = 1,
};
