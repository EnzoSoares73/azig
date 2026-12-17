const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const azig = @import("azig");
const sv = azig.sv;
const support = @import("support.zig");
const raw_client = support.raw_client;
const sleepMs = support.sleepMs;

const Events = struct {
    finished: std.atomic.Value(u32) = .init(0),
    canceled: std.atomic.Value(u32) = .init(0),

    fn expect(counter: *std.atomic.Value(u32), expected: u32) !void {
        for (0..300) |_| {
            if (counter.load(.acquire) == expected) return;
            raw_client.sleep(10);
        }
        try testing.expectEqual(expected, counter.load(.acquire));
    }
};

const contexts: azig.Contexts = .{ .Injected = struct { *Events } };
const Server = azig.Server(contexts);
const Client = azig.testing.Client(contexts);

const Room = struct { room: []const u8 };
const ChatSocket = azig.WebSocket(.{
    .Receive = sv.Schema(.{ .text = sv.String(.{ .min = 1, .max = 10 }) }, .{}),
    .Send = struct { room: []const u8, text: []const u8 },
    .protocols = &.{ "chat.v2", "chat.v1" },
});

const GameSocket = azig.WebSocket(.{
    .Receive = sv.Union(.{
        .move = sv.Schema(.{ .x = sv.Number(i32, .{ .min = 0, .max = 7 }) }, .{}),
        .say = sv.Derive(struct { text: []const u8 }, .{}),
        .leave = sv.Schema(.{}, .{}),
    }, .{ .tag = "type" }),
    .Send = sv.Union(.{
        .moved = sv.Derive(struct { x: i32 }, .{}),
        .said = sv.Schema(.{ .text = sv.String(.{ .max = 5 }) }, .{}),
        .invalid = sv.Derive(struct { path: []const u8, message: []const u8 }, .{}),
    }, .{ .tag = "type" }),
});

const router: azig.Router = .{
    .produces = &.{"application/json"},
    .routes = &.{
        .on(.GET, "/echo", echo, .{ .middlewares = .of(.{tag}) }),
        .on(.GET, "/rooms/:room", chat, .{ .websocket = .{ .origins = &.{"https://app.com"} } }),
        .on(.GET, "/game", game, .{}),
        .on(.GET, "/patient", patient, .{}),
        .on(.GET, "/broken", broken, .{}),
        .on(.GET, "/db", database, .{}),
        .on(.GET, "/small", small, .{}),
        .on(.GET, "/goodbye", goodbye, .{}),
        .on(.GET, "/pings", echo, .{ .websocket = .{ .ping_interval = .fromMilliseconds(100) } }),
        .on(.GET, "/flood", flood, .{ .websocket = .{ .send_timeout = .fromMilliseconds(200) } }),
        .on(.GET, "/deaf", deaf, .{ .handler_timeout = .fromMilliseconds(100) }),
        .on(.GET, "/ticks", ticks, .{ .handler_timeout = .fromMilliseconds(50) }),
        .on(.GET, "/denied", echo, .{ .middlewares = .of(.{deny}) }),
        .on(.GET, "/http", http, .{}),
    },
};

fn tag(response: *azig.Response, next: azig.Next) !void {
    try response.addHeader("X-Tag", "1");
    try next.run();
}

fn deny(_: azig.Next) !void {
    return error.Unauthorized;
}

fn http() []const u8 {
    return "http";
}

fn echo(ws: *azig.WebSocket(.{}), events: *Events) !void {
    defer _ = events.finished.fetchAdd(1, .release);
    while (try ws.receive()) |message| try ws.send(message);
}

fn chat(path: azig.Path(Room), ws: *ChatSocket) !void {
    while (true) {
        const message = ws.receive() catch |err| {
            if (err != error.InvalidMessage or !mem.eql(u8, path.room, "lenient")) return err;
            try ws.send(.{ .room = "errors", .text = ws.issues()[0].message });
            continue;
        } orelse return;
        try ws.send(.{ .room = path.room, .text = message.text });
    }
}

fn game(ws: *GameSocket) !void {
    while (true) {
        const message = ws.receive() catch |err| {
            if (err != error.InvalidMessage) return err;
            const issue = ws.issues()[0];
            try ws.send(.{ .invalid = .{ .path = issue.path, .message = issue.message } });
            continue;
        } orelse return;
        switch (message) {
            .move => |move| try ws.send(.{ .moved = .{ .x = move.x } }),
            .say => |say| try ws.send(.{ .said = .{ .text = say.text } }),
            .leave => return,
        }
    }
}

fn patient(io: std.Io, ws: *azig.WebSocket(.{}), events: *Events) !void {
    while (ws.receive() catch null) |_| {}
    try sleepMs(io, 50);
    _ = events.finished.fetchAdd(1, .release);
}

fn broken(ws: *azig.WebSocket(.{})) !void {
    _ = try ws.receive();
    return error.DiskOnFire;
}

/// Not the socket's own error.
fn database(_: *azig.WebSocket(.{})) !void {
    return error.ConnectionClosed;
}

fn small(ws: *azig.WebSocket(.{ .max_message_size = 4 })) !void {
    while (try ws.receive()) |message| try ws.send(message);
}

fn goodbye(ws: *azig.WebSocket(.{})) !void {
    try ws.send(.{ .text = "last words" });
    ws.close(@fromBackingInt(4000), "bye");
}

fn flood(ws: *azig.WebSocket(.{}), events: *Events) !void {
    defer _ = events.finished.fetchAdd(1, .release);
    const data: [32 * 1024]u8 = @splat('x');
    while (true) try ws.send(.{ .binary = &data });
}

fn deaf(io: std.Io, ws: *azig.WebSocket(.{}), events: *Events) !void {
    _ = ws;
    sleepMs(io, 60_000) catch |err| {
        _ = events.canceled.fetchAdd(1, .release);
        return err;
    };
}

fn ticks(io: std.Io, ws: *azig.WebSocket(.{})) !void {
    for (0..3) |_| {
        try sleepMs(io, 60);
        try ws.send(.{ .text = "tick" });
    }
}

const handshake_headers = "Host: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";

pub const RawSocket = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    buffer: [70_000]u8,

    const io = raw_client.io;

    pub fn open(self: *RawSocket, port: u16, path: []const u8, early: []const u8) !void {
        self.stream = try raw_client.connect(port);
        errdefer self.close();
        self.reader = self.stream.reader(io, &self.buffer);
        const request = try std.fmt.allocPrint(testing.allocator, "GET {s} HTTP/1.1\r\n" ++ handshake_headers ++ "\r\n{s}", .{ path, early });
        defer testing.allocator.free(request);
        try raw_client.send(self.stream, request);
        try testing.expectEqualStrings("HTTP/1.1 101 Switching Protocols\r\n", try self.reader.interface.takeDelimiterInclusive('\n'));
        while (true) {
            const line = try self.reader.interface.takeDelimiterInclusive('\n');
            try testing.expect(!std.ascii.startsWithIgnoreCase(line, "content-length"));
            if (line.len == 2) return;
        }
    }

    pub fn send(self: *RawSocket, opcode: u8, payload: []const u8) !void {
        var header: [8]u8 = @splat(0);
        header[0] = 0x80 | opcode;
        const len: usize = if (payload.len <= 125) blk: {
            header[1] = 0x80 | @as(u8, @intCast(payload.len));
            break :blk 6;
        } else blk: {
            header[1] = 0x80 | 126;
            mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
            break :blk 8;
        };
        try raw_client.send(self.stream, header[0..len]);
        try raw_client.send(self.stream, payload);
    }

    pub fn expect(self: *RawSocket, opcode: u8, payload: []const u8) !void {
        const r = &self.reader.interface;
        try testing.expectEqual(0x80 | opcode, try r.takeByte());
        const short = try r.takeByte();
        const len = if (short == 126) try r.takeInt(u16, .big) else short;
        try testing.expectEqualStrings(payload, try r.take(len));
    }

    fn expectEnd(self: *RawSocket) !void {
        try testing.expectError(error.EndOfStream, self.reader.interface.takeByte());
    }

    pub fn close(self: *RawSocket) void {
        self.stream.close(io);
    }
};

const Fixture = struct {
    events: Events = .{},
    server: Server = undefined,
    running: support.RunningServer(Server) = undefined,

    fn start(self: *Fixture) !void {
        self.server = .init(testing.allocator, router, .{
            .inject = .{&self.events},
            .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } },
        });
        self.running = try support.startServer(&self.server);
    }

    fn stop(self: *Fixture) void {
        self.running.stop();
        self.server.deinit();
    }
};

test "a socket echoes until the client closes it" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/echo", "\x81\x85\x00\x00\x00\x00early");
    defer socket.close();
    try socket.expect(1, "early");

    const large: [60_000]u8 = @splat('x');
    for (0..20) |_| {
        try socket.send(2, &large);
        try socket.expect(2, &large);
    }
    try socket.send(9, "are you there");
    try socket.expect(10, "are you there");
    try socket.send(8, "\x03\xe9");
    try socket.expect(8, "\x03\xe9");
    try socket.expectEnd();
    try Events.expect(&fixture.events.finished, 1);
}

test "refused handshakes are HTTP responses" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "GET /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", "HTTP/1.1 426 " },
        .{ "HEAD /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", "HTTP/1.1 426 " },
        .{ "GET /echo HTTP/1.1\r\n" ++ handshake_headers ++ "Origin: http://evil.com\r\n\r\n", "HTTP/1.1 403 " },
        .{ "GET /denied HTTP/1.1\r\n" ++ handshake_headers ++ "\r\n", "HTTP/1.1 401 " },
        .{ "GET /nothing HTTP/1.1\r\n" ++ handshake_headers ++ "\r\n", "HTTP/1.1 404 " },
        .{ "GET /http HTTP/1.1\r\n" ++ handshake_headers ++ "\r\n", "HTTP/1.1 200 " },
    };
    for (cases) |case| {
        const stream = try raw_client.connect(fixture.running.port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, case[0]);
        const received = try raw_client.receiveAll(stream, testing.allocator);
        defer testing.allocator.free(received);
        try testing.expectStringStartsWith(received, case[1]);
    }
}

test "the server closes once the handler returns, after what it sent" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/goodbye", "");
    defer socket.close();
    try socket.expect(1, "last words");
    try socket.expect(8, "\x0f\xa0bye");
    try socket.send(8, "\x0f\xa0");
    try socket.expectEnd();
}

test "protocol errors reach the client as close codes" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\x81\x00", "\x03\xea" },
        .{ "\x81\x81\x00\x00\x00\x00\xff", "\x03\xef" },
        .{ "\x81\x85\x00\x00\x00\x00", "\x03\xf1" },
    };
    for (cases) |case| {
        var socket: RawSocket = undefined;
        try socket.open(fixture.running.port, "/small", case[0]);
        defer socket.close();
        try socket.expect(8, case[1]);
        const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
        try socket.expectEnd();
        try testing.expect(support.msSince(start) < 1000);
    }
}

test "a handler outlives its client to clean up, but not for longer than its timeout" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/patient", "");
    socket.close();
    try Events.expect(&fixture.events.finished, 1);

    try socket.open(fixture.running.port, "/deaf", "");
    try socket.send(8, "");
    try socket.expect(8, "");
    try socket.expectEnd();
    socket.close();
    try Events.expect(&fixture.events.canceled, 1);
}

test "handler_timeout does not apply to an open socket" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/ticks", "");
    defer socket.close();
    for (0..3) |_| try socket.expect(1, "tick");
    try socket.expect(8, "\x03\xe8");
}

test "clients that do not answer pings are disconnected" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/pings", "");
    defer socket.close();
    for (0..3) |_| {
        try socket.expect(9, "");
        try socket.send(10, "");
    }
    try testing.expectEqual(0, fixture.events.finished.load(.acquire));
    try socket.expect(9, "");
    try socket.expectEnd();
    try Events.expect(&fixture.events.finished, 1);
}

test "clients that stop reading are disconnected" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/flood", "");
    defer socket.close();
    try Events.expect(&fixture.events.finished, 1);
}

test "a client that only sends does not fill the server's memory, and loses nothing" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/echo", "");
    defer socket.close();
    const Sender = struct {
        fn run(s: *RawSocket) void {
            var data: [50_000]u8 = @splat(0);
            for (0..200) |i| {
                mem.writeInt(u32, data[0..4], @intCast(i), .big);
                s.send(2, &data) catch return;
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Sender.run, .{&socket});
    defer thread.join();
    raw_client.sleep(200);
    var expected: [50_000]u8 = @splat(0);
    for (0..200) |i| {
        mem.writeInt(u32, expected[0..4], @intCast(i), .big);
        try socket.expect(2, &expected);
    }
}

test "stopping the server closes sockets as going away and cancels their handlers" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.server.deinit();

    var idle: RawSocket = undefined;
    try idle.open(fixture.running.port, "/echo", "");
    defer idle.close();
    var busy: RawSocket = undefined;
    try busy.open(fixture.running.port, "/deaf", "");
    defer busy.close();

    const start = std.Io.Clock.Timestamp.now(raw_client.io, .awake);
    fixture.server.stop();
    for ([_]*RawSocket{ &idle, &busy }) |socket| {
        try socket.expect(8, "\x03\xe9");
        try socket.send(8, "\x03\xe9");
        try socket.expectEnd();
    }
    fixture.running.stop();
    try testing.expect(support.msSince(start) < 1500);
    try testing.expectEqual(1, fixture.events.finished.load(.acquire));
    try testing.expectEqual(1, fixture.events.canceled.load(.acquire));
}

test "the test client exchanges typed messages" {
    var events: Events = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&events} });
    defer client.deinit();

    const ws = try client.websocket("/rooms/zig", .{ .headers = &.{
        .{ .name = "Origin", .value = "https://app.com" },
        .{ .name = "Sec-WebSocket-Protocol", .value = "chat.v1, chat.v2" },
    } });
    try testing.expectEqual(.switching_protocols, ws.response.status);
    try testing.expectEqualStrings("chat.v2", ws.response.headers.get("Sec-WebSocket-Protocol").?);
    try ws.sendJson(.{ .text = "hi" });
    const reply = try ws.receiveJson(struct { room: []const u8, text: []const u8 });
    try testing.expectEqualStrings("zig", reply.room);
    try testing.expectEqualStrings("hi", reply.text);
    try ws.close();
    try testing.expectError(error.ConnectionClosed, ws.send(.{ .text = "late" }));
}

test "invalid messages close the connection unless the handler goes on" {
    var events: Events = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&events} });
    defer client.deinit();

    const lenient = try client.websocket("/rooms/lenient", .{});
    try lenient.sendJson(.{ .text = "" });
    try testing.expectEqualStrings("{\"room\":\"errors\",\"text\":\"must be at least 1 character\"}", (try lenient.receive()).?.text);
    try lenient.send(.{ .binary = "{}" });
    try testing.expectEqualStrings("{\"room\":\"errors\",\"text\":\"must be text\"}", (try lenient.receive()).?.text);
    try lenient.sendJson(.{ .text = "ok" });
    try testing.expectEqualStrings("{\"room\":\"lenient\",\"text\":\"ok\"}", (try lenient.receive()).?.text);

    const strict = try client.websocket("/rooms/strict", .{});
    try strict.send(.{ .text = "{" });
    try testing.expectEqual(null, try strict.receive());
    try testing.expectEqual(azig.CloseCode.policy_violation, strict.close_code.?);
    try testing.expectError(error.InvalidMessage, strict.close());
}

test "the test client sees refusals, headers and handler errors" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var events: Events = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&events} });
    defer client.deinit();

    const denied = try client.websocket("/denied", .{});
    try testing.expectEqual(.unauthorized, denied.response.status);
    try testing.expectEqual(error.Unauthorized, denied.response.err.?);
    try testing.expectError(error.ConnectionClosed, denied.send(.{ .text = "x" }));
    try testing.expectEqual(.ok, (try client.websocket("/http", .{})).response.status);
    try testing.expectEqual(.upgrade_required, (try client.request(.GET, "/echo", .{})).status);

    const tagged = try client.websocket("/echo", .{});
    try testing.expectEqualStrings("1", tagged.response.headers.get("X-Tag").?);

    const failing = try client.websocket("/broken", .{});
    try failing.send(.{ .text = "go" });
    try testing.expectEqual(null, try failing.receive());
    try testing.expectEqual(azig.CloseCode.internal_error, failing.close_code.?);
    try testing.expectError(error.DiskOnFire, failing.close());

    const unrelated = try client.websocket("/db", .{});
    try testing.expectEqual(null, try unrelated.receive());
    try testing.expectEqual(azig.CloseCode.internal_error, unrelated.close_code.?);
    try testing.expectError(error.ConnectionClosed, unrelated.close());
}

test "messages can be unions" {
    var events: Events = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&events} });
    defer client.deinit();
    const socket = try client.websocket("/game", .{});

    for ([_][2][]const u8{
        .{ "{\"type\":\"move\",\"x\":3}", "{\"type\":\"moved\",\"x\":3}" },
        .{ "{\"text\":\"hi\",\"type\":\"say\"}", "{\"type\":\"said\",\"text\":\"hi\"}" },
    }) |case| {
        try socket.send(.{ .text = case[0] });
        try testing.expectEqualStrings(case[1], (try socket.receive()).?.text);
    }

    const Invalid = struct { type: []const u8, path: []const u8 };
    for ([_][2][]const u8{
        .{ "{\"type\":\"move\",\"x\":8}", "x" },
        .{ "{\"type\":\"fly\"}", "type" },
        .{ "{\"x\":1}", "type" },
        .{ "[]", "" },
    }) |case| {
        try socket.send(.{ .text = case[0] });
        const invalid = try socket.receiveJson(Invalid);
        try testing.expectEqualStrings("invalid", invalid.type);
        try testing.expectEqualStrings(case[1], invalid.path);
    }

    try socket.sendJson(.{ .type = "leave" });
    try testing.expectEqual(null, try socket.receive());
    try testing.expectEqual(azig.CloseCode.normal, socket.close_code.?);
    try socket.close();
}

test "a union's constraints are checked when sending in debug builds" {
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var events: Events = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&events} });
    defer client.deinit();
    const socket = try client.websocket("/game", .{});
    try socket.sendJson(.{ .type = "say", .text = "too long" });
    try testing.expectEqual(null, try socket.receive());
    try testing.expectEqual(azig.CloseCode.internal_error, socket.close_code.?);
    try testing.expectError(error.SchemaMismatch, socket.close());
}
