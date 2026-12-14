//! Values injected into every request, and a request context a middleware fills in.
//! Handlers take them by type: `*Visits`, `Greeting` and `*RequestContext`.
//! Run it with `zig build run-contexts`, then: curl localhost:2500/ -H "X-User: ana"

const std = @import("std");
const azig = @import("azig");

const Greeting = struct { text: []const u8 };

const Visits = struct {
    count: std.atomic.Value(u32) = .init(0),
};

const RequestContext = struct {
    user: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    var visits: Visits = .{};

    try Server.run(init.gpa, .{
        .middlewares = .of(.{authenticate}),
        .handlers = &.{.on(.GET, "/", greet, .{})},
    }, .{ .inject = .{ &visits, Greeting{ .text = "Hello" } } });
}

/// What handlers can take besides the built-in parameters.
const Server = azig.Server(.{ .Injected = struct { *Visits, Greeting }, .RequestContext = RequestContext });

/// Without the header, `Header` answers 400 before this runs.
fn authenticate(user: azig.Header("X-User"), context: *RequestContext, next: azig.Next) !void {
    context.* = .{ .user = user.value };
    try next.run();
}

fn greet(greeting: Greeting, visits: *Visits, context: *RequestContext, response: *azig.Response) !void {
    const count = visits.count.fetchAdd(1, .monotonic) + 1;
    try response.print("{s}, {s}! Visit {d}.", .{ greeting.text, context.user, count });
}
