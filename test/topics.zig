const std = @import("std");
const testing = std.testing;
const azig = @import("azig");
const support = @import("support.zig");
const raw_client = support.raw_client;
const RawSocket = @import("websocket.zig").RawSocket;

const Room = struct { room: []const u8 };
const RoomSocket = azig.WebSocket(.{ .Send = struct { text: []const u8 } });
const RawTopicSocket = azig.WebSocket(.{});

const Server = azig.Server(.{});
const router: azig.Router = .{
    .websocket = .{ .max_backlog = 256 * 1024, .send_timeout = .fromMilliseconds(500) },
    .routes = &.{
        .on(.GET, "/rooms/:room", join, .{}),
        .on(.POST, "/rooms/:room", announce, .{}),
        .on(.POST, "/offloaded/:room", announce, .{ .offload = true }),
        .on(.GET, "/raw/:room", joinRaw, .{}),
        .on(.POST, "/raw/:room/flood", flood, .{}),
        .on(.POST, "/tagged", nothing, .{ .middlewares = .of(.{notify}) }),
    },
};

fn join(path: azig.Path(Room), ws: *RoomSocket) !void {
    var room = try ws.subscribe(path.room);
    try ws.send(.{ .text = "ready" });
    while (try ws.receive()) |message| {
        if (std.mem.eql(u8, message.bytes(), "leave")) {
            room.leave();
            room = try ws.subscribe("elsewhere");
            try ws.send(.{ .text = "left" });
        } else if (std.mem.startsWith(u8, message.bytes(), "others ")) {
            try room.publishToOthers(.{ .text = message.bytes()[7..] });
        } else {
            try room.publish(.{ .text = message.bytes() });
        }
    }
}

fn announce(path: azig.Path(Room), request: *azig.Request, topic: azig.Topic(RoomSocket)) !void {
    try topic.publish(path.room, .{ .text = request.body orelse "" });
}

fn notify(topic: azig.Topic(RoomSocket), next: azig.Next) !void {
    try topic.publish("1", .{ .text = "middleware" });
    try next.run();
}

fn nothing() void {}

fn joinRaw(path: azig.Path(Room), ws: *RawTopicSocket) !void {
    const room = try ws.subscribe(path.room);
    try ws.send(.{ .text = "ready" });
    while (try ws.receive()) |message| try room.publish(message);
}

fn flood(io: std.Io, path: azig.Path(Room), topic: azig.Topic(RawTopicSocket)) !void {
    const data: [32 * 1024]u8 = @splat('x');
    for (0..400) |_| {
        try topic.publish(path.room, .{ .binary = &data });
        try support.sleepMs(io, 1);
    }
    try topic.publish(path.room, .{ .text = "done" });
}

fn tick(topic: azig.Topic(RoomSocket)) !void {
    try topic.publish("ticks", .{ .text = "tick" });
}

const jobs = [_]Server.Job{.every("tick", .fromMilliseconds(50), tick, .{})};

const Fixture = struct {
    server: Server = undefined,
    running: support.RunningServer(Server) = undefined,

    fn start(self: *Fixture) !void {
        self.server = .init(testing.allocator, router, .{
            .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 4 } },
            .jobs = &jobs,
        });
        self.running = try support.startServer(&self.server);
    }

    fn stop(self: *Fixture) void {
        self.running.stop();
        self.server.deinit();
    }

    fn post(self: *Fixture, path: []const u8, body: []const u8) !void {
        const stream = try raw_client.connect(self.running.port);
        defer stream.close(raw_client.io);
        const request = try std.fmt.allocPrint(testing.allocator, "POST {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ path, body.len, body });
        defer testing.allocator.free(request);
        try raw_client.send(stream, request);
        const response = try raw_client.receiveAll(stream, testing.allocator);
        defer testing.allocator.free(response);
        try testing.expectStringStartsWith(response, "HTTP/1.1 200 ");
    }
};

const ready = "{\"text\":\"ready\"}";

test "published messages reach the topic's sockets on every loop" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    const members = try testing.allocator.alloc(RawSocket, 16);
    defer testing.allocator.free(members);
    for (members) |*member| try member.open(fixture.running.port, "/rooms/1", "");
    defer for (members) |*member| member.close();
    var outsider: RawSocket = undefined;
    try outsider.open(fixture.running.port, "/rooms/2", "");
    defer outsider.close();
    // Another type of socket, with the same topic name.
    var other_type: RawSocket = undefined;
    try other_type.open(fixture.running.port, "/raw/1", "");
    defer other_type.close();
    for (members) |*member| try member.expect(1, ready);
    try outsider.expect(1, ready);
    try other_type.expect(1, "ready");

    try members[0].send(1, "hello");
    for (members) |*member| try member.expect(1, "{\"text\":\"hello\"}");
    try members[1].send(1, "others psst");
    for (members, 0..) |*member, i| if (i != 1) try member.expect(1, "{\"text\":\"psst\"}");
    try fixture.post("/rooms/1", "from http");
    for (members) |*member| try member.expect(1, "{\"text\":\"from http\"}");
    try fixture.post("/offloaded/1", "from a thread");
    for (members) |*member| try member.expect(1, "{\"text\":\"from a thread\"}");
    try fixture.post("/tagged", "");
    for (members) |*member| try member.expect(1, "{\"text\":\"middleware\"}");

    try members[2].send(1, "leave");
    try members[2].expect(1, "{\"text\":\"left\"}");
    try members[0].send(1, "bye");
    for (members, 0..) |*member, i| if (i != 2) try member.expect(1, "{\"text\":\"bye\"}");
    try members[2].send(1, "alone");
    try members[2].expect(1, "{\"text\":\"alone\"}");

    try outsider.send(1, "only here");
    try outsider.expect(1, "{\"text\":\"only here\"}");
    try other_type.send(2, "\xff");
    try other_type.expect(2, "\xff");
}

test "jobs publish too" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();
    var socket: RawSocket = undefined;
    try socket.open(fixture.running.port, "/rooms/ticks", "");
    defer socket.close();
    try socket.expect(1, ready);
    for (0..2) |_| try socket.expect(1, "{\"text\":\"tick\"}");
}

test "every socket sees the messages of a topic in the same order" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    const members = try testing.allocator.alloc(RawSocket, 8);
    defer testing.allocator.free(members);
    for (members) |*member| try member.open(fixture.running.port, "/raw/1", "");
    defer for (members) |*member| member.close();
    for (members) |*member| try member.expect(1, "ready");

    const rounds = 50;
    for (0..rounds) |_| for (members, 0..) |*member, i| try member.send(2, &.{@intCast(i)});
    var expected: [rounds * 8]u8 = undefined;
    for (members, 0..) |*member, i| for (&expected) |*sender| {
        const bytes = try member.reader.interface.take(3);
        if (i == 0) sender.* = bytes[2] else try testing.expectEqual(sender.*, bytes[2]);
    };
}

test "a client that stops reading is dropped without holding the others back" {
    var fixture: Fixture = .{};
    try fixture.start();
    defer fixture.stop();

    var stuck: RawSocket = undefined;
    try stuck.open(fixture.running.port, "/raw/1", "");
    defer stuck.close();
    var healthy: RawSocket = undefined;
    try healthy.open(fixture.running.port, "/raw/1", "");
    defer healthy.close();
    try healthy.expect(1, "ready");
    try stuck.expect(1, "ready");

    var publisher = try std.Thread.spawn(.{}, struct {
        fn run(f: *Fixture) void {
            f.post("/raw/1/flood", "") catch |err| std.debug.panic("{t}", .{err});
        }
    }.run, .{&fixture});
    defer publisher.join();
    const data: [32 * 1024]u8 = @splat('x');
    for (0..400) |_| try healthy.expect(2, &data);
    try healthy.expect(1, "done");

    raw_client.sleep(1500);
    var received: usize = 0;
    while (stuck.reader.interface.discardShort(64 * 1024)) |n| {
        received += n;
        if (n < 64 * 1024) break;
    } else |_| {}
    try testing.expect(received < 400 * data.len);
}

test "sockets come and go while others publish and the server stops" {
    for (0..5) |_| {
        var fixture: Fixture = .{};
        try fixture.start();
        defer fixture.stop();
        var stopping: std.atomic.Value(bool) = .init(false);
        var served: std.atomic.Value(usize) = .init(0);

        const Visitor = struct {
            fn run(port: u16, stop: *std.atomic.Value(bool), count: *std.atomic.Value(usize)) void {
                const socket = testing.allocator.create(RawSocket) catch return;
                defer testing.allocator.destroy(socket);
                while (!stop.load(.acquire)) {
                    visit(socket, port) catch continue;
                    _ = count.fetchAdd(1, .monotonic);
                }
            }

            fn visit(socket: *RawSocket, port: u16) !void {
                try socket.open(port, "/rooms/1", "");
                defer socket.close();
                for (0..5) |_| {
                    try socket.send(1, "hi");
                    _ = try socket.reader.interface.take(3);
                }
            }
        };
        var visitors: [12]std.Thread = undefined;
        for (&visitors) |*visitor| visitor.* = try std.Thread.spawn(.{}, Visitor.run, .{ fixture.running.port, &stopping, &served });
        raw_client.sleep(150);
        fixture.running.stop();
        stopping.store(true, .release);
        for (visitors) |visitor| visitor.join();
        try testing.expect(served.load(.monotonic) > 0);
    }
}

test "the test client publishes between its sockets and requests" {
    var client: azig.testing.Client(.{}) = .init(testing.allocator, router, .{});
    defer client.deinit();
    const a = try client.websocket("/rooms/1", .{});
    const b = try client.websocket("/rooms/1", .{});
    const Text = struct { text: []const u8 };
    for ([_]*azig.testing.WebSocket{ a, b }) |socket| try testing.expectEqualStrings("ready", (try socket.receiveJson(Text)).text);

    try a.send(.{ .text = "others hi" });
    try testing.expectEqualStrings("hi", (try b.receiveJson(Text)).text);
    try testing.expectEqual(.ok, (try client.request(.POST, "/rooms/1", .{ .body = "news" })).status);
    try testing.expectEqualStrings("news", (try a.receiveJson(Text)).text);
    try testing.expectEqualStrings("news", (try b.receiveJson(Text)).text);

    try a.close();
    try testing.expectEqual(.ok, (try client.request(.POST, "/rooms/1", .{ .body = "still here" })).status);
    try testing.expectEqualStrings("still here", (try b.receiveJson(Text)).text);
}
