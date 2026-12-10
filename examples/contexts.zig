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

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app_context: AppContext = .{ .greeting = "Hello" };

    var server = try azig.Server(.{ .AppContext = AppContext, .RequestContext = RequestContext }).init(allocator, .{}, .{
        .middlewares = .of(.{authenticate}),
        .handlers = &.{.get("/", greet)},
    }, &app_context);
    defer server.deinit();
    try server.start();
}

/// Without the header, `Header` answers 400 before this runs.
fn authenticate(user: azig.Header("X-User"), context: *RequestContext, action: azig.Action) !void {
    context.* = .{ .user = user.value };
    try action.next();
}

fn greet(app: *AppContext, context: *RequestContext, response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{s}, {s}!", .{ app.greeting, context.user });
}
