const std = @import("std");
const builtin = @import("builtin");
const sv = @import("schema_validator");
const Response = @import("../http/response.zig").Response;
const GenericRequest = @import("../http/request.zig").GenericRequest;
const GenericAction = @import("action.zig").GenericAction;
const GenericRouter = @import("router.zig").GenericRouter;
const RouteConfig = @import("router.zig").RouteConfig;
const Params = @import("router.zig").Params;
const Fields = @import("../http/fields.zig").Fields;
const ValueIterator = @import("../http/fields.zig").ValueIterator;
const HttpError = @import("../http/http_error.zig").HttpError;
const negotiation = @import("../http/negotiation.zig");
const invoke = @import("handler.zig").invoke;
const comptimeJoin = @import("../util.zig").comptimeJoin;
const Endpoint = @import("handler.zig").Endpoint;
const libuv_io = @import("../io/libuv.zig");

/// A schema-validator schema for each part of the request to validate. Parts without one keep
/// their raw type in `Request`.
pub const Schemas = struct {
    query_params: ?type = null,
    path_params: ?type = null,
    body: ?type = null,
    response: ?type = null,
};

const logger = std.log.scoped(.route);

fn ResponseType(comptime schemas: Schemas) type {
    return if (schemas.response) |R| TypedResponse(R) else Response;
}

pub fn TypedResponse(comptime R: type) type {
    if (!@hasDecl(R, "Type"))
        @compileError("response must be a schema-validator validator, got " ++ @typeName(R));
    const required = (!@hasDecl(R, "required") or R.required) and !(@hasDecl(R, "nullable") and R.nullable);

    return struct {
        const Self = @This();

        pub const body_required = required;

        status_code: u16,
        /// Must be set when `body_required`, or the response is a 500.
        body: ?R.Type = null,
        headers: *Fields,
        arena: *std.heap.ArenaAllocator,

        fn init(raw: *Response) Self {
            return .{ .status_code = raw.status_code, .headers = &raw.headers, .arena = &raw.arena };
        }

        pub fn addHeader(self: *Self, name: []const u8, value: []const u8) !void {
            try Response.validateHeader(name, value);
            try self.headers.append(name, value);
        }

        pub fn setHeader(self: *Self, name: []const u8, value: []const u8) !void {
            try Response.validateHeader(name, value);
            try self.headers.put(name, value);
        }

        fn finish(self: *const Self, raw: *Response, method: []const u8, path: []const u8) !void {
            raw.status_code = self.status_code;
            const value = self.body orelse {
                if (required) {
                    logger.warn("{s} {s}: no response body was set, though the response schema requires one", .{ method, path });
                    return HttpError.InternalServerError;
                }
                raw.body = null;
                return;
            };
            if (comptime check_constraints) try checkConstraints(raw.arena.allocator(), value, method, path);
            var out: std.Io.Writer.Allocating = .init(raw.arena.allocator());
            try R.stringify(value, .{}, &out.writer);
            raw.body = out.written();
            raw.content_type = json_media_type;
        }

        const check_constraints = builtin.mode == .debug;

        fn checkConstraints(arena: std.mem.Allocator, value: R.Type, method: []const u8, path: []const u8) !void {
            const result = try R.validateLeaky(arena, value);
            if (result == .ok) return;
            for (result.issues()) |issue| {
                logger.warn("{s} {s}: the response body does not match its schema: {f}", .{
                    method, path, issue.formatWith(sv.English{}),
                });
            }
            return HttpError.InternalServerError;
        }
    };
}

const json_media_type = "application/json";

fn responseConfig(comptime schemas: Schemas, comptime config: RouteConfig, comptime path: []const u8) RouteConfig {
    if (schemas.response == null) return config;
    var out = config;
    if (config.produces) |produces| {
        for (produces) |media_type| {
            if (!std.ascii.eqlIgnoreCase(media_type, json_media_type))
                @compileError("route " ++ path ++ ": a response schema is sent as " ++ json_media_type ++ ", so produces cannot offer \"" ++ media_type ++ "\"");
        }
    } else out.produces = &.{json_media_type};
    return out;
}

fn QueryType(comptime schemas: Schemas) type {
    const Q = schemas.query_params orelse return *const Fields;
    if (!@hasDecl(Q, "parseFieldsLeaky"))
        @compileError("query_params must be a schema-validator Schema, got " ++ @typeName(Q));
    return Q.Type;
}

fn PathType(comptime schemas: Schemas) type {
    const P = schemas.path_params orelse return *const Params;
    if (!@hasDecl(P, "parseFieldsLeaky"))
        @compileError("path_params must be a schema-validator Schema, got " ++ @typeName(P));
    return P.Type;
}

fn isForm(comptime B: type) bool {
    return @hasDecl(B, "form_schema");
}

/// A form body sets the handler's `consumes`, so a router's `consumes` (for JSON, say) cannot
/// reject it.
fn requestConfig(comptime schemas: Schemas, comptime config: RouteConfig, comptime path: []const u8) RouteConfig {
    const B = schemas.body orelse return config;
    if (!isForm(B)) return config;
    var out = config;
    if (config.consumes) |consumes| {
        if (consumes.len == 0)
            @compileError("route " ++ path ++ ": a form body cannot turn consumes off");
        for (consumes) |media_type| {
            if (!B.accepts(media_type))
                @compileError("route " ++ path ++ ": a form body cannot be \"" ++ media_type ++ "\", only " ++ comptimeJoin(B.media_types, ", "));
        }
    } else out.consumes = B.media_types;
    return out;
}

fn bodyMediaTypes(comptime schemas: Schemas, comptime config: RouteConfig, comptime path: []const u8) []const []const u8 {
    const B = schemas.body orelse return &.{};
    return if (isForm(B)) requestConfig(schemas, config, path).consumes.? else &.{json_media_type};
}

fn BodyType(comptime schemas: Schemas) type {
    const B = schemas.body orelse return ?[]const u8;
    if (isForm(B)) return if (B.required) B.Type else ?B.Type;
    if (!@hasDecl(B, "parseJsonLeaky"))
        @compileError("body must be a schema-validator validator, got " ++ @typeName(B));
    const required = !@hasDecl(B, "required") or B.required;
    const nullable = @hasDecl(B, "nullable") and B.nullable;
    return if (required and !nullable) B.Type else ?B.Type;
}

/// The request a typed route's middlewares and callback receive. `query_params`, `path_params`
/// and `body` have the types of their schemas; without a schema they are the raw values.
pub fn TypedRequest(comptime RequestContext: type, comptime schemas: Schemas) type {
    return struct {
        const Self = @This();

        method: []const u8,
        path: []const u8,
        version: []const u8,
        query_params: QueryType(schemas),
        path_params: PathType(schemas),
        body: BodyType(schemas),
        /// Shared with the router middlewares; changes are visible both ways.
        context: *RequestContext,
        /// Body media type without parameters. Set only with `consumes`, after the middlewares run.
        content_type: ?[]const u8 = null,
        headers: *const Fields,

        /// The first value of a header. `name` must be canonical (`Content-Length`).
        pub fn getHeader(self: *const Self, name: []const u8) ?[]const u8 {
            return self.headers.get(name);
        }

        /// Every value of a header, in order. `name` must be canonical.
        pub fn getHeaders(self: *const Self, name: []const u8) ValueIterator {
            return self.headers.getAll(name);
        }
    };
}

pub fn TypedMiddleware(comptime AppContext: type, comptime RequestContext: type, comptime schemas: Schemas) type {
    const Req = TypedRequest(RequestContext, schemas);
    const Res = ResponseType(schemas);
    const Act = TypedAction(AppContext, RequestContext, schemas);
    if (AppContext == void)
        return *const fn (std.Io, *Req, *Res, Act) anyerror!void
    else
        return *const fn (*AppContext, std.Io, *Req, *Res, Act) anyerror!void;
}

pub fn TypedCallback(comptime AppContext: type, comptime RequestContext: type, comptime schemas: Schemas) type {
    const Req = TypedRequest(RequestContext, schemas);
    const Res = ResponseType(schemas);
    if (AppContext == void)
        return *const fn (std.Io, *Req, *Res) anyerror!void
    else
        return *const fn (*AppContext, std.Io, *Req, *Res) anyerror!void;
}

/// Runs a typed route's middlewares, then its callback. Like the router's `Action`, a
/// middleware that does not call `next` ends the chain.
pub fn TypedAction(comptime AppContext: type, comptime RequestContext: type, comptime schemas: Schemas) type {
    return struct {
        const Self = @This();
        const Outer = GenericAction(AppContext, RequestContext);

        io: std.Io,
        request: *TypedRequest(RequestContext, schemas),
        response: *ResponseType(schemas),
        app_context: *AppContext,
        index: u8 = 0,
        middleware_list: []const TypedMiddleware(AppContext, RequestContext, schemas),
        callback: TypedCallback(AppContext, RequestContext, schemas),
        /// The router's action that reached this route, for its config and checks.
        outer: *const Outer,

        pub fn next(self: Self) !void {
            if (self.index == self.middleware_list.len) {
                try self.outer.checkRoute();
                self.request.content_type = self.outer.request.content_type;
                if (self.outer.config.offload) {
                    try libuv_io.offload(self.io, call, .{ self, libuv_io.threadedIo(self.io) });
                } else {
                    try call(self, self.io);
                }
                return;
            }
            const middleware = self.middleware_list[self.index];
            var action = self;
            action.index += 1;
            try invoke(AppContext, middleware, self.app_context, .{ self.io, self.request, self.response, action });
        }

        fn call(self: Self, io: std.Io) anyerror!void {
            return invoke(AppContext, self.callback, self.app_context, .{ io, self.request, self.response });
        }
    };
}

/// The types of a typed route, and constructors for its `Router.Handler`.
pub fn Route(comptime AppContext: type, comptime RequestContext: type, comptime schemas: Schemas) type {
    return struct {
        pub const Request = TypedRequest(RequestContext, schemas);
        pub const Action = TypedAction(AppContext, RequestContext, schemas);
        pub const Middleware = TypedMiddleware(AppContext, RequestContext, schemas);
        pub const Callback = TypedCallback(AppContext, RequestContext, schemas);
        pub const Response = ResponseType(schemas);
        pub const route_schemas = schemas;
        const RouterHandler = GenericRouter(AppContext, RequestContext).Handler;
        const Outer = GenericAction(AppContext, RequestContext);

        /// Like `Router.Handler`, with typed middlewares and callback.
        pub const Handler = struct {
            path: []const u8 = "",
            method: ?std.http.Method = .GET,
            callback: TypedCallback(AppContext, RequestContext, schemas),
            /// Run after the routers' middlewares and the validation, for this handler only.
            middlewares: []const TypedMiddleware(AppContext, RequestContext, schemas) = &.{},
            config: RouteConfig = .{},
        };

        pub fn handler(comptime h: Handler) RouterHandler {
            return .{ .path = h.path, .method = h.method, .endpoint = endpoint(h), .config = responseConfig(schemas, requestConfig(schemas, h.config, h.path), h.path) };
        }

        pub fn get(comptime path: []const u8, comptime callback: TypedCallback(AppContext, RequestContext, schemas)) RouterHandler {
            return handler(.{ .path = path, .method = .GET, .callback = callback });
        }
        pub fn post(comptime path: []const u8, comptime callback: TypedCallback(AppContext, RequestContext, schemas)) RouterHandler {
            return handler(.{ .path = path, .method = .POST, .callback = callback });
        }
        pub fn put(comptime path: []const u8, comptime callback: TypedCallback(AppContext, RequestContext, schemas)) RouterHandler {
            return handler(.{ .path = path, .method = .PUT, .callback = callback });
        }
        pub fn patch(comptime path: []const u8, comptime callback: TypedCallback(AppContext, RequestContext, schemas)) RouterHandler {
            return handler(.{ .path = path, .method = .PATCH, .callback = callback });
        }
        pub fn delete(comptime path: []const u8, comptime callback: TypedCallback(AppContext, RequestContext, schemas)) RouterHandler {
            return handler(.{ .path = path, .method = .DELETE, .callback = callback });
        }

        fn endpoint(comptime h: Handler) Endpoint(AppContext, RequestContext) {
            return struct {
                fn run(outer: Outer) anyerror!void {
                    var request: TypedRequest(RequestContext, schemas) = undefined;
                    const body_types = comptime bodyMediaTypes(schemas, h.config, h.path);
                    if (!try parse(RequestContext, schemas, body_types, outer.request, outer.response, &request)) return;
                    var typed = if (comptime schemas.response != null) ResponseType(schemas).init(outer.response) else {};
                    const action: TypedAction(AppContext, RequestContext, schemas) = .{
                        .io = outer.io,
                        .request = &request,
                        .response = if (comptime schemas.response != null) &typed else outer.response,
                        .app_context = outer.app_context,
                        .middleware_list = h.middlewares,
                        .callback = h.callback,
                        .outer = &outer,
                    };
                    try action.next();
                    if (comptime schemas.response != null) try typed.finish(outer.response, outer.request.method, outer.request.path);
                }
            }.run;
        }
    };
}

const Issue = struct {
    location: []const u8,
    path: []const u8,
    message: []const u8,
};

fn parse(
    comptime RequestContext: type,
    comptime schemas: Schemas,
    comptime body_types: []const []const u8,
    raw: *GenericRequest(RequestContext),
    response: *Response,
    out: *TypedRequest(RequestContext, schemas),
) !bool {
    const arena = response.arena.allocator();
    var issues: std.ArrayList(Issue) = .empty;
    var malformed = false;

    out.* = .{
        .method = raw.method,
        .path = raw.path,
        .version = raw.version,
        .context = &raw.context,
        .headers = &raw.headers,
        .query_params = undefined,
        .path_params = undefined,
        .body = undefined,
    };

    if (schemas.query_params) |Q| {
        const result = try Q.parseFieldsLeaky(arena, raw.query_params.list.items);
        switch (result) {
            .ok => |v| out.query_params = v,
            .invalid => |found| try collect(arena, &issues, "query_params", found),
        }
    } else out.query_params = &raw.query_params;

    if (schemas.path_params) |P| {
        const result = try P.parseFieldsLeaky(arena, raw.path_params.items());
        switch (result) {
            .ok => |v| out.path_params = v,
            .invalid => |found| try collect(arena, &issues, "path_params", found),
        }
    } else out.path_params = &raw.path_params;

    if (schemas.body) |B| {
        const body = raw.body orelse "";
        if (body.len == 0) {
            if (comptime @hasDecl(B, "required") and !B.required)
                out.body = null
            else
                try issues.append(arena, .{ .location = "body", .path = "", .message = "is required" });
        } else if (comptime isForm(B)) {
            const content_type = try checkBodyType(RequestContext, raw, response, body_types);
            const outcome = B.parseLeaky(arena, content_type, body) catch |err| return switch (err) {
                error.InvalidContentType => HttpError.BadRequest,
                error.Unsupported => HttpError.UnsupportedMediaType,
                error.TooLarge => HttpError.PayloadTooLarge,
                error.OutOfMemory => error.OutOfMemory,
            };
            if (outcome.value) |v| {
                out.body = v;
            } else {
                malformed = outcome.malformed;
                try collect(arena, &issues, "body", outcome.issues);
            }
        } else {
            _ = try checkBodyType(RequestContext, raw, response, body_types);
            switch (try B.parseJsonLeaky(arena, body)) {
                .ok => |v| out.body = v,
                .invalid => |found| {
                    malformed = found[0].code == .invalid_json;
                    try collect(arena, &issues, "body", found);
                },
            }
        }
    } else out.body = raw.body;

    if (issues.items.len == 0) return true;
    try reject(arena, response, if (malformed) 422 else 400, issues.items);
    return false;
}

fn checkBodyType(
    comptime RequestContext: type,
    request: *GenericRequest(RequestContext),
    response: *Response,
    comptime accepted: []const []const u8,
) ![]const u8 {
    const value = try request.bodyContentType();
    _ = negotiation.matchContentType(accepted, value) catch |err| switch (err) {
        error.Malformed => return HttpError.BadRequest,
        error.Unsupported => {
            const header = comptimeJoin(accepted, ", ");
            if (std.mem.eql(u8, request.method, "POST")) try response.addHeader("Accept-Post", header);
            if (std.mem.eql(u8, request.method, "PATCH")) try response.addHeader("Accept-Patch", header);
            return HttpError.UnsupportedMediaType;
        },
    };
    return value;
}

fn collect(arena: std.mem.Allocator, out: *std.ArrayList(Issue), location: []const u8, issues: []const sv.Issue) !void {
    for (issues) |issue| {
        var message: std.Io.Writer.Allocating = .init(arena);
        sv.English.writeCode(issue.code, &message.writer) catch return error.OutOfMemory;
        try out.append(arena, .{
            .location = location,
            .path = try std.fmt.allocPrint(arena, "{f}", .{issue.path("")}),
            .message = message.written(),
        });
    }
}

/// 422 when the body is not valid JSON, 400 for every other issue.
fn reject(arena: std.mem.Allocator, response: *Response, status: u16, issues: []const Issue) !void {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .errors = issues }, .{}, &out.writer);
    response.status_code = status;
    response.content_type = "application/json";
    response.body = out.written();
}

const testing = std.testing;
const test_allowed_methods: *const [6][]const u8 = &.{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD" };
const TestRequestContext = struct { user: u32 = 0 };
const RawRequest = GenericRequest(TestRequestContext);
const OuterAction = GenericAction(void, TestRequestContext);

const Search = sv.Schema(.{
    .q = sv.String(.{ .min = 1 }),
    .page = sv.Number(u32, .{ .required = false, .min = 1 }),
}, .{});
const UserPath = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 5 }) }, .{});

const All = Route(void, TestRequestContext, .{ .query_params = Search, .path_params = UserPath, .body = NewName });

const Seen = struct { page: ?u32, id: u32, name: [5]u8, name_len: usize, user: u32 };

const Harness = struct {
    arena: std.heap.ArenaAllocator,
    request: RawRequest,
    response: Response,

    var seen: ?Seen = null;
    var seen_by_middleware = false;

    fn middleware(_: std.Io, request: *All.Request, _: *Response, action: All.Action) anyerror!void {
        seen_by_middleware = request.path_params.id > 0;
        request.context.user = request.path_params.id * 10;
        try action.next();
    }

    fn callback(_: std.Io, request: *All.Request, _: *Response) anyerror!void {
        var s: Seen = .{ .page = request.query_params.page, .id = request.path_params.id, .name = undefined, .name_len = request.body.name.len, .user = request.context.user };
        @memcpy(s.name[0..s.name_len], request.body.name);
        seen = s;
        try testing.expectEqualStrings("zig", request.query_params.q);
        try testing.expectEqualStrings("application/json", request.getHeader("Content-Type").?);
    }

    const endpoint = All.handler(.{ .method = .PUT, .callback = callback, .middlewares = &.{middleware} }).endpoint.?;

    fn run(self: *Harness, raw: []const u8, id: []const u8, body: ?[]const u8) !void {
        self.arena = .init(testing.allocator);
        const allocator = self.arena.allocator();
        self.response = Response.init(allocator);
        self.request = RawRequest.init(allocator);
        self.request.context = .{};
        try self.request.parseRequest(try allocator.dupe(u8, raw), test_allowed_methods);
        self.request.path_params.fields[0] = .{ .name = "id", .value = id };
        self.request.path_params.len = 1;
        self.request.body = body;

        seen = null;
        seen_by_middleware = false;
        const action: OuterAction = .{
            .io = testing.io,
            .request = &self.request,
            .response = &self.response,
            .index = 0,
            .app_context = undefined,
            .middleware_list = &.{},
            .endpoint = endpoint,
        };
        try action.next();
    }

    fn deinit(self: *Harness) void {
        self.arena.deinit();
    }
};

const json_put = "PUT /users/7?q=zig&page=2 HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n";

test "Request has the schemas' types, and the raw ones without a schema" {
    try testing.expectEqual(Search.Type, @FieldType(All.Request, "query_params"));
    try testing.expectEqual(UserPath.Type, @FieldType(All.Request, "path_params"));
    try testing.expectEqual(NewName.Type, @FieldType(All.Request, "body"));
    const Plain = TypedRequest(void, .{});
    try testing.expectEqual(*const Fields, @FieldType(Plain, "query_params"));
    try testing.expectEqual(*const Params, @FieldType(Plain, "path_params"));
    try testing.expectEqual(?[]const u8, @FieldType(Plain, "body"));
    try testing.expectEqual(?NewName.Type, @FieldType(TypedRequest(void, .{ .body = sv.Schema(NewName, .{ .required = false }) }), "body"));
    try testing.expect(TypedRequest(void, .{ .body = NewName }) == TypedRequest(void, .{ .body = NewName }));
}

test "valid input reaches the typed middlewares and the handler" {
    var h: Harness = undefined;
    try h.run(json_put, "7", "{\"name\": \"Ana\"}");
    defer h.deinit();
    try testing.expect(Harness.seen_by_middleware);
    const seen = Harness.seen.?;
    try testing.expectEqual(@as(?u32, 2), seen.page);
    try testing.expectEqual(@as(u32, 7), seen.id);
    try testing.expectEqualStrings("Ana", seen.name[0..seen.name_len]);
    try testing.expectEqual(@as(u16, 200), h.response.status_code);
    try testing.expectEqual(@as(u32, 70), seen.user);
    try testing.expectEqual(@as(u32, 70), h.request.context.user);
}

test "every invalid part is reported in one 400" {
    var h: Harness = undefined;
    try h.run("PUT /users/0?page=x HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n", "0", "{\"name\": \"too long\"}");
    defer h.deinit();
    try testing.expect(Harness.seen == null);
    try testing.expect(!Harness.seen_by_middleware);
    try testing.expectEqual(@as(u16, 400), h.response.status_code);
    try testing.expectEqualStrings("application/json", h.response.content_type.?);
    try testing.expectEqualStrings(
        \\{"errors":[{"location":"query_params","path":"q","message":"is required"},{"location":"query_params","path":"page","message":"must be a number"},{"location":"path_params","path":"id","message":"must be at least 1"},{"location":"body","path":"name","message":"must be at most 5 characters"}]}
    , h.response.body.?);
}

test "malformed JSON is a 422" {
    var h: Harness = undefined;
    try h.run(json_put, "7", "{\"name\": ");
    defer h.deinit();
    try testing.expectEqual(@as(u16, 422), h.response.status_code);
    try testing.expectEqualStrings(
        \\{"errors":[{"location":"body","path":"","message":"must be valid JSON"}]}
    , h.response.body.?);
}

test "malformed JSON is a 422 even with other issues" {
    var h: Harness = undefined;
    try h.run("PUT /users/0 HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n", "0", "{");
    defer h.deinit();
    try testing.expectEqual(@as(u16, 422), h.response.status_code);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, h.response.body.?, "\"location\""));
}

test "valid JSON of the wrong shape is a 400" {
    var h: Harness = undefined;
    try h.run(json_put, "7", "[1]");
    defer h.deinit();
    try testing.expectEqual(@as(u16, 400), h.response.status_code);
    try testing.expectEqualStrings(
        \\{"errors":[{"location":"body","path":"","message":"must be an object"}]}
    , h.response.body.?);
}

test "a missing required body is reported" {
    var h: Harness = undefined;
    try h.run(json_put, "7", null);
    defer h.deinit();
    try testing.expectEqual(@as(u16, 400), h.response.status_code);
    try testing.expectEqualStrings(
        \\{"errors":[{"location":"body","path":"","message":"is required"}]}
    , h.response.body.?);
}

test "a body that is not JSON is a 415" {
    var h: Harness = undefined;
    try testing.expectError(HttpError.UnsupportedMediaType, h.run(
        "PUT /users/7?q=zig HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n\r\n",
        "7",
        "{\"name\": \"Ana\"}",
    ));
    h.deinit();
}

test "an optional body may be missing; parts without a schema stay raw" {
    const Opt = Route(void, void, .{ .body = sv.Schema(NewName, .{ .required = false }) });
    const S = struct {
        var body: ?NewName.Type = undefined;
        var page: ?[]const u8 = null;
        fn callback(_: std.Io, request: *Opt.Request, _: *Response) anyerror!void {
            body = request.body;
            page = request.query_params.get("page");
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    var request = GenericRequest(void).init(arena.allocator());
    try request.parseRequest(try arena.allocator().dupe(u8, "GET /x?page=3 HTTP/1.1\r\nHost: x\r\n\r\n"), test_allowed_methods);
    const action: GenericAction(void, void) = .{
        .io = testing.io,
        .request = &request,
        .response = &response,
        .index = 0,
        .app_context = undefined,
        .middleware_list = &.{},
        .endpoint = Opt.get("/x", S.callback).endpoint.?,
    };
    try action.next();
    try testing.expectEqual(@as(?NewName.Type, null), S.body);
    try testing.expectEqualStrings("3", S.page.?);
}

test "a typed middleware that does not call next ends the chain" {
    const R = Route(void, void, .{ .path_params = UserPath });
    const S = struct {
        var called = false;
        fn stop(_: std.Io, _: *R.Request, response: *Response, _: R.Action) anyerror!void {
            response.status_code = 403;
        }
        fn callback(_: std.Io, _: *R.Request, _: *Response) anyerror!void {
            called = true;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    var request = GenericRequest(void).init(arena.allocator());
    try request.parseRequest(try arena.allocator().dupe(u8, "GET /u/1 HTTP/1.1\r\nHost: x\r\n\r\n"), test_allowed_methods);
    request.path_params.fields[0] = .{ .name = "id", .value = "1" };
    request.path_params.len = 1;
    const action: GenericAction(void, void) = .{
        .io = testing.io,
        .request = &request,
        .response = &response,
        .index = 0,
        .app_context = undefined,
        .middleware_list = &.{},
        .endpoint = R.handler(.{ .callback = S.callback, .middlewares = &.{S.stop} }).endpoint.?,
    };
    try action.next();
    try testing.expect(!S.called);
    try testing.expectEqual(@as(u16, 403), response.status_code);
}

test "typed routes with an app context" {
    const App = struct { hits: u32 = 0 };
    const R = Route(App, void, .{ .path_params = UserPath });
    const S = struct {
        fn mw(app: *App, _: std.Io, request: *R.Request, _: *Response, action: R.Action) anyerror!void {
            app.hits += request.path_params.id;
            try action.next();
        }
        fn callback(app: *App, _: std.Io, request: *R.Request, _: *Response) anyerror!void {
            app.hits += request.path_params.id;
        }
    };
    var app: App = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    var request = GenericRequest(void).init(arena.allocator());
    try request.parseRequest(try arena.allocator().dupe(u8, "GET /u/4 HTTP/1.1\r\nHost: x\r\n\r\n"), test_allowed_methods);
    request.path_params.fields[0] = .{ .name = "id", .value = "4" };
    request.path_params.len = 1;
    const action: GenericAction(App, void) = .{
        .io = testing.io,
        .request = &request,
        .response = &response,
        .index = 0,
        .app_context = &app,
        .middleware_list = &.{},
        .endpoint = R.handler(.{ .callback = S.callback, .middlewares = &.{S.mw} }).endpoint.?,
    };
    try action.next();
    try testing.expectEqual(@as(u32, 8), app.hits);
}

const UserOut = sv.Schema(.{
    .id = sv.Number(u32, .{}),
    .name = sv.String(.{}),
    .nickname = sv.String(.{ .required = false }),
    .tags = sv.Array(sv.String(.{}), .{}),
}, .{});

fn runTyped(endpoint: Endpoint(void, void), raw: []const u8, arena: std.mem.Allocator, response: *Response) !void {
    var request = GenericRequest(void).init(arena);
    try request.parseRequest(try arena.dupe(u8, raw), test_allowed_methods);
    const action: GenericAction(void, void) = .{
        .io = testing.io,
        .request = &request,
        .response = response,
        .index = 0,
        .app_context = undefined,
        .middleware_list = &.{},
        .endpoint = endpoint,
    };
    try action.next();
}

test "a response schema gives the route a typed response, sent as JSON" {
    const R = Route(void, void, .{ .response = UserOut });
    try testing.expectEqual(?UserOut.Type, @FieldType(R.Response, "body"));
    try testing.expect(R.Response.body_required);
    try testing.expectEqual(Response, Route(void, void, .{}).Response);
    try testing.expect(!Route(void, void, .{ .response = sv.Schema(UserOut, .{ .nullable = true }) }).Response.body_required);

    const S = struct {
        fn callback(_: std.Io, _: *R.Request, response: *R.Response) anyerror!void {
            response.status_code = 201;
            try response.addHeader("Location", "/u/7");
            response.body = .{ .id = 7, .name = "Ana", .tags = &.{ "a", "b" } };
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    try runTyped(R.get("/u", S.callback).endpoint.?, "GET /u HTTP/1.1\r\nHost: x\r\n\r\n", arena.allocator(), &response);
    try testing.expectEqual(@as(u16, 201), response.status_code);
    try testing.expectEqualStrings("/u/7", response.headers.get("Location").?);
    try testing.expectEqualStrings("application/json", response.content_type.?);
    try testing.expectEqualStrings(
        \\{"id":7,"name":"Ana","nickname":null,"tags":["a","b"]}
    , response.body.?);
}

test "a typed middleware can set the body and end the chain" {
    const R = Route(void, void, .{ .response = UserOut });
    const S = struct {
        var called = false;
        fn cached(_: std.Io, _: *R.Request, response: *R.Response, _: R.Action) anyerror!void {
            response.body = .{ .id = 1, .name = "cached", .tags = &.{} };
        }
        fn callback(_: std.Io, _: *R.Request, _: *R.Response) anyerror!void {
            called = true;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    const endpoint = R.handler(.{ .callback = S.callback, .middlewares = &.{S.cached} }).endpoint.?;
    try runTyped(endpoint, "GET /u HTTP/1.1\r\nHost: x\r\n\r\n", arena.allocator(), &response);
    try testing.expect(!S.called);
    try testing.expectEqualStrings(
        \\{"id":1,"name":"cached","nickname":null,"tags":[]}
    , response.body.?);
}

test "a required response body that is never set is a 500" {
    const R = Route(void, void, .{ .response = UserOut });
    const S = struct {
        fn callback(_: std.Io, _: *R.Request, _: *R.Response) anyerror!void {}
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    try testing.expectError(HttpError.InternalServerError, runTyped(R.get("/u", S.callback).endpoint.?, "GET /u HTTP/1.1\r\nHost: x\r\n\r\n", arena.allocator(), &response));
}

test "an optional response body left null sends no body" {
    const R = Route(void, void, .{ .response = sv.Schema(UserOut, .{ .required = false }) });
    const S = struct {
        fn callback(_: std.Io, _: *R.Request, response: *R.Response) anyerror!void {
            response.status_code = 204;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    try runTyped(R.get("/u", S.callback).endpoint.?, "GET /u HTTP/1.1\r\nHost: x\r\n\r\n", arena.allocator(), &response);
    try testing.expectEqual(@as(u16, 204), response.status_code);
    try testing.expect(response.body == null);
}

test "debug builds check the response body against the schema's constraints" {
    if (builtin.mode != .debug) return error.SkipZigTest;
    const R = Route(void, void, .{ .response = sv.Schema(.{
        .name = sv.String(.{ .min = 1 }),
        .items = sv.Array(sv.Number(u8, .{ .max = 9 }), .{}),
    }, .{}) });
    const S = struct {
        var name: []const u8 = "";
        fn callback(_: std.Io, _: *R.Request, response: *R.Response) anyerror!void {
            response.body = .{ .name = name, .items = &.{ 1, 2 } };
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    const endpoint = R.get("/u", S.callback).endpoint.?;
    const raw = "GET /u HTTP/1.1\r\nHost: x\r\n\r\n";
    S.name = "";
    try testing.expectError(HttpError.InternalServerError, runTyped(endpoint, raw, arena.allocator(), &response));
    S.name = "ok";
    try runTyped(endpoint, raw, arena.allocator(), &response);
    try testing.expectEqualStrings(
        \\{"name":"ok","items":[1,2]}
    , response.body.?);
}

test "a response schema makes the route produce JSON" {
    const R = Route(void, void, .{ .response = UserOut });
    const S = struct {
        fn callback(_: std.Io, _: *R.Request, _: *R.Response) anyerror!void {}
    };
    const produces = R.get("/u", S.callback).config.produces.?;
    try testing.expectEqual(@as(usize, 1), produces.len);
    try testing.expectEqualStrings("application/json", produces[0]);
    const off = R.handler(.{ .callback = S.callback, .config = .{ .produces = &.{} } });
    try testing.expectEqual(@as(usize, 0), off.config.produces.?.len);
}

const form_schema = @import("form_schema.zig");

const UploadForm = form_schema.Form(.{
    .title = sv.String(.{ .min = 1 }),
    .photo = form_schema.FormFile(.{ .types = &.{"image/*"} }),
}, .{});
const Upload = Route(void, void, .{ .body = UploadForm });

const FormHarness = struct {
    arena: std.heap.ArenaAllocator,
    request: GenericRequest(void),
    response: Response,

    var title: ?[]const u8 = null;
    var photo: ?[]const u8 = null;

    fn callback(_: std.Io, request: *Upload.Request, _: *Response) anyerror!void {
        title = request.body.title;
        photo = request.body.photo.data;
    }

    fn run(self: *FormHarness, head: []const u8, body: []const u8) !void {
        self.arena = .init(testing.allocator);
        const a = self.arena.allocator();
        self.response = Response.init(a);
        self.request = GenericRequest(void).init(a);
        try self.request.parseRequest(try a.dupe(u8, head), test_allowed_methods);
        self.request.body = if (body.len > 0) try a.dupe(u8, body) else null;
        title = null;
        photo = null;
        const action: GenericAction(void, void) = .{
            .io = testing.io,
            .request = &self.request,
            .response = &self.response,
            .index = 0,
            .app_context = undefined,
            .middleware_list = &.{},
            .endpoint = Upload.post("/upload", callback).endpoint.?,
        };
        try action.next();
    }
};

const form_head = "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n";
const form_body =
    "--B\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nBeach\r\n" ++
    "--B\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"b.png\"\r\nContent-Type: image/png\r\n\r\nPNG\r\n" ++
    "--B--";

test "a form body reaches the handler typed" {
    var h: FormHarness = undefined;
    defer h.arena.deinit();
    try h.run(form_head, form_body);
    try testing.expectEqualStrings("Beach", FormHarness.title.?);
    try testing.expectEqualStrings("PNG", FormHarness.photo.?);
    try testing.expectEqual(@as(u16, 200), h.response.status_code);
}

test "an invalid form is a 400 and a malformed one a 422" {
    var h: FormHarness = undefined;
    try h.run(form_head, "--B\r\nContent-Disposition: form-data; name=\"photo\"\r\n\r\ntext\r\n--B--");
    try testing.expect(FormHarness.title == null);
    try testing.expectEqual(@as(u16, 400), h.response.status_code);
    try testing.expectEqualStrings(
        \\{"errors":[{"location":"body","path":"title","message":"is required"},{"location":"body","path":"photo","message":"must be a file"}]}
    , h.response.body.?);
    h.arena.deinit();

    try h.run(form_head, "--B\r\ngarbage");
    try testing.expectEqual(@as(u16, 422), h.response.status_code);
    try testing.expectEqualStrings(
        \\{"errors":[{"location":"body","path":"","message":"must be valid multipart/form-data"}]}
    , h.response.body.?);
    h.arena.deinit();

    try h.run(form_head, "");
    try testing.expectEqual(@as(u16, 400), h.response.status_code);
    h.arena.deinit();
}

test "a form route rejects other media types and broken boundaries" {
    var h: FormHarness = undefined;
    try testing.expectError(HttpError.UnsupportedMediaType, h.run("POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n", "{}"));
    try testing.expectEqualStrings("multipart/form-data", h.response.headers.get("Accept-Post").?);
    h.arena.deinit();

    // Files can only be sent as multipart.
    try testing.expectError(HttpError.UnsupportedMediaType, h.run("POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n", "title=x"));
    h.arena.deinit();

    try testing.expectError(HttpError.BadRequest, h.run("POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data\r\n\r\n", form_body));
    h.arena.deinit();
}

test "a form route defaults its consumes, and checks the one it is given" {
    try testing.expectEqualSlices([]const u8, &.{"multipart/form-data"}, Upload.post("/u", FormHarness.callback).config.consumes.?);
    const SearchRoute = Route(void, void, .{ .body = form_schema.Form(.{ .q = sv.String(.{}) }, .{}) });
    const S = struct {
        fn cb(_: std.Io, _: *SearchRoute.Request, _: *Response) anyerror!void {}
    };
    try testing.expectEqual(@as(usize, 2), SearchRoute.post("/s", S.cb).config.consumes.?.len);
    const only_urlencoded = SearchRoute.handler(.{ .method = .POST, .callback = S.cb, .config = .{ .consumes = &.{"application/x-www-form-urlencoded"} } });
    try testing.expectEqual(@as(usize, 1), only_urlencoded.config.consumes.?.len);
}
