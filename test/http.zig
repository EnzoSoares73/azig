//! End-to-end tests of HTTP handling: parsing, keep-alive and pipelining, timeouts and limits.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const testing = std.testing;
const uv = @import("uv");
const azig_lib = @import("azig");
const azig = azig_lib;
const Config = azig.Config;
const Request = azig.Request;
const Response = azig.Response;
const Next = azig.Next;
const Router = azig.Router;
const HttpError = azig.HttpError;
const support = @import("support.zig");
const startServer = support.startServer;
const localUri = support.localUri;
const raw_client = support.raw_client;
const echoPathAndBody = support.echoPathAndBody;
const sleepMs = support.sleepMs;
const msSince = support.msSince;

/// The server's limits these tests probe; they mirror `src/constants.zig`.
const read_chunk_size: usize = 4096;
/// `suggested_buffer_size`.
const max_head_size: usize = 65536;

test "start returns an error when the port is already in use" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const TestServer = azig.Server(.{});

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(_: std.Io, _: *Request, _: *Response) !void {}
    }.onResponse;

    var first = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = .{ .listen = .{ .port = 0, .reuse_port = false }, .workers = .{ .threads = 1 } } });
    defer first.deinit();
    var running = try startServer(&first);
    defer running.stop();
    const port = running.port;

    var second = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = .{ .listen = .{ .reuse_port = false }, .workers = .{ .threads = 1 } } });
    defer second.deinit();
    second.config.listen.port = port;
    if (second.start()) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expect(err == error.BindFailed or err == error.ListenFailed);
    }
}

test "stop called before start makes start return" {
    const TestServer = azig.Server(.{});

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(_: std.Io, _: *Request, _: *Response) !void {}
    }.onResponse;

    var server = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    server.stop();
    // Would block forever if the early stop request were lost.
    try server.start();
}

test "testing server" {
    const TestServer = azig.Server(.{});

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(_: std.Io, request: *Request, response: *Response) !void {
            if (mem.eql(u8, request.path, "/")) {
                response.body = "Home Page";
                try response.addHeader("Content-Type", "text/plain");
            } else if (mem.eql(u8, request.path, "/error")) {
                return HttpError.InternalServerError;
            } else if (mem.eql(u8, request.path, "/bad-request")) {
                return HttpError.BadRequest;
            } else if (mem.eql(u8, request.path, "/fail")) {
                return response.fail(error.Conflict, "already exists", .{});
            } else if (mem.eql(u8, request.path, "/timeout")) {
                response.status = .request_timeout;
            } else if (mem.eql(u8, request.path, "/custom-status")) {
                response.status = .created;
                response.body = "Created";
            } else if (mem.eql(u8, request.path, "/chunked")) {
                response.body = request.body orelse "";
                try response.addHeader("Content-Type", "text/plain");
            } else {
                response.status = .not_found;
                response.body = "Not Found";
            }
        }
    }.onResponse;

    var server = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    var client = std.http.Client{ .allocator = allocator, .io = std.testing.io };
    defer client.deinit();

    {
        var allocating = try std.Io.Writer.Allocating.initCapacity(allocator, 1024);
        defer allocating.deinit();
        const uri = localUri(port, "");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri }, .response_writer = &allocating.writer });

        try testing.expectEqual(std.http.Status.ok, req.status);
        try testing.expectEqualStrings("Home Page", allocating.written());
    }

    {
        const uri = localUri(port, "/error");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri } });

        try testing.expectEqual(std.http.Status.internal_server_error, req.status);
    }

    {
        const uri = localUri(port, "/bad-request");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri } });

        try testing.expectEqual(std.http.Status.bad_request, req.status);
    }

    {
        var allocating = try std.Io.Writer.Allocating.initCapacity(allocator, 1024);
        defer allocating.deinit();
        const uri = localUri(port, "/fail");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri }, .response_writer = &allocating.writer });

        try testing.expectEqual(std.http.Status.conflict, req.status);
        try testing.expectEqualStrings("{\"title\":\"Conflict\",\"status\":409,\"detail\":\"already exists\"}", allocating.written());
    }

    {
        const uri = localUri(port, "/timeout");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri } });

        try testing.expectEqual(std.http.Status.request_timeout, req.status);
    }

    {
        var allocating = try std.Io.Writer.Allocating.initCapacity(allocator, 1024);
        defer allocating.deinit();

        const uri = localUri(port, "/custom-status");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri }, .response_writer = &allocating.writer });

        try testing.expectEqual(std.http.Status.created, req.status);
        try testing.expectEqualStrings("Created", allocating.written());
    }

    {
        var allocating = try std.Io.Writer.Allocating.initCapacity(allocator, 1024);
        defer allocating.deinit();

        const uri = localUri(port, "/not-found");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri }, .response_writer = &allocating.writer });

        try testing.expectEqual(std.http.Status.not_found, req.status);
        try testing.expectEqualStrings("Not Found", allocating.written());
    }

    {
        var buffer: [131072]u8 = undefined;
        for (0..buffer.len) |i| {
            buffer[i] = @intCast(i % 256);
        }

        const uri = localUri(port, "");
        const req = try client.fetch(.{ .method = .POST, .location = .{ .uri = uri }, .payload = &buffer });

        try testing.expectEqual(std.http.Status.ok, req.status);
    }

    // Moves the read buffer after the head is parsed (slices must be rebased), then reuses a
    // write buffer grown past its retained limit.
    {
        const payload = try allocator.alloc(u8, 200_000);
        defer allocator.free(payload);
        for (payload, 0..) |*byte, i| byte.* = @intCast(i % 251);

        var allocating = try std.Io.Writer.Allocating.initCapacity(allocator, payload.len);
        defer allocating.deinit();

        const echo_uri = localUri(port, "/chunked");
        const echo = try client.fetch(.{ .method = .POST, .location = .{ .uri = echo_uri }, .payload = payload, .response_writer = &allocating.writer });
        try testing.expectEqual(std.http.Status.ok, echo.status);
        try testing.expectEqualSlices(u8, payload, allocating.written());

        var small = try std.Io.Writer.Allocating.initCapacity(allocator, 64);
        defer small.deinit();
        const root_uri = localUri(port, "");
        const root = try client.fetch(.{ .method = .GET, .location = .{ .uri = root_uri }, .response_writer = &small.writer });
        try testing.expectEqual(std.http.Status.ok, root.status);
        try testing.expectEqualStrings("Home Page", small.written());
    }

    {
        const uri = localUri(port, "");
        var req = try client.request(.POST, uri, .{});
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = 0 };

        var body = try req.sendBodyUnflushed(&.{});
        try body.end();
        try req.connection.?.flush();

        const redirect_buffer: []u8 = try allocator.alloc(u8, 8 * 1024);
        defer allocator.free(redirect_buffer);

        const response = try req.receiveHead(redirect_buffer);
        try testing.expectEqual(std.http.Status.ok, response.head.status);
    }

    {
        var allocating = try std.Io.Writer.Allocating.initCapacity(allocator, 1024);
        defer allocating.deinit();

        const uri = localUri(port, "/chunked");
        var req = try client.request(.POST, uri, .{});
        defer req.deinit();

        req.transfer_encoding = .chunked;
        var staging: [1024]u8 = undefined;
        var body = try req.sendBody(&staging);

        var writer = body.writer;
        _ = try writer.write("Hello");
        _ = try writer.write(" World");
        _ = try writer.write("!");

        try body.end();
        try req.connection.?.flush();

        const redirect_buffer: []u8 = try allocator.alloc(u8, 8 * 1024);
        defer allocator.free(redirect_buffer);

        const response = try req.receiveHead(redirect_buffer);

        try testing.expectEqual(std.http.Status.ok, response.head.status);
    }
}

test "should handle mid-request timeout gracefully" {
    const TestServer = azig.Server(.{});

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(io: std.Io, _: *Request, _: *Response) !void {
            try std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(200) }, io);
        }
    }.onResponse;

    var server = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = Config{
        .listen = .{ .port = 0 },
        .workers = .{ .threads = 1 },
        .limits = .{ .handler_timeout = .fromMilliseconds(100) },
    } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    var client = std.http.Client{ .allocator = allocator, .io = std.testing.io };
    defer client.deinit();

    {
        const uri = localUri(port, "");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri } });

        try testing.expectEqual(std.http.Status.request_timeout, req.status);
    }
}

test "should handle mid-request timeout gracefully, where afterProcess is called BEFORE the on_close callback from the timeout" {
    const TestServer = azig.Server(.{});

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(io: std.Io, _: *Request, _: *Response) !void {
            // Just past the 100 ms timeout, so the handler ends around when the 408 closes the
            // connection (afterProcess may run before the close callbacks). Shielded from the cancel.
            const old = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(old);
            std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(110) }, io) catch unreachable;
        }
    }.onResponse;

    var server = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = Config{
        .workers = .{ .threads = 1 },
        .limits = .{ .handler_timeout = .fromMilliseconds(100) },
    } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    var client = std.http.Client{ .allocator = allocator, .io = std.testing.io };
    defer client.deinit();

    {
        const uri = localUri(port, "");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri } });

        try testing.expectEqual(std.http.Status.request_timeout, req.status);
    }
}

test "should enforce max_payload_size limit" {
    const TestServer = azig.Server(.{});

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(_: std.Io, _: *Request, _: *Response) !void {}
    }.onResponse;

    const max_payload_size: u64 = comptime std.math.pow(u64, 2, 17);
    var server = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", onResponse, .{})} }, .{ .config = Config{
        .workers = .{ .threads = 1 },
        .limits = .{ .max_payload_size = max_payload_size },
    } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    var client = std.http.Client{ .allocator = allocator, .io = std.testing.io };
    defer client.deinit();

    {
        var buffer: [std.math.pow(u64, 2, 18)]u8 = undefined;
        for (0..buffer.len) |i| {
            buffer[i] = @intCast(i % 256);
        }

        const uri = localUri(port, "");
        const req = try client.fetch(.{ .method = .POST, .location = .{ .uri = uri }, .payload = &buffer });

        try testing.expectEqual(std.http.Status.payload_too_large, req.status);
    }
}

test "pipelined requests sent in a single write are answered in order" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);

    try raw_client.send(stream, "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "POST /b HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello" ++
        "POST /c HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n" ++
        "GET /d HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");

    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    for ([_][]const u8{ "/a:", "/b:hello", "/c:abcde", "/d:" }) |body| {
        const response = try raw_client.okResponse(allocator, body);
        defer allocator.free(response);
        try expected.appendSlice(allocator, response);
    }
    try testing.expectEqualStrings(expected.items, received);
}

test "pipelined requests split across reads, including a large body, are answered in order" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);

    // Several read chunks, so the read buffer grows (and may move) after the head is parsed.
    const large_body = try allocator.alloc(u8, 5 * read_chunk_size + 123);
    defer allocator.free(large_body);
    for (large_body, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));

    const large_head = try std.fmt.allocPrint(allocator, "POST /large HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{large_body.len});
    defer allocator.free(large_head);

    try raw_client.send(stream, "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\nPOST /second HTTP/1.1\r\nHo");
    raw_client.sleep(50);
    try raw_client.send(stream, "st: localhost\r\nContent-Length: 3\r\n\r\nxyz");
    try raw_client.send(stream, large_head);
    try raw_client.send(stream, large_body[0..1000]);
    raw_client.sleep(50);
    try raw_client.send(stream, large_body[1000..]);

    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);

    const large_echo = try std.fmt.allocPrint(allocator, "/large:{s}", .{large_body});
    defer allocator.free(large_echo);

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    for ([_][]const u8{ "/first:", "/second:xyz", large_echo }) |body| {
        const response = try raw_client.okResponse(allocator, body);
        defer allocator.free(response);
        try expected.appendSlice(allocator, response);
    }
    try testing.expectEqualStrings(expected.items, received);
}

const large_body_size = 4 * 1024 * 1024;

/// "/echo" answers with the request's own bytes, anything else with the arena's.
fn largeBody(arena: mem.Allocator, request: *Request, response: *Response) !void {
    if (mem.eql(u8, request.path, "/echo")) {
        response.body = request.body;
        return;
    }
    const body = try arena.alloc(u8, large_body_size);
    for (body, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 251 +% request.path.len);
    response.body = body;
}

test "large bodies are sent intact to a slow reader, with pipelined requests after them" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{ .on(.ANY, "/echo", largeBody, .{}), .on(.ANY, "/:name", largeBody, .{}) } }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const echoed = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(echoed);
    for (echoed, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% i / 253);

    var requests: std.ArrayList(u8) = .empty;
    defer requests.deinit(allocator);
    try requests.print(allocator, "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{echoed.len});
    try requests.appendSlice(allocator, echoed);
    try requests.appendSlice(allocator, "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "HEAD /a HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /abc HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\n\r\n";
    try expected.print(allocator, head, .{echoed.len});
    try expected.appendSlice(allocator, echoed);
    for ([_]struct { usize, bool }{ .{ 2, true }, .{ 2, false }, .{ 4, true } }) |case| {
        const path_len, const has_body = case;
        try expected.print(allocator, head, .{large_body_size});
        if (has_body) for (0..large_body_size) |i| try expected.append(allocator, @truncate(i *% 31 +% i / 251 +% path_len));
    }

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, requests.items);
    // Lets the socket buffers fill up, so writes stay in flight.
    raw_client.sleep(100);

    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    try testing.expectEqual(expected.items.len, received.len);
    try testing.expect(mem.eql(u8, expected.items, received));
}

test "a connection closed while a large body is being written releases everything" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "/:name", largeBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const request = "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n";
    {
        const gone = try raw_client.connect(running.port);
        defer gone.close(raw_client.io);
        try raw_client.send(gone, request);
        raw_client.sleep(100);
    }
    // This one never reads: the server stops with its write in flight.
    const stuck = try raw_client.connect(running.port);
    defer stuck.close(raw_client.io);
    try raw_client.send(stuck, request);
    raw_client.sleep(100);
    running.stop();
}

test "bytes sent after an inactivity timeout are ignored and the server keeps serving" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .idle_timeout = .fromMilliseconds(100) } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    {
        const stream = try raw_client.connect(port);
        defer stream.close(raw_client.io);

        try raw_client.send(stream, "GET /slow HTTP/1.1\r\nHost: loc");
        raw_client.sleep(150);
        // Arrives after the timeout and must be ignored; the send fails if already closed.
        raw_client.send(stream, "alhost\r\n\r\nGET /late HTTP/1.1\r\nHost: localhost\r\n\r\n") catch {};

        // The server closed with unread bytes, so a reset may lose the 408 client-side.
        const received = raw_client.receiveAll(stream, allocator) catch try allocator.dupe(u8, "");
        defer allocator.free(received);
        if (received.len > 0) {
            try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 408 "));
            try testing.expect(mem.indexOf(u8, received, "/late") == null);
            try testing.expect(mem.indexOf(u8, received, "200 OK") == null);
        }
    }

    {
        const stream = try raw_client.connect(port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");

        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        const expected = try raw_client.okResponse(allocator, "/after:");
        defer allocator.free(expected);
        try testing.expectEqualStrings(expected, received);
    }
}

fn headerPerPath(arena: std.mem.Allocator, request: *Request, response: *Response) !void {
    if (mem.eql(u8, request.path, "/first")) try response.addHeader("X-First", "yes");
    response.body = try arena.dupe(u8, request.path);
}

test "a reused request and response carry nothing over to the next request" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", headerPerPath, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1, .pool_size = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET /first?a=1 HTTP/1.1\r\nHost: localhost\r\nX-Only-First: 1\r\n\r\n" ++
        "GET /second HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);

    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nX-First: yes\r\nContent-Type: text/plain\r\nContent-Length: 6\r\n\r\n/first" ++
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\n/second", received);
}

test "connections past max_connections get a 503 and the slot is reused once freed" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .max_connections = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const first = try raw_client.connect(port);
    {
        defer first.close(raw_client.io);
        // Served first, so the server has accepted it before the second one arrives.
        try raw_client.send(first, "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var buf: [256]u8 = undefined;
        var reader = first.reader(raw_client.io, &buf);
        _ = try reader.interface.peekByte();

        const second = try raw_client.connect(port);
        defer second.close(raw_client.io);
        raw_client.send(second, "GET /second HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n") catch {};
        const received = try raw_client.receiveAll(second, allocator);
        defer allocator.free(received);
        try testing.expectEqualStrings("HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/problem+json\r\nContent-Length: 44\r\n\r\n{\"title\":\"Service Unavailable\",\"status\":503}", received);
    }

    // Retried until the server has seen the first connection close.
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const stream = try raw_client.connect(port);
        defer stream.close(raw_client.io);
        raw_client.send(stream, "GET /third HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n") catch {};
        const received = raw_client.receiveAll(stream, allocator) catch try allocator.dupe(u8, "");
        defer allocator.free(received);
        if ((received.len == 0 or mem.startsWith(u8, received, "HTTP/1.1 503")) and attempt < 20) {
            raw_client.sleep(10);
            continue;
        }
        const expected = try raw_client.okResponse(allocator, "/third:");
        defer allocator.free(expected);
        try testing.expectEqualStrings(expected, received);
        break;
    }
}

test "an oversized request head gets a 431, whether it is complete or not" {
    const allocator = testing.allocator;
    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const filler = try allocator.alloc(u8, max_head_size);
    defer allocator.free(filler);
    @memset(filler, 'a');

    for ([_][]const u8{ "\r\n\r\n", "" }) |end| {
        const stream = try raw_client.connect(running.port);
        defer stream.close(raw_client.io);
        const head = try std.fmt.allocPrint(allocator, "GET / HTTP/1.1\r\nHost: localhost\r\nX-Filler: {s}{s}", .{ filler, end });
        defer allocator.free(head);
        try raw_client.send(stream, head);

        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expectEqualStrings("HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Type: application/problem+json\r\nContent-Length: 56\r\n\r\n{\"title\":\"Request Header Fields Too Large\",\"status\":431}", received);
    }
}

test "a chunked body larger than max_payload_size gets a 413, whether it is complete or not" {
    const allocator = testing.allocator;
    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .max_payload_size = 16 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const head = "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n";
    const chunks = "10\r\n0123456789abcdef\r\n5\r\nhello\r\n";
    for ([_][]const u8{ head ++ chunks, head ++ chunks ++ "0\r\n\r\n" }) |request| {
        const stream = try raw_client.connect(running.port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, request);

        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 413 "));
    }

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    const expected = try raw_client.okResponse(allocator, "/:hello");
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, received);
}

test "a chunked body and the head after it, arriving in pieces, are read whole" {
    const allocator = testing.allocator;
    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try request.appendSlice(allocator, "POST /a HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n");
    for (0..2000) |i| {
        var chunk: [100]u8 = undefined;
        for (&chunk, 0..) |*c, j| c.* = 'a' + @as(u8, @intCast((i + j) % 26));
        try request.print(allocator, "64\r\n{s}\r\n", .{&chunk});
        try body.appendSlice(allocator, &chunk);
    }
    try request.appendSlice(allocator, "0\r\n\r\nGET /b HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    // The last pieces split the last chunk and the next request's head.
    const len = request.items.len;
    var sent: usize = 0;
    for ([_]usize{ 30, 100, 70_001, 150_000, len - 62, len - 59, len - 30, len - 1, len }) |end| {
        try raw_client.send(stream, request.items[sent..end]);
        sent = end;
        raw_client.sleep(20);
    }

    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    const first_body = try mem.concat(allocator, u8, &.{ "/a:", body.items });
    defer allocator.free(first_body);
    const first = try raw_client.okResponse(allocator, first_body);
    defer allocator.free(first);
    const second = try raw_client.okResponse(allocator, "/b:");
    defer allocator.free(second);
    const expected = try mem.concat(allocator, u8, &.{ first, second });
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, received);
}

test "a rejected request's body is drained, so the error response is not lost to a reset" {
    const allocator = testing.allocator;
    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .max_payload_size = 1024 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const body = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(body);
    @memset(body, 'x');

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    // The body is still sent: closing with it unread would reset and could lose the 413.
    try raw_client.send(stream, std.fmt.comptimePrint("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{256 * 1024}));
    try raw_client.send(stream, body);

    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    try testing.expectEqualStrings("HTTP/1.1 413 Payload Too Large\r\nContent-Type: application/problem+json\r\nContent-Length: 42\r\n\r\n{\"title\":\"Payload Too Large\",\"status\":413}", received);
}

const limited_router: Router = .{
    .routes = &.{.on(.ANY, "/", echoPathAndBody, .{})},
    .routers = &.{.{
        .path = "/uploads",
        .max_payload_size = 64,
        .routes = &.{
            .on(.ANY, "/big", echoPathAndBody, .{}),
            .on(.ANY, "/tiny", echoPathAndBody, .{ .max_payload_size = 4 }),
        },
    }},
};

fn statusOf(port: u16, request: []const u8) ![]u8 {
    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, request);
    const received = try raw_client.receiveAll(stream, testing.allocator);
    defer testing.allocator.free(received);
    return testing.allocator.dupe(u8, received[0..@min(received.len, 12)]);
}

fn post(comptime path: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("POST {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ path, body.len, body });
}

fn chunkedPost(comptime path: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("POST {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ path, body.len, body });
}

test "a route's max_payload_size replaces the server's, larger or smaller" {
    var server = azig.Server(.{}).init(testing.allocator, limited_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .max_payload_size = 16 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const forty = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ post("/", forty), "HTTP/1.1 413" },
        .{ post("/uploads/big", forty), "HTTP/1.1 200" },
        .{ chunkedPost("/uploads/big", forty), "HTTP/1.1 200" },
        .{ post("/uploads/big", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"), "HTTP/1.1 413" },
        .{ chunkedPost("/uploads/big", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"), "HTTP/1.1 413" },
        .{ post("/uploads/tiny", "12345"), "HTTP/1.1 413" },
        .{ post("/uploads/tiny", "1234"), "HTTP/1.1 200" },
        // Paths without a route keep the server's limit.
        .{ post("/uploads/nope", forty), "HTTP/1.1 413" },
    };
    for (cases) |case| {
        const status = try statusOf(running.port, case[0]);
        defer testing.allocator.free(status);
        testing.expectEqualStrings(case[1], status) catch |err| {
            std.debug.print("request: {s}\n", .{case[0]});
            return err;
        };
    }
}

const continue_response = "HTTP/1.1 100 Continue\r\n\r\n";

test "Expect: 100-continue gets a 100 before the body is sent" {
    var server = azig.Server(.{}).init(testing.allocator, limited_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .max_payload_size = 16 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "POST /uploads/big HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n");

    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(raw_client.io, &buffer);
    try testing.expectEqualStrings(continue_response, try reader.interface.take(continue_response.len));

    try raw_client.send(stream, "hello");
    const rest = try reader.interface.allocRemaining(testing.allocator, .unlimited);
    defer testing.allocator.free(rest);
    const expected = try raw_client.okResponse(testing.allocator, "/uploads/big:hello");
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, rest);
}

test "Expect: 100-continue gets no 100 when the body is too large or already sent" {
    var server = azig.Server(.{}).init(testing.allocator, limited_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .max_payload_size = 16 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const allocator = testing.allocator;

    {
        const stream = try raw_client.connect(running.port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, "POST /uploads/big HTTP/1.1\r\nHost: localhost\r\nExpect: 100-continue\r\nContent-Length: 1000\r\n\r\n");
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expectEqualStrings("HTTP/1.1 413 Payload Too Large\r\nContent-Type: application/problem+json\r\nContent-Length: 42\r\n\r\n{\"title\":\"Payload Too Large\",\"status\":413}", received);
    }
    {
        const stream = try raw_client.connect(running.port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, "POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi");
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        const expected = try raw_client.okResponse(allocator, "/:hi");
        defer allocator.free(expected);
        try testing.expectEqualStrings(expected, received);
    }
}

test "an Expect other than 100-continue is a 417" {
    var server = azig.Server(.{}).init(testing.allocator, limited_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const status = try statusOf(running.port, "POST / HTTP/1.1\r\nHost: localhost\r\nExpect: something\r\nContent-Length: 2\r\n\r\nhi");
    defer testing.allocator.free(status);
    try testing.expectEqualStrings("HTTP/1.1 417", status);
}
