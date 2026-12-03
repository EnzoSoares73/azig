const std = @import("std");
const mem = std.mem;

pub const Mode = enum {
    path,
    query,
};

/// `dest` may be `src`: decoding never writes ahead of what it has read.
pub fn decode(dest: []u8, src: []const u8, comptime mode: Mode) error{Invalid}![]u8 {
    std.debug.assert(dest.len >= src.len);
    var w: usize = 0;
    var r: usize = 0;
    while (r < src.len) : (w += 1) {
        switch (src[r]) {
            '%' => {
                if (r + 2 >= src.len) return error.Invalid;
                const hi = std.fmt.charToDigit(src[r + 1], 16) catch return error.Invalid;
                const lo = std.fmt.charToDigit(src[r + 2], 16) catch return error.Invalid;
                dest[w] = hi << 4 | lo;
                if (mode == .path and dest[w] == '/') return error.Invalid;
                r += 3;
            },
            '+' => {
                dest[w] = if (mode == .query) ' ' else '+';
                r += 1;
            },
            else => |c| {
                dest[w] = c;
                r += 1;
            },
        }
    }
    return dest[0..w];
}

/// The copy may be shorter than its allocation, so `arena` should be an arena.
pub fn decodeAlloc(arena: mem.Allocator, src: []const u8) (error{Invalid} || mem.Allocator.Error)![]const u8 {
    if (mem.indexOfAny(u8, src, "%+") == null) return src;
    return decode(try arena.alloc(u8, src.len), src, .query);
}

const testing = std.testing;

test "decode handles escapes, plus signs and invalid escapes" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("a b/c", try decode(&buf, "a+b%2Fc", .query));
    try testing.expectEqualStrings("a+b", try decode(&buf, "a+b", .path));
    try testing.expectError(error.Invalid, decode(&buf, "a%2Fb", .path));
    try testing.expectError(error.Invalid, decode(&buf, "%4", .query));
    try testing.expectError(error.Invalid, decode(&buf, "%zz", .query));
}

test "decode works in place" {
    var buf = "x%41y".*;
    try testing.expectEqualStrings("xAy", try decode(&buf, &buf, .query));
}

test "decodeAlloc only copies when it has to" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plain = "plain";
    try testing.expectEqual(plain.ptr, (try decodeAlloc(arena.allocator(), plain)).ptr);
    try testing.expectEqualStrings("a b c", try decodeAlloc(arena.allocator(), "a%20b+c"));
}
