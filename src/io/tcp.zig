//! TCP sockets and DNS lookups of the libuv `Io` (see `libuv.zig`).

const std = @import("std");
const uv = @import("uv");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const Libuv = @import("libuv.zig").Libuv;
const Fiber = @import("fiber.zig").Fiber;
const WaitList = @import("fiber.zig").WaitList;

/// Most buffers passed to one `uv_write`; a larger write is done in parts.
pub const max_write_buffers = 32;

/// A TCP socket managed by libuv (see `Libuv.findSocket`).
pub const TcpSocket = struct {
    lio: *Libuv,
    allocator: Allocator,
    tcp: uv.uv_tcp_t = undefined,
    os_handle: net.Socket.Handle = undefined,
    /// Whether `os_handle` is in `Libuv.sockets`.
    registered: bool = false,
    closing: bool = false,

    /// Listening sockets: connections libuv reported that have not been accepted yet.
    pending: u32 = 0,
    /// Listening sockets: an error libuv reported instead of a connection.
    listen_status: c_int = 0,
    accept_waiters: WaitList = .{},

    /// The read in progress, if any. Lives on the reading fiber's stack.
    read_op: ?*ReadOp = null,

    pub const ReadOp = struct { fiber: *Fiber, buffer: []u8, result: ?isize = null };
    pub const WriteOp = struct { req: uv.uv_write_t = undefined, fiber: *Fiber, status: ?c_int = null };
    pub const ConnectOp = struct { req: uv.uv_connect_t = undefined, fiber: *Fiber, status: ?c_int = null };

    pub fn stream(s: *TcpSocket) *uv.uv_stream_t {
        return @ptrCast(&s.tcp);
    }

    pub fn localAddress(s: *TcpSocket) net.IpAddress {
        var storage: uv.struct_sockaddr_storage = undefined;
        var len: c_int = @sizeOf(uv.struct_sockaddr_storage);
        if (uv.uv_tcp_getsockname(&s.tcp, @ptrCast(&storage), &len) != 0) return .{ .ip4 = .loopback(0) };
        return Io.Threaded.addressFromPosix(@ptrCast(@alignCast(&storage)));
    }

    pub fn peerAddress(s: *TcpSocket) net.IpAddress {
        var storage: uv.struct_sockaddr_storage = undefined;
        var len: c_int = @sizeOf(uv.struct_sockaddr_storage);
        if (uv.uv_tcp_getpeername(&s.tcp, @ptrCast(&storage), &len) != 0) return .{ .ip4 = .loopback(0) };
        return Io.Threaded.addressFromPosix(@ptrCast(@alignCast(&storage)));
    }

    pub fn onClosed(handle: [*c]uv.uv_handle_t) callconv(.c) void {
        const s: *TcpSocket = @ptrCast(@alignCast(handle.*.data));
        s.allocator.destroy(s);
    }

    pub fn onConnection(server: [*c]uv.uv_stream_t, status: c_int) callconv(.c) void {
        const s: *TcpSocket = @ptrCast(@alignCast(server.*.data));
        if (status < 0) s.listen_status = status else s.pending += 1;
        if (s.accept_waiters.oldest()) |fiber| s.lio.wake(fiber, .normal);
        s.lio.drain();
    }

    pub fn onConnect(req: [*c]uv.uv_connect_t, status: c_int) callconv(.c) void {
        const op: *ConnectOp = @ptrCast(@alignCast(req.*.data));
        op.status = status;
        op.fiber.lio.wake(op.fiber, .normal);
        op.fiber.lio.drain();
    }

    pub fn onAlloc(handle: [*c]uv.uv_handle_t, _: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
        const s: *TcpSocket = @ptrCast(@alignCast(handle.*.data));
        if (s.read_op) |op| {
            buf.* = uv.uv_buf_init(op.buffer.ptr, @intCast(@min(op.buffer.len, std.math.maxInt(c_uint))));
        } else {
            buf.* = uv.uv_buf_init(null, 0);
        }
    }

    pub fn onRead(handle: [*c]uv.uv_stream_t, nread: isize, _: [*c]const uv.uv_buf_t) callconv(.c) void {
        const s: *TcpSocket = @ptrCast(@alignCast(handle.*.data));
        if (nread == 0) return; // nothing read (EAGAIN)
        const op = s.read_op orelse return;
        s.read_op = null;
        _ = uv.uv_read_stop(handle);
        op.result = nread;
        s.lio.wake(op.fiber, .normal);
        s.lio.drain();
    }

    pub fn onWrite(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
        const op: *WriteOp = @ptrCast(@alignCast(req.*.data));
        op.status = status;
        op.fiber.lio.wake(op.fiber, .normal);
        op.fiber.lio.drain();
    }
};

pub const LookupOp = struct {
    req: uv.uv_getaddrinfo_t = undefined,
    fiber: *Fiber,
    status: ?c_int = null,
    res: [*c]uv.struct_addrinfo = null,

    pub fn onResolved(req: [*c]uv.uv_getaddrinfo_t, status: c_int, res: [*c]uv.struct_addrinfo) callconv(.c) void {
        const op: *LookupOp = @ptrCast(@alignCast(req.*.data));
        op.status = status;
        op.res = res;
        op.fiber.lio.wake(op.fiber, .normal);
        op.fiber.lio.drain();
    }
};

pub fn socketKey(handle: net.Socket.Handle) usize {
    return switch (@typeInfo(net.Socket.Handle)) {
        .pointer => @intFromPtr(handle),
        else => @intCast(handle),
    };
}

pub fn socketHandleFromUv(fd: uv.uv_os_fd_t) net.Socket.Handle {
    const raw = if (@typeInfo(@TypeOf(fd)) == .optional) fd.? else fd;
    return switch (@typeInfo(net.Socket.Handle)) {
        .pointer => @ptrCast(raw),
        else => @intCast(raw),
    };
}

pub fn uvAddress(address: *const net.IpAddress, storage: *Io.Threaded.PosixAddress) *const uv.struct_sockaddr {
    _ = Io.Threaded.addressToPosix(address, storage);
    return @ptrCast(storage);
}

pub fn addressFamily(address: *const net.IpAddress) c_int {
    return switch (address.*) {
        .ip4 => uv.AF_INET,
        .ip6 => uv.AF_INET6,
    };
}

/// Translates a libuv error code into the matching error of `E`, or `error.Unexpected`.
pub fn uvError(comptime E: type, code: c_int) E {
    const candidates: []const []const u8 = switch (code) {
        uv.UV_ECONNREFUSED => &.{"ConnectionRefused"},
        uv.UV_ECONNRESET, uv.UV_EPIPE => &.{"ConnectionResetByPeer"},
        uv.UV_ECONNABORTED => &.{ "ConnectionAborted", "ConnectionResetByPeer" },
        uv.UV_ETIMEDOUT => &.{ "ConnectionTimedOut", "Timeout" },
        uv.UV_ENETUNREACH => &.{"NetworkUnreachable"},
        uv.UV_EHOSTUNREACH => &.{"HostUnreachable"},
        uv.UV_ENETDOWN => &.{"NetworkDown"},
        uv.UV_EADDRINUSE => &.{"AddressInUse"},
        uv.UV_EADDRNOTAVAIL => &.{"AddressUnavailable"},
        uv.UV_EAFNOSUPPORT => &.{"AddressFamilyUnsupported"},
        uv.UV_EACCES, uv.UV_EPERM => &.{"AccessDenied"},
        uv.UV_EMFILE => &.{"ProcessFdQuotaExceeded"},
        uv.UV_ENFILE => &.{"SystemFdQuotaExceeded"},
        uv.UV_ENOMEM, uv.UV_ENOBUFS => &.{"SystemResources"},
        uv.UV_ENOTCONN, uv.UV_ECANCELED => &.{ "SocketUnconnected", "SocketNotListening" },
        uv.UV_EPROTONOSUPPORT => &.{"ProtocolUnsupportedBySystem"},
        uv.UV_EAGAIN => &.{"WouldBlock"},
        else => &.{},
    };
    const names = @typeInfo(E).error_set.error_names.?;
    for (candidates) |candidate| {
        inline for (names) |name| {
            if (std.mem.eql(u8, name, candidate)) return @field(E, name);
        }
    }
    return error.Unexpected;
}
