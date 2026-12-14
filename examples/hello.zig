//! The smallest server: "Hello, World!" on `GET /`. Run it with `zig build run-hello`.

const std = @import("std");
const azig = @import("azig");

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, .{ .handlers = &.{.on(.GET, "/", onResponse, .{})} }, .{});
}

fn onResponse() []const u8 {
    return "Hello, World!";
}
