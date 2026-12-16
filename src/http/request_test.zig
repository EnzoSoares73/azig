//! Tests of request parsing (see `request.zig`).

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const http_request = @import("request.zig");
const Request = http_request.Request;
const HttpError = @import("http_error.zig").HttpError;

test "Request initialization and cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    try testing.expect(request.body == null);

    http_request.deinit(&slot);
}

test "parse simple GET request" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    const request_raw: []const u8 =
        "GET /index.html HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "User-Agent: test-agent\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expectEqual(.GET, request.method);
    try testing.expectEqualStrings("/index.html", request.path);
    try testing.expectEqualStrings("HTTP/1.1", request.version);
    try testing.expectEqual(@as(?[]const u8, null), request.body);

    try testing.expectEqualStrings("example.com", request.headers.get("Host").?);
    try testing.expectEqualStrings("test-agent", request.headers.get("User-Agent").?);

    http_request.deinit(&slot);
}

test "parse POST request with body" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    const request_raw =
        "POST /submit HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 18\r\n" ++
        "\r\n" ++
        "{\"key\": \"value\"}";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expectEqual(.POST, request.method);
    try testing.expectEqualStrings("/submit", request.path);
    try testing.expectEqualStrings("HTTP/1.1", request.version);
    try testing.expectEqualStrings("{\"key\": \"value\"}", request.body.?);

    try testing.expectEqualStrings("application/json", request.headers.get("Content-Type").?);
    try testing.expectEqualStrings("18", request.headers.get("Content-Length").?);
    try testing.expectEqualStrings("application/json", request.headers.get("content-type").?);
    try testing.expectEqualStrings("example.com", request.headers.get("HOST").?);
    try testing.expect(request.headers.get("content-typ") == null);
    var lengths = request.headers.getAll("CONTENT-length");
    try testing.expectEqualStrings("18", lengths.next().?);
    try testing.expect(lengths.next() == null);

    http_request.deinit(&slot);
}

test "header name capitalization" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "content-type: text/html\r\n" ++
        "user-AGENT: test-agent\r\n" ++
        "x-custom-header: value\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expect(request.headers.get("Content-Type") != null);
    try testing.expect(request.headers.get("User-Agent") != null);
    try testing.expect(request.headers.get("X-Custom-Header") != null);

    http_request.deinit(&slot);
}

test "invalid request format" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    try testing.expectError(HttpError.BadRequest, http_request.parseRequest(request, try allocator.dupe(u8, "GET HTTP/1.1\r\n\r\n")));

    try testing.expectError(HttpError.HttpVersionNotSupported, http_request.parseRequest(request, try allocator.dupe(u8, "GET /path HTTP/1\r\n\r\n")));

    try testing.expectError(HttpError.BadRequest, http_request.parseRequest(request, try allocator.dupe(u8, "GET /path HTTP/1.1\r\ninvalidheader\r\n\r\n")));

    http_request.deinit(&slot);
}

test "request with multiple headers" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Accept: text/html\r\n" ++
        "Accept-Language: en-US\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expectEqual(@as(usize, 4), request.headers.count());
    try testing.expectEqualStrings("example.com", request.headers.get("Host").?);
    try testing.expectEqualStrings("text/html", request.headers.get("Accept").?);
    try testing.expectEqualStrings("en-US", request.headers.get("Accept-Language").?);
    try testing.expectEqualStrings("keep-alive", request.headers.get("Connection").?);

    http_request.deinit(&slot);
}

test "request with empty headers" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "host: example.com\r\n" ++
        "Empty-Header: \r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expectEqual(@as(usize, 2), request.headers.count());
    try testing.expectEqualStrings("", request.headers.get("Empty-Header").?);

    http_request.deinit(&slot);
}

test "request with query parameters" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;

    const request_raw =
        "GET /path?param1=value1&param2=value2&flag HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expectEqualStrings("/path", request.path);

    try testing.expectEqual(@as(usize, 3), request.query_params.count());
    try testing.expectEqualStrings("value1", request.query_params.get("param1").?);
    try testing.expectEqualStrings("value2", request.query_params.get("param2").?);
    try testing.expectEqualStrings("", request.query_params.get("flag").?);

    http_request.deinit(&slot);
}

fn parseTargetForTest(request: *Request, buf: []u8, comptime target: []const u8) !void {
    const raw = "GET " ++ target ++ " HTTP/1.1\r\nHost: example.com\r\n\r\n";
    @memcpy(buf[0..raw.len], raw);
    try http_request.parseRequest(request, buf[0..raw.len]);
}

test "path and query parameters are percent-decoded" {
    var slot = http_request.init(testing.allocator);
    const request = &slot.request;
    defer http_request.deinit(&slot);

    const raw = try testing.allocator.dupe(u8, "GET /caf%C3%A9/a+b%20c?na%6De=John+Doe%21&a%26b=1%3D2&%3F HTTP/1.1\r\nHost: example.com\r\n\r\n");
    defer testing.allocator.free(raw);
    try http_request.parseRequest(request, raw);

    try testing.expectEqualStrings("/café/a+b c", request.path);
    try testing.expectEqual(@as(usize, 3), request.query_params.count());
    try testing.expectEqualStrings("John Doe!", request.query_params.get("name").?);
    try testing.expectEqualStrings("1=2", request.query_params.get("a&b").?);
    try testing.expectEqualStrings("", request.query_params.get("?").?);
}

test "malformed percent-encoding is rejected" {
    inline for (.{ "/a%zz", "/a%4", "/a%", "/?q=%G1", "/?q=1%", "/?%=1" }) |target| {
        var slot = http_request.init(testing.allocator);
        const request = &slot.request;
        defer http_request.deinit(&slot);
        var buf: [128]u8 = undefined;
        try testing.expectError(HttpError.BadRequest, parseTargetForTest(request, &buf, target));
    }
}

test "an encoded slash in the path is rejected, but not in the query" {
    var slot = http_request.init(testing.allocator);
    const request = &slot.request;
    defer http_request.deinit(&slot);
    var buf: [128]u8 = undefined;
    try testing.expectError(HttpError.BadRequest, parseTargetForTest(request, &buf, "/files/a%2Fb"));
    try testing.expectError(HttpError.BadRequest, parseTargetForTest(request, &buf, "/files/a%2fb"));

    var ok_slot = http_request.init(testing.allocator);

    const ok = &ok_slot.request;
    defer http_request.deinit(&ok_slot);
    try parseTargetForTest(ok, &buf, "/files?p=a%2Fb");
    try testing.expectEqualStrings("a/b", ok.query_params.get("p").?);
}

test "test basic chunked body parsing" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try http_request.parseChunkedBody(request);

    try testing.expectEqualStrings("MozillaDeveloperNetwork", request.body.?);
}

test "test with empty chunk in the middle" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try testing.expectError(HttpError.BadRequest, http_request.parseChunkedBody(request));
}

test "test with decimal chunk size" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try http_request.parseChunkedBody(request);

    try testing.expectEqualStrings("0123456789", request.body.?);
}

test "test with missing terminating chunk" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try testing.expectError(HttpError.BadRequest, http_request.parseChunkedBody(request));
}

test "test with invalid chunk size" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try testing.expectError(error.InvalidCharacter, http_request.parseChunkedBody(request));
}

test "test with chunk size too large (would go beyond end of body)" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try testing.expectError(HttpError.BadRequest, http_request.parseChunkedBody(request));
}

test "test with missing CRLF after chunk data" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try testing.expectError(HttpError.BadRequest, http_request.parseChunkedBody(request));
}

test "test with content after final chunk" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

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
    try http_request.parseRequest(request, mutable_request);

    try testing.expectError(HttpError.BadRequest, http_request.parseChunkedBody(request));
}

fn testBodyLength(head: []const u8, data: []const u8) !?usize {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const mutable_head = try allocator.dupe(u8, head);
    try http_request.parseRequest(request, mutable_head);

    return http_request.bodyLength(request, data);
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

test "bodyLength finds a chunked body's end however its bytes arrive" {
    const bodies = [_][]const u8{
        "5\r\nHello\r\n0\r\n\r\n",
        "5\r\n0\r\n\r\n\r\n0\r\n\r\n",
        "5;name=value\r\nHello\r\n1\r\n\r\r\n0;last\r\nX-Trailer: 1\r\nX-Other: 2\r\n\r\n",
    };
    for (bodies) |body| {
        const received = try mem.concat(testing.allocator, u8, &.{ body, next_request });
        defer testing.allocator.free(received);
        for (1..body.len + 2) |step| {
            var slot = http_request.init(testing.allocator);
            defer http_request.deinit(&slot);
            var head = chunked_head.*;
            try http_request.parseRequest(&slot.request, &head);

            var len: usize = 0;
            while (len < body.len) : (len = @min(len + step, received.len)) {
                try testing.expectEqual(null, try http_request.bodyLength(&slot.request, received[0..len]));
            }
            try testing.expectEqual(body.len, try http_request.bodyLength(&slot.request, received[0..len]));
        }
    }
}

test "bodyLength rejects a malformed chunk after valid ones" {
    var slot = http_request.init(testing.allocator);
    defer http_request.deinit(&slot);
    var head = chunked_head.*;
    try http_request.parseRequest(&slot.request, &head);

    try testing.expectEqual(null, try http_request.bodyLength(&slot.request, "5\r\nHello\r\n2\r\nab"));
    try testing.expectError(HttpError.BadRequest, http_request.bodyLength(&slot.request, "5\r\nHello\r\n2\r\nabc\r\n"));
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
    try testing.expectEqual(@as(?usize, null), http_request.headLength("GET / HTTP/1.1\r\nHost: exa", 0));
    try testing.expectEqual(@as(?usize, null), http_request.headLength("GET / HTTP/1.1\r\nHost: example.com\r\n", 0));
    try testing.expectEqual(@as(?usize, next_request.len), http_request.headLength(next_request ++ "GET", 0));
}

test "headLength edge cases" {
    try testing.expectEqual(@as(?usize, null), http_request.headLength("", 0));
    try testing.expectEqual(@as(?usize, null), http_request.headLength("\n", 0));
    try testing.expectEqual(@as(?usize, null), http_request.headLength("\r\n\r", 0));
    try testing.expectEqual(@as(?usize, 4), http_request.headLength("\r\n\r\n", 0));
    // Bare LFs and lone CRs do not terminate the head.
    try testing.expectEqual(@as(?usize, null), http_request.headLength("GET / HTTP/1.1\n\n", 0));
    try testing.expectEqual(@as(?usize, null), http_request.headLength("GET / HTTP/1.1\r\n\n\r\n", 0));
    try testing.expectEqual(@as(?usize, 18), http_request.headLength("GET / HTTP/1.1\r\n\r\n", 0));
    // Long enough to hit the vectorized path.
    const long_head = comptime blk: {
        var head: []const u8 = "GET / HTTP/1.1\r\n";
        for (0..20) |_| head = head ++ "X-Header: some value here\r\n";
        break :blk head ++ "\r\n";
    };
    try testing.expectEqual(@as(?usize, long_head.len), http_request.headLength(long_head ++ "GET / HTTP/1.1", 0));
    for (0..long_head.len + 1) |n| {
        const expected = if (mem.indexOf(u8, long_head[0..n], "\r\n\r\n")) |e| e + 4 else null;
        try testing.expectEqual(expected, http_request.headLength(long_head[0..n], 0));
        if (n > 0) try testing.expectEqual(expected, http_request.headLength(long_head[0..n], n - 1));
    }
}

fn testParse(raw: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    try http_request.parseRequest(request, try allocator.dupe(u8, raw));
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

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const raw = "GET / HTTP/1.1\r\nHost: example.com\r\nAccept: text/html\r\naccept: application/json\r\n\r\n";
    try http_request.parseRequest(request, try allocator.dupe(u8, raw));

    try testing.expectEqual(@as(usize, 3), request.headers.count());
    try testing.expectEqualStrings("text/html", request.headers.get("Accept").?);
    try testing.expectEqualStrings("text/html", request.headers.get("accept").?);
    var values = request.headers.getAll("Accept");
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

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expect(http_request.isKeepAlive(request));
}

test "isKeepAlive with close header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Connection: close\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expect(!http_request.isKeepAlive(request));
}

test "isKeepAlive with no Connection header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expect(http_request.isKeepAlive(request));
}

test "isKeepAlive with mixed case Connection header" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "Connection: Keep-Alive\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);

    try testing.expect(http_request.isKeepAlive(request));
}

test "host validation with valid IP address" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: 192.168.1.1\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);
}

test "host validation with valid IP address and port" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: 192.168.1.1:8080\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);
}

test "host validation: ports and malformed hosts" {
    const cases = [_]struct { []const u8, bool }{
        .{ "example.com:80", true },
        .{ "example.com.", true },
        .{ "[::1]", true },
        .{ "[::1]:8080", true },
        .{ "", false },
        .{ ":80", false },
        .{ "::1", false },
        .{ "[::1", false },
        .{ "[::1]junk", false },
        .{ "[example.com]", false },
        .{ "example.com:", false },
        .{ "example.com:0", false },
        .{ "example.com:65536", false },
        .{ "example.com:80:junk", false },
        .{ "example.com:+80", false },
        .{ "example.com:8_0", false },
        .{ "192.168.1.1:+80", false },
        .{ "[::1]:8_0", false },
    };
    for (cases) |case| {
        const host, const valid = case;
        var slot = http_request.init(testing.allocator);
        defer http_request.deinit(&slot);
        const raw = try std.fmt.allocPrint(testing.allocator, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{host});
        defer testing.allocator.free(raw);
        const result = http_request.parseRequest(&slot.request, raw);
        errdefer std.debug.print("host: {s}\n", .{host});
        if (valid) try result else try testing.expectError(HttpError.BadRequest, result);
    }
}

test "host validation with valid domain name" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);
}

test "host validation with valid domain name and subdomain" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: sub.example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);
}

test "host validation with valid domain name and port" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example.com:8080\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);
}

test "host validation with domain containing hyphens" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: my-example-domain.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try http_request.parseRequest(request, mutable_request);
}

test "host validation with invalid domain starting with hyphen" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: -example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, http_request.parseRequest(request, mutable_request));
}

test "host validation with invalid domain ending with hyphen" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example-.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, http_request.parseRequest(request, mutable_request));
}

test "host validation with invalid domain containing invalid character" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: example!.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, http_request.parseRequest(request, mutable_request));
}

test "host validation with empty host" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "GET / HTTP/1.1\r\n" ++
        "Host: \r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.BadRequest, http_request.parseRequest(request, mutable_request));
}

test "validate method function with invalid method" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var slot = http_request.init(allocator);

    const request = &slot.request;
    defer http_request.deinit(&slot);

    const request_raw =
        "INVALID / HTTP/1.1\r\n" ++
        "Host: example.com\r\n" ++
        "\r\n";

    const mutable_request = try allocator.dupe(u8, request_raw);
    defer allocator.free(mutable_request);
    try testing.expectError(HttpError.MethodNotAllowed, http_request.parseRequest(request, mutable_request));
}

fn parseFormOf(arena: std.mem.Allocator, head_and_body: []const u8) !@import("form.zig").FormData {
    var slot = http_request.init(arena);
    const request = &slot.request;
    try http_request.parseRequest(request, try arena.dupe(u8, head_and_body));
    request.arena = arena;
    return request.parseForm(.{});
}

test "parseForm reads a multipart body as a browser sends it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raw =
        "POST /upload HTTP/1.1\r\n" ++
        "Host: localhost:2500\r\n" ++
        "Content-Type: multipart/form-data; boundary=----WebKitFormBoundaryePkpFF7tjBAqx29L\r\n" ++
        "\r\n" ++
        "------WebKitFormBoundaryePkpFF7tjBAqx29L\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n" ++
        "\r\n" ++
        "My \"holiday\" photo\r\n" ++
        "------WebKitFormBoundaryePkpFF7tjBAqx29L\r\n" ++
        "Content-Disposition: form-data; name=\"photo\"; filename=\"beach %22sunny%22.jpg\"\r\n" ++
        "Content-Type: image/jpeg\r\n" ++
        "\r\n" ++
        "\xff\xd8\xff\xe0JFIF\r\n\r\n------WebKitFormBoundary\xff\xd9\r\n" ++
        "------WebKitFormBoundaryePkpFF7tjBAqx29L\r\n" ++
        "Content-Disposition: form-data; name=\"extra\"; filename=\"\"\r\n" ++
        "Content-Type: application/octet-stream\r\n" ++
        "\r\n" ++
        "\r\n" ++
        "------WebKitFormBoundaryePkpFF7tjBAqx29L--\r\n";
    const form = try parseFormOf(arena.allocator(), raw);
    try testing.expectEqualStrings("My \"holiday\" photo", form.fields.get("title").?);
    const photo = form.file("photo").?;
    try testing.expectEqualStrings("beach %22sunny%22.jpg", photo.filename);
    try testing.expectEqualStrings("image/jpeg", photo.content_type);
    try testing.expectEqualStrings("\xff\xd8\xff\xe0JFIF\r\n\r\n------WebKitFormBoundary\xff\xd9", photo.data);
    try testing.expect(form.file("extra") == null);
}

test "parseForm reads a multipart body as curl -F sends it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raw =
        "POST /upload HTTP/1.1\r\n" ++
        "Host: localhost\r\n" ++
        "Content-Type: multipart/form-data; boundary=------------------------Hx1uWr8pPpqfTJUcm4f1Xs\r\n" ++
        "\r\n" ++
        "--------------------------Hx1uWr8pPpqfTJUcm4f1Xs\r\n" ++
        "Content-Disposition: form-data; name=\"name\"\r\n" ++
        "\r\n" ++
        "Ana\r\n" ++
        "--------------------------Hx1uWr8pPpqfTJUcm4f1Xs\r\n" ++
        "Content-Disposition: form-data; name=\"doc\"; filename=\"notes.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "line 1\nline 2\n\r\n" ++
        "--------------------------Hx1uWr8pPpqfTJUcm4f1Xs--\r\n";
    const form = try parseFormOf(arena.allocator(), raw);
    try testing.expectEqualStrings("Ana", form.fields.get("name").?);
    try testing.expectEqualStrings("line 1\nline 2\n", form.file("doc").?.data);
}

test "parseForm reads a urlencoded body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const form = try parseFormOf(arena.allocator(), "POST / HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nq=a+b%21&page=2");
    try testing.expectEqualStrings("a b!", form.fields.get("q").?);
    try testing.expectEqualStrings("2", form.fields.get("page").?);
}

test "parseForm without a body is an empty form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const form = try parseFormOf(arena.allocator(), "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqual(@as(usize, 0), form.fields.count());
    try testing.expectEqual(@as(usize, 0), form.file_list.len);
}

test "parseForm maps failures to HTTP errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "POST / HTTP/1.1\r\nHost: x\r\n";
    try testing.expectError(HttpError.UnsupportedMediaType, parseFormOf(a, head ++ "Content-Type: application/json\r\n\r\n{}"));
    try testing.expectError(HttpError.UnsupportedMediaType, parseFormOf(a, head ++ "\r\na=1"));
    try testing.expectError(HttpError.BadRequest, parseFormOf(a, head ++ "Content-Type: multipart/form-data\r\n\r\n--b--"));
    try testing.expectError(HttpError.BadRequest, parseFormOf(a, head ++ "Content-Type: multipart/form-data; boundary=b\r\n\r\n--b\r\nno headers"));
    try testing.expectError(HttpError.BadRequest, parseFormOf(a, head ++ "Content-Type: application/x-www-form-urlencoded\r\nContent-Type: text/plain\r\n\r\na=1"));
    try testing.expectError(HttpError.BadRequest, parseFormOf(a, head ++ "Content-Type: application/x-www-form-urlencoded\r\n\r\na=%G0"));

    var slot = http_request.init(a);

    const request = &slot.request;
    request.arena = a;
    try http_request.parseRequest(request, try a.dupe(u8, head ++ "Content-Type: application/x-www-form-urlencoded\r\n\r\na=1&b=2"));
    try testing.expectError(HttpError.PayloadTooLarge, request.parseForm(.{ .max_parts = 1 }));
}
