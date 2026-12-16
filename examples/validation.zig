//! Extractors: path params, query params and a JSON body, checked against plain structs or
//! schemas with constraints, and a typed JSON response. Run it with `zig build run-validation`, then:
//!   curl -X PUT "localhost:2500/users/7?notify=true" -H "Content-Type: application/json" -d "{\"name\":\"Ana\"}"
//!   curl -X PUT localhost:2500/users/0 -H "Content-Type: application/json" -d "{\"name\":\"\"}"   # 400
//!   curl localhost:2500/users/7

const std = @import("std");
const azig = @import("azig");
const sv = azig.sv;

const UserId = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});
const Notify = struct { notify: bool = false };
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 50 }) }, .{});
const User = struct { id: u32, name: []const u8, nickname: ?[]const u8 = null };

const router: azig.Router = .{
    .routes = &.{
        .on(.PUT, "/users/:id", renameUser, .{ .middlewares = .of(.{notReserved}) }),
        .on(.GET, "/users/:id", getUser, .{}),
    },
};

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, router, .{});
}

/// Its own parameters are validated before it runs, and the handler's only after: user 1 is a 403
/// whatever the body.
fn notReserved(path: azig.Path(UserId), next: azig.Next) !void {
    if (path.id == 1) return error.Forbidden;
    try next.run();
}

fn renameUser(path: azig.Path(UserId), query: azig.Query(Notify), body: azig.Body(NewName), response: *azig.Response) !void {
    try response.print("user {d} is now {s} (notify: {})", .{ path.id, body.name, query.notify });
}

fn getUser(path: azig.Path(UserId)) azig.Json(User) {
    return .from(.{ .id = path.id, .name = "Ana" });
}
