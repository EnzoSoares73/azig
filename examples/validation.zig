//! Typed routes: path params, query params and JSON body checked against schemas, and a typed
//! JSON response. Run it with `zig build run-validation`, then:
//!   curl -X PUT "localhost:2500/users/7?notify=true" -H "Content-Type: application/json" -d "{\"name\":\"Ana\"}"
//!   curl -X PUT localhost:2500/users/0 -H "Content-Type: application/json" -d "{\"name\":\"\"}"   # 400
//!   curl localhost:2500/users/7

const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const UserId = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});

const Rename = azig.Route(.{
    .path_params = UserId,
    .query_params = sv.Schema(.{ .notify = sv.Boolean(.{ .required = false }) }, .{}),
    .body = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 50 }) }, .{}),
});

const GetUser = azig.Route(.{
    .path_params = UserId,
    .response = sv.Schema(.{
        .id = sv.Number(u32, .{}),
        .name = sv.String(.{}),
        .nickname = sv.String(.{ .required = false }),
    }, .{}),
});

const router: azig.Router = .{
    .handlers = &.{
        Rename.handler(.{
            .path = "/users/:id",
            .method = .PUT,
            .callback = renameUser,
            .middlewares = &.{notReserved},
        }),
        GetUser.get("/users/:id", getUser),
    },
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, router, {});
    defer server.deinit();
    try server.start();
}

/// A route's own middlewares see the validated input too.
fn notReserved(_: std.Io, request: *Rename.Request, _: *Rename.Response, action: Rename.Action) !void {
    if (request.path_params.id == 1) return error.Forbidden;
    try action.next();
}

fn renameUser(_: std.Io, request: *Rename.Request, response: *Rename.Response) !void {
    const id: u32 = request.path_params.id;
    const notify: bool = request.query_params.notify orelse false;
    const name: []const u8 = request.body.name;
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "user {d} is now {s} (notify: {})", .{ id, name, notify });
}

fn getUser(_: std.Io, request: *GetUser.Request, response: *GetUser.Response) !void {
    response.body = .{ .id = request.path_params.id, .name = "Ana" };
}
