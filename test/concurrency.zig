//! End-to-end tests of concurrency: tasks, offloading, cancelation, and worker threads.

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

test "slow handlers do not stall the server" {
    const allocator = testing.allocator;

    const handler = struct {
        fn handler(io: std.Io, request: *Request, response: *Response) !void {
            if (mem.eql(u8, request.path, "/slow")) try sleepMs(io, 600);
            response.body = request.path;
        }
    }.handler;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", handler, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    // More slow requests than libuv's 4-thread pool could run at once.
    var slow_streams: [16]std.Io.net.Stream = undefined;
    for (&slow_streams) |*stream| {
        stream.* = try raw_client.connect(port);
        try raw_client.send(stream.*, "GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    }
    defer for (slow_streams) |stream| stream.close(raw_client.io);
    raw_client.sleep(50);

    {
        const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
        const stream = try raw_client.connect(port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, "GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        const expected = try raw_client.okResponse(allocator, "/fast");
        defer allocator.free(expected);
        try testing.expectEqualStrings(expected, received);
        try testing.expect(msSince(start) < 400);
    }

    const expected = try raw_client.okResponse(allocator, "/slow");
    defer allocator.free(expected);
    for (slow_streams) |stream| {
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expectEqualStrings(expected, received);
    }
}

test "offloaded handlers block a pool thread, not the event loop" {
    const allocator = testing.allocator;

    const handlers = struct {
        fn busy(io: std.Io, _: *Request, response: *Response) !void {
            // Holds its thread without going through the Io, like a CPU-heavy computation.
            const start = uv.uv_hrtime();
            while (uv.uv_hrtime() - start < 500 * std.time.ns_per_ms) std.atomic.spinLoopHint();
            // The Io it gets works on this thread.
            try sleepMs(io, 1);
            response.body = "busy";
        }

        fn fast(_: std.Io, _: *Request, response: *Response) !void {
            response.body = "fast";
        }

        fn middleware(_: std.Io, _: *Request, response: *Response, next: Next) !void {
            try response.addHeader("X-Middleware", "ran");
            try next.run();
        }
    };

    var server = azig.Server(.{}).init(allocator, .{
        .middlewares = .of(.{handlers.middleware}),
        .routes = &.{
            .on(.GET, "/busy", handlers.busy, .{ .offload = true }),
            .on(.GET, "/fast", handlers.fast, .{}),
        },
    }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const busy = try raw_client.connect(port);
    defer busy.close(raw_client.io);
    try raw_client.send(busy, "GET /busy HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    raw_client.sleep(50);

    {
        const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
        const stream = try raw_client.connect(port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, "GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\nfast"));
        try testing.expect(msSince(start) < 300);
    }

    const received = try raw_client.receiveAll(busy, allocator);
    defer allocator.free(received);
    try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 "));
    try testing.expect(mem.indexOf(u8, received, "X-Middleware: ran\r\n") != null);
    try testing.expect(mem.endsWith(u8, received, "\r\n\r\nbusy"));
}

test "handlers can run io.async tasks concurrently" {
    const allocator = testing.allocator;

    const handler = struct {
        fn slowValue(io: std.Io, value: u32) std.Io.Cancelable!u32 {
            try sleepMs(io, 200);
            return value;
        }

        fn handler(io: std.Io, _: *Request, response: *Response) !void {
            var a = io.async(slowValue, .{ io, 1 });
            defer _ = a.cancel(io) catch {};
            var b = io.async(slowValue, .{ io, 2 });
            defer _ = b.cancel(io) catch {};
            const sum = try a.await(io) + try b.await(io);
            try response.print("{d}", .{sum});
        }
    }.handler;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", handler, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    const expected = try raw_client.okResponse(allocator, "3");
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, received);
    // The two 200 ms waits overlap.
    try testing.expect(msSince(start) < 380);
}

var timed_out_handler_canceled = std.atomic.Value(bool).init(false);

test "a handler that exceeds the timeout is canceled" {
    const allocator = testing.allocator;

    const handler = struct {
        fn handler(io: std.Io, _: *Request, _: *Response) !void {
            sleepMs(io, 60_000) catch |err| {
                timed_out_handler_canceled.store(true, .release);
                return err;
            };
        }
    }.handler;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", handler, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 }, .limits = .{ .handler_timeout = .fromMilliseconds(100) } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 408 "));

    var attempts: usize = 0;
    while (!timed_out_handler_canceled.load(.acquire) and attempts < 100) : (attempts += 1) raw_client.sleep(10);
    try testing.expect(timed_out_handler_canceled.load(.acquire));
}

test "handlers have their own timeout, which routes override, whatever the idle one" {
    const allocator = testing.allocator;

    const S = struct {
        fn handler(io: std.Io, _: *Request, response: *Response) !void {
            try sleepMs(io, 400);
            response.body = "done";
        }
        fn forever(io: std.Io) !void {
            try sleepMs(io, 60_000);
        }
    };

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{
        .on(.GET, "/default", S.handler, .{}),
        .on(.GET, "/unlimited", S.handler, .{ .handler_timeout = .max }),
        .on(.GET, "/short", S.forever, .{ .handler_timeout = .fromMilliseconds(100) }),
    } }, .{ .config = .{
        .listen = .{ .port = 0 },
        .workers = .{ .threads = 1 },
        .limits = .{ .idle_timeout = .fromMilliseconds(200), .handler_timeout = .fromSeconds(30) },
    } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    // All at once, so the short deadline is armed behind longer ones and must overtake them.
    const paths = [_][]const u8{ "/unlimited", "/default", "/short" };
    const expected = [_][]const u8{ "HTTP/1.1 200 ", "HTTP/1.1 200 ", "HTTP/1.1 408 " };
    var streams: [paths.len]std.Io.net.Stream = undefined;
    var opened: usize = 0;
    defer for (streams[0..opened]) |stream| stream.close(raw_client.io);
    for (paths, &streams) |path, *stream| {
        stream.* = try raw_client.connect(running.port);
        opened += 1;
        var buf: [128]u8 = undefined;
        try raw_client.send(stream.*, try std.fmt.bufPrint(&buf, "GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{path}));
    }
    for (streams, expected) |stream, status| {
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expectStringStartsWith(received, status);
    }
}

test "stop cancels the handlers still running" {
    const allocator = testing.allocator;

    const handler = struct {
        fn handler(io: std.Io, _: *Request, _: *Response) !void {
            try sleepMs(io, 60_000);
        }
    }.handler;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", handler, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    raw_client.sleep(100);

    // Without cancelation, start() would only return after the 60 s handler.
    const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
    running.stop();
    try testing.expect(msSince(start) < 2000);
}

/// A slow TCP backend (think database), running on its own threads outside the server.
const slow_backend = struct {
    var address: std.Io.net.IpAddress = undefined;

    fn run(server: *std.Io.net.Server, connections: usize) void {
        var threads: [16]?std.Thread = @splat(null);
        for (threads[0..connections]) |*thread| {
            const stream = server.accept(raw_client.io) catch break;
            thread.* = std.Thread.spawn(.{}, serve, .{stream}) catch {
                stream.close(raw_client.io);
                break;
            };
        }
        for (threads) |thread| if (thread) |t| t.join();
    }

    fn serve(stream: std.Io.net.Stream) void {
        defer stream.close(raw_client.io);
        var read_buffer: [64]u8 = undefined;
        var reader = stream.reader(raw_client.io, &read_buffer);
        const query = reader.interface.takeDelimiterExclusive('\n') catch return;
        raw_client.sleep(300);
        var write_buffer: [64]u8 = undefined;
        var writer = stream.writer(raw_client.io, &write_buffer);
        writer.interface.print("rows for {s}\n", .{query}) catch return;
        writer.interface.flush() catch return;
    }
};

test "handlers query a TCP backend concurrently through io" {
    const allocator = testing.allocator;

    const request_count = 8;
    var backend = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(raw_client.io, .{});
    defer backend.deinit(raw_client.io);
    slow_backend.address = backend.socket.address;
    const backend_thread = try std.Thread.spawn(.{}, slow_backend.run, .{ &backend, request_count });
    defer backend_thread.join();

    const handler = struct {
        fn handler(io: std.Io, arena: std.mem.Allocator, request: *Request, response: *Response) !void {
            const stream = try slow_backend.address.connect(io, .{ .mode = .stream });
            defer stream.close(io);
            var write_buffer: [64]u8 = undefined;
            var writer = stream.writer(io, &write_buffer);
            try writer.interface.print("{s}\n", .{request.path});
            try writer.interface.flush();
            var read_buffer: [64]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            const rows = try reader.interface.takeDelimiterExclusive('\n');
            response.body = try arena.dupe(u8, rows);
        }
    }.handler;

    var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", handler, .{})} }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
    var streams: [request_count]std.Io.net.Stream = undefined;
    for (&streams, 0..) |*stream, i| {
        stream.* = try raw_client.connect(port);
        var request_buffer: [128]u8 = undefined;
        try raw_client.send(stream.*, try std.fmt.bufPrint(&request_buffer, "GET /{d} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{i}));
    }
    defer for (streams) |stream| stream.close(raw_client.io);

    for (streams, 0..) |stream, i| {
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        var body_buffer: [32]u8 = undefined;
        const expected = try raw_client.okResponse(allocator, try std.fmt.bufPrint(&body_buffer, "rows for /{d}", .{i}));
        defer allocator.free(expected);
        try testing.expectEqualStrings(expected, received);
    }
    // The eight 300 ms queries overlap.
    try testing.expect(msSince(start) < 1500);
}

const WorkerTestApp = struct {
    mutex: std.Io.Mutex = .init,
    thread_ids: [16]std.Thread.Id = undefined,
    thread_count: usize = 0,
    requests: std.atomic.Value(usize) = .init(0),

    fn handle(app: *WorkerTestApp, _: std.Io, _: *Request, _: *Response) !void {
        _ = app.requests.fetchAdd(1, .monotonic);
        app.record(std.Thread.getCurrentId());
        // Blocks the thread so other workers must accept; else on Windows one thread can accept all.
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(10) }, std.Io.Threaded.global_single_threaded.io()) catch {};
    }

    fn record(app: *WorkerTestApp, id: std.Thread.Id) void {
        // Workers contend here, so block the thread, not the task (see `Config.workers.processes`).
        app.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer app.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        for (app.thread_ids[0..app.thread_count]) |known| {
            if (known == id) return;
        }
        if (app.thread_count < app.thread_ids.len) {
            app.thread_ids[app.thread_count] = id;
            app.thread_count += 1;
        }
    }
};

test "reuse_port spreads connections across threads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The kernel hashes connections across listeners: 64 landing on one of 4 is vanishingly unlikely.
    try expectSpreadAcrossWorkers(.{ .listen = .{ .port = 0, .reuse_port = true }, .workers = .{ .threads = 4 } });
}

test "stop called before start makes start return with several threads" {
    const allocator = testing.allocator;

    inline for (.{ true, false }) |reuse_port| {
        var server = azig.Server(.{}).init(allocator, .{ .routes = &.{.on(.ANY, "", echoPathAndBody, .{})} }, .{ .config = .{ .listen = .{ .port = 0, .reuse_port = reuse_port }, .workers = .{ .threads = 3 } } });
        defer server.deinit();
        server.stop();
        // Would block forever if any worker missed the early stop request.
        try server.start();
    }
}

fn expectSpreadAcrossWorkers(comptime config: Config) !void {
    const allocator = testing.allocator;

    var app: WorkerTestApp = .{};
    const TestServer = azig_lib.Server(.{ .Injected = struct { *WorkerTestApp } });
    var server = TestServer.init(allocator, .{ .routes = &.{.on(.ANY, "", WorkerTestApp.handle, .{})} }, .{ .config = config, .inject = .{&app} });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const connection_count = 64;
    var streams: [connection_count]std.Io.net.Stream = undefined;
    var opened: usize = 0;
    defer for (streams[0..opened]) |stream| stream.close(raw_client.io);
    for (&streams) |*stream| {
        stream.* = try raw_client.connect(port);
        opened += 1;
        try raw_client.send(stream.*, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    }
    for (streams) |stream| {
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK"));
    }

    try testing.expectEqual(@as(usize, connection_count), app.requests.load(.monotonic));
    try testing.expect(app.thread_count >= 2);

    running.stop();
    try testing.expectEqual(@as(?u16, null), server.listeningPort());
}

test "threads sharing a socket all accept connections" {
    try expectSpreadAcrossWorkers(.{ .listen = .{ .port = 0, .reuse_port = false }, .workers = .{ .threads = 4 } });
}
