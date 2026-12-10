//! A router tree with middlewares, path params, route config and content negotiation.
//! Run it with `zig build run-routing`, then try:
//!   curl localhost:2500/api/v1/users/42 -H "X-User: ana"
//!   curl localhost:2500/api/v1/report -H "X-User: ana" -H "Accept: text/csv"

const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const UserId = sv.Schema(.{ .id = sv.Number(u32, .{}) }, .{});
const PostId = sv.Schema(.{ .id = sv.Number(u32, .{}), .post = sv.Number(u32, .{}) }, .{});

const router: azig.Router = .{
    .middlewares = .of(.{logRequest}),
    .handlers = &.{.get("/", home)},
    .routes = &.{.{
        .path = "/api/v1",
        .middlewares = .of(.{authenticate}),
        .handlers = &.{
            .get("/users", listUsers),
            .on(.POST, "/users", createUser, .{ .middlewares = .of(.{requireAdmin}), .config = .{ .status = .created } }),
            .get("/users/:id", getUser),
            .get("/users/:id/posts/:post", getPost),
            .on(.GET, "/report", report, .{ .config = .{ .produces = &.{ "application/json", "text/csv" } } }),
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
fn logRequest(request: *azig.Request, action: azig.Action) !void {
    std.log.info("{s} {s}", .{ request.method, request.path });
    try action.next();
}

/// Runs for every path under /api/v1, so unknown ones get a 401 rather than a 404.
fn authenticate(request: *azig.Request, action: azig.Action) !void {
    if (request.getHeader("X-User") == null) return error.Unauthorized;
    try action.next();
}

/// Runs after the route's parameters are validated, for this route only.
fn requireAdmin(user: azig.Header("X-User"), action: azig.Action) !void {
    if (!std.mem.eql(u8, user.value, "admin")) return error.Forbidden;
    try action.next();
}

fn home(response: *azig.Response) void {
    response.body = "home";
}

fn listUsers(response: *azig.Response) void {
    response.body = "[\"ana\",\"bo\"]";
}

fn createUser(response: *azig.Response) void {
    response.body = "created"; // 201, from the route config
}

fn getUser(path: azig.Path(UserId), response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "user {d}", .{path.id});
}

fn getPost(path: azig.Path(PostId), response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "post {d} of user {d}", .{ path.post, path.id });
}

/// `response.content_type` holds the type the client's Accept header picked.
fn report(response: *azig.Response) void {
    response.body = if (std.mem.eql(u8, response.content_type.?, "text/csv")) "month,total\njan,3\n" else "[{\"month\":\"jan\",\"total\":3}]";
}
