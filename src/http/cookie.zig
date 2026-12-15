const std = @import("std");
const mem = std.mem;
const http_header = @import("header.zig");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const b64 = std.base64.url_safe_no_pad;

pub const SameSite = enum { strict, lax, none };

pub const Options = struct {
    path: ?[]const u8 = "/",
    domain: ?[]const u8 = null,
    /// Seconds. null makes a session cookie; 0 expires it now.
    max_age: ?u32 = null,
    http_only: bool = false,
    secure: bool = false,
    same_site: ?SameSite = .lax,
    /// CHIPS: a cookie kept separately for each top-level site. Requires `secure`.
    partitioned: bool = false,
};

pub const Error = error{ InvalidCookie, CookieTooLarge };

/// Signs cookies with HMAC-SHA256. Signed is not encrypted: the client can read the value.
pub const Signer = struct {
    key: []const u8,

    pub const min_key_length = 32;

    /// `key` is not copied.
    pub fn init(key: []const u8) error{WeakKey}!Signer {
        if (key.len < min_key_length) return error.WeakKey;
        return .{ .key = key };
    }
};

// Browsers drop larger cookies without a word (RFC 6265bis §5.6).
const max_name_value_length = 4096;
const max_attribute_length = 1024;

/// A `Set-Cookie` value, allocated from `arena`.
pub fn format(arena: mem.Allocator, name: []const u8, value: []const u8, opts: Options) (Error || mem.Allocator.Error)![]u8 {
    if (!isValidValue(value)) return error.InvalidCookie;
    return formatChecked(arena, name, value, opts);
}

/// Like `format`, with `value` (any bytes) sent as `b64url(value)[.expiry].b64url(mac)`. The MAC
/// covers `name=` and everything before it, so a value can't be moved to another cookie, and the
/// unix-seconds expiry, present when `max_age` is set, so the server can refuse a cookie the
/// client kept past it.
pub fn formatSigned(arena: mem.Allocator, signer: Signer, now: i64, name: []const u8, value: []const u8, opts: Options) (Error || mem.Allocator.Error)![]u8 {
    var body: std.ArrayList(u8) = .empty;
    try body.ensureTotalCapacity(arena, b64.Encoder.calcSize(value.len));
    body.items.len = b64.Encoder.encode(body.unusedCapacitySlice(), value).len;
    if (opts.max_age) |age| try body.print(arena, ".{d}", .{now + age});

    var mac: [HmacSha256.mac_length]u8 = undefined;
    var hmac = HmacSha256.init(signer.key);
    hmac.update(name);
    hmac.update("=");
    hmac.update(body.items);
    hmac.final(&mac);

    var encoded_mac: [b64.Encoder.calcSize(mac.len)]u8 = undefined;
    try body.append(arena, '.');
    try body.appendSlice(arena, b64.Encoder.encode(&encoded_mac, &mac));
    return formatChecked(arena, name, body.items, opts);
}

fn formatChecked(arena: mem.Allocator, name: []const u8, value: []const u8, opts: Options) (Error || mem.Allocator.Error)![]u8 {
    try validate(name, opts);
    if (name.len + value.len > max_name_value_length) return error.CookieTooLarge;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}={s}", .{ name, value });
    if (opts.path) |path| try out.print(arena, "; Path={s}", .{path});
    if (opts.domain) |domain| try out.print(arena, "; Domain={s}", .{domain});
    if (opts.max_age) |age| try out.print(arena, "; Max-Age={d}", .{age});
    if (opts.http_only) try out.appendSlice(arena, "; HttpOnly");
    if (opts.secure) try out.appendSlice(arena, "; Secure");
    if (opts.same_site) |same_site| try out.appendSlice(arena, switch (same_site) {
        .strict => "; SameSite=Strict",
        .lax => "; SameSite=Lax",
        .none => "; SameSite=None",
    });
    if (opts.partitioned) try out.appendSlice(arena, "; Partitioned");
    return out.items;
}

fn validate(name: []const u8, opts: Options) Error!void {
    if (!http_header.isValidName(name)) return error.InvalidCookie;
    inline for (.{ opts.path, opts.domain }) |attribute| {
        if (attribute) |a| {
            if (!isValidAttribute(a)) return error.InvalidCookie;
            if (a.len > max_attribute_length) return error.CookieTooLarge;
        }
    }
    if ((opts.same_site == .none or opts.partitioned) and !opts.secure) return error.InvalidCookie;
    if (mem.startsWith(u8, name, "__Secure-") and !opts.secure) return error.InvalidCookie;
    if (mem.startsWith(u8, name, "__Host-")) {
        const root_path = if (opts.path) |p| mem.eql(u8, p, "/") else false;
        if (!opts.secure or opts.domain != null or !root_path) return error.InvalidCookie;
    }
}

/// RFC 6265 §4.1.1: cookie-octets, optionally in one pair of double quotes.
fn isValidValue(value: []const u8) bool {
    const inner = if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value[1 .. value.len - 1] else value;
    for (inner) |c| {
        switch (c) {
            0x21, 0x23...0x2B, 0x2D...0x3A, 0x3C...0x5B, 0x5D...0x7E => {},
            else => return false,
        }
    }
    return true;
}

fn isValidAttribute(value: []const u8) bool {
    for (value) |c| {
        if (c == ';' or std.ascii.isControl(c)) return false;
    }
    return true;
}

const testing = std.testing;

fn expectFormat(expected: []const u8, name: []const u8, value: []const u8, opts: Options) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try format(arena.allocator(), name, value, opts));
}

fn expectFormatError(expected: Error, name: []const u8, value: []const u8, opts: Options) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(expected, format(arena.allocator(), name, value, opts));
}

test "cookie defaults" {
    try expectFormat("theme=dark; Path=/; SameSite=Lax", "theme", "dark", .{});
}

test "cookie with every attribute" {
    try expectFormat(
        "id=1; Path=/app; Domain=example.com; Max-Age=3600; HttpOnly; Secure; SameSite=None; Partitioned",
        "id",
        "1",
        .{ .path = "/app", .domain = "example.com", .max_age = 3600, .http_only = true, .secure = true, .same_site = .none, .partitioned = true },
    );
    try expectFormat("id=1", "id", "1", .{ .path = null, .same_site = null });
    try expectFormat("id=\"ab\"", "id", "\"ab\"", .{ .path = null, .same_site = null });
}

test "cookie names and values are validated" {
    try expectFormatError(error.InvalidCookie, "", "v", .{});
    try expectFormatError(error.InvalidCookie, "a=b", "v", .{});
    try expectFormatError(error.InvalidCookie, "id", "a b", .{});
    try expectFormatError(error.InvalidCookie, "id", "a;b", .{});
    try expectFormatError(error.InvalidCookie, "id", "a,b", .{});
    try expectFormatError(error.InvalidCookie, "id", "a\\b", .{});
    try expectFormatError(error.InvalidCookie, "id", "\"a\"b\"", .{});
    try expectFormatError(error.InvalidCookie, "id", "v\r\nX-Injected: 1", .{});
    try expectFormatError(error.InvalidCookie, "id", "v", .{ .path = "/; Domain=evil.com" });
    try expectFormatError(error.InvalidCookie, "id", "v", .{ .domain = "a\nb" });
}

test "cookie attributes that require Secure" {
    try expectFormatError(error.InvalidCookie, "id", "v", .{ .same_site = .none });
    try expectFormatError(error.InvalidCookie, "id", "v", .{ .partitioned = true });
    try expectFormatError(error.InvalidCookie, "__Secure-id", "v", .{});
    try expectFormat("__Secure-id=v; Path=/; Secure; SameSite=Lax", "__Secure-id", "v", .{ .secure = true });
    try expectFormatError(error.InvalidCookie, "__Host-id", "v", .{});
    try expectFormatError(error.InvalidCookie, "__Host-id", "v", .{ .secure = true, .domain = "example.com" });
    try expectFormatError(error.InvalidCookie, "__Host-id", "v", .{ .secure = true, .path = "/app" });
    try expectFormatError(error.InvalidCookie, "__Host-id", "v", .{ .secure = true, .path = null });
    try expectFormat("__Host-id=v; Path=/; Secure; SameSite=Lax", "__Host-id", "v", .{ .secure = true });
}

test "cookies too large for browsers are refused" {
    const long: [max_name_value_length - 1]u8 = @splat('a');
    try expectFormat("id=" ++ long[0 .. long.len - 1] ++ "; Path=/; SameSite=Lax", "id", long[0 .. long.len - 1], .{});
    try expectFormatError(error.CookieTooLarge, "id", &long, .{});
    const long_path: [max_attribute_length + 1]u8 = @splat('/');
    try expectFormatError(error.CookieTooLarge, "id", "v", .{ .path = &long_path });
}

const test_key: [Signer.min_key_length]u8 = @splat('k');

fn expectedMac(key: []const u8, message: []const u8) [b64.Encoder.calcSize(HmacSha256.mac_length)]u8 {
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, message, key);
    var encoded: [b64.Encoder.calcSize(HmacSha256.mac_length)]u8 = undefined;
    _ = b64.Encoder.encode(&encoded, &mac);
    return encoded;
}

test "signed cookies carry the value in base64url and a MAC over the name and value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const signer: Signer = try .init(&test_key);

    const cookie = try formatSigned(arena.allocator(), signer, 1_000, "session", "user 42; admin", .{ .path = null, .same_site = null });
    const mac = expectedMac(signer.key, "session=dXNlciA0MjsgYWRtaW4");
    try testing.expectEqualStrings("session=dXNlciA0MjsgYWRtaW4." ++ mac, cookie);

    const other = try formatSigned(arena.allocator(), signer, 1_000, "pref", "user 42; admin", .{ .path = null, .same_site = null });
    try testing.expect(!mem.endsWith(u8, other, &mac));
}

test "signed cookies with a max age sign their expiry" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const signer: Signer = try .init(&test_key);

    const cookie = try formatSigned(arena.allocator(), signer, 1_000, "id", "", .{ .max_age = 60, .same_site = null });
    const mac = expectedMac(signer.key, "id=.1060");
    try testing.expectEqualStrings("id=.1060." ++ mac ++ "; Path=/; Max-Age=60", cookie);
}

test "signer keys must be at least 32 bytes" {
    try testing.expectError(error.WeakKey, Signer.init(test_key[1..]));
}
