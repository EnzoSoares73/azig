//! A router tree with middlewares, path params, route config and content negotiation.
//! Run it with `zig build run-routing`, then try:
//!   curl localhost:2500/api/v1/users/42 -H "X-User: ana"
//!   curl localhost:2500/api/v1/report -H "X-User: ana" -H "Accept: text/csv"

const std = @import("std");
const azig = @import("azig").Azig(void, void);

const router: azig.Router = .{
    .middlewares = &.{logRequest},
    .handlers = &.{.get("/", home)},
    .routes = &.{.{
        .path = "/api/v1",
        .middlewares = &.{authenticate},
        .handlers = &.{
            .get("/users", listUsers),
            .{ .path = "/users", .method = .POST, .callback = createUser, .middlewares = &.{requireAdmin}, .config = .{ .status = .created } },
            .get("/users/:id", getUser),
            .get("/users/:id/posts/:post", getPost),
            .{ .path = "/report", .method = .GET, .callback = report, .config = .{ .produces = &.{ "application/json", "text/csv" } } },
        },
    }},
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, router, {});
    defer server.deinit();
    try server.start();
}

/// Runs for every request, including the ones that match no route.
fn logRequest(_: std.Io, request: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    std.log.info("{s} {s}", .{ request.method, request.path });
    try action.next();
}

/// Runs for every path under /api/v1, so unknown ones get a 401 rather than a 404.
fn authenticate(_: std.Io, request: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    if (request.getHeader("X-User") == null) return error.Unauthorized;
    try action.next();
}

fn requireAdmin(_: std.Io, request: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    if (!std.mem.eql(u8, request.getHeader("X-User").?, "admin")) return error.Forbidden;
    try action.next();
}

fn home(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    response.body = "home";
}

fn listUsers(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    response.body = "[\"ana\",\"bo\"]";
}

fn createUser(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    response.body = "created"; // 201, from the route config
}

fn getUser(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "user {s}", .{request.path_params.get("id").?});
}

fn getPost(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    const user_id = request.path_params.get("id").?;
    const post_id = request.path_params.get("post").?;
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "post {s} of user {s}", .{ post_id, user_id });
}

/// `response.content_type` holds the type the client's Accept header picked.
fn report(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    response.body = if (std.mem.eql(u8, response.content_type.?, "text/csv")) "month,total\njan,3\n" else "[{\"month\":\"jan\",\"total\":3}]";
}
