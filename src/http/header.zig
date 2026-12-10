const std = @import("std");
const ascii = std.ascii;

/// A header name must be a non-empty token (RFC 9110 §5.1).
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!isTokenChar(c)) return false;
    }
    return true;
}

/// A header value must not contain CR, LF or NUL (RFC 9110 §5.5). Allowing them would let
/// a value end the header line early and inject headers, or even a body, into a response.
pub fn isValidValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

pub fn isTokenChar(c: u8) bool {
    return ascii.isAlphanumeric(c) or switch (c) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// Rewrites a header name in canonical form: `content-type` becomes `Content-Type`.
pub fn canonicalize(name: []u8) void {
    var casing: Casing = .{};
    for (name) |*c| c.* = casing.next(c.*);
}

/// Whether `name`, in canonical form, is `other` once canonicalized.
pub fn eqlCanonical(name: []const u8, other: []const u8) bool {
    if (name.len != other.len) return false;
    var casing: Casing = .{};
    for (name, other) |a, b| {
        if (a != casing.next(b)) return false;
    }
    return true;
}

const Casing = struct {
    upper: bool = true,

    fn next(self: *Casing, c: u8) u8 {
        if (self.upper and ascii.isAlphabetic(c)) {
            self.upper = false;
            return ascii.toUpper(c);
        }
        self.upper = c == '-';
        return ascii.toLower(c);
    }
};

const testing = std.testing;

test "header name validation" {
    try testing.expect(isValidName("Content-Type"));
    try testing.expect(isValidName("X-Custom_Header.1"));
    try testing.expect(!isValidName(""));
    try testing.expect(!isValidName("Content-Length "));
    try testing.expect(!isValidName("Bad:Name"));
    try testing.expect(!isValidName("X-Injected\r\nSet-Cookie"));
}

test "canonical header names" {
    var name = "x-REQUEST-id".*;
    canonicalize(&name);
    try testing.expectEqualStrings("X-Request-Id", &name);
    try testing.expect(eqlCanonical("Content-Type", "content-type"));
    try testing.expect(eqlCanonical("Content-Type", "CONTENT-TYPE"));
    try testing.expect(eqlCanonical("Content-Type", "Content-Type"));
    try testing.expect(!eqlCanonical("Content-Type", "Content-Length"));
    try testing.expect(!eqlCanonical("Content-Type", "content-type "));
}

test "header value validation" {
    try testing.expect(isValidValue("text/html; charset=utf-8"));
    try testing.expect(isValidValue(""));
    try testing.expect(!isValidValue("value\r\nSet-Cookie: session=evil"));
    try testing.expect(!isValidValue("value\n"));
}
