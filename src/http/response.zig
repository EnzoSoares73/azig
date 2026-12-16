const std = @import("std");
const mem = std.mem;
const Fields = @import("fields.zig").Fields;
const View = @import("fields.zig").View;
const HttpError = @import("http_error.zig").HttpError;
const Issue = @import("failure.zig").Issue;
const testing = std.testing;
const http_header = @import("header.zig");
const cookie = @import("cookie.zig");

pub const Response = struct {
    status: std.http.Status = .ok,
    /// Must stay valid and unchanged until the response has been sent, which may be after other
    /// requests have run: large bodies are sent without being copied.
    body: ?[]const u8 = null,
    /// Read-only: set them with `addHeader` and `setHeader`. Names are matched
    /// case-insensitively.
    headers: View = .{ .eql = std.ascii.eqlIgnoreCase },

    pub const Error = error{InvalidHeader} || mem.Allocator.Error;

    /// Returns error.InvalidHeader if the name is not a valid token or the value contains
    /// CR, LF or NUL, which would allow header injection, and for `Content-Length` and
    /// `Transfer-Encoding`, which the server sets from the body. Repeated names are all sent
    /// (e.g. several `Set-Cookie`); use `setHeader` to replace a value.
    pub fn addHeader(self: *Response, name: []const u8, value: []const u8) Error!void {
        try validateHeader(name, value);
        const slot = slotOf(self);
        defer self.headers = slot.headers.view();
        try slot.headers.append(name, value);
    }

    /// Like `addHeader`, but replaces every previous value of `name`.
    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) Error!void {
        try validateHeader(name, value);
        const slot = slotOf(self);
        defer self.headers = slot.headers.view();
        try slot.headers.put(name, value);
    }

    pub const CookieError = cookie.Error || Error;

    /// Returns error.InvalidCookie if the name is not a token, the value has bytes RFC 6265
    /// doesn't allow, or an attribute the options need (or the `__Secure-`/`__Host-` name
    /// prefixes need) is missing, and error.CookieTooLarge if browsers would drop it.
    pub fn setCookie(self: *Response, name: []const u8, value: []const u8, opts: cookie.Options) CookieError!void {
        try self.addHeader("Set-Cookie", try cookie.format(arenaAllocator(self), name, value, opts));
    }

    /// Like `setCookie`, but `value` may hold any bytes and is signed with `signer`; `io` gives
    /// the time its `max_age` is counted from.
    pub fn setSignedCookie(self: *Response, io: std.Io, signer: cookie.Signer, name: []const u8, value: []const u8, opts: cookie.Options) CookieError!void {
        const now = std.Io.Clock.real.now(io).toSeconds();
        try self.addHeader("Set-Cookie", try cookie.formatSigned(arenaAllocator(self), signer, now, name, value, opts));
    }

    /// `opts` must have the `path` and `domain` the cookie was set with.
    pub fn clearCookie(self: *Response, name: []const u8, opts: cookie.Options) CookieError!void {
        var expired = opts;
        expired.max_age = .zero;
        try self.setCookie(name, "", expired);
    }

    pub fn print(self: *Response, comptime format: []const u8, args: anytype) !void {
        self.body = try std.fmt.allocPrint(arenaAllocator(self), format, args);
    }

    /// Fails the request with `err`'s status, and `message` for the error formatter to send
    /// (see `Router.on_error`). Return what it returns:
    /// `return response.fail(error.BadRequest, "{s} is too short", .{name});`
    pub fn fail(self: *Response, err: HttpError, comptime format: []const u8, args: anytype) HttpError {
        const message = std.fmt.allocPrint(arenaAllocator(self), format, args) catch null;
        return recordFailure(self, .{ .err = err, .message = message });
    }
};

/// A pooled response, with the storage behind its read-only fields.
pub const Slot = struct {
    response: Response = .{},
    headers: Fields,
    arena: std.heap.ArenaAllocator,
    failure: ?FailureDetail = null,
};

/// What `fail` or validation recorded about the error the request is failing with.
pub const FailureDetail = struct {
    err: HttpError,
    message: ?[]const u8 = null,
    issues: []const Issue = &.{},
};

pub fn recordFailure(self: *Response, detail: FailureDetail) HttpError {
    slotOf(self).failure = detail;
    return detail.err;
}

pub fn slotOf(self: *Response) *Slot {
    return @fieldParentPtr("response", self);
}

/// The request's arena, freed once the response has been sent. Handlers take it as a
/// `std.mem.Allocator` parameter.
pub fn arenaAllocator(self: *Response) mem.Allocator {
    return slotOf(self).arena.allocator();
}

const retained_arena_bytes = 64 * 1024;

pub fn init(allocator: mem.Allocator) Slot {
    return .{
        .headers = .initWith(allocator, std.ascii.eqlIgnoreCase),
        .arena = .init(allocator),
    };
}

/// Prepares the response for the next request, keeping some of its memory.
pub fn reset(slot: *Slot) void {
    slot.headers.reset();
    _ = slot.arena.reset(.{ .retain_with_limit = retained_arena_bytes });
    slot.response = .{};
    slot.failure = null;
}

pub fn deinit(slot: *Slot) void {
    slot.headers.deinit();
    slot.arena.deinit();
    slot.* = undefined;
}

/// A body without a `Content-Type` is sent as `text/plain`.
pub fn setDefaultContentType(self: *Response) mem.Allocator.Error!void {
    if (self.body == null or self.headers.get("Content-Type") != null) return;
    const slot = slotOf(self);
    defer self.headers = slot.headers.view();
    try slot.headers.append("Content-Type", "text/plain");
}

/// Removes every header, for a response replaced as a whole.
pub fn clearHeaders(self: *Response) void {
    const slot = slotOf(self);
    slot.headers.clear();
    self.headers = slot.headers.view();
}

fn validateHeader(name: []const u8, value: []const u8) Response.Error!void {
    if (!http_header.isValidName(name) or !http_header.isValidValue(value)) {
        return Response.Error.InvalidHeader;
    }
    // A second framing header could let the client read the body differently.
    if (std.ascii.eqlIgnoreCase(name, "Content-Length") or std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
        return Response.Error.InvalidHeader;
    }
}

/// Serializes into a new caller-owned buffer. It does not reference the response, so it
/// outlives it (and its arena), e.g. during an async write.
pub fn toString(self: *Response, allocator: std.mem.Allocator, send_body: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try serializeInto(self, allocator, &out, send_body);
    return out.toOwnedSlice(allocator);
}

/// Serializes the response into `out`, replacing its contents. `out`'s existing
/// capacity is reused, so a buffer kept across responses only allocates when it grows.
/// On error `out` is left empty (its capacity is kept).
pub fn serializeInto(self: *Response, allocator: std.mem.Allocator, out: *std.ArrayList(u8), send_body: bool) !void {
    out.clearRetainingCapacity();

    const size = calculateSerializedSize(self, send_body);
    try out.ensureTotalCapacity(allocator, size);

    var writer = std.Io.Writer.fixed(out.allocatedSlice()[0..size]);
    try writeToStream(self, &writer, send_body);
    std.debug.assert(writer.end == size);

    out.items.len = size;
}

fn calculateSerializedSize(self: *Response, send_body: bool) usize {
    var size: usize = 0;

    const status_text = reasonPhrase(self.status);
    size += "HTTP/1.1 ".len;
    size += std.fmt.count("{d}", .{@backingInt(self.status)});
    size += " ".len;
    size += status_text.len;
    size += "\r\n".len;

    for (slotOf(self).headers.items()) |field| {
        size += field.name.len;
        size += ": ".len;
        size += field.value.len;
        size += "\r\n".len;
    }

    const content_length = "Content-Length";
    const len = if (self.body) |b| b.len else 0;
    size += content_length.len;
    size += ": ".len;
    size += std.fmt.count("{d}", .{len});
    size += "\r\n".len;

    size += "\r\n".len;

    if (send_body) {
        if (self.body) |b| {
            size += b.len;
        }
    }

    return size;
}

fn writeToStream(self: *Response, writer: *std.Io.Writer, send_body: bool) !void {
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{
        @backingInt(self.status),
        reasonPhrase(self.status),
    });

    for (slotOf(self).headers.items()) |field| {
        try writer.print("{s}: {s}\r\n", .{ field.name, field.value });
    }

    const len = if (self.body) |b| b.len else 0;
    try writer.print("Content-Length: {d}\r\n", .{len});

    try writer.writeAll("\r\n");

    if (send_body) {
        if (self.body) |b| {
            try writer.writeAll(b);
        }
    }
}

fn reasonPhrase(status: std.http.Status) []const u8 {
    return status.phrase() orelse "Unknown";
}

/// Drops the body, and its `Content-Type`, keeping the other headers.
pub fn setResponseError(self: *Response, code: u16) void {
    const slot = slotOf(self);
    slot.headers.remove("Content-Type");
    self.headers = slot.headers.view();
    self.body = null;
    self.status = @fromBackingInt(@as(u10, @intCast(code)));
}

test "Response initialization and cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;

    try testing.expectEqual(200, @backingInt(response.status));
    try testing.expectEqual(@as(?[]const u8, null), response.body);
    try testing.expectEqual(@as(usize, 0), response.headers.count());

    deinit(&slot);
}

test "Response addHeader" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;

    try response.addHeader("Content-Type", "application/json");
    try response.addHeader("X-Custom-Header", "test-value");

    try testing.expectEqual(@as(usize, 2), response.headers.count());
    try testing.expectEqualStrings("application/json", response.headers.get("Content-Type").?);
    try testing.expectEqualStrings("test-value", response.headers.get("X-Custom-Header").?);

    deinit(&slot);
}

test "Response toString with small response" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;

    try response.addHeader("Content-Type", "text/plain");
    response.body = "Hello, World!";

    const response_str = try toString(response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Content-Type: text/plain\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 13\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\nHello, World!"));

    deinit(&slot);
}

test "Response toString with large response" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;

    const body_size = 5000;
    const large_body = try allocator.alloc(u8, body_size);
    defer allocator.free(large_body);
    @memset(large_body, 'A');
    response.body = large_body;

    const response_str = try toString(response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 5000\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "\r\n\r\n").? + 4 + body_size == response_str.len);

    deinit(&slot);
}

test "Response status code strings" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;

    response.status = .ok;
    const ok_str = try toString(response, allocator, true);
    defer allocator.free(ok_str);
    try testing.expect(mem.startsWith(u8, ok_str, "HTTP/1.1 200 OK\r\n"));

    response.status = .not_found;
    const not_found_str = try toString(response, allocator, true);
    defer allocator.free(not_found_str);
    try testing.expect(mem.startsWith(u8, not_found_str, "HTTP/1.1 404 Not Found\r\n"));

    response.status = @fromBackingInt(999);
    const unknown_str = try toString(response, allocator, true);
    defer allocator.free(unknown_str);
    try testing.expect(mem.startsWith(u8, unknown_str, "HTTP/1.1 999 Unknown\r\n"));

    deinit(&slot);
}

test "Response with no body" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;
    try response.addHeader("X-Empty", "true");
    response.body = null;

    const response_str = try toString(response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "X-Empty: true\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 0\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\n"));

    deinit(&slot);
}

test "Response calculateSerializedSize" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;

    try response.addHeader("Content-Type", "text/html");
    response.body = "<html></html>";

    const size = calculateSerializedSize(response, true);
    const expected_size =
        "HTTP/1.1 200 OK\r\n".len +
        "Content-Type: text/html\r\n".len +
        "Content-Length: 12\r\n".len +
        "\r\n".len +
        "<html></html>".len;

    try testing.expectEqual(expected_size, size);

    deinit(&slot);
}

test "Response without send_body keeps Content-Length but omits the body (HEAD)" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;
    defer deinit(&slot);

    response.body = "Hello, World!";

    const response_str = try toString(response, allocator, false);
    defer allocator.free(response_str);

    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 13\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Hello") == null);
}

test "Response addHeader rejects header injection" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;
    defer deinit(&slot);

    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("X-Name", "value\r\nSet-Cookie: session=evil"));
    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("X-Name\r\nSet-Cookie", "evil"));
    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("", "value"));
    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("content-length", "3"));
    try testing.expectError(Response.Error.InvalidHeader, response.setHeader("Transfer-Encoding", "chunked"));
    try testing.expectEqual(@as(usize, 0), response.headers.count());
}

test "Response setResponseError keeps the headers and drops the body" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = init(allocator);
    const response = &slot.response;
    try response.addHeader("Access-Control-Allow-Origin", "*");
    response.body = "partial";
    setResponseError(response, 404);

    const response_str = try toString(response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 404 Not Found\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Access-Control-Allow-Origin: *\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 0\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\n"));

    deinit(&slot);
}

test "Response sends every value of a repeated header" {
    var slot = init(testing.allocator);
    const response = &slot.response;
    defer deinit(&slot);

    try response.addHeader("Set-Cookie", "a=1");
    try response.addHeader("Set-Cookie", "b=2");
    const out = try toString(response, testing.allocator, true);
    defer testing.allocator.free(out);

    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 0\r\n\r\n", out);
}

test "Response cookies are sent as Set-Cookie headers" {
    var slot = init(testing.allocator);
    const response = &slot.response;
    defer deinit(&slot);

    try response.setCookie("theme", "dark", .{});
    try response.clearCookie("session", .{ .path = "/app", .secure = true });
    try testing.expectError(Response.CookieError.InvalidCookie, response.setCookie("theme", "a;b", .{}));

    const out = try toString(response, testing.allocator, true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\n" ++
        "Set-Cookie: theme=dark; Path=/; SameSite=Lax\r\n" ++
        "Set-Cookie: session=; Path=/app; Max-Age=0; Secure; SameSite=Lax\r\n" ++
        "Content-Length: 0\r\n\r\n", out);
}

test "Response fail records its message for the error, without touching the response" {
    var slot = init(testing.allocator);
    const response = &slot.response;
    defer deinit(&slot);

    try testing.expectEqual(HttpError.BadRequest, response.fail(HttpError.BadRequest, "{s} is required", .{"q"}));
    try testing.expectEqual(.ok, response.status);
    try testing.expectEqual(@as(?[]const u8, null), response.body);
    try testing.expectEqualStrings("q is required", slot.failure.?.message.?);

    reset(&slot);
    try testing.expectEqual(@as(?FailureDetail, null), slot.failure);
}

test "Response reset clears everything set by the previous request" {
    var slot = init(testing.allocator);
    const response = &slot.response;
    defer deinit(&slot);

    try response.addHeader("X-Old", "1");
    response.body = try arenaAllocator(response).dupe(u8, "old body");
    response.status = .not_found;

    reset(&slot);

    try testing.expectEqual(@as(usize, 0), response.headers.count());
    try testing.expectEqual(@as(?[]const u8, null), response.body);
    try testing.expectEqual(200, @backingInt(response.status));
}

test "Response setResponseError drops the body's Content-Type" {
    var slot = init(testing.allocator);
    defer deinit(&slot);
    const response = &slot.response;

    try response.setHeader("Content-Type", "application/json");
    try response.addHeader("X-Request-Id", "1");
    response.body = "{}";
    setResponseError(response, 500);

    const out = try toString(response, testing.allocator, true);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("HTTP/1.1 500 Internal Server Error\r\nX-Request-Id: 1\r\nContent-Length: 0\r\n\r\n", out);
    try testing.expectEqual(null, response.headers.get("Content-Type"));
}

test "Response header names are matched case-insensitively" {
    var slot = init(testing.allocator);
    defer deinit(&slot);
    const response = &slot.response;

    try response.setHeader("Content-Type", "text/plain");
    try response.setHeader("content-type", "application/json");
    try testing.expectEqual(@as(usize, 1), response.headers.count());
    try testing.expectEqualStrings("application/json", response.headers.get("CONTENT-TYPE").?);
}
