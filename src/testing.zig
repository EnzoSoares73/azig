//! Tests handlers, middlewares and routers without a server: requests go through the router as
//! they would in one, but over no socket.

const std = @import("std");
const Contexts = @import("azig.zig").Contexts;
const Config = @import("config.zig").Config;
const http_request = @import("http/request.zig");
const http_response = @import("http/response.zig");
const View = @import("http/fields.zig").View;
const Field = @import("http/fields.zig").Field;
const http_header = @import("http/header.zig");
const http_error = @import("http/http_error.zig");
const HttpError = http_error.HttpError;
const failure = @import("http/failure.zig");
const routing = @import("routing/router.zig");
const Dispatch = @import("routing/dispatch.zig").Dispatch;
const checkRequestContext = @import("routing/dispatch.zig").checkRequestContext;

pub const Header = Field;

pub const RequestOptions = struct {
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
};

/// What the client would receive. Valid until the `Client`'s `deinit`.
pub const Response = struct {
    status: std.http.Status,
    headers: View,
    /// Empty when there is none.
    body: []const u8,
    /// The error the request failed with, which a client never sees: what is behind a 500.
    err: ?anyerror,
    arena: std.mem.Allocator,

    /// The body parsed as JSON into a plain type. Fields `T` does not have are ignored.
    pub fn json(self: Response, comptime T: type) !T {
        return std.json.parseFromSliceLeaky(T, self.arena, self.body, .{ .ignore_unknown_fields = true });
    }
};

/// Sends requests to a router, for tests only. `contexts` are the server's:
///
/// ```
/// var client: azig.testing.Client(.{}) = .init(std.testing.allocator, router, .{});
/// defer client.deinit();
/// const response = try client.request(.GET, "/users/7", .{});
/// try std.testing.expectEqual(.ok, response.status);
/// ```
///
/// Handlers run on `std.testing.io`, one request at a time. Timeouts and jobs do not.
pub fn Client(comptime contexts: Contexts) type {
    const Injected = contexts.Injected;
    const RequestContext = contexts.RequestContext;
    comptime checkRequestContext(RequestContext);

    return struct {
        arena: std.heap.ArenaAllocator,
        table: routing.Table,
        injected: Injected,
        max_payload_size: u64,

        const Self = @This();

        pub const Options = if (@typeInfo(Injected).@"struct".field_types.len == 0) struct {
            /// Only `limits.max_payload_size` has an effect.
            config: Config = .{},
            inject: Injected = .{},
        } else struct {
            /// Only `limits.max_payload_size` has an effect.
            config: Config = .{},
            inject: Injected,
        };

        pub fn init(allocator: std.mem.Allocator, comptime router: routing.Router, options: Options) Self {
            return .{
                .arena = .init(allocator),
                .table = routing.Compiled(Injected, RequestContext, router).table,
                .injected = options.inject,
                .max_payload_size = options.config.limits.max_payload_size,
            };
        }

        /// Frees every response.
        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.* = undefined;
        }

        /// `target` is a path with an optional query, percent-encoded, like `/search?q=a%20b`.
        /// `Host` and `Content-Length` are added unless given. Errors are about the request being
        /// impossible to send; a handler's error is in the response, like for any client.
        pub fn request(self: *Self, method: std.http.Method, target: []const u8, options: RequestOptions) !Response {
            const arena = self.arena.allocator();
            const raw = try writeHead(arena, method, target, options);

            const request_slot = try arena.create(http_request.Slot);
            request_slot.* = http_request.init(arena);
            const response_slot = try arena.create(http_response.Slot);
            response_slot.* = http_response.init(arena);
            const response = &response_slot.response;

            const err: ?anyerror = if (self.read(&request_slot.request, raw, options.body)) |_| blk: {
                var request_context: RequestContext = if (RequestContext == void) {} else .{};
                const dispatch: Dispatch = .init(self.table, std.testing.io, &self.injected, &request_context, &request_slot.request, response);
                break :blk dispatch.run();
            } else |err| blk: {
                failure.respond(self.table.on_error, .{ .status = failure.statusOf(err), .err = err }, null, response);
                break :blk err;
            };

            const body = if (method == .HEAD) "" else response.body orelse "";
            return .{
                .status = response.status,
                .headers = response.headers,
                // It may point into something the next request changes.
                .body = try arena.dupe(u8, body),
                .err = err,
                .arena = arena,
            };
        }

        /// `request` with `value` as its JSON body, and its `Content-Type` unless given.
        pub fn requestJson(self: *Self, method: std.http.Method, target: []const u8, value: anytype, options: struct { headers: []const Header = &.{} }) !Response {
            const arena = self.arena.allocator();
            const body = try std.json.Stringify.valueAlloc(arena, value, .{});
            const headers = if (hasHeader(options.headers, "Content-Type"))
                options.headers
            else
                try std.mem.concat(arena, Header, &.{ options.headers, &.{.{ .name = "Content-Type", .value = "application/json" }} });
            return self.request(method, target, .{ .headers = headers, .body = body });
        }

        fn read(self: *Self, parsed: *http_request.Request, raw: []u8, body: ?[]const u8) HttpError!void {
            http_request.parseRequest(parsed, raw) catch |err|
                return http_error.toHttpError(err, HttpError.BadRequest);
            const content = body orelse return;
            if (content.len == 0) return;
            if (content.len > self.table.payloadLimit(parsed, self.max_payload_size)) return HttpError.PayloadTooLarge;
            parsed.body = content;
        }
    };
}

fn writeHead(arena: std.mem.Allocator, method: std.http.Method, target: []const u8, options: RequestOptions) ![]u8 {
    if (target.len == 0 or target[0] != '/') return error.InvalidTarget;
    for (target) |c| if (c <= ' ' or c == 0x7f) return error.InvalidTarget;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("{t} {s} HTTP/1.1\r\n", .{ method, target });
    if (!hasHeader(options.headers, "Host")) try w.writeAll("Host: localhost\r\n");
    for (options.headers) |h| {
        if (!http_header.isValidName(h.name) or !http_header.isValidValue(h.value)) return error.InvalidHeader;
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (options.body) |body| {
        if (!hasHeader(options.headers, "Content-Length")) try w.print("Content-Length: {d}\r\n", .{body.len});
    }
    try w.writeAll("\r\n");
    return out.written();
}

fn hasHeader(headers: []const Header, name: []const u8) bool {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}
