const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;
const Fields = @import("fields.zig").Fields;
const ValueIterator = @import("fields.zig").ValueIterator;
const testing = std.testing;
const supported_versions = @import("../constants.zig").supported_versions;
const HttpError = @import("http_error.zig").HttpError;
const http_header = @import("header.zig");
const Params = @import("../router.zig").Params;

/// An address unique to `T`, to check `Request.input` casts at runtime.
pub fn typeId(comptime T: type) *const anyopaque {
    return &struct {
        const Of = T;
        var id: u8 = 0;
    }.id;
}

pub fn GenericRequest(comptime RequestContext: type) type {
    return struct {
        method: []const u8,
        path: []const u8,
        version: []const u8,
        headers: Fields,
        query_params: Fields,
        path_params: Params,
        body: ?[]const u8,
        context: RequestContext,
        /// The body's media type without parameters, set when the route has `consumes`.
        content_type: ?[]const u8 = null,
        /// Set by the `validate` middleware for the rest of the chain. Read it with `getInput`.
        input: ?*const anyopaque = null,
        input_type: ?*const anyopaque = null,

        const Self = @This();

        pub fn init(allocator: mem.Allocator) Self {
            return Self{
                .body = null,
                .headers = Fields.init(allocator),
                .query_params = Fields.init(allocator),
                .path_params = .{},
                .method = undefined,
                .path = undefined,
                .version = undefined,
                .context = undefined,
            };
        }

        pub fn reset(self: *Self) void {
            self.headers.reset();
            self.query_params.reset();
            self.body = null;
            self.content_type = null;
            self.input = null;
            self.input_type = null;
            self.path_params = .{};
            self.method = undefined;
            self.path = undefined;
            self.version = undefined;
            self.context = undefined;
        }

        pub fn deinit(self: *Self) void {
            self.headers.deinit();
            self.query_params.deinit();
            self.* = undefined;
        }

        /// The first value of a header. `name` must be canonical (`Content-Length`, not
        /// `content-length`): the parser stores names that way.
        pub fn getHeader(self: *const Self, name: []const u8) ?[]const u8 {
            return self.headers.get(name);
        }

        /// Every value of a header, in order. `name` must be canonical, as in `getHeader`.
        pub fn getHeaders(self: *const Self, name: []const u8) ValueIterator {
            return self.headers.getAll(name);
        }

        /// What a `validate` middleware earlier in the chain parsed.
        pub fn getInput(self: *const Self, comptime T: type) *const T {
            return self.maybeInput(T) orelse @panic("the request has no input of type " ++ @typeName(T));
        }

        pub fn maybeInput(self: *const Self, comptime T: type) ?*const T {
            if (self.input_type != typeId(T)) return null;
            return @ptrCast(@alignCast(self.input.?));
        }

        /// Decodes a chunked body in place. `self.body` must hold exactly one complete chunked
        /// message (as delimited by `bodyLength`); anything after the last chunk is an error.
        pub fn parseChunkedBody(self: *Self) !void {
            const body = self.body orelse return;
            const out = @constCast(body);

            var pos: usize = 0;
            var cursor: usize = 0;
            while (true) {
                const chunk = (try nextChunk(body, pos)) orelse return HttpError.BadRequest;
                if (chunk.len == 0) {
                    if (chunk.next != body.len) {
                        return HttpError.BadRequest;
                    }
                    break;
                }

                // cursor <= chunk.start, so the copy never overwrites framing that is still unread.
                std.mem.copyForwards(u8, out[cursor..], body[chunk.start..][0..chunk.len]);
                cursor += chunk.len;
                pos = chunk.next;
            }
            self.body = body[0..cursor];
        }

        /// Returns how many of the bytes following the request head belong to this request's
        /// body (for a chunked body, including its framing), or null if `data` does not hold the
        /// whole body yet. Bytes after that belong to the next (pipelined) request.
        pub fn bodyLength(self: *Self, data: []const u8) !?usize {
            const content_length_header = self.getHeader("Content-Length");
            const transfer_encoding_header = self.getHeader("Transfer-Encoding");

            if (transfer_encoding_header) |transfer_encoding| {
                // A request must not have both (RFC 9112 §6.3); accepting it enables request smuggling.
                if (content_length_header != null) {
                    return HttpError.BadRequest;
                }
                if (!ascii.eqlIgnoreCase(transfer_encoding, "chunked")) {
                    return HttpError.BadRequest;
                }

                var pos: usize = 0;
                while (try nextChunk(data, pos)) |chunk| {
                    if (chunk.len == 0) {
                        return chunk.next;
                    }
                    pos = chunk.next;
                }
                return null;
            }

            if (content_length_header) |header| {
                if (header.len == 0) return HttpError.BadRequest;
                for (header) |c| {
                    if (!ascii.isDigit(c)) return HttpError.BadRequest;
                }
                const content_length = std.fmt.parseInt(usize, header, 10) catch return HttpError.BadRequest;
                return if (data.len >= content_length) content_length else null;
            }

            // Without Content-Length or Transfer-Encoding a request has no body.
            return 0;
        }

        const Chunk = struct {
            /// Offset of the chunk data.
            start: usize,
            /// Length of the chunk data; 0 for the last chunk.
            len: usize,
            /// Offset right after this chunk. For the last chunk, the end of the message
            /// (after the trailer section, which is ignored).
            next: usize,
        };

        /// Parses the chunk starting at `pos`. Returns null if `data` doesn't hold all of it yet.
        fn nextChunk(data: []const u8, pos: usize) !?Chunk {
            const line_end = mem.indexOfPos(u8, data, pos, "\r\n") orelse return null;

            var size_str = data[pos..line_end];
            // Chunk extensions (";name=value") are allowed and ignored.
            if (mem.indexOfScalar(u8, size_str, ';')) |extension_start| {
                size_str = mem.trim(u8, size_str[0..extension_start], " \t");
            }
            if (size_str.len == 0) return error.InvalidCharacter;
            // std.fmt.parseInt also accepts signs and underscores, which are not valid here.
            for (size_str) |c| {
                if (!ascii.isHex(c)) return error.InvalidCharacter;
            }
            const size = try std.fmt.parseInt(usize, size_str, 16);

            const start = line_end + 2;

            if (size == 0) {
                // Last chunk: an optional trailer section, then an empty line.
                if (data.len < start + 2) return null;
                if (mem.eql(u8, data[start .. start + 2], "\r\n")) {
                    return .{ .start = start, .len = 0, .next = start + 2 };
                }
                const trailer_end = mem.indexOfPos(u8, data, start, "\r\n\r\n") orelse return null;
                return .{ .start = start, .len = 0, .next = trailer_end + 4 };
            }

            // Written to avoid overflowing on huge chunk sizes.
            const available = data.len - start;
            if (size > available or available - size < 2) return null;
            if (!mem.eql(u8, data[start + size ..][0..2], "\r\n")) {
                return HttpError.BadRequest;
            }
            return .{ .start = start, .len = size, .next = start + size + 2 };
        }

        /// Returns the length of the request head (request line + headers + the empty line),
        /// or null if the head is not complete yet.
        pub fn headLength(data: []const u8) ?usize {
            var pos: usize = 3;
            while (mem.indexOfScalarPos(u8, data, pos, '\n')) |lf| {
                if (data[lf - 1] == '\r' and data[lf - 2] == '\n' and data[lf - 3] == '\r') {
                    return lf + 1;
                }
                pos = lf + 1;
            }
            return null;
        }

        fn isValidMethod(method: []const u8, allowed_methods: []const []const u8) bool {
            for (allowed_methods) |allowed_method| {
                if (std.mem.eql(u8, method, allowed_method)) {
                    return true;
                }
            }
            return false;
        }

        pub fn parseRequest(self: *Self, request_raw: []u8, allowed_methods: []const []const u8) !void {
            const headers_start = try self.parseRequestLine(request_raw, allowed_methods);
            const body_start = try self.parseHeaders(request_raw, headers_start);
            if (body_start < request_raw.len) {
                self.body = request_raw[body_start..];
            }
        }

        /// Returns the offset of the first header line.
        fn parseRequestLine(self: *Self, request_raw: []u8, allowed_methods: []const []const u8) !usize {
            const method_end = mem.indexOfScalar(u8, request_raw, ' ') orelse return HttpError.BadRequest;
            self.method = request_raw[0..method_end];
            if (!isValidMethod(self.method, allowed_methods)) {
                return HttpError.MethodNotAllowed;
            }

            const path_start = method_end + 1;
            const path_end = mem.indexOfScalarPos(u8, request_raw, path_start, ' ') orelse return HttpError.BadRequest;
            try self.parseTarget(request_raw[path_start..path_end]);

            const version_start = path_end + 1;
            const version_end = mem.indexOfScalarPos(u8, request_raw, version_start, '\r') orelse return HttpError.BadRequest;
            self.version = request_raw[version_start..version_end];
            for (supported_versions) |supported_version| {
                if (mem.eql(u8, self.version, supported_version)) break;
            } else {
                return HttpError.HttpVersionNotSupported;
            }
            return version_end + 2;
        }

        /// Splits the request target into the path and the query parameters, percent-decoding
        /// both in place.
        fn parseTarget(self: *Self, target: []u8) !void {
            const query_start = mem.indexOfScalar(u8, target, '?') orelse target.len;
            self.path = try percentDecode(target[0..query_start], .path);
            if (query_start == target.len) return;

            var query_iter = mem.splitScalar(u8, target[query_start + 1 ..], '&');
            while (query_iter.next()) |param_const| {
                const param = @constCast(param_const);
                if (mem.indexOfScalar(u8, param, '=')) |equals_pos| {
                    try self.query_params.append(
                        try percentDecode(param[0..equals_pos], .query),
                        try percentDecode(param[equals_pos + 1 ..], .query),
                    );
                } else if (param.len > 0) {
                    try self.query_params.append(try percentDecode(param, .query), "");
                }
            }
        }

        fn percentDecode(buf: []u8, comptime part: enum { path, query }) HttpError![]u8 {
            var w: usize = 0;
            var r: usize = 0;
            while (r < buf.len) : (w += 1) {
                switch (buf[r]) {
                    '%' => {
                        if (r + 2 >= buf.len) return HttpError.BadRequest;
                        const hi = std.fmt.charToDigit(buf[r + 1], 16) catch return HttpError.BadRequest;
                        const lo = std.fmt.charToDigit(buf[r + 2], 16) catch return HttpError.BadRequest;
                        buf[w] = hi << 4 | lo;
                        if (part == .path and buf[w] == '/') return HttpError.BadRequest;
                        r += 3;
                    },
                    '+' => {
                        buf[w] = if (part == .query) ' ' else '+';
                        r += 1;
                    },
                    else => |c| {
                        buf[w] = c;
                        r += 1;
                    },
                }
            }
            return buf[0..w];
        }

        /// Parses the header lines from `start` up to the empty line; returns the offset after it.
        fn parseHeaders(self: *Self, request_raw: []u8, start: usize) !usize {
            var i = start;
            var has_host_header = false;
            while (i < request_raw.len) {
                if (i + 1 < request_raw.len and request_raw[i] == '\r' and request_raw[i + 1] == '\n') {
                    i += 2;
                    break;
                }

                const line_end = mem.indexOfScalarPos(u8, request_raw, i, '\r') orelse return HttpError.BadRequest;
                if (line_end + 1 >= request_raw.len or request_raw[line_end + 1] != '\n') {
                    return HttpError.BadRequest;
                }
                const colon_pos = mem.indexOfScalar(u8, request_raw[i..line_end], ':') orelse return HttpError.BadRequest;

                // No trimming of the name: whitespace before the colon must be rejected
                // (RFC 9112 §5.1), otherwise proxies and this server may disagree on the headers.
                const key = request_raw[i .. i + colon_pos];
                if (!http_header.isValidName(key)) {
                    return HttpError.BadRequest;
                }
                const value = mem.trim(u8, request_raw[i + colon_pos + 1 .. line_end], " \t");

                capitalizeHeaderName(key);

                // These decide how the request is routed and framed, so a repeated value is
                // ambiguous (and a request smuggling vector).
                if (isSingletonHeader(key) and self.headers.get(key) != null) {
                    return HttpError.BadRequest;
                }
                try self.headers.append(key, value);

                if (mem.eql(u8, key, "Host")) {
                    has_host_header = isValidHost(value);
                }

                i = line_end + 2;
            }

            if (!has_host_header) {
                return HttpError.BadRequest;
            }
            return i;
        }

        fn isSingletonHeader(name: []const u8) bool {
            return std.mem.eql(u8, name, "Host") or
                std.mem.eql(u8, name, "Content-Length") or
                std.mem.eql(u8, name, "Transfer-Encoding");
        }

        fn capitalizeHeaderName(name: []u8) void {
            var capitalize = true;
            for (name) |*c| {
                if (capitalize and ascii.isAlphabetic(c.*)) {
                    c.* = ascii.toUpper(c.*);
                    capitalize = false;
                } else {
                    c.* = ascii.toLower(c.*);
                    capitalize = (c.* == '-');
                }
            }
        }

        fn isValidHost(host: []const u8) bool {
            if (std.Io.net.IpAddress.parseLiteral(host)) |_| {
                return true;
            } else |_| {
                var iterator = std.mem.splitScalar(u8, host, ':');
                if (iterator.next()) |hostname| {
                    if (!isValidDomain(hostname)) return false;
                    if (iterator.next()) |port| {
                        return isValidPort(port);
                    }
                    return true;
                }
                return false;
            }
        }

        fn isValidPort(port: []const u8) bool {
            if (port.len == 0) return false;
            const p = std.fmt.parseInt(u16, port, 10) catch return false;
            return p > 0;
        }

        fn isValidDomain(domain: []const u8) bool {
            if (domain.len == 0 or domain.len > 253) {
                return false;
            }

            var labels = std.mem.splitScalar(u8, domain, '.');
            var label_count: usize = 0;

            while (labels.next()) |label| {
                label_count += 1;

                if (label.len == 0 or label.len > 63) {
                    return false;
                }

                if (label[0] == '-' or label[label.len - 1] == '-') {
                    return false;
                }

                for (label) |c| {
                    if (!ascii.isAlphanumeric(c) and c != '-') {
                        return false;
                    }
                }
            }

            return label_count > 0;
        }

        pub fn isKeepAlive(self: *Self) bool {
            const connection_header = self.getHeader("Connection");

            if (connection_header) |header| {
                if (!std.ascii.eqlIgnoreCase(header, "keep-alive")) {
                    return false;
                }
            }

            return true;
        }
    };
}

const test_allowed_methods: *const [6][]const u8 = &.{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD" };

test "Request initialization and cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    try testing.expect(request.body == null);

    request.deinit();
}

test "parse simple GET request" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    const request_raw: []const u8 =
        "GET /index.html HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "User-Agent: test-agent\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectEqualStrings("GET", request.method);
    try testing.expectEqualStrings("/index.html", request.path);
    try testing.expectEqualStrings("HTTP/1.1", request.version);
    try testing.expectEqual(@as(?[]const u8, null), request.body);

    try testing.expectEqualStrings("example.com", request.getHeader("Host").?);
    try testing.expectEqualStrings("test-agent", request.getHeader("User-Agent").?);

    request.deinit();
}

test "parse POST request with body" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 18\r\n" ++
        "\r\n" ++
        "{\"key\": \"value\"}";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectEqualStrings("POST", request.method);
    try testing.expectEqualStrings("/submit", request.path);
    try testing.expectEqualStrings("HTTP/1.1", request.version);
    try testing.expectEqualStrings("{\"key\": \"value\"}", request.body.?);

    try testing.expectEqualStrings("application/json", request.getHeader("Content-Type").?);
    try testing.expectEqualStrings("18", request.getHeader("Content-Length").?);

    request.deinit();
}

test "header name capitalization" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "content-type: text/html\r\n" ++
        "user-AGENT: test-agent\r\n" ++
        "x-custom-header: value\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expect(request.getHeader("Content-Type") != null);
    try testing.expect(request.getHeader("User-Agent") != null);
    try testing.expect(request.getHeader("X-Custom-Header") != null);

    request.deinit();
}

test "invalid request format" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    try testing.expectError(HttpError.BadRequest, request.parseRequest(try allocator.dupe(u8, "GET HTTP/1.1\r\n\r\n"), test_allowed_methods));

    try testing.expectError(HttpError.HttpVersionNotSupported, request.parseRequest(try allocator.dupe(u8, "GET /path HTTP/1\r\n\r\n"), test_allowed_methods));

    try testing.expectError(HttpError.BadRequest, request.parseRequest(try allocator.dupe(u8, "GET /path HTTP/1.1\r\ninvalidheader\r\n\r\n"), test_allowed_methods));

    request.deinit();
}

test "request with multiple headers" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Accept: text/html\r\n" ++
        "Accept-Language: en-US\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectEqual(@as(usize, 4), request.headers.count());
    try testing.expectEqualStrings("example.com", request.getHeader("Host").?);
    try testing.expectEqualStrings("text/html", request.getHeader("Accept").?);
    try testing.expectEqualStrings("en-US", request.getHeader("Accept-Language").?);
    try testing.expectEqualStrings("keep-alive", request.getHeader("Connection").?);

    request.deinit();
}

test "request with empty headers" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "Empty-Header: \r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectEqual(@as(usize, 2), request.headers.count());
    try testing.expectEqualStrings("", request.getHeader("Empty-Header").?);

    request.deinit();
}

test "request with query parameters" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);

    const request_raw =
        "GET /path?param1=value1&param2=value2&flag HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectEqualStrings("/path", request.path);

    try testing.expectEqual(@as(usize, 3), request.query_params.count());
    try testing.expectEqualStrings("value1", request.query_params.get("param1").?);
    try testing.expectEqualStrings("value2", request.query_params.get("param2").?);
    try testing.expectEqualStrings("", request.query_params.get("flag").?);

    request.deinit();
}

fn parseTargetForTest(request: *GenericRequest(void), buf: []u8, comptime target: []const u8) !void {
    const raw = "GET " ++ target ++ " HTTP/1.1\r\nHost: example.com\r\n\r\n";
    @memcpy(buf[0..raw.len], raw);
    try request.parseRequest(buf[0..raw.len], test_allowed_methods);
}

test "path and query parameters are percent-decoded" {
    var request = GenericRequest(void).init(testing.allocator);
    defer request.deinit();

    const raw = try testing.allocator.dupe(u8, "GET /caf%C3%A9/a+b%20c?na%6De=John+Doe%21&a%26b=1%3D2&%3F HTTP/1.1\r\nHost: example.com\r\n\r\n");
    defer testing.allocator.free(raw);
    try request.parseRequest(raw, test_allowed_methods);

    try testing.expectEqualStrings("/café/a+b c", request.path);
    try testing.expectEqual(@as(usize, 3), request.query_params.count());
    try testing.expectEqualStrings("John Doe!", request.query_params.get("name").?);
    try testing.expectEqualStrings("1=2", request.query_params.get("a&b").?);
    try testing.expectEqualStrings("", request.query_params.get("?").?);
}

test "malformed percent-encoding is rejected" {
    inline for (.{ "/a%zz", "/a%4", "/a%", "/?q=%G1", "/?q=1%", "/?%=1" }) |target| {
        var request = GenericRequest(void).init(testing.allocator);
        defer request.deinit();
        var buf: [128]u8 = undefined;
        try testing.expectError(HttpError.BadRequest, parseTargetForTest(&request, &buf, target));
    }
}

test "an encoded slash in the path is rejected, but not in the query" {
    var request = GenericRequest(void).init(testing.allocator);
    defer request.deinit();
    var buf: [128]u8 = undefined;
    try testing.expectError(HttpError.BadRequest, parseTargetForTest(&request, &buf, "/files/a%2Fb"));
    try testing.expectError(HttpError.BadRequest, parseTargetForTest(&request, &buf, "/files/a%2fb"));

    var ok = GenericRequest(void).init(testing.allocator);
    defer ok.deinit();
    try parseTargetForTest(&ok, &buf, "/files?p=a%2Fb");
    try testing.expectEqualStrings("a/b", ok.query_params.get("p").?);
}

test "test basic chunked body parsing" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "7\r\n" ++
        "Mozilla\r\n" ++
        "9\r\n" ++
        "Developer\r\n" ++
        "7\r\n" ++
        "Network\r\n" ++
        "0\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try request.parseChunkedBody();

    try testing.expectEqualStrings("MozillaDeveloperNetwork", request.body.?);
}

test "test with empty chunk in the middle" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "5\r\n" ++
        "Hello\r\n" ++
        "0\r\n" ++
        "\r\n" ++
        "5\r\n" ++
        "World\r\n" ++
        "0\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectError(HttpError.BadRequest, request.parseChunkedBody());
}

test "test with decimal chunk size" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "A\r\n" ++
        "0123456789\r\n" ++
        "0\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try request.parseChunkedBody();

    try testing.expectEqualStrings("0123456789", request.body.?);
}

test "test with missing terminating chunk" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "5\r\n" ++
        "Hello\r\n" ++
        "5\r\n" ++
        "World\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectError(HttpError.BadRequest, request.parseChunkedBody());
}

test "test with invalid chunk size" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "XYZ\r\n" ++
        "Hello\r\n" ++
        "0\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectError(error.InvalidCharacter, request.parseChunkedBody());
}

test "test with chunk size too large (would go beyond end of body)" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "50\r\n" ++
        "Hello\r\n" ++
        "0\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectError(HttpError.BadRequest, request.parseChunkedBody());
}

test "test with missing CRLF after chunk data" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "5\r\n" ++
        "Hello" ++
        "0\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectError(HttpError.BadRequest, request.parseChunkedBody());
}

test "test with content after final chunk" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "5\r\n" ++
        "Hello\r\n" ++
        "0\r\n" ++
        "\r\n" ++
        "Extra content that shouldn't be here";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expectError(HttpError.BadRequest, request.parseChunkedBody());
}

/// Parses `head` and returns `bodyLength(data)` for it.
fn testBodyLength(head: []const u8, data: []const u8) !?usize {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const mutable_head = try allocator.dupe(u8, head);
    try request.parseRequest(mutable_head, test_allowed_methods);

    return request.bodyLength(data);
}

const content_length_head =
    "POST / HTTP/1.1\r\n" ++
    "Host: example.com\r\n" ++
    "Content-Length: 5\r\n" ++
    "\r\n";

const chunked_head =
    "POST / HTTP/1.1\r\n" ++
    "Host: example.com\r\n" ++
    "Transfer-Encoding: chunked\r\n" ++
    "\r\n";

const next_request = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";

test "bodyLength with Content-Length matching the data" {
    try testing.expectEqual(@as(?usize, 5), try testBodyLength(content_length_head, "Hello"));
}

test "bodyLength with Content-Length greater than the data waits for more" {
    try testing.expectEqual(@as(?usize, null), try testBodyLength(content_length_head, "Hel"));
}

test "bodyLength with Content-Length less than the data leaves the rest for the next request" {
    try testing.expectEqual(@as(?usize, 5), try testBodyLength(content_length_head, "Hello" ++ next_request));
}

test "bodyLength with Content-Length zero" {
    const head = "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n";
    try testing.expectEqual(@as(?usize, 0), try testBodyLength(head, ""));
}

test "bodyLength rejects a Content-Length that is not a plain number" {
    const head = "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: +5\r\n\r\n";
    try testing.expectError(HttpError.BadRequest, testBodyLength(head, "Hello"));
}

test "bodyLength with a complete chunked body" {
    const body = "5\r\nHello\r\n0\r\n\r\n";
    try testing.expectEqual(@as(?usize, body.len), try testBodyLength(chunked_head, body));
}

test "bodyLength with a chunked body followed by a pipelined request" {
    const body = "5\r\nHello\r\n0\r\n\r\n";
    try testing.expectEqual(@as(?usize, body.len), try testBodyLength(chunked_head, body ++ next_request));
}

test "bodyLength with an incomplete chunked body waits for more" {
    try testing.expectEqual(@as(?usize, null), try testBodyLength(chunked_head, "5\r\nHello\r\n"));
}

test "bodyLength is not fooled by a terminator inside chunk data" {
    // The chunk data is "0\r\n\r\n", which the old implementation mistook for the last chunk.
    try testing.expectEqual(@as(?usize, null), try testBodyLength(chunked_head, "5\r\n0\r\n\r\n\r\n"));

    const body = "5\r\n0\r\n\r\n\r\n0\r\n\r\n";
    try testing.expectEqual(@as(?usize, body.len), try testBodyLength(chunked_head, body));
}

test "bodyLength with chunk extensions and trailers" {
    const body = "5;name=value\r\nHello\r\n0\r\nX-Trailer: 1\r\n\r\n";
    try testing.expectEqual(@as(?usize, body.len), try testBodyLength(chunked_head, body));
}

test "bodyLength with both Content-Length and Transfer-Encoding chunked" {
    const head =
        "POST / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Content-Length: 5\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n";
    try testing.expectError(HttpError.BadRequest, testBodyLength(head, "5\r\nHello\r\n0\r\n\r\n"));
}

test "bodyLength rejects unsupported transfer encodings" {
    const head = "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: gzip\r\n\r\n";
    try testing.expectError(HttpError.BadRequest, testBodyLength(head, "data"));
}

test "bodyLength without Content-Length or Transfer-Encoding is zero, even with more data" {
    const head = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";
    try testing.expectEqual(@as(?usize, 0), try testBodyLength(head, ""));
    try testing.expectEqual(@as(?usize, 0), try testBodyLength(head, next_request));
}

test "headLength waits for the empty line" {
    const Request = GenericRequest(void);
    try testing.expectEqual(@as(?usize, null), Request.headLength("GET / HTTP/1.1\r\nHost: exa"));
    try testing.expectEqual(@as(?usize, null), Request.headLength("GET / HTTP/1.1\r\nHost: example.com\r\n"));
    try testing.expectEqual(@as(?usize, next_request.len), Request.headLength(next_request ++ "GET"));
}

test "headLength edge cases" {
    const Request = GenericRequest(void);
    try testing.expectEqual(@as(?usize, null), Request.headLength(""));
    try testing.expectEqual(@as(?usize, null), Request.headLength("\n"));
    try testing.expectEqual(@as(?usize, null), Request.headLength("\r\n\r"));
    try testing.expectEqual(@as(?usize, 4), Request.headLength("\r\n\r\n"));
    // Bare LFs and lone CRs do not terminate the head.
    try testing.expectEqual(@as(?usize, null), Request.headLength("GET / HTTP/1.1\n\n"));
    try testing.expectEqual(@as(?usize, null), Request.headLength("GET / HTTP/1.1\r\n\n\r\n"));
    try testing.expectEqual(@as(?usize, 18), Request.headLength("GET / HTTP/1.1\r\n\r\n"));
    // A head long enough to exercise the vectorized path, with many non-terminating LFs.
    const long_head = comptime blk: {
        var head: []const u8 = "GET / HTTP/1.1\r\n";
        for (0..20) |_| head = head ++ "X-Header: some value here\r\n";
        break :blk head ++ "\r\n";
    };
    try testing.expectEqual(@as(?usize, long_head.len), Request.headLength(long_head ++ "GET / HTTP/1.1"));
    // Must match the reference implementation on every prefix.
    for (0..long_head.len + 1) |n| {
        const expected = if (mem.indexOf(u8, long_head[0..n], "\r\n\r\n")) |e| e + 4 else null;
        try testing.expectEqual(expected, Request.headLength(long_head[0..n]));
    }
}

/// Parses `raw` as a request head and returns the result of parseRequest.
fn testParse(raw: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    try request.parseRequest(try allocator.dupe(u8, raw), test_allowed_methods);
}

test "parseRequest rejects duplicated framing and routing headers" {
    try testing.expectError(HttpError.BadRequest, testParse("POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n"));
    try testing.expectError(HttpError.BadRequest, testParse("GET / HTTP/1.1\r\nHost: example.com\r\nHost: other.com\r\n\r\n"));
    try testing.expectError(HttpError.BadRequest, testParse("POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\ntransfer-encoding: chunked\r\n\r\n"));
}

test "parseRequest keeps every value of other repeated headers, in order" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const raw = "GET / HTTP/1.1\r\nHost: example.com\r\nAccept: text/html\r\naccept: application/json\r\n\r\n";
    try request.parseRequest(try allocator.dupe(u8, raw), test_allowed_methods);

    try testing.expectEqual(@as(usize, 3), request.headers.count());
    try testing.expectEqualStrings("text/html", request.getHeader("Accept").?);
    try testing.expectEqual(@as(?[]const u8, null), request.getHeader("accept"));
    var values = request.getHeaders("Accept");
    try testing.expectEqualStrings("text/html", values.next().?);
    try testing.expectEqualStrings("application/json", values.next().?);
    try testing.expectEqual(@as(?[]const u8, null), values.next());
}

test "parseRequest rejects invalid header names and line endings" {
    // Whitespace between the name and the colon.
    try testing.expectError(HttpError.BadRequest, testParse("POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length : 5\r\n\r\n"));
    // Empty name.
    try testing.expectError(HttpError.BadRequest, testParse("GET / HTTP/1.1\r\nHost: example.com\r\n: value\r\n\r\n"));
    // Bare CR inside the head.
    try testing.expectError(HttpError.BadRequest, testParse("GET / HTTP/1.1\r\nHost: example.com\rX-Other: 1\r\n\r\n"));
}

test "isKeepAlive with keep-alive header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expect(request.isKeepAlive());
}

test "isKeepAlive with close header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Connection: close\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expect(!request.isKeepAlive());
}

test "isKeepAlive with no Connection header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expect(request.isKeepAlive());
}

test "isKeepAlive with mixed case Connection header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Connection: Keep-Alive\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);

    try testing.expect(request.isKeepAlive());
}

test "host validation with valid IP address" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: 192.168.1.1\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);
}

test "host validation with valid IP address and port" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: 192.168.1.1:8080\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);
}

test "host validation with valid domain name" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);
}

test "host validation with valid domain name and subdomain" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: sub.example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);
}

test "host validation with valid domain name and port" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com:8080\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);
}

test "host validation with domain containing hyphens" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: my-example-domain.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try request.parseRequest(mutable_request, test_allowed_methods);
}

test "host validation with invalid domain starting with hyphen" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: -example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, request.parseRequest(mutable_request, test_allowed_methods));
}

test "host validation with invalid domain ending with hyphen" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example-.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, request.parseRequest(mutable_request, test_allowed_methods));
}

test "host validation with invalid domain containing invalid character" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example!.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, request.parseRequest(mutable_request, test_allowed_methods));
}

test "host validation with empty host" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: \r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, request.parseRequest(mutable_request, test_allowed_methods));
}

test "validate method function with invalid method" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var request = GenericRequest(void).init(allocator);
    defer request.deinit();

    const request_raw =
        "INVALID / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.MethodNotAllowed, request.parseRequest(mutable_request, test_allowed_methods));
}

test "typeId is unique per type" {
    const A = struct { a: u8 };
    const B = struct { a: u8 };
    try testing.expect(typeId(A) == typeId(A));
    try testing.expect(typeId(A) != typeId(B));
    try testing.expect(typeId(u8) != typeId(u16));
}

test "getInput casts only to the type that was set" {
    const A = struct { a: u8 };
    const B = struct { a: u8 };
    var request = GenericRequest(void).init(testing.allocator);
    defer request.deinit();
    try testing.expectEqual(@as(?*const A, null), request.maybeInput(A));

    const a: A = .{ .a = 7 };
    request.input = &a;
    request.input_type = typeId(A);
    try testing.expectEqual(@as(u8, 7), request.getInput(A).a);
    try testing.expectEqual(@as(?*const B, null), request.maybeInput(B));

    request.reset();
    try testing.expectEqual(@as(?*const A, null), request.maybeInput(A));
}
