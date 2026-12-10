//! An app context shared by every request, and a request context a middleware fills in.
//! Handlers take them as `*AppContext` and `*RequestContext`.
//! Run it with `zig build run-contexts`, then: curl localhost:2500/ -H "X-User: ana"

const std = @import("std");
const azig = @import("azig");

const AppContext = struct {
    greeting: []const u8,
};

const RequestContext = struct {
    user: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    var app_context: AppContext = .{ .greeting = "Hello" };

    try azig.Server(.{ .AppContext = AppContext, .RequestContext = RequestContext }).run(init.gpa, .{
        .middlewares = .of(.{authenticate}),
        .handlers = &.{.get("/", greet)},
    }, .{ .app = &app_context });
}

/// Without the header, `Header` answers 400 before this runs.
fn authenticate(user: azig.Header("X-User"), context: *RequestContext, next: azig.Next) !void {
    context.* = .{ .user = user.value };
    try next.run();
}

fn greet(app: *AppContext, context: *RequestContext, response: *azig.Response) !void {
    try response.print("{s}, {s}!", .{ app.greeting, context.user });
}
