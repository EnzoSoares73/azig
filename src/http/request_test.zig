//! Tests of request parsing (see `request.zig`).

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const GenericRequest = @import("request.zig").GenericRequest;
const HttpError = @import("http_error.zig").HttpError;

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
    // The chunk data is "0\r\n\r\n", not the last chunk.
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
    // Long enough to hit the vectorized path.
    const long_head = comptime blk: {
        var head: []const u8 = "GET / HTTP/1.1\r\n";
        for (0..20) |_| head = head ++ "X-Header: some value here\r\n";
        break :blk head ++ "\r\n";
    };
    try testing.expectEqual(@as(?usize, long_head.len), Request.headLength(long_head ++ "GET / HTTP/1.1"));
    for (0..long_head.len + 1) |n| {
        const expected = if (mem.indexOf(u8, long_head[0..n], "\r\n\r\n")) |e| e + 4 else null;
        try testing.expectEqual(expected, Request.headLength(long_head[0..n]));
    }
}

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
    // No whitespace before the colon (RFC 9112 §5.1).
    try testing.expectError(HttpError.BadRequest, testParse("POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length : 5\r\n\r\n"));
    try testing.expectError(HttpError.BadRequest, testParse("GET / HTTP/1.1\r\nHost: example.com\r\n: value\r\n\r\n"));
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
