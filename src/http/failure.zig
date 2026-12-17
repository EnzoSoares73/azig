const std = @import("std");
const http_error = @import("http_error.zig");
const HttpError = http_error.HttpError;
const http_response = @import("response.zig");
const Response = http_response.Response;
const Request = @import("request.zig").Request;

pub const Issue = struct {
    location: []const u8,
    path: []const u8,
    message: []const u8,
};

pub const Failure = struct {
    status: std.http.Status,
    message: ?[]const u8 = null,
    issues: []const Issue = &.{},
    /// For logging only: may be any error, so don't send it to the client.
    err: anyerror,
};

/// `request` is null when the failure happened before one was parsed.
pub const Formatter = *const fn (failure: Failure, request: ?*const Request, response: *Response) anyerror!void;

/// `application/problem+json` (RFC 9457).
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

pub const statusOf = http_error.statusOf;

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

pub fn respond(format: Formatter, failure: Failure, request: ?*const Request, response: *Response) void {
    http_response.setResponseError(response, failure.status);
    formatInto(format, failure, request, response) catch {
        http_response.setResponseError(response, failure.status);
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
