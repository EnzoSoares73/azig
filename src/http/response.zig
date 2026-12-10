const std = @import("std");
const mem = std.mem;
const Fields = @import("fields.zig").Fields;
const testing = std.testing;
const http_header = @import("header.zig");

pub const Response = struct {
    status: std.http.Status,
    headers: Fields,
    body: ?[]const u8,
    /// Freed when the response is done; a reused response keeps up to `retained_arena_bytes`.
    arena: std.heap.ArenaAllocator,
    content_type: ?[]const u8 = null,

    pub const Error = error{InvalidHeader};

    /// Returns error.InvalidHeader if the name is not a valid token or the value contains
    /// CR, LF or NUL, which would allow header injection. Repeated names are all sent
    /// (e.g. several `Set-Cookie`); use `setHeader` to replace a value.
    pub fn addHeader(self: *Response, name: []const u8, value: []const u8) !void {
        try validateHeader(name, value);
        try self.headers.append(name, value);
    }

    /// Like `addHeader`, but replaces every previous value of `name`.
    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
        try validateHeader(name, value);
        try self.headers.put(name, value);
    }

    pub fn print(self: *Response, comptime format: []const u8, args: anytype) !void {
        self.body = try std.fmt.allocPrint(arenaAllocator(self), format, args);
    }

    /// Answers with an error status and a text/plain `message`, keeping the headers set so far.
    /// Return what it returns: `return response.fail(.bad_request, "q is required");`
    pub fn fail(self: *Response, status: std.http.Status, message: []const u8) error{Responded} {
        std.debug.assert(@backingInt(status) >= 400);
        self.status = status;
        self.content_type = "text/plain";
        self.body = message;
        return error.Responded;
    }
};

/// The request's arena, freed once the response has been sent. Handlers take it as a
/// `std.mem.Allocator` parameter.
pub fn arenaAllocator(self: *Response) mem.Allocator {
    return self.arena.allocator();
}

const retained_arena_bytes = 64 * 1024;

pub fn init(allocator: mem.Allocator) Response {
    return Response{
        .body = null,
        .headers = Fields.init(allocator),
        .status = .ok,
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
}

/// Prepares the response for the next request, keeping some of its memory.
pub fn reset(self: *Response) void {
    self.headers.reset();
    _ = self.arena.reset(.{ .retain_with_limit = retained_arena_bytes });
    self.body = null;
    self.status = .ok;
    self.content_type = null;
}

pub fn deinit(self: *Response) void {
    self.headers.deinit();
    self.arena.deinit();
    self.* = undefined;
}

fn validateHeader(name: []const u8, value: []const u8) Response.Error!void {
    if (!http_header.isValidName(name) or !http_header.isValidValue(value)) {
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

    const size = try calculateSerializedSize(self, send_body);
    try out.ensureTotalCapacity(allocator, size);

    var writer = std.Io.Writer.fixed(out.allocatedSlice()[0..size]);
    try writeToStream(self, &writer, send_body);
    std.debug.assert(writer.end == size);

    out.items.len = size;
}

fn calculateSerializedSize(self: *Response, send_body: bool) !usize {
    var size: usize = 0;

    const status_text = reasonPhrase(self.status);
    size += "HTTP/1.1 ".len;
    size += std.fmt.count("{d}", .{@backingInt(self.status)});
    size += " ".len;
    size += status_text.len;
    size += "\r\n".len;

    for (self.headers.items()) |field| {
        // Checked here too, since handlers can also write to the headers directly.
        try validateHeader(field.name, field.value);
        size += field.name.len;
        size += ": ".len;
        size += field.value.len;
        size += "\r\n".len;
    }

    if (implicitContentType(self)) |ct| {
        if (!http_header.isValidValue(ct)) return Response.Error.InvalidHeader;
        size += "Content-Type: ".len + ct.len + "\r\n".len;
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

    for (self.headers.items()) |field| {
        try writer.print("{s}: {s}\r\n", .{ field.name, field.value });
    }

    if (implicitContentType(self)) |ct| try writer.print("Content-Type: {s}\r\n", .{ct});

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

/// Should be sent when there is a body and no explicit header.
fn implicitContentType(self: *const Response) ?[]const u8 {
    const ct = self.content_type orelse return null;
    if (self.body == null) return null;
    for (self.headers.items()) |field| {
        if (std.ascii.eqlIgnoreCase(field.name, "Content-Type")) return null;
    }
    return ct;
}

pub fn setResponseError(self: *Response, code: u16) void {
    self.body = null;
    self.status = @fromBackingInt(@as(u10, @intCast(code)));
}

test "Response initialization and cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);

    try testing.expectEqual(200, @backingInt(response.status));
    try testing.expectEqual(@as(?[]const u8, null), response.body);
    try testing.expectEqual(@as(usize, 0), response.headers.count());

    deinit(&response);
}

test "Response addHeader" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);

    try response.addHeader("Content-Type", "application/json");
    try response.addHeader("X-Custom-Header", "test-value");

    try testing.expectEqual(@as(usize, 2), response.headers.count());
    try testing.expectEqualStrings("application/json", response.headers.get("Content-Type").?);
    try testing.expectEqualStrings("test-value", response.headers.get("X-Custom-Header").?);

    deinit(&response);
}

test "Response toString with small response" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);

    try response.addHeader("Content-Type", "text/plain");
    response.body = "Hello, World!";

    const response_str = try toString(&response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Content-Type: text/plain\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 13\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\nHello, World!"));

    deinit(&response);
}

test "Response toString with large response" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);

    const body_size = 5000;
    const large_body = try allocator.alloc(u8, body_size);
    defer allocator.free(large_body);
    @memset(large_body, 'A');
    response.body = large_body;

    const response_str = try toString(&response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 5000\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "\r\n\r\n").? + 4 + body_size == response_str.len);

    deinit(&response);
}

test "Response status code strings" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);

    response.status = .ok;
    const ok_str = try toString(&response, allocator, true);
    defer allocator.free(ok_str);
    try testing.expect(mem.startsWith(u8, ok_str, "HTTP/1.1 200 OK\r\n"));

    response.status = .not_found;
    const not_found_str = try toString(&response, allocator, true);
    defer allocator.free(not_found_str);
    try testing.expect(mem.startsWith(u8, not_found_str, "HTTP/1.1 404 Not Found\r\n"));

    response.status = @fromBackingInt(999);
    const unknown_str = try toString(&response, allocator, true);
    defer allocator.free(unknown_str);
    try testing.expect(mem.startsWith(u8, unknown_str, "HTTP/1.1 999 Unknown\r\n"));

    deinit(&response);
}

test "Response with no body" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);
    try response.addHeader("X-Empty", "true");
    response.body = null;

    const response_str = try toString(&response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "X-Empty: true\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 0\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\n"));

    deinit(&response);
}

test "Response calculateSerializedSize" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);

    try response.addHeader("Content-Type", "text/html");
    response.body = "<html></html>";

    const size = try calculateSerializedSize(&response, true);
    const expected_size =
        "HTTP/1.1 200 OK\r\n".len +
        "Content-Type: text/html\r\n".len +
        "Content-Length: 12\r\n".len +
        "\r\n".len +
        "<html></html>".len;

    try testing.expectEqual(expected_size, size);

    deinit(&response);
}

test "Response without send_body keeps Content-Length but omits the body (HEAD)" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);
    defer deinit(&response);

    response.body = "Hello, World!";

    const response_str = try toString(&response, allocator, false);
    defer allocator.free(response_str);

    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 13\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Hello") == null);
}

test "Response addHeader rejects header injection" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);
    defer deinit(&response);

    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("X-Name", "value\r\nSet-Cookie: session=evil"));
    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("X-Name\r\nSet-Cookie", "evil"));
    try testing.expectError(Response.Error.InvalidHeader, response.addHeader("", "value"));
    try testing.expectEqual(@as(usize, 0), response.headers.count());
}

test "Response toString rejects invalid headers written to the map directly" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);
    defer deinit(&response);

    try response.headers.put("X-Name", "value\r\n\r\ninjected body");
    try testing.expectError(Response.Error.InvalidHeader, toString(&response, allocator, true));
}

test "Response setResponseError keeps the headers and drops the body" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);
    try response.addHeader("Access-Control-Allow-Origin", "*");
    response.body = "partial";
    setResponseError(&response, 404);

    const response_str = try toString(&response, allocator, true);
    defer allocator.free(response_str);

    try testing.expect(mem.startsWith(u8, response_str, "HTTP/1.1 404 Not Found\r\n"));
    try testing.expect(mem.indexOf(u8, response_str, "Access-Control-Allow-Origin: *\r\n") != null);
    try testing.expect(mem.indexOf(u8, response_str, "Content-Length: 0\r\n") != null);
    try testing.expect(mem.endsWith(u8, response_str, "\r\n\r\n"));

    deinit(&response);
}

test "Response sends every value of a repeated header" {
    var response = init(testing.allocator);
    defer deinit(&response);

    try response.addHeader("Set-Cookie", "a=1");
    try response.addHeader("Set-Cookie", "b=2");
    const out = try toString(&response, testing.allocator, true);
    defer testing.allocator.free(out);

    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 0\r\n\r\n", out);
}

test "Response fail sets a text error body and keeps the headers" {
    var response = init(testing.allocator);
    defer deinit(&response);

    try response.addHeader("X-Request-Id", "1");
    try testing.expectEqual(error.Responded, response.fail(.bad_request, "q is required"));
    try testing.expectEqual(.bad_request, response.status);
    try testing.expectEqualStrings("text/plain", response.content_type.?);
    try testing.expectEqualStrings("q is required", response.body.?);
    try testing.expectEqualStrings("1", response.headers.get("X-Request-Id").?);
}

test "Response reset clears everything set by the previous request" {
    var response = init(testing.allocator);
    defer deinit(&response);

    try response.addHeader("X-Old", "1");
    response.body = try arenaAllocator(&response).dupe(u8, "old body");
    response.status = .not_found;

    reset(&response);

    try testing.expectEqual(@as(usize, 0), response.headers.count());
    try testing.expectEqual(@as(?[]const u8, null), response.body);
    try testing.expectEqual(200, @backingInt(response.status));
}

test "Response content_type is sent only with a body and without an explicit header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var response = init(allocator);
    response.content_type = "application/json";

    var out = try toString(&response, allocator, true);
    try testing.expect(mem.indexOf(u8, out, "Content-Type") == null);

    response.body = "{}";
    out = try toString(&response, allocator, true);
    try testing.expect(mem.indexOf(u8, out, "Content-Type: application/json\r\n") != null);
    try testing.expect(mem.endsWith(u8, out, "\r\n\r\n{}"));

    try response.addHeader("content-type", "text/plain");
    out = try toString(&response, allocator, true);
    // Header names are case-insensitive: the explicit one replaces content_type.
    try testing.expect(mem.indexOf(u8, out, "content-type: text/plain\r\n") != null);
    try testing.expect(mem.indexOf(u8, out, "application/json") == null);

    reset(&response);
    try testing.expectEqual(@as(?[]const u8, null), response.content_type);
}
