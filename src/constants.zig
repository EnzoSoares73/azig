pub const default_port: u16 = 2500;
pub const default_pool_size: u16 = 256;
pub const default_inactivity_timeout: u64 = 15_000;
pub const default_backlog_size: u16 = 256;
pub const default_listen_address = if (@import("builtin").is_test) "127.0.0.1" else "0.0.0.0";
pub const default_max_payload_size: u64 = 1_048_576;
/// Stack size of each request handler (handlers run as fibers on the event loop).
pub const default_task_stack_size: usize = 256 * 1024;
pub const default_max_connections: u32 = 1024;
pub const default_stall_threshold: u64 = 100;
pub const default_allowed_methods: *const [7][]const u8 = &.{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS" };
pub const suggested_buffer_size: usize = 65536;
/// Minimum free space handed to libuv for each read. Reads go straight into the
/// connection's read buffer, which grows past this only for large requests.
pub const read_chunk_size: usize = 4096;

pub const supported_versions = [_][]const u8{"HTTP/1.1"};
