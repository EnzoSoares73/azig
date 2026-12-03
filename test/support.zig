//! End-to-end test helpers: a server on its own thread and a raw TCP client.

const std = @import("std");
const mem = std.mem;
const azig = @import("azig").Azig(void, void);

/// Waits until the server is accepting connections and returns the port it is listening on.
pub fn waitUntilListening(server: anytype) !u16 {
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        if (server.listeningPort()) |port| return port;
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(10) }, std.testing.io) catch {};
    }
    return error.ServerDidNotStart;
}

/// A server running on its own thread, from `startServer` until `stop`.
pub fn RunningServer(comptime S: type) type {
    return struct {
        server: *S,
        thread: ?std.Thread,
        port: u16,

        pub fn stop(self: *@This()) void {
            const thread = self.thread orelse return;
            self.server.stop();
            thread.join();
            self.thread = null;
        }
    };
}

pub fn startServer(server: anytype) !RunningServer(@TypeOf(server.*)) {
    const thread = try std.Thread.spawn(.{}, @TypeOf(server.*).start, .{server});
    errdefer {
        server.stop();
        thread.join();
    }
    return .{ .server = server, .thread = thread, .port = try waitUntilListening(server) };
}

pub fn localUri(port: u16, path: []const u8) std.Uri {
    return .{ .scheme = "http", .host = .{ .raw = "127.0.0.1" }, .port = port, .path = .{ .raw = path } };
}

/// Raw socket, so tests control exactly which bytes arrive in each read.
pub const raw_client = struct {
    pub const io = std.testing.io;

    pub fn connect(port: u16) !std.Io.net.Stream {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
        return address.connect(io, .{ .mode = .stream });
    }

    pub fn send(stream: std.Io.net.Stream, bytes: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    /// Reads until the server closes the connection.
    pub fn receiveAll(stream: std.Io.net.Stream, allocator: mem.Allocator) ![]u8 {
        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        return reader.interface.allocRemaining(allocator, .unlimited);
    }

    pub fn sleep(ms: i64) void {
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(ms) }, io) catch {};
    }

    /// The exact bytes the server sends for a 200 response with this body and no headers.
    pub fn okResponse(allocator: mem.Allocator, body: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    }
};

/// Answers every request with "<path>:<body>", so responses show which request they belong to.
pub fn echoPathAndBody(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{s}:{s}", .{ request.path, request.body orelse "" });
}

pub fn sleepMs(io: std.Io, ms: i64) std.Io.Cancelable!void {
    return std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(ms) }, io);
}

pub fn msSince(start: std.Io.Clock.Timestamp) i64 {
    return start.untilNow(raw_client.io).raw.toMilliseconds();
}
