const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;
const negotiation = @import("negotiation.zig");
const http_header = @import("header.zig");

pub const Limits = struct {
    max_parts: u16 = 128,
    max_part_header_size: u32 = 8 * 1024,
};

pub const Error = error{
    Malformed,
    TooManyParts,
    PartHeadersTooLarge,
    OutOfMemory,
};

pub const max_boundary_len = 70;

pub fn isValidBoundary(boundary: []const u8) bool {
    if (boundary.len == 0 or boundary.len > max_boundary_len) return false;
    if (boundary[boundary.len - 1] == ' ') return false;
    for (boundary) |c| {
        const ok = ascii.isAlphanumeric(c) or switch (c) {
            '\'', '(', ')', '+', '_', ',', '-', '.', '/', ':', '=', '?', ' ' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

pub const Part = struct {
    name: []const u8,
    filename: ?[]const u8,
    content_type: []const u8,
    raw_headers: []const u8,
    data: []const u8,

    pub fn getHeader(self: Part, name: []const u8) ?[]const u8 {
        var lines = mem.splitSequence(u8, self.raw_headers, "\r\n");
        while (lines.next()) |line| {
            const colon = mem.indexOfScalar(u8, line, ':') orelse continue;
            if (ascii.eqlIgnoreCase(line[0..colon], name)) return mem.trim(u8, line[colon + 1 ..], " \t");
        }
        return null;
    }
};

pub const PartIterator = struct {
    arena: mem.Allocator,
    body: []const u8,
    limits: Limits,
    delimiter_buf: [4 + max_boundary_len]u8,
    delimiter_len: u8,
    pos: usize = 0,
    state: enum { start, parts, done } = .start,
    count: u16 = 0,

    pub fn init(arena: mem.Allocator, body: []const u8, boundary: []const u8, limits: Limits) error{Malformed}!PartIterator {
        if (!isValidBoundary(boundary)) return error.Malformed;
        var it: PartIterator = .{
            .arena = arena,
            .body = body,
            .limits = limits,
            .delimiter_buf = undefined,
            .delimiter_len = @intCast(4 + boundary.len),
        };
        @memcpy(it.delimiter_buf[0..4], "\r\n--");
        @memcpy(it.delimiter_buf[4..][0..boundary.len], boundary);
        return it;
    }

    fn delimiter(it: *const PartIterator) []const u8 {
        return it.delimiter_buf[0..it.delimiter_len];
    }

    pub fn next(it: *PartIterator) Error!?Part {
        switch (it.state) {
            .done => return null,
            .start => {
                try it.skipPreamble();
                if (it.state == .done) return null;
            },
            .parts => {},
        }

        if (it.count == it.limits.max_parts) return error.TooManyParts;
        it.count += 1;

        const raw_headers = try it.readHeaders();
        var part = try parseHeaders(it.arena, raw_headers);

        const end = mem.indexOfPos(u8, it.body, it.pos, it.delimiter()) orelse return error.Malformed;
        part.data = it.body[it.pos..end];
        it.pos = end + it.delimiter_len;
        try it.afterDelimiter();
        return part;
    }

    fn skipPreamble(it: *PartIterator) Error!void {
        const dash_boundary = it.delimiter()[2..];
        if (mem.startsWith(u8, it.body, dash_boundary)) {
            it.pos = dash_boundary.len;
        } else {
            const start = mem.indexOf(u8, it.body, it.delimiter()) orelse return error.Malformed;
            it.pos = start + it.delimiter_len;
        }
        try it.afterDelimiter();
    }

    fn afterDelimiter(it: *PartIterator) Error!void {
        const rest = it.body[it.pos..];
        if (mem.startsWith(u8, rest, "--")) {
            it.state = .done;
            return;
        }
        var i: usize = 0;
        while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) i += 1;
        if (!mem.startsWith(u8, rest[i..], "\r\n")) return error.Malformed;
        it.pos += i + 2;
        it.state = .parts;
    }

    fn readHeaders(it: *PartIterator) Error![]const u8 {
        const rest = it.body[it.pos..];
        if (mem.startsWith(u8, rest, "\r\n")) {
            it.pos += 2;
            return "";
        }
        const limit = it.limits.max_part_header_size;
        const window = rest[0..@min(rest.len, @as(usize, limit) + 4)];
        const end = mem.indexOf(u8, window, "\r\n\r\n") orelse
            return if (window.len < rest.len) error.PartHeadersTooLarge else error.Malformed;
        it.pos += end + 4;
        return rest[0..end];
    }
};

fn parseHeaders(arena: mem.Allocator, raw_headers: []const u8) Error!Part {
    var disposition: ?[]const u8 = null;
    var content_type: ?[]const u8 = null;

    var lines = mem.splitSequence(u8, raw_headers, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return error.Malformed;
        const colon = mem.indexOfScalar(u8, line, ':') orelse return error.Malformed;
        const name = line[0..colon];
        const value = mem.trim(u8, line[colon + 1 ..], " \t");
        if (!http_header.isValidName(name) or !http_header.isValidValue(value)) return error.Malformed;

        if (ascii.eqlIgnoreCase(name, "Content-Disposition")) {
            if (disposition != null) return error.Malformed;
            disposition = value;
        } else if (ascii.eqlIgnoreCase(name, "Content-Type")) {
            if (content_type != null) return error.Malformed;
            content_type = value;
        } else if (ascii.eqlIgnoreCase(name, "Content-Transfer-Encoding")) {
            if (!ascii.eqlIgnoreCase(value, "binary") and !ascii.eqlIgnoreCase(value, "8bit") and !ascii.eqlIgnoreCase(value, "7bit"))
                return error.Malformed;
        }
    }

    var part: Part = .{
        .name = undefined,
        .filename = null,
        .content_type = "text/plain",
        .raw_headers = raw_headers,
        .data = undefined,
    };

    const d = disposition orelse return error.Malformed;
    const disposition_type = mem.trim(u8, d[0 .. mem.indexOfScalar(u8, d, ';') orelse d.len], " \t");
    if (!ascii.eqlIgnoreCase(disposition_type, "form-data")) return error.Malformed;

    var name: ?[]const u8 = null;
    var params: negotiation.ParameterIterator = .init(d);
    while (try params.next()) |p| {
        if (ascii.eqlIgnoreCase(p.name, "name")) {
            if (name != null) return error.Malformed;
            name = try p.value(arena);
        } else if (ascii.eqlIgnoreCase(p.name, "filename")) {
            if (part.filename != null) return error.Malformed;
            part.filename = try p.value(arena);
        }
    }
    part.name = name orelse return error.Malformed;

    if (content_type) |value| {
        part.content_type = negotiation.matchContentType(&.{"*/*"}, value) catch return error.Malformed;
    }
    return part;
}

const testing = std.testing;

fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    return out;
}

fn collect(arena: mem.Allocator, body: []const u8, boundary: []const u8, limits: Limits) Error![]const Part {
    var it = try PartIterator.init(arena, body, boundary, limits);
    var parts: std.ArrayList(Part) = .empty;
    while (try it.next()) |part| try parts.append(arena, part);
    return parts.items;
}

test "boundary validation" {
    try testing.expect(isValidBoundary("----WebKitFormBoundary7MA4YWxkTrZu0gW"));
    try testing.expect(isValidBoundary("a'()+_,-./:=? b"));
    try testing.expect(isValidBoundary(comptime repeat("x", 70)));
    try testing.expect(!isValidBoundary(comptime repeat("x", 71)));
    try testing.expect(!isValidBoundary(""));
    try testing.expect(!isValidBoundary("ends with space "));
    try testing.expect(!isValidBoundary("semi;colon"));
    try testing.expect(!isValidBoundary("quote\""));
}

test "parses text fields and files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body =
        "--XyZ\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n" ++
        "\r\n" ++
        "Hello\r\n" ++
        "--XyZ\r\n" ++
        "Content-Disposition: form-data; name=\"avatar\"; filename=\"me.png\"\r\n" ++
        "Content-Type: image/png\r\n" ++
        "\r\n" ++
        "\x89PNG\r\n\x00\xff\r\n" ++
        "--XyZ--\r\n";
    const parts = try collect(arena.allocator(), body, "XyZ", .{});
    try testing.expectEqual(@as(usize, 2), parts.len);

    try testing.expectEqualStrings("title", parts[0].name);
    try testing.expectEqual(@as(?[]const u8, null), parts[0].filename);
    try testing.expectEqualStrings("text/plain", parts[0].content_type);
    try testing.expectEqualStrings("Hello", parts[0].data);

    try testing.expectEqualStrings("avatar", parts[1].name);
    try testing.expectEqualStrings("me.png", parts[1].filename.?);
    try testing.expectEqualStrings("image/png", parts[1].content_type);
    try testing.expectEqualStrings("\x89PNG\r\n\x00\xff", parts[1].data);
    try testing.expectEqualStrings("image/png", parts[1].getHeader("content-type").?);

    try testing.expect(@intFromPtr(parts[0].data.ptr) > @intFromPtr(body.ptr));
    try testing.expect(@intFromPtr(parts[0].data.ptr) < @intFromPtr(body.ptr) + body.len);
}

test "ignores the preamble and epilogue, and accepts whitespace after a boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body =
        "This is the preamble.\r\n" ++
        "--b \t\r\n" ++
        "Content-Disposition: form-data; name=a\r\n" ++
        "\r\n" ++
        "1\r\n" ++
        "--b--\r\n" ++
        "This is the epilogue, with a fake --b\r\n";
    const parts = try collect(arena.allocator(), body, "b", .{});
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expectEqualStrings("a", parts[0].name);
    try testing.expectEqualStrings("1", parts[0].data);
}

test "empty data, empty bodies and a body with no parts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parts = try collect(a, "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"\"\r\n\r\n\r\n--b--", "b", .{});
    try testing.expectEqual(@as(usize, 1), parts.len);
    try testing.expectEqualStrings("", parts[0].filename.?);
    try testing.expectEqualStrings("", parts[0].data);

    try testing.expectEqual(@as(usize, 0), (try collect(a, "--b--\r\n", "b", .{})).len);
    try testing.expectError(error.Malformed, collect(a, "", "b", .{}));
}

test "a boundary-like line inside the data must be followed by -- or CRLF" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parts = try collect(a, "--bound\r\nContent-Disposition: form-data; name=x\r\n\r\nline\r\n--bo\r\n--bound--", "bound", .{});
    try testing.expectEqualStrings("line\r\n--bo", parts[0].data);

    try testing.expectError(error.Malformed, collect(a, "--b\r\nContent-Disposition: form-data; name=x\r\n\r\ny\r\n--bXYZ\r\n--b--", "b", .{}));
}

test "a long quoted boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const boundary = "gc0p4Jq0M2Yt08jU534c0p'()+_,-./:=? " ++ comptime repeat("x", 35);
    try testing.expectEqual(@as(usize, 70), boundary.len);
    const body = "--" ++ boundary ++ "\r\nContent-Disposition: form-data; name=k\r\n\r\nv\r\n--" ++ boundary ++ "--";
    const parts = try collect(arena.allocator(), body, boundary, .{});
    try testing.expectEqualStrings("v", parts[0].data);
}

test "decodes escaped names and keeps other backslashes and percent escapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body =
        "--b\r\n" ++
        "content-disposition: FORM-DATA; NAME=\"say \\\"hi\\\"\"; filename=\"C:\\dir\\a%22b.txt\"\r\n" ++
        "\r\n" ++
        "x\r\n" ++
        "--b--";
    const parts = try collect(arena.allocator(), body, "b", .{});
    try testing.expectEqualStrings("say \"hi\"", parts[0].name);
    try testing.expectEqualStrings("C:\\dir\\a%22b.txt", parts[0].filename.?);
}

test "a part's Content-Type loses its parameters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body =
        "--b\r\n" ++
        "Content-Disposition: form-data; name=f; filename=x\r\n" ++
        "Content-Type: application/octet-stream; foo=bar\r\n" ++
        "\r\n" ++
        "\r\n" ++
        "--b--";
    const parts = try collect(arena.allocator(), body, "b", .{});
    try testing.expectEqualStrings("application/octet-stream", parts[0].content_type);
}

test "malformed bodies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{
        "Content-Disposition: form-data; name=x\r\n\r\ny",
        "--b\r\nContent-Disposition: form-data; name=x\r\n\r\ny",
        "--b\r\nContent-Disposition: form-data; name=x\r\n\r\ny\r\n--b\r\n",
        "--b\nContent-Disposition: form-data; name=x\n\ny\n--b--",
        "--b\r\nContent-Type: text/plain\r\n\r\ny\r\n--b--",
        "--b\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: attachment; name=x\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: form-data; filename=x\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: form-data; name=x; name=y\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: form-data; name=x\r\nContent-Disposition: form-data; name=y\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: form-data; name=\"x\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: form-data; name=x\r\nContent-Type: nope\r\n\r\ny\r\n--b--",
        "--b\r\nContent-Disposition: form-data; name=x\r\nContent-Transfer-Encoding: base64\r\n\r\neQ==\r\n--b--",
        "--b\r\nContent-Disposition: form-data;\r\n name=x\r\n\r\ny\r\n--b--",
        "--b junk\r\nContent-Disposition: form-data; name=x\r\n\r\ny\r\n--b--",
    };
    for (cases) |body| {
        testing.expectError(error.Malformed, collect(a, body, "b", .{})) catch |err| {
            std.debug.print("case: {s}\n", .{body});
            return err;
        };
    }
    try testing.expectError(error.Malformed, PartIterator.init(a, "", "bad;boundary", .{}));
}

test "limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const part = "--b\r\nContent-Disposition: form-data; name=x\r\n\r\ny\r\n";

    _ = try collect(a, comptime repeat(part, 3) ++ "--b--", "b", .{ .max_parts = 3 });
    try testing.expectError(error.TooManyParts, collect(a, comptime repeat(part, 4) ++ "--b--", "b", .{ .max_parts = 3 }));

    const headers = "Content-Disposition: form-data; name=x\r\nX-Pad: " ++ comptime repeat("p", 50);
    const body = "--b\r\n" ++ headers ++ "\r\n\r\ny\r\n--b--";
    _ = try collect(a, body, "b", .{ .max_part_header_size = headers.len });
    try testing.expectError(error.PartHeadersTooLarge, collect(a, body, "b", .{ .max_part_header_size = headers.len - 1 }));
}
