//! A router tree with middlewares, path params, route config and content negotiation.
//! Run it with `zig build run-routing`, then try:
//!   curl localhost:2500/api/v1/users/42 -H "X-User: ana"
//!   curl localhost:2500/api/v1/report -H "X-User: ana" -H "Accept: text/csv"

const std = @import("std");
const azig = @import("azig");
const sv = azig.sv;

const UserId = sv.Schema(.{ .id = sv.Number(u32, .{}) }, .{});
const PostId = sv.Schema(.{ .id = sv.Number(u32, .{}), .post = sv.Number(u32, .{}) }, .{});

const router: azig.Router = .{
    .middlewares = .of(.{logRequest}),
    .handlers = &.{.on(.GET, "/", home, .{})},
    .routes = &.{.{
        .path = "/api/v1",
        .middlewares = .of(.{authenticate}),
        .handlers = &.{
            .on(.GET, "/users", listUsers, .{}),
            .on(.POST, "/users", createUser, .{ .middlewares = .of(.{requireAdmin}), .status = .created }),
            .on(.GET, "/users/:id", getUser, .{}),
            .on(.GET, "/users/:id/posts/:post", getPost, .{}),
            .on(.GET, "/report", report, .{ .produces = &.{ "application/json", "text/csv" } }),
        },
    }},
};

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, router, .{});
}

/// Runs for every request, including the ones that match no route.
fn logRequest(request: *azig.Request, next: azig.Next) !void {
    std.log.info("{t} {s}", .{ request.method, request.path });
    try next.run();
}

/// Runs for every path under /api/v1, so unknown ones get a 401 rather than a 404.
fn authenticate(request: *azig.Request, next: azig.Next) !void {
    if (request.getHeader("X-User") == null) return error.Unauthorized;
    try next.run();
}

/// Runs after the route's parameters are validated, for this route only.
fn requireAdmin(user: azig.Header("X-User"), next: azig.Next) !void {
    if (!std.mem.eql(u8, user.value, "admin")) return error.Forbidden;
    try next.run();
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
    try response.print("user {d}", .{path.id});
}

fn getPost(path: azig.Path(PostId), response: *azig.Response) !void {
    try response.print("post {d} of user {d}", .{ path.post, path.id });
}

/// The response's `Content-Type` holds the type the client's Accept header picked.
fn report(response: *azig.Response) void {
    response.body = if (std.mem.eql(u8, response.headers.get("Content-Type").?, "text/csv")) "month,total\njan,3\n" else "[{\"month\":\"jan\",\"total\":3}]";
}
