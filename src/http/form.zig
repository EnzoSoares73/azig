const std = @import("std");
const mem = std.mem;
const Fields = @import("fields.zig").Fields;
const multipart = @import("multipart.zig");
const negotiation = @import("negotiation.zig");
const percent = @import("percent.zig");

pub const media_types = [_][]const u8{ multipart_type, urlencoded_type };
const multipart_type = "multipart/form-data";
const urlencoded_type = "application/x-www-form-urlencoded";

pub const Options = struct {
    max_parts: u16 = 128,
    max_part_header_size: u32 = 8 * 1024,
};

/// `filename` and `content_type` come from the client: never use `filename` as a path as is.
pub const File = struct {
    name: []const u8,
    filename: []const u8,
    content_type: []const u8,
    data: []const u8,
};

pub const FormData = struct {
    fields: Fields,
    file_list: []const File,

    pub fn empty(arena: mem.Allocator) FormData {
        return .{ .fields = Fields.init(arena), .file_list = &.{} };
    }

    pub fn file(self: *const FormData, name: []const u8) ?File {
        var it = self.files(name);
        return it.next();
    }

    pub fn files(self: *const FormData, name: []const u8) FileIterator {
        return .{ .list = self.file_list, .name = name };
    }
};

pub const FileIterator = struct {
    list: []const File,
    name: []const u8,
    index: usize = 0,

    pub fn next(it: *FileIterator) ?File {
        while (it.index < it.list.len) {
            const f = it.list[it.index];
            it.index += 1;
            if (mem.eql(u8, f.name, it.name)) return f;
        }
        return null;
    }
};

pub const Error = error{
    InvalidContentType,
    Unsupported,
    InvalidBody,
    TooLarge,
    OutOfMemory,
};

pub fn parse(arena: mem.Allocator, content_type: []const u8, body: []const u8, options: Options) Error!FormData {
    const media = negotiation.matchContentType(&media_types, content_type) catch |err| return switch (err) {
        error.Malformed => error.InvalidContentType,
        error.Unsupported => error.Unsupported,
    };
    return if (std.ascii.eqlIgnoreCase(media, multipart_type))
        parseMultipart(arena, content_type, body, options)
    else
        parseUrlencoded(arena, body, options);
}

fn parseMultipart(arena: mem.Allocator, content_type: []const u8, body: []const u8, options: Options) Error!FormData {
    const boundary = (negotiation.parameter(arena, content_type, "boundary") catch |err| return switch (err) {
        error.Malformed => error.InvalidContentType,
        error.OutOfMemory => error.OutOfMemory,
    }) orelse return error.InvalidContentType;

    var parts = multipart.PartIterator.init(arena, body, boundary, .{
        .max_parts = options.max_parts,
        .max_part_header_size = options.max_part_header_size,
    }) catch return error.InvalidContentType;

    var form: FormData = .empty(arena);
    var file_list: std.ArrayList(File) = .empty;
    while (parts.next() catch |err| return switch (err) {
        error.Malformed => error.InvalidBody,
        error.TooManyParts, error.PartHeadersTooLarge => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
    }) |part| {
        if (part.filename) |filename| {
            // What browsers send for a file input left empty.
            if (filename.len == 0 and part.data.len == 0) continue;
            try file_list.append(arena, .{
                .name = part.name,
                .filename = filename,
                .content_type = part.content_type,
                .data = part.data,
            });
        } else {
            try form.fields.append(part.name, part.data);
        }
    }
    form.file_list = file_list.items;
    return form;
}

fn parseUrlencoded(arena: mem.Allocator, body: []const u8, options: Options) Error!FormData {
    var form: FormData = .empty(arena);
    var count: usize = 0;
    var pairs = mem.splitScalar(u8, body, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        count += 1;
        if (count > options.max_parts) return error.TooLarge;
        const eq = mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const name = try decode(arena, pair[0..eq]);
        const value = if (eq < pair.len) try decode(arena, pair[eq + 1 ..]) else "";
        try form.fields.append(name, value);
    }
    return form;
}

fn decode(arena: mem.Allocator, s: []const u8) Error![]const u8 {
    return percent.decodeAlloc(arena, s) catch |err| switch (err) {
        error.Invalid => error.InvalidBody,
        error.OutOfMemory => error.OutOfMemory,
    };
}

const testing = std.testing;

fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    return out;
}

test "multipart: fields, files, repeated names and skipped empty file inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body =
        "--B\r\nContent-Disposition: form-data; name=\"tag\"\r\n\r\nzig\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"tag\"\r\n\r\nhttp\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"doc\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nA\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"doc\"; filename=\"b.bin\"\r\nContent-Type: application/octet-stream\r\n\r\nB\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n" ++
        "--B--\r\n";
    const form = try parse(arena.allocator(), "multipart/form-data; boundary=B", body, .{});

    try testing.expectEqualStrings("zig", form.fields.get("tag").?);
    var tags = form.fields.getAll("tag");
    _ = tags.next();
    try testing.expectEqualStrings("http", tags.next().?);

    try testing.expectEqual(@as(usize, 2), form.file_list.len);
    try testing.expectEqualStrings("a.txt", form.file("doc").?.filename);
    var docs = form.files("doc");
    _ = docs.next();
    const b = docs.next().?;
    try testing.expectEqualStrings("b.bin", b.filename);
    try testing.expectEqualStrings("application/octet-stream", b.content_type);
    try testing.expectEqualStrings("B", b.data);
    try testing.expect(docs.next() == null);
    try testing.expect(form.file("empty") == null);
    try testing.expect(form.fields.get("empty") == null);
}

test "multipart: a quoted boundary, and errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "--a:b\r\nContent-Disposition: form-data; name=k\r\n\r\nv\r\n--a:b--";
    const form = try parse(a, "Multipart/Form-Data; charset=utf-8; boundary=\"a:b\"", body, .{});
    try testing.expectEqualStrings("v", form.fields.get("k").?);

    try testing.expectError(error.InvalidContentType, parse(a, "multipart/form-data", body, .{}));
    try testing.expectError(error.InvalidContentType, parse(a, "multipart/form-data; boundary=", body, .{}));
    try testing.expectError(error.InvalidContentType, parse(a, "multipart/form-data; boundary=x; boundary=y", body, .{}));
    try testing.expectError(error.InvalidContentType, parse(a, "multipart/form-data; boundary=\"" ++ comptime repeat("x", 71) ++ "\"", body, .{}));
    try testing.expectError(error.InvalidContentType, parse(a, "multipart", body, .{}));
    try testing.expectError(error.Unsupported, parse(a, "application/json", body, .{}));
    try testing.expectError(error.InvalidBody, parse(a, "multipart/form-data; boundary=zz", body, .{}));
    try testing.expectError(error.TooLarge, parse(a, "multipart/form-data; boundary=\"a:b\"", body, .{ .max_parts = 0 }));
}

test "urlencoded: decoding, repeated names, empty values and limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "name=Ana+Maria&tag=a&&tag=b%26c&flag&empty=&caf%C3%A9=%E2%9C%93";
    const form = try parse(a, "application/x-www-form-urlencoded", body, .{});

    try testing.expectEqualStrings("Ana Maria", form.fields.get("name").?);
    var tags = form.fields.getAll("tag");
    try testing.expectEqualStrings("a", tags.next().?);
    try testing.expectEqualStrings("b&c", tags.next().?);
    try testing.expectEqualStrings("", form.fields.get("flag").?);
    try testing.expectEqualStrings("", form.fields.get("empty").?);
    try testing.expectEqualStrings("\u{2713}", form.fields.get("caf\u{e9}").?);
    try testing.expectEqual(@as(usize, 6), form.fields.count());
    try testing.expectEqual(@as(usize, 0), form.file_list.len);
    try testing.expectEqualStrings("name=Ana+Maria&tag=a&&tag=b%26c&flag&empty=&caf%C3%A9=%E2%9C%93", body);

    try testing.expectError(error.InvalidBody, parse(a, "application/x-www-form-urlencoded", "a=%zz", .{}));
    _ = try parse(a, "application/x-www-form-urlencoded", "a=1&b=2", .{ .max_parts = 2 });
    try testing.expectError(error.TooLarge, parse(a, "application/x-www-form-urlencoded", "a=1&b=2&c=3", .{ .max_parts = 2 }));
}
