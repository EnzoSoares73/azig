//! Form bodies: a typed upload route, and a plain handler reading a form. Run it with
//! `zig build run-forms`, then:
//!   curl localhost:2500/photos -F title=Beach -F "photo=@beach.png;type=image/png"
//!   curl localhost:2500/photos -F title=Beach -F photo=not-a-file                # 400
//!   curl localhost:2500/search -d "q=zig+http&page=2"

const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const AddPhoto = azig.Route(.{
    .body = azig.Form(.{
        .title = sv.String(.{ .min = 1, .max = 100 }),
        .tags = sv.Array(sv.String(.{}), .{ .required = false }),
        .photo = azig.FormFile(.{ .max_size = 5 << 20, .types = &.{ "image/png", "image/jpeg" } }),
        .extras = azig.FormFiles(.{ .required = false, .max_count = 5 }),
    }, .{}),
});

const router: azig.Router = .{
    .handlers = &.{
        AddPhoto.handler(.{ .path = "/photos", .method = .POST, .callback = addPhoto, .config = .{ .max_payload_size = 32 << 20 } }),
        .{ .path = "/search", .method = .POST, .callback = search },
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

fn addPhoto(_: std.Io, request: *AddPhoto.Request, response: *AddPhoto.Response) !void {
    const photo: azig.File = request.body.photo;
    const tags = request.body.tags orelse &.{};
    const extras = request.body.extras orelse &.{};
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{s}: {d} bytes of {s}, {d} tags, {d} extra files\n", .{
        request.body.title, photo.data.len, photo.content_type, tags.len, extras.len,
    });
}

fn search(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    const form = try request.parseForm(response.arena.allocator(), .{});
    const q = form.fields.get("q") orelse return error.BadRequest;
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "searching for {s}\n", .{q});
}
