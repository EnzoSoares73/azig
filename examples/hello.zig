//! The smallest server: "Hello, World!" on `GET /`. Run it with `zig build run-hello`.

const std = @import("std");
const azig = @import("azig");

pub fn main(init: std.process.Init) !void {
    try azig.run(init.gpa, .{ .handlers = &.{.get("/", onResponse)} }, .{});
}

fn onResponse(response: *azig.Response) !void {
    response.content_type = "text/plain";
    response.body = "Hello, World!";
}
