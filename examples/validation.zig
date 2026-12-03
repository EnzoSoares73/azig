//! A typed route: path params, query params and JSON body checked against schemas.
//! Run it with `zig build run-validation`, then:
//!   curl -X PUT "localhost:2500/users/7?notify=true" -H "Content-Type: application/json" -d "{\"name\":\"Ana\"}"
//!   curl -X PUT localhost:2500/users/0 -H "Content-Type: application/json" -d "{\"name\":\"\"}"   # 400

const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const Rename = azig.Route(.{
    .path_params = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{}),
    .query_params = sv.Schema(.{ .notify = sv.Boolean(.{ .required = false }) }, .{}),
    .body = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 50 }) }, .{}),
});

const router: azig.Router = .{
    .handlers = &.{
        Rename.handler(.{
            .path = "/users/:id",
            .method = .PUT,
            .callback = renameUser,
            .middlewares = &.{notReserved},
        }),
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
fn notReserved(_: std.Io, request: *Rename.Request, _: *azig.Response, action: Rename.Action) !void {
    if (request.path_params.id == 1) return error.Forbidden;
    try action.next();
}

fn renameUser(_: std.Io, request: *Rename.Request, response: *azig.Response) !void {
    const id: u32 = request.path_params.id;
    const notify: bool = request.query_params.notify orelse false;
    const name: []const u8 = request.body.name;
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "user {d} is now {s} (notify: {})", .{ id, name, notify });
}
