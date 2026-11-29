const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const logger = std.log.scoped(.server);

const is_windows = builtin.os.tag == .windows;

pub const Socket = uv.uv_os_sock_t;

/// Fills `sockets` with listening sockets, independent of any loop, and returns the bound port
/// (resolves port 0). With `reuse_port` each one is bound separately (SO_REUSEPORT); otherwise
/// they are copies of a single socket.
pub fn listen(comptime internals: anytype, allocator: std.mem.Allocator, config: anytype, sockets: []Socket, reuse_port: bool) internals.Error!u16 {
    const handles = try allocator.alloc(uv.uv_tcp_t, if (reuse_port) sockets.len else 1);
    defer allocator.free(handles);
    var loop: uv.uv_loop_t = undefined;
    try internals.uvCheck(uv.uv_loop_init(&loop), "initialize the event loop", error.LoopInitFailed);
    defer internals.closeLoop(&loop);

    var port = config.port;
    for (handles) |*tcp| {
        try internals.uvCheck(uv.uv_tcp_init(&loop, tcp), "initialize the server handle", error.ServerInitFailed);
        // Bound through libuv only: uv_listen would also watch it on this loop.
        port = try internals.bindAndListen(allocator, config, tcp, port, reuse_port, null);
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
