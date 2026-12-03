//! An app context shared by every request, and a request context a middleware fills in.
//! Run it with `zig build run-contexts`, then: curl localhost:2500/ -H "X-User: ana"

const std = @import("std");
const azig = @import("azig").Azig(AppContext, RequestContext);

const AppContext = struct {
    greeting: []const u8,
};

const RequestContext = struct {
    user: []const u8,
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app_context: AppContext = .{ .greeting = "Hello" };

    var server = try azig.Server.init(allocator, .{}, .{
        .middlewares = &.{authenticate},
        .handlers = &.{.get("/", greet)},
    }, &app_context);
    defer server.deinit();
    try server.start();
}

fn authenticate(_: *AppContext, _: std.Io, request: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    request.context = .{ .user = request.getHeader("X-User") orelse return error.Unauthorized };
    try action.next();
}

fn greet(app: *AppContext, _: std.Io, request: *azig.Request, response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{s}, {s}!", .{ app.greeting, request.context.user });
}
