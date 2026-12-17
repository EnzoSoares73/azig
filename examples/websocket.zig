//! WebSockets. Run with `zig build run-websocket`, then, in a browser's console at http://localhost:2500:
//!   const ws = new WebSocket("ws://localhost:2500/greet/Ana");
//!   ws.onmessage = (e) => console.log(e.data);
//!   ws.send(JSON.stringify({ text: "hi" }));

const std = @import("std");
const azig = @import("azig");
const sv = azig.sv;

const User = struct { name: []const u8 };
const GreetSocket = azig.WebSocket(.{
    .Receive = sv.Schema(.{ .text = sv.String(.{ .min = 1, .max = 500 }) }, .{}),
    .Send = struct { from: []const u8, text: []const u8 },
});

const router: azig.Router = .{
    .routes = &.{
        .on(.GET, "/", home, .{}),
        .on(.GET, "/greet/:name", greet, .{}),
        .on(.GET, "/echo", echo, .{}),
        .on(.GET, "/clock", clock, .{}),
    },
};

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, router, .{});
}

fn home() []const u8 {
    return "Open the console";
}

fn greet(path: azig.Path(User), ws: *GreetSocket) !void {
    try ws.send(.{ .from = "server", .text = "welcome" });
    while (try ws.receive()) |message| {
        try ws.send(.{ .from = path.name, .text = message.text });
    }
}

fn echo(ws: *azig.WebSocket(.{ .max_message_size = 16 << 20 })) !void {
    while (try ws.receive()) |message| try ws.send(message.kind, message.data);
}

fn clock(io: std.Io, ws: *azig.WebSocket(.{})) !void {
    while (true) {
        var buffer: [32]u8 = undefined;
        const now = std.Io.Clock.real.now(io).toSeconds();
        try ws.send(.text, try std.fmt.bufPrint(&buffer, "{d}", .{now}));
        try io.sleep(.fromSeconds(1), .awake);
    }
}
