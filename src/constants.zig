const std = @import("std");

pub const default_port: u16 = 2500;
pub const default_pool_size: u16 = 256;
pub const default_idle_timeout: std.Io.Duration = .fromSeconds(15);
pub const default_handler_timeout: std.Io.Duration = .fromSeconds(15);
pub const default_backlog_size: u16 = 256;
pub const default_listen_address = if (@import("builtin").is_test) "127.0.0.1" else "0.0.0.0";
pub const default_max_payload_size: u64 = 1_048_576;
pub const default_task_stack_size: usize = 256 * 1024;
pub const default_max_connections: u32 = 1024;
pub const default_stall_threshold: std.Io.Duration = .fromMilliseconds(100);
pub const default_allowed_methods: []const std.http.Method = &.{ .GET, .POST, .PUT, .PATCH, .DELETE, .HEAD, .OPTIONS };
pub const suggested_buffer_size: usize = 65536;
/// Minimum free space handed to libuv for each read, straight into the connection's read buffer.
pub const read_chunk_size: usize = 4096;

pub const supported_versions = [_][]const u8{"HTTP/1.1"};
