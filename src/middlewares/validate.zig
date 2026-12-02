const std = @import("std");
const sv = @import("schema_validator");
const Middleware = @import("../handler.zig").Middleware;
const wrapMiddleware = @import("../handler.zig").wrapMiddleware;
const Response = @import("../http/response.zig").Response;
const GenericRequest = @import("../http/request.zig").GenericRequest;
const typeId = @import("../http/request.zig").typeId;
const GenericAction = @import("../action.zig").GenericAction;
const HttpError = @import("../http/http_error.zig").HttpError;
const negotiation = @import("../http/negotiation.zig");

pub const Schemas = struct {
    query_params: ?type = null,
    path_params: ?type = null,
    body: ?type = null,
};

pub fn Input(comptime schemas: Schemas) type {
    var names: [3][]const u8 = undefined;
    var types: [3]type = undefined;
    var n: usize = 0;
    if (schemas.query_params) |Q| {
        names[n] = "query_params";
        types[n] = FieldsType(Q, "query_params");
        n += 1;
    }
    if (schemas.path_params) |P| {
        names[n] = "path_params";
        types[n] = FieldsType(P, "path_params");
        n += 1;
    }
    if (schemas.body) |B| {
        names[n] = "body";
        types[n] = BodyType(B);
        n += 1;
    }
    const attrs: [3]std.builtin.Type.Struct.FieldAttributes = @splat(.{});
    return @Struct(.auto, null, names[0..n], types[0..n], attrs[0..n]);
}

fn FieldsType(comptime S: type, comptime what: []const u8) type {
    if (!@hasDecl(S, "parseFieldsLeaky"))
        @compileError(what ++ " must be a schema-validator Schema, got " ++ @typeName(S));
    return S.Type;
}

fn BodyType(comptime B: type) type {
    if (!@hasDecl(B, "parseJsonLeaky"))
        @compileError("body must be a schema-validator validator, got " ++ @typeName(B));
    const required = !@hasDecl(B, "required") or B.required;
    const nullable = @hasDecl(B, "nullable") and B.nullable;
    return if (required and !nullable) B.Type else ?B.Type;
}

const Issue = struct {
    location: []const u8,
    path: []const u8,
    message: []const u8,
};

pub fn ValidateMiddleware(
    comptime AppContext: type,
    comptime RequestContext: type,
    comptime schemas: Schemas,
) Middleware(AppContext, RequestContext) {
    const Request = GenericRequest(RequestContext);
    const Action = GenericAction(AppContext, RequestContext);
    const In = Input(schemas);

    return wrapMiddleware(AppContext, RequestContext, struct {
        fn handle(_: std.Io, request: *Request, response: *Response, action: Action) anyerror!void {
            const arena = response.arena.allocator();
            var input: In = undefined;
            var issues: std.ArrayList(Issue) = .empty;
            var malformed = false;

            if (schemas.query_params) |Q| {
                const result = try Q.parseFieldsLeaky(arena, request.query_params.list.items);
                if (result.value) |v| input.query_params = v else try collect(arena, &issues, "query_params", result.issues());
            }
            if (schemas.path_params) |P| {
                const result = try P.parseFieldsLeaky(arena, request.path_params.items());
                if (result.value) |v| input.path_params = v else try collect(arena, &issues, "path_params", result.issues());
            }
            if (schemas.body) |B| {
                const body = request.body orelse "";
                if (body.len == 0) {
                    if (comptime @hasDecl(B, "required") and !B.required)
                        input.body = null
                    else
                        try issues.append(arena, .{ .location = "body", .path = "", .message = "is required" });
                } else {
                    try checkJson(request, response);
                    const result = try B.parseJsonLeaky(arena, body);
                    if (result.isValid()) {
                        input.body = if (@typeInfo(@TypeOf(input.body)) == .optional) result.value else result.value.?;
                    } else {
                        malformed = std.mem.eql(u8, result.issues()[0].message, invalid_json_message);
                        try collect(arena, &issues, "body", result.issues());
                    }
                }
            }

            if (issues.items.len > 0) return reject(arena, response, if (malformed) 422 else 400, issues.items);

            request.input = &input;
            request.input_type = typeId(In);
            defer {
                request.input = null;
                request.input_type = null;
            }
            try action.next();
        }

        fn checkJson(request: *Request, response: *Response) !void {
            const value = request.getHeader("Content-Type") orelse "application/octet-stream";
            _ = negotiation.matchContentType(&.{"application/json"}, value) catch |err| switch (err) {
                error.Malformed => return HttpError.BadRequest,
                error.Unsupported => {
                    if (std.mem.eql(u8, request.method, "POST")) try response.addHeader("Accept-Post", "application/json");
                    if (std.mem.eql(u8, request.method, "PATCH")) try response.addHeader("Accept-Patch", "application/json");
                    return HttpError.UnsupportedMediaType;
                },
            };
        }
    }.handle);
}

fn collect(arena: std.mem.Allocator, out: *std.ArrayList(Issue), location: []const u8, issues: anytype) !void {
    for (issues) |issue| try out.append(arena, .{ .location = location, .path = issue.path, .message = issue.message });
}

const invalid_json_message = "must be valid JSON";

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
const TestRequest = GenericRequest(void);
const TestAction = GenericAction(void, void);
const Field = @import("../http/fields.zig").Field;

const Search = sv.Schema(.{
    .q = sv.String(.{ .min = 1 }),
    .page = sv.Number(u32, .{ .required = false, .min = 1 }),
}, .{});
const UserPath = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 5 }) }, .{});

const all: Schemas = .{ .query_params = Search, .path_params = UserPath, .body = NewName };
const AllInput = Input(all);

const Harness = struct {
    arena: std.heap.ArenaAllocator,
    request: TestRequest,
    response: Response,

    var seen: ?AllInput = null;
    var seen_by_middleware = false;

    fn after(_: std.Io, request: *TestRequest, _: *Response, action: TestAction) anyerror!void {
        seen_by_middleware = request.maybeInput(AllInput) != null;
        try action.next();
    }

    fn callback(_: std.Io, request: *TestRequest, _: *Response) anyerror!void {
        const input = request.getInput(AllInput);
        seen = input.*;
        // Strings are copied out, since the arena they point into is freed with the harness.
        try testing.expectEqualStrings("zig", input.query_params.q);
    }

    fn run(self: *Harness, raw: []const u8, id: []const u8, body: ?[]const u8) !void {
        self.arena = .init(testing.allocator);
        const allocator = self.arena.allocator();
        self.response = Response.init(allocator);
        self.request = TestRequest.init(allocator);
        try self.request.parseRequest(try allocator.dupe(u8, raw), test_allowed_methods);
        self.request.path_params.fields[0] = .{ .name = "id", .value = id };
        self.request.path_params.len = 1;
        self.request.body = body;

        seen = null;
        seen_by_middleware = false;
        const action: TestAction = .{
            .io = testing.io,
            .request = &self.request,
            .response = &self.response,
            .index = 0,
            .app_context = undefined,
            .middleware_list = &.{ ValidateMiddleware(void, void, all), after },
            .callback = callback,
        };
        try action.next();
        try testing.expectEqual(@as(?*const anyopaque, null), self.request.input);
    }

    fn deinit(self: *Harness) void {
        self.response.deinit();
        self.request.deinit();
        self.arena.deinit();
    }
};

const json_put = "PUT /users/7?q=zig&page=2 HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n";

test "Input has a field per schema" {
    try testing.expectEqual(Search.Type, @FieldType(AllInput, "query_params"));
    try testing.expectEqual(UserPath.Type, @FieldType(AllInput, "path_params"));
    try testing.expectEqual(NewName.Type, @FieldType(AllInput, "body"));
    try testing.expectEqual(@as(usize, 1), @typeInfo(Input(.{ .body = NewName })).@"struct".field_names.len);
    try testing.expectEqual(?NewName.Type, @FieldType(Input(.{ .body = sv.Schema(NewName, .{ .required = false }) }), "body"));
    try testing.expect(Input(.{ .body = NewName }) == Input(.{ .body = NewName }));
}

test "valid input reaches later middlewares and the handler" {
    var h: Harness = undefined;
    try h.run(json_put, "7", "{\"name\": \"Ana\"}");
    defer h.deinit();
    try testing.expect(Harness.seen_by_middleware);
    const input = Harness.seen.?;
    try testing.expectEqual(@as(?u32, 2), input.query_params.page);
    try testing.expectEqual(@as(u32, 7), input.path_params.id);
    try testing.expectEqual(@as(u16, 200), h.response.status_code);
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

test "an optional body may be missing" {
    const Opt = Input(.{ .body = sv.Schema(NewName, .{ .required = false }) });
    const S = struct {
        var body: ?NewName.Type = undefined;
        fn callback(_: std.Io, request: *TestRequest, _: *Response) anyerror!void {
            body = request.getInput(Opt).body;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response = Response.init(arena.allocator());
    var request = TestRequest.init(arena.allocator());
    const action: TestAction = .{
        .io = testing.io,
        .request = &request,
        .response = &response,
        .index = 0,
        .app_context = undefined,
        .middleware_list = &.{ValidateMiddleware(void, void, .{ .body = sv.Schema(NewName, .{ .required = false }) })},
        .callback = S.callback,
    };
    try action.next();
    try testing.expectEqual(@as(?NewName.Type, null), S.body);
}
