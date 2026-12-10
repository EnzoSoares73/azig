//! Extractors: path params, query params and a JSON body checked against schemas, and a typed
//! JSON response. Run it with `zig build run-validation`, then:
//!   curl -X PUT "localhost:2500/users/7?notify=true" -H "Content-Type: application/json" -d "{\"name\":\"Ana\"}"
//!   curl -X PUT localhost:2500/users/0 -H "Content-Type: application/json" -d "{\"name\":\"\"}"   # 400
//!   curl localhost:2500/users/7

const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const UserId = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});
const Notify = sv.Schema(.{ .notify = sv.Boolean(.{ .required = false }) }, .{});
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 50 }) }, .{});
const User = sv.Schema(.{
    .id = sv.Number(u32, .{}),
    .name = sv.String(.{}),
    .nickname = sv.String(.{ .required = false }),
}, .{});

const router: azig.Router = .{
    .handlers = &.{
        .on(.PUT, "/users/:id", renameUser, .{ .middlewares = .of(.{notReserved}) }),
        .get("/users/:id", getUser),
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

/// A route's middlewares run once every parameter, theirs and the handler's, has been validated.
fn notReserved(path: azig.Path(UserId), action: azig.Action) !void {
    if (path.id == 1) return error.Forbidden;
    try action.next();
}

fn renameUser(path: azig.Path(UserId), query: azig.Query(Notify), body: azig.Body(NewName), response: *azig.Response) !void {
    const notify = query.notify orelse false;
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "user {d} is now {s} (notify: {})", .{ path.id, body.name, notify });
}

fn getUser(path: azig.Path(UserId)) azig.Json(User) {
    return .from(.{ .id = path.id, .name = "Ana" });
}
