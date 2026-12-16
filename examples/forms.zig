//! Form bodies: typed routes, with and without constraints, and a plain handler reading a form. Run it with
//! `zig build run-forms`, then:
//!   curl localhost:2500/photos -F title=Beach -F "photo=@beach.png;type=image/png"
//!   curl localhost:2500/photos -F title=Beach -F photo=not-a-file                # 400
//!   curl localhost:2500/notes -F text=hello -F attachment=@build.zig
//!   curl localhost:2500/search -d "q=zig+http&page=2"

const std = @import("std");
const azig = @import("azig");
const sv = azig.sv;

const Photo = azig.Form(.{
    .title = sv.String(.{ .min = 1, .max = 100 }),
    .tags = sv.Array(sv.String(.{}), .{ .required = false }),
    .photo = azig.FormFile(.{ .max_size = 5 << 20, .types = &.{ "image/png", "image/jpeg" } }),
    .extras = azig.FormFiles(.{ .required = false, .max_count = 5 }),
}, .{});

const Note = struct { text: []const u8, attachment: ?azig.File };

const router: azig.Router = .{
    .routes = &.{
        .on(.POST, "/photos", addPhoto, .{ .max_payload_size = 32 << 20 }),
        .on(.POST, "/notes", addNote, .{}),
        .on(.POST, "/search", search, .{}),
    },
};

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, router, .{});
}

fn addPhoto(form: azig.Body(Photo), response: *azig.Response) !void {
    const photo: azig.File = form.photo;
    const tags = form.tags orelse &.{};
    const extras = form.extras orelse &.{};
    try response.print("{s}: {d} bytes of {s}, {d} tags, {d} extra files\n", .{
        form.title, photo.data.len, photo.content_type, tags.len, extras.len,
    });
}

fn addNote(note: azig.Body(azig.Form(Note, .{})), response: *azig.Response) !void {
    try response.print("{s} ({s})\n", .{ note.text, if (note.attachment) |file| file.filename else "no attachment" });
}

fn search(request: *azig.Request, response: *azig.Response) !void {
    const form = try request.parseForm(.{});
    const q = form.fields.get("q") orelse return error.BadRequest;
    try response.print("searching for {s}\n", .{q});
}
