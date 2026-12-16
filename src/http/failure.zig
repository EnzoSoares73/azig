//! Error responses: every error a request ends with becomes a `Failure`, which the route's
//! formatter (`Router.on_error`, `problemJson` by default) turns into the response.

const std = @import("std");
const http_error = @import("http_error.zig");
const HttpError = http_error.HttpError;
const http_response = @import("response.zig");
const Response = http_response.Response;
const Request = @import("request.zig").Request;

/// Something wrong with a part of the request, found by an extractor.
pub const Issue = struct {
    location: []const u8,
    path: []const u8,
    message: []const u8,
};

/// Why a request failed.
pub const Failure = struct {
    status: std.http.Status,
    /// From `response.fail`; null otherwise.
    message: ?[]const u8 = null,
    /// What validation found; empty otherwise.
    issues: []const Issue = &.{},
    /// The error the request ended with, for logging. Not meant for the client: a 500 may
    /// come from any error.
    err: anyerror,
};

/// Fills in the response for a failure. `request` is null when the server answers before
/// one has been parsed (a malformed request, a timeout, ...). The response starts with the
/// failure's status and the headers set so far, without a body.
pub const Formatter = *const fn (failure: Failure, request: ?*const Request, response: *Response) anyerror!void;

/// The default formatter: an `application/problem+json` body (RFC 9457), with the issues in
/// `errors`: `{"title":"Bad Request","status":400,"detail":"...","errors":[...]}`.
pub fn problemJson(failure: Failure, _: ?*const Request, response: *Response) !void {
    const code = @backingInt(failure.status);
    const body: struct {
        title: []const u8,
        status: @TypeOf(code),
        detail: ?[]const u8,
        errors: ?[]const Issue,
    } = .{
        .title = failure.status.phrase() orelse "Error",
        .status = code,
        .detail = failure.message,
        .errors = if (failure.issues.len > 0) failure.issues else null,
    };
    var out: std.Io.Writer.Allocating = .init(http_response.arenaAllocator(response));
    std.json.Stringify.value(body, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    try response.setHeader("Content-Type", "application/problem+json");
    response.body = out.written();
}

pub fn statusOf(err: HttpError) std.http.Status {
    return @fromBackingInt(@as(u10, @intCast(http_error.errorToStatusCode(err))));
}

/// The failure `err` stands for: an `HttpError`'s status, or a 500, with what `response.fail`
/// or validation recorded for that error.
pub fn of(response: *Response, err: anyerror) Failure {
    const mapped = http_error.toHttpError(err, HttpError.InternalServerError);
    var failure: Failure = .{ .status = statusOf(mapped), .err = err };
    if (http_response.slotOf(response).failure) |detail| {
        if (detail.err == err) {
            failure.message = detail.message;
            failure.issues = detail.issues;
        }
    }
    return failure;
}

/// Replaces the response with `format`'s answer to `failure`, or with the bare status when
/// `format` fails.
pub fn respond(format: Formatter, failure: Failure, request: ?*const Request, response: *Response) void {
    http_response.setResponseError(response, @backingInt(failure.status));
    formatInto(format, failure, request, response) catch {
        http_response.setResponseError(response, @backingInt(failure.status));
    };
}

fn formatInto(format: Formatter, failure: Failure, request: ?*const Request, response: *Response) !void {
    try format(failure, request, response);
    try http_response.setDefaultContentType(response);
}

const testing = std.testing;

test "problemJson writes the title, status, and the detail and issues when present" {
    var slot = http_response.init(testing.allocator);
    defer http_response.deinit(&slot);
    const response = &slot.response;

    respond(problemJson, .{ .status = .not_found, .err = error.NotFound }, null, response);
    try testing.expectEqual(.not_found, response.status);
    try testing.expectEqualStrings("application/problem+json", response.headers.get("Content-Type").?);
    try testing.expectEqualStrings("{\"title\":\"Not Found\",\"status\":404}", response.body.?);

    const issues = [_]Issue{.{ .location = "query_params", .path = "q", .message = "is required" }};
    respond(problemJson, .{ .status = .bad_request, .message = "a \"quoted\" detail", .issues = &issues, .err = error.BadRequest }, null, response);
    try testing.expectEqual(@as(usize, 1), response.headers.count());
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"detail":"a \"quoted\" detail","errors":[{"location":"query_params","path":"q","message":"is required"}]}
    , response.body.?);
}

test "of maps errors to statuses and keeps what fail recorded for the same error" {
    var slot = http_response.init(testing.allocator);
    defer http_response.deinit(&slot);
    const response = &slot.response;

    try testing.expectEqual(.internal_server_error, of(response, error.OutOfMemory).status);

    try testing.expectEqual(HttpError.Conflict, response.fail(HttpError.Conflict, "taken", .{}));
    const failure = of(response, error.Conflict);
    try testing.expectEqual(.conflict, failure.status);
    try testing.expectEqualStrings("taken", failure.message.?);
    // Another error replaced it on the way up: the message was about the first one.
    try testing.expectEqual(@as(?[]const u8, null), of(response, error.Forbidden).message);
}

test "respond falls back to the bare status when the formatter fails" {
    var slot = http_response.init(testing.allocator);
    defer http_response.deinit(&slot);
    const response = &slot.response;

    const S = struct {
        fn broken(_: Failure, _: ?*const Request, r: *Response) !void {
            r.body = "half";
            return error.Oops;
        }
    };
    respond(S.broken, .{ .status = .forbidden, .err = error.Forbidden }, null, response);
    try testing.expectEqual(.forbidden, response.status);
    try testing.expectEqual(@as(?[]const u8, null), response.body);
}
