//! Chat rooms: WebSockets that share topics. Run with `zig build run-rooms`, then, in the console of
//! two browser tabs at http://localhost:2500:
//!   const ws = new WebSocket("ws://localhost:2500/rooms/1");
//!   ws.onmessage = (e) => console.log(e.data);
//!   ws.send(JSON.stringify({ text: "hi" }));
//! Or post to everyone in the room: curl localhost:2500/rooms/1 -d "Hello, room"

const std = @import("std");
const azig = @import("azig");
const sv = azig.sv;

const Room = struct { room: []const u8 };
const RoomSocket = azig.WebSocket(.{
    .Receive = sv.Schema(.{ .text = sv.String(.{ .min = 1, .max = 500 }) }, .{}),
    .Send = struct { text: []const u8 },
});

const router: azig.Router = .{
    .routes = &.{
        .on(.GET, "/", home, .{}),
        .on(.GET, "/rooms/:room", chat, .{}),
        .on(.POST, "/rooms/:room", announce, .{}),
    },
};

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, router, .{});
}

fn home() []const u8 {
    return "Open the console";
}

fn chat(path: azig.Path(Room), ws: *RoomSocket) !void {
    const room = try ws.subscribe(path.room);
    try room.publishToOthers(.{ .text = "Someone joined" });
    while (try ws.receive()) |message| try room.publish(.{ .text = message.text });
}

fn announce(path: azig.Path(Room), request: *azig.Request, topic: azig.Topic(RoomSocket)) !void {
    try topic.publish(path.room, .{ .text = request.body orelse "" });
}
