//! The opening handshake (RFC 6455 section 4.2).

const std = @import("std");
const mem = std.mem;
const http_request = @import("../http/request.zig");
const Request = http_request.Request;
const http_response = @import("../http/response.zig");
const Response = http_response.Response;
const HttpError = @import("../http/http_error.zig").HttpError;
const fields = @import("../http/fields.zig");

pub const Options = struct {
    /// Null allows only the request's own host, `"*"` any. Requests without an `Origin` pass.
    origins: ?[]const []const u8 = null,
    /// A client silent for two of these is disconnected. `.max` for no pings.
    ping_interval: std.Io.Duration = .fromSeconds(30),
    /// How long a client may go without reading what it is sent.
    send_timeout: std.Io.Duration = .fromSeconds(15),
    /// Bytes. A client this far behind on published messages is disconnected.
    max_backlog: usize = 1024 * 1024,
};

const accept_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub fn check(request: *const Request, response: *Response, origins: ?[]const []const u8) !void {
    const headers = request.headers;
    if (request.method != .GET or
        !hasToken(headers.getAll("Upgrade"), "websocket", std.ascii.eqlIgnoreCase) or
        !hasToken(headers.getAll("Connection"), "upgrade", std.ascii.eqlIgnoreCase))
    {
        try setUpgradeHeaders(response);
        return response.fail(HttpError.UpgradeRequired, "this route only accepts WebSocket connections", .{});
    }
    if (!mem.eql(u8, headers.get("Sec-WebSocket-Version") orelse "", "13")) {
        try setUpgradeHeaders(response);
        try response.setHeader("Sec-WebSocket-Version", "13");
        return response.fail(HttpError.UpgradeRequired, "Sec-WebSocket-Version must be 13", .{});
    }
    if (!isValidKey(headers.get("Sec-WebSocket-Key") orelse ""))
        return response.fail(HttpError.BadRequest, "Sec-WebSocket-Key must be 16 bytes in base64", .{});
    if (request.body != null) return response.fail(HttpError.BadRequest, "a WebSocket handshake has no body", .{});
    if (headers.get("Origin")) |origin| {
        if (!isAllowedOrigin(origin, headers.get("Host") orelse "", origins))
            return response.fail(HttpError.Forbidden, "this origin is not allowed", .{});
    }
}

pub fn selectProtocol(request: *const Request, protocols: []const []const u8) ?[]const u8 {
    for (protocols) |protocol| {
        if (hasToken(request.headers.getAll("Sec-WebSocket-Protocol"), protocol, fields.exact)) return protocol;
    }
    return null;
}

/// `request` must have passed `check`.
pub fn accept(request: *const Request, response: *Response, protocol: ?[]const u8) !void {
    const arena = http_response.arenaAllocator(response);
    var sha1: std.crypto.hash.Sha1 = .init(.{});
    sha1.update(request.headers.get("Sec-WebSocket-Key").?);
    sha1.update(accept_guid);
    const digest = sha1.finalResult();
    const encoder = std.base64.standard.Encoder;
    const key = try arena.alloc(u8, encoder.calcSize(digest.len));

    response.status = .switching_protocols;
    try setUpgradeHeaders(response);
    try response.setHeader("Sec-WebSocket-Accept", encoder.encode(key, &digest));
    if (protocol) |name| try response.setHeader("Sec-WebSocket-Protocol", name);
}

fn setUpgradeHeaders(response: *Response) !void {
    try response.setHeader("Upgrade", "websocket");
    try response.setHeader("Connection", "Upgrade");
}

fn hasToken(values: fields.ValueIterator, token: []const u8, eql: fields.Eql) bool {
    var it = values;
    while (it.next()) |list| {
        var tokens = mem.tokenizeAny(u8, list, ", \t");
        while (tokens.next()) |t| if (eql(t, token)) return true;
    }
    return false;
}

fn isValidKey(key: []const u8) bool {
    const decoder = std.base64.standard.Decoder;
    var nonce: [16]u8 = undefined;
    const len = decoder.calcSizeForSlice(key) catch return false;
    if (len != nonce.len) return false;
    decoder.decode(&nonce, key) catch return false;
    return true;
}

fn isAllowedOrigin(origin: []const u8, host: []const u8, origins: ?[]const []const u8) bool {
    if (origins) |allowed| {
        for (allowed) |o| if (mem.eql(u8, o, "*") or std.ascii.eqlIgnoreCase(o, origin)) return true;
        return false;
    }
    const scheme_end = mem.find(u8, origin, "://") orelse return false;
    return std.ascii.eqlIgnoreCase(origin[scheme_end + 3 ..], host);
}

const testing = std.testing;

const TestExchange = struct {
    request: http_request.Slot,
    response: http_response.Slot,
    raw: []u8,

    const valid_headers = "Upgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";

    fn init(self: *TestExchange, headers: []const u8) !void {
        self.raw = try std.fmt.allocPrint(testing.allocator, "GET /chat HTTP/1.1\r\nHost: example.com:8080\r\n{s}\r\n", .{headers});
        self.request = http_request.init(testing.allocator);
        self.response = http_response.init(testing.allocator);
        try http_request.parseRequest(&self.request.request, self.raw);
    }

    fn deinit(self: *TestExchange) void {
        http_request.deinit(&self.request);
        http_response.deinit(&self.response);
        testing.allocator.free(self.raw);
    }
};

fn expectCheck(expected: ?anyerror, headers: []const u8, origins: ?[]const []const u8) !void {
    var exchange: TestExchange = undefined;
    try exchange.init(headers);
    defer exchange.deinit();
    const result: ?anyerror = if (check(&exchange.request.request, &exchange.response.response, origins)) |_| null else |err| err;
    try testing.expectEqual(expected, result);
}

test "the handshake of RFC 6455 section 1.3 is accepted" {
    var exchange: TestExchange = undefined;
    try exchange.init(TestExchange.valid_headers ++ "Sec-WebSocket-Protocol: chat, superchat\r\n");
    defer exchange.deinit();
    const request = &exchange.request.request;
    const response = &exchange.response.response;

    try check(request, response, null);
    try testing.expectEqualStrings("superchat", selectProtocol(request, &.{ "other", "superchat", "chat" }).?);
    try testing.expectEqual(null, selectProtocol(request, &.{"super"}));
    try accept(request, response, "chat");
    try testing.expectEqual(.switching_protocols, response.status);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", response.headers.get("Sec-WebSocket-Accept").?);
    try testing.expectEqualStrings("chat", response.headers.get("Sec-WebSocket-Protocol").?);
}

test "incomplete handshakes are refused" {
    const upgrade = "Upgrade: websocket\r\nConnection: Upgrade\r\n";
    try expectCheck(error.UpgradeRequired, "", null);
    try expectCheck(error.UpgradeRequired, "Upgrade: h2c\r\nConnection: Upgrade\r\n", null);
    try expectCheck(error.UpgradeRequired, "Upgrade: websocket\r\n", null);
    try expectCheck(error.UpgradeRequired, upgrade ++ "Sec-WebSocket-Version: 8\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n", null);
    try expectCheck(error.BadRequest, upgrade ++ "Sec-WebSocket-Version: 13\r\n", null);
    try expectCheck(error.BadRequest, upgrade ++ "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: c2hvcnQ=\r\n", null);
    try expectCheck(error.BadRequest, upgrade ++ "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ????????????????????????\r\n", null);
}

test "only the request's host is an allowed origin by default" {
    const valid = TestExchange.valid_headers;
    try expectCheck(null, valid ++ "Origin: https://Example.com:8080\r\n", null);
    try expectCheck(error.Forbidden, valid ++ "Origin: https://example.com\r\n", null);
    try expectCheck(error.Forbidden, valid ++ "Origin: https://evil.com\r\n", null);
    try expectCheck(error.Forbidden, valid ++ "Origin: null\r\n", null);
    try expectCheck(null, valid ++ "Origin: https://app.com\r\n", &.{ "https://other.com", "https://app.com" });
    try expectCheck(error.Forbidden, valid ++ "Origin: https://example.com:8080\r\n", &.{"https://app.com"});
    try expectCheck(null, valid ++ "Origin: null\r\n", &.{"*"});
}
