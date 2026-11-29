const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const util = @import("../util.zig");
const logger = std.log.scoped(.server);
const Config = @import("../config.zig").Config;

const is_windows = builtin.os.tag == .windows;

pub const Socket = uv.uv_os_sock_t;

pub const ListenError = error{ LoopInitFailed, ServerInitFailed, InvalidListenAddress, BindFailed, ListenFailed } || std.mem.Allocator.Error;

/// SO_REUSEPORT is only used on Linux, where it spreads connections across the listeners.
pub fn usesReusePort(config: Config) bool {
    return config.reuse_port and builtin.os.tag == .linux;
}

/// Fills `sockets` with listening sockets, independent of any loop, and returns the bound port
/// (resolves port 0). With `reuse_port` each one is bound separately (SO_REUSEPORT); otherwise
/// they are copies of a single socket.
pub fn listen(allocator: std.mem.Allocator, config: Config, sockets: []Socket, reuse_port: bool) ListenError!u16 {
    const handles = try allocator.alloc(uv.uv_tcp_t, if (reuse_port) sockets.len else 1);
    defer allocator.free(handles);
    var loop: uv.uv_loop_t = undefined;
    try util.initLoop(&loop);
    defer util.closeLoop(&loop);

    var port = config.port;
    for (handles) |*tcp| {
        try util.uvCheck(uv.uv_tcp_init(&loop, tcp), "initialize the server handle", error.ServerInitFailed);
        // Bound through libuv only: uv_listen would also watch it on this loop.
        port = try bind(allocator, config, tcp, port, reuse_port);
        try listenRaw(tcp, config.backlog_size);
    }

    var opened: usize = 0;
    errdefer for (sockets[0..opened]) |socket| close(socket);
    for (sockets, 0..) |*socket, i| {
        // Closing the loop closes the handles' own sockets.
        socket.* = duplicate(&handles[if (reuse_port) i else 0]) orelse {
            logger.warn("Failed to duplicate the listening socket", .{});
            return error.ServerInitFailed;
        };
        opened += 1;
    }
    return port;
}

/// Binds `tcp` without listening; returns the bound port (resolves port 0).
fn bind(allocator: std.mem.Allocator, config: Config, tcp: *uv.uv_tcp_t, port: u16, reuse_port: bool) ListenError!u16 {
    // libuv expects a null-terminated string; the configured address is a plain slice.
    const listen_address = try allocator.dupeSentinel(u8, config.listen_address, 0);
    defer allocator.free(listen_address);

    var addr: uv.struct_sockaddr_in = undefined;
    try util.uvCheck(uv.uv_ip4_addr(listen_address.ptr, @intCast(port), &addr), "parse the listen address", error.InvalidListenAddress);
    const flags: c_uint = if (reuse_port) uv.UV_TCP_REUSEPORT else 0;
    try util.uvCheck(uv.uv_tcp_bind(tcp, @ptrCast(&addr), flags), "bind the server", error.BindFailed);
    // libuv reports a failed bind (EADDRINUSE) only from uv_listen; the socket then has no
    // port yet.
    const bound = boundPort(tcp) orelse 0;
    if (bound == 0) {
        logger.warn("Failed to bind the server: address already in use", .{});
        return error.BindFailed;
    }
    return bound;
}

pub fn boundPort(tcp: *uv.uv_tcp_t) ?u16 {
    var addr: uv.struct_sockaddr_in = undefined;
    var len: c_int = @sizeOf(uv.struct_sockaddr_in);
    if (uv.uv_tcp_getsockname(tcp, @ptrCast(&addr), &len) != 0) return null;
    return std.mem.bigToNative(u16, addr.sin_port);
}

pub fn close(socket: Socket) void {
    _ = if (is_windows) uv.closesocket(socket) else std.c.close(socket);
}

fn duplicate(tcp: *uv.uv_tcp_t) ?Socket {
    var fd: uv.uv_os_fd_t = undefined;
    if (uv.uv_fileno(@ptrCast(tcp), &fd) != 0) return null;
    if (is_windows) {
        var info: uv.WSAPROTOCOL_INFOW = undefined;
        if (uv.WSADuplicateSocketW(@intFromPtr(fd), @intCast(uv.uv_os_getpid()), &info) != 0) return null;
        const socket = uv.WSASocketW(uv.FROM_PROTOCOL_INFO, uv.FROM_PROTOCOL_INFO, uv.FROM_PROTOCOL_INFO, &info, 0, uv.WSA_FLAG_OVERLAPPED | uv.WSA_FLAG_NO_HANDLE_INHERIT);
        return if (socket == uv.INVALID_SOCKET) null else socket;
    }
    const socket = std.c.dup(fd);
    return if (socket < 0) null else socket;
}

/// Surfaces errors early: on Windows libuv reports a failed bind only once listening.
fn listenRaw(tcp: *uv.uv_tcp_t, backlog: u16) error{ListenFailed}!void {
    var fd: uv.uv_os_fd_t = undefined;
    if (uv.uv_fileno(@ptrCast(tcp), &fd) == 0) {
        if (is_windows) {
            if (uv.listen(@intFromPtr(fd), backlog) == 0) return;
            logger.warn("Failed to listen (error {d})", .{uv.WSAGetLastError()});
        } else {
            if (std.c.listen(fd, backlog) == 0) return;
            logger.warn("Failed to listen: {s}", .{@tagName(std.c.errno(-1))});
        }
    }
    return error.ListenFailed;
}
