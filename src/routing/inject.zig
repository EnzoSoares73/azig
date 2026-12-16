//! Fills handler and middleware parameters by type. The extractors of each middleware, and of the
//! handler, are validated just before it runs, reporting all of its issues in one 400. A route's
//! own middlewares and its handler share what they extract.

const std = @import("std");
const builtin = @import("builtin");
const sv = @import("schema_validator");
const http_response = @import("../http/response.zig");
const Response = http_response.Response;
const http_request = @import("../http/request.zig");
const Request = http_request.Request;
const HttpError = @import("../http/http_error.zig").HttpError;
const negotiation = @import("../http/negotiation.zig");
const http_header = @import("../http/header.zig");
const CookieSigner = @import("../http/cookie.zig").Signer;
const next_mod = @import("next.zig");
const Next = next_mod.Next;
const RouteConfig = @import("router.zig").RouteConfig;
const comptimeJoin = @import("../util.zig").comptimeJoin;
const libuv_io = @import("../io/libuv.zig");

const logger = std.log.scoped(.route);
const json_media_type = "application/json";

const failure = @import("../http/failure.zig");
const Issue = failure.Issue;

/// Every issue found by the extractors of one middleware or handler.
const IssueList = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(Issue) = .empty,
    /// A 422 rather than a 400: the body could not be parsed at all.
    malformed: bool = false,

    /// Fails the request with a 400, or a 422, listing the issues.
    fn reject(self: *const IssueList, response: *Response) HttpError {
        const err = if (self.malformed) HttpError.UnprocessableContent else HttpError.BadRequest;
        return http_response.recordFailure(response, .{ .err = err, .issues = self.list.items });
    }
};

/// Where an extractor reports its issues, under its `location`.
pub const Issues = struct {
    all: *IssueList,
    location: []const u8,
    /// The extractor's `path`.
    path: []const u8,

    /// An issue at the extractor's `path`.
    pub fn add(self: *Issues, message: []const u8) !void {
        return self.addAt(self.path, message);
    }

    /// An issue at another path, like a field of the part the extractor reads.
    pub fn addAt(self: *Issues, path: []const u8, message: []const u8) !void {
        try self.all.list.append(self.all.arena, .{ .location = self.location, .path = path, .message = message });
    }

    fn addAll(self: *Issues, found: []const sv.Issue) !void {
        const arena = self.all.arena;
        for (found) |issue| {
            var message: std.Io.Writer.Allocating = .init(arena);
            sv.English.writeCode(issue.code, &message.writer) catch return error.OutOfMemory;
            try self.addAt(try std.fmt.allocPrint(arena, "{f}", .{issue.path("")}), message.written());
        }
    }

    fn setMalformed(self: *Issues) void {
        self.all.malformed = true;
    }
};

/// What an extractor reads the request from.
pub const ExtractContext = struct {
    request: *const Request,
    /// The request's arena, freed once the response has been sent.
    arena: std.mem.Allocator,
    io: std.Io,
};

/// `missing` is a 400 for a required parameter and null for an optional one.
pub fn Extraction(comptime T: type) type {
    return union(enum) { ok: T, missing, invalid };
}

/// Comptime field linking an extractor type to its implementation, so it takes no space.
const marker = "azig.extractor";
const FieldAttributes = std.lang.Type.Struct.FieldAttributes;

/// Has the fields of `Value` so handlers read `path.id`; a non-struct value is in `.value`.
fn Extractor(comptime Value: type, comptime Impl: type) type {
    const m: FieldAttributes = .{ .@"comptime" = true, .default_value_ptr = &@as(Impl, .{}) };
    switch (@typeInfo(Value)) {
        .@"struct" => |s| if (!s.is_tuple) return @Struct(
            .auto,
            null,
            s.field_names ++ &[_][:0]const u8{marker},
            s.field_types ++ &[_]type{Impl},
            s.field_attrs ++ &[_]FieldAttributes{m},
        ),
        else => {},
    }
    return @Struct(.auto, null, &.{ "value", marker }, &.{ Value, Impl }, &.{ .{}, m });
}

fn wrap(comptime T: type, value: anytype) T {
    var out: T = undefined;
    if (comptime @hasField(T, "value") and !(@typeInfo(@TypeOf(value)) == .@"struct" and @hasField(@TypeOf(value), "value"))) {
        out.value = value;
    } else {
        inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |name| @field(out, name) = @field(value, name);
    }
    return out;
}

/// What `unwrap` returns: the value an extractor type was made from.
fn Unwrapped(comptime T: type) type {
    if (@typeInfo(T) != .@"struct" or !@hasField(T, marker))
        @compileError("unwrap takes a Path, Query, Body, Header, Cookie or SignedCookie, got " ++ @typeName(T));
    return @FieldType(Payload(@FieldType(T, marker).extract), "ok");
}

/// The plain value behind an extractor: the `NewUser` of an `azig.Body(NewUser)`, to pass on or
/// store.
pub fn unwrap(part: anytype) Unwrapped(@TypeOf(part)) {
    const Value = Unwrapped(@TypeOf(part));
    if (comptime @typeInfo(Value) != .@"struct" or @typeInfo(Value).@"struct".is_tuple) return part.value;
    var out: Value = undefined;
    inline for (@typeInfo(Value).@"struct".field_names) |name| @field(out, name) = @field(part, name);
    return out;
}

fn isForm(comptime B: type) bool {
    return @hasDecl(B, "form_schema");
}

/// The schema of `T`: `T` itself when it is a schema-validator validator or an `azig.Form`, or one
/// derived from a plain type.
fn SchemaOf(comptime T: type, comptime what: []const u8) type {
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (isForm(T) or (@hasDecl(T, "Type") and @hasDecl(T, "fromValue"))) return T;
            if (!s.is_tuple) return sv.Derive(T, .{});
        },
        // Derive only takes structs, so borrow the validator it gives a field.
        .pointer => return sv.Derive(struct { value: T }, .{}).schema_fields.value,
        else => {},
    }
    @compileError(what ++ " takes a struct or a schema-validator validator, got " ++ @typeName(T));
}

/// Path and query params are named, so only objects can hold them.
fn FieldsSchemaOf(comptime T: type, comptime what: []const u8) type {
    const S = SchemaOf(T, what);
    if (!@hasDecl(S, "parseFieldsLeaky")) @compileError(what ++ " takes a struct or a schema-validator Schema, got " ++ @typeName(T));
    const fields = S.schema_fields;
    for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        if (!readsText(@field(fields, name)))
            @compileError(what ++ " field '" ++ name ++ "'" ++ (if (S == T) "" else " of " ++ @typeName(T)) ++
                " can't be read from text; use numbers, bool, []const u8, enums, slices of those or a validator with fromText");
    }
    return S;
}

fn readsText(comptime V: type) bool {
    if (@hasDecl(V, "ItemValidator")) return @hasDecl(V.ItemValidator, "fromText");
    return @hasDecl(V, "fromText") or @hasDecl(V, "fromTexts");
}

/// On a 415, `extractFor` sends the accepted types in `Accept-Post` or `Accept-Patch`.
fn bodyType(request: *const Request, comptime accepted: []const []const u8) ![]const u8 {
    const value = try http_request.bodyContentType(request);
    _ = negotiation.matchContentType(accepted, value) catch |err| return switch (err) {
        error.Malformed => HttpError.BadRequest,
        error.Unsupported => HttpError.UnsupportedMediaType,
    };
    return value;
}

/// `T` is a plain struct or a schema-validator Schema.
pub fn Path(comptime T: type) type {
    const S = FieldsSchemaOf(T, "Path");
    return Extractor(S.Type, struct {
        pub const location = "path_params";
        pub const order = 1;
        pub const path_schema = S;
        pub fn extract(ctx: ExtractContext, issues: *Issues) !Extraction(S.Type) {
            const arena = ctx.arena;
            switch (try S.parseFieldsLeaky(arena, ctx.request.path_params.items())) {
                .ok => |v| return .{ .ok = v },
                .invalid => |found| {
                    try issues.addAll(found);
                    return .invalid;
                },
            }
        }
    });
}

/// `T` is a plain struct or a schema-validator Schema.
pub fn Query(comptime T: type) type {
    const S = FieldsSchemaOf(T, "Query");
    return Extractor(S.Type, struct {
        pub const location = "query_params";
        pub const order = 0;
        pub fn extract(ctx: ExtractContext, issues: *Issues) !Extraction(S.Type) {
            const arena = ctx.arena;
            switch (try S.parseFieldsLeaky(arena, ctx.request.query_params.items())) {
                .ok => |v| return .{ .ok = v },
                .invalid => |found| {
                    try issues.addAll(found);
                    return .invalid;
                },
            }
        }
    });
}

/// A JSON body, or a form body (`azig.Form`), which sets the route's `consumes`. `T` is a plain
/// struct or slice, a schema-validator validator or an `azig.Form`.
pub fn Body(comptime T: type) type {
    const B = SchemaOf(T, "Body");
    return Extractor(B.Type, struct {
        pub const location = "body";
        pub const order = 3;
        pub const body_schema = B;
        pub const accepted_header = comptimeJoin(if (isForm(B)) B.media_types else &.{json_media_type}, ", ");
        pub fn extract(ctx: ExtractContext, issues: *Issues) !Extraction(B.Type) {
            const arena = ctx.arena;
            const body = ctx.request.body orelse "";
            if (body.len == 0) return .missing;
            if (comptime isForm(B)) {
                const content_type = try bodyType(ctx.request, B.media_types);
                const outcome = B.parseLeaky(arena, content_type, body) catch |err| return switch (err) {
                    error.InvalidContentType => error.BadRequest,
                    error.Unsupported => error.UnsupportedMediaType,
                    error.TooLarge => error.PayloadTooLarge,
                    error.OutOfMemory => error.OutOfMemory,
                };
                if (outcome.value) |v| return .{ .ok = v };
                if (outcome.malformed) issues.setMalformed();
                try issues.addAll(outcome.issues);
                return .invalid;
            }
            _ = try bodyType(ctx.request, &.{json_media_type});
            switch (try sv.parseJsonLeaky(B, arena, body)) {
                .ok => |v| return .{ .ok = v },
                .invalid => |found| {
                    if (found[0].code == .invalid_json) issues.setMalformed();
                    try issues.addAll(found);
                    return .invalid;
                },
            }
        }
    });
}

/// Header names are case-insensitive; issues name the header in canonical form (`X-User`).
pub fn Header(comptime name: []const u8) type {
    if (!http_header.isValidName(name)) @compileError("Header(\"" ++ name ++ "\"): not a valid header name");
    const canonical = comptime blk: {
        var buf = name[0..name.len].*;
        http_header.canonicalize(&buf);
        const final = buf;
        break :blk &final;
    };
    return Extractor([]const u8, struct {
        pub const location = "headers";
        pub const path = canonical;
        pub const order = 2;
        pub fn extract(ctx: ExtractContext, _: *Issues) !Extraction([]const u8) {
            return if (ctx.request.headers.get(canonical)) |v| .{ .ok = v } else .missing;
        }
    });
}

pub fn Cookie(comptime name: []const u8) type {
    if (!http_header.isValidName(name)) @compileError("Cookie(\"" ++ name ++ "\"): not a valid cookie name");
    return Extractor([]const u8, struct {
        pub const location = "cookies";
        pub const path = name;
        pub const order = 2;
        pub fn extract(ctx: ExtractContext, _: *Issues) !Extraction([]const u8) {
            return if (ctx.request.getCookie(name)) |v| .{ .ok = v } else .missing;
        }
    });
}

/// A cookie set with `Response.setSignedCookie`, verified with the injected `CookieSigner`. One
/// that fails verification or has expired counts as missing.
pub fn SignedCookie(comptime name: []const u8) type {
    if (!http_header.isValidName(name)) @compileError("SignedCookie(\"" ++ name ++ "\"): not a valid cookie name");
    return Extractor([]const u8, struct {
        pub const location = "cookies";
        pub const path = name;
        pub const order = 2;
        pub fn extract(ctx: ExtractContext, _: *Issues, signer: CookieSigner) !Extraction([]const u8) {
            return if (try ctx.request.getSignedCookie(ctx.io, signer, name)) |v| .{ .ok = v } else .missing;
        }
    });
}

/// A handler's return value, sent as JSON. Build it with `.from(value)`. `T` is a plain struct or
/// slice, or a schema-validator validator.
pub fn Json(comptime T: type) type {
    const S = SchemaOf(T, "Json");
    if (isForm(S)) @compileError("Json cannot send an azig.Form");
    return JsonWith(S);
}

fn JsonWith(comptime S: type) type {
    return struct {
        const Self = @This();

        pub const schema = S;

        value: S.Type,

        pub fn from(value: S.Type) Self {
            return .{ .value = value };
        }

        fn write(self: Self, response: *Response, method: std.http.Method, path: []const u8) !void {
            const arena = http_response.arenaAllocator(response);
            if (comptime builtin.mode == .debug) try checkConstraints(arena, self.value, method, path);
            var out: std.Io.Writer.Allocating = .init(arena);
            try sv.stringify(S, self.value, .{}, &out.writer);
            response.body = out.written();
            try response.setHeader("Content-Type", json_media_type);
        }

        fn checkConstraints(arena: std.mem.Allocator, value: S.Type, method: std.http.Method, path: []const u8) !void {
            const result = try sv.validateLeaky(S, arena, value);
            if (result == .ok) return;
            for (result.issues()) |issue| {
                logger.warn("{t} {s}: the response body does not match its schema: {f}", .{
                    method, path, issue.formatWith(sv.English{}),
                });
            }
            return HttpError.InternalServerError;
        }
    };
}

fn FnType(comptime f: anytype) type {
    const F = @TypeOf(f);
    return switch (@typeInfo(F)) {
        .@"fn" => F,
        .pointer => |p| if (@typeInfo(p.child) == .@"fn") p.child else @compileError("expected a function, got " ++ @typeName(F)),
        else => @compileError("expected a function, got " ++ @typeName(F)),
    };
}

fn paramTypes(comptime f: anytype) []const ?type {
    return @typeInfo(FnType(f)).@"fn".param_types;
}

/// A type with its own `extract` is its own implementation.
fn ImplOf(comptime T: type) ?type {
    return comptime switch (@typeInfo(T)) {
        .@"struct" => if (@hasField(T, marker)) @FieldType(T, marker) else if (@hasDecl(T, "extract")) T else null,
        else => null,
    };
}

fn extractorOf(comptime P: type) ?type {
    const T = switch (@typeInfo(P)) {
        .optional => |o| o.child,
        else => P,
    };
    return if (ImplOf(T) != null) T else null;
}

fn isJson(comptime T: type) bool {
    return comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "schema") and JsonWith(T.schema) == T;
}

/// The return type of `f` without its error set.
fn Payload(comptime f: anytype) type {
    const R = @typeInfo(FnType(f)).@"fn".return_type orelse
        @compileError("the return type of " ++ @typeName(FnType(f)) ++ " must not be generic");
    return switch (@typeInfo(R)) {
        .error_union => |e| e.payload,
        else => R,
    };
}

/// The `Json(S)` a handler returns, through `?`, or null.
fn JsonOf(comptime f: anytype) ?type {
    const P = Payload(f);
    const T = switch (@typeInfo(P)) {
        .optional => |o| o.child,
        else => P,
    };
    return if (isJson(T)) T else null;
}

fn checkReturn(comptime f: anytype, comptime where: []const u8, comptime is_handler: bool) void {
    const P = Payload(f);
    if (P == void) return;
    if (!is_handler) @compileError(where ++ ": a middleware returns void, got " ++ @typeName(P));
    const Value = if (@typeInfo(P) == .optional) @typeInfo(P).optional.child else P;
    if (Value != []const u8 and Value != []u8 and !isJson(Value))
        @compileError(where ++ ": a handler returns void, []const u8, azig.Json(S) or an optional of those two, got " ++ @typeName(P));
}

/// Sends what a handler returned: a slice as is, a `Json` as JSON, null as no body.
fn respond(comptime P: type, result: P, response: *Response, method: std.http.Method, path: []const u8) !void {
    if (P == void) return;
    if (P == []const u8 or P == []u8) {
        response.body = result;
    } else if (comptime isJson(P)) {
        try result.write(response, method, path);
    } else if (result) |value| {
        try respond(@TypeOf(value), value, response, method, path);
    } else {
        response.body = null;
    }
}

fn addAcceptHeader(request: *const Request, response: *Response, header: []const u8) !void {
    switch (request.method) {
        .POST => try response.addHeader("Accept-Post", header),
        .PATCH => try response.addHeader("Accept-Patch", header),
        else => {},
    }
}

fn checkConcrete(comptime f: anytype, comptime where: []const u8) void {
    inline for (comptime paramTypes(f), 0..) |maybe_t, i| {
        if (maybe_t == null) @compileError(where ++ ": parameter " ++ std.fmt.comptimePrint("{d}", .{i}) ++ " is anytype or generic; handler parameters need concrete types");
    }
}

fn orderOf(comptime T: type) comptime_int {
    const Impl = ImplOf(T).?;
    return if (@hasDecl(Impl, "order")) Impl.order else 4;
}

/// Each extractor once, so `Path(S)` and `?Path(S)` share one extraction. Sorted by `order` so
/// issues are listed the same way whatever the declaration order.
fn extractorTypes(comptime f: anytype, comptime middlewares: anytype) []const type {
    comptime {
        var distinct: []const type = &.{};
        for (0..middlewares.len + 1) |i| {
            const params = if (i == 0) paramTypes(f) else paramTypes(middlewares[i - 1]);
            for (params) |maybe_t| {
                const T = extractorOf(maybe_t orelse continue) orelse continue;
                if (std.mem.indexOfScalar(type, distinct, T) == null) distinct = distinct ++ &[_]type{T};
            }
        }
        var sorted = distinct[0..distinct.len].*;
        for (0..sorted.len) |i| {
            var j = i;
            while (j > 0 and orderOf(sorted[j - 1]) > orderOf(sorted[j])) : (j -= 1) {
                std.mem.swap(type, &sorted[j - 1], &sorted[j]);
            }
        }
        const final = sorted;
        return &final;
    }
}

/// How `f` takes the extractor `T`: required when any of its parameters is.
fn useOf(comptime f: anytype, comptime T: type) enum { none, optional, required } {
    comptime {
        const params = paramTypes(f);
        if (std.mem.indexOfScalar(?type, params, T) != null) return .required;
        if (std.mem.indexOfScalar(?type, params, ?T) != null) return .optional;
        return .none;
    }
}

/// Whether `f` takes an extractor of path params or the body. Such router middlewares are left
/// out of 404 and 405 responses: without a route there are no params, nor a body it accepts.
pub fn needsRoute(comptime f: anytype) bool {
    for (paramTypes(f)) |maybe_t| {
        const T = extractorOf(maybe_t orelse continue) orelse continue;
        const Impl = ImplOf(T).?;
        if (!@hasDecl(Impl, "location")) continue;
        for ([_][]const u8{ "path_params", "body" }) |location| {
            if (std.mem.eql(u8, Impl.location, location)) return true;
        }
    }
    return false;
}

/// The first param a `Path` of `f` requires that `path`, a route's full path, does not have.
pub fn missingPathParam(comptime f: anytype, comptime path: []const u8) ?[]const u8 {
    for (paramTypes(f)) |maybe_t| {
        const T = extractorOf(maybe_t orelse continue) orelse continue;
        const Impl = ImplOf(T).?;
        if (!@hasDecl(Impl, "path_schema")) continue;
        const info = @typeInfo(Impl.path_schema.Type).@"struct";
        for (info.field_names, info.field_attrs) |name, attrs| {
            const V = @field(Impl.path_schema.schema_fields, name);
            const required = (!@hasDecl(V, "required") or V.required) and attrs.default_value_ptr == null;
            if (required and !hasParam(path, name)) return name;
        }
    }
    return null;
}

fn hasParam(comptime path: []const u8, comptime name: []const u8) bool {
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment[0] == ':' and std.mem.eql(u8, segment[1..], name)) return true;
    }
    return false;
}

/// What became of one extractor of a request.
fn Extracted(comptime T: type) type {
    return union(enum) { pending, missing, value: T };
}

/// An `Extracted` per extractor, shared by the functions that take them.
fn Store(comptime types: []const type) type {
    comptime {
        var slots: [types.len]type = undefined;
        for (types, &slots) |T, *slot| slot.* = Extracted(T);
        return @Tuple(&slots);
    }
}

fn emptyStore(comptime types: []const type) Store(types) {
    var store: Store(types) = undefined;
    inline for (0..types.len) |i| store[i] = .pending;
    return store;
}

/// A Body sets `consumes` (an explicit one may only narrow it); a Json return sets `produces`.
pub fn configFor(comptime f: anytype, comptime middlewares: anytype, comptime config: RouteConfig, comptime where: []const u8) RouteConfig {
    comptime {
        var out = config;
        var body: ?type = null;
        for (extractorTypes(f, middlewares)) |T| {
            const Impl = ImplOf(T).?;
            if (!@hasDecl(Impl, "body_schema")) continue;
            if (body != null and body.? != Impl.body_schema) @compileError(where ++ ": takes more than one Body");
            body = Impl.body_schema;
        }
        if (body) |B| if (isForm(B)) {
            if (config.consumes) |consumes| {
                if (consumes.len == 0) @compileError(where ++ ": a form body cannot turn consumes off");
                for (consumes) |media_type| {
                    if (!B.accepts(media_type))
                        @compileError(where ++ ": a form body cannot be \"" ++ media_type ++ "\", only " ++ comptimeJoin(B.media_types, ", "));
                }
            } else out.consumes = B.media_types;
        } else {
            if (config.consumes) |consumes| {
                for (consumes) |media_type| {
                    _ = negotiation.matchContentType(&.{media_type}, json_media_type) catch
                        @compileError(where ++ ": a JSON body cannot be \"" ++ media_type ++ "\"");
                }
            } else out.consumes = &.{json_media_type};
        };
        if (JsonOf(f) != null) {
            if (config.produces) |produces| {
                for (produces) |media_type| {
                    if (!std.ascii.eqlIgnoreCase(media_type, json_media_type))
                        @compileError(where ++ ": a Json response is sent as " ++ json_media_type ++ ", so produces cannot offer \"" ++ media_type ++ "\"");
                }
            } else out.produces = &.{json_media_type};
        }
        return out;
    }
}

/// Each type once, and none the injector already fills some other way, so a parameter's type
/// always says where its value comes from.
fn checkInjected(comptime Injected: type, comptime RequestContext: type) void {
    const type_info = @typeInfo(Injected);
    if (type_info != .@"struct" or !type_info.@"struct".is_tuple)
        @compileError("injected values must be a tuple, like .{ &db, config }, got " ++ @typeName(Injected));
    const info = type_info.@"struct";
    for (info.field_types, 0..) |T, i| {
        if (std.mem.indexOfScalar(type, info.field_types[0..i], T) != null)
            @compileError("injected values hold two " ++ @typeName(T) ++ "; wrap one in its own struct to tell them apart");
        if (extractorOf(T) != null)
            @compileError("cannot inject " ++ @typeName(T) ++ ": it is an extractor");
        const reserved = [_]type{ std.Io, *Request, *const Request, *Response, std.mem.Allocator, Next, ExtractContext, *Issues };
        if (std.mem.indexOfScalar(type, &reserved, T) != null or (RequestContext != void and T == *RequestContext))
            @compileError("cannot inject " ++ @typeName(T) ++ ": azig already fills parameters of that type");
    }
}

fn injectedIndex(comptime Injected: type, comptime T: type) ?usize {
    return std.mem.indexOfScalar(type, @typeInfo(Injected).@"struct".field_types, T);
}

pub fn Injector(comptime Injected: type, comptime RequestContext: type) type {
    comptime checkInjected(Injected, RequestContext);
    return struct {
        fn injected(action: Next) *const Injected {
            return @ptrCast(@alignCast(next_mod.stateOf(action).chain.injected));
        }

        /// `extract(ExtractContext, *Issues, ...)`: the parameters after `*Issues` are injected.
        fn extractArgs(comptime Impl: type, comptime where: []const u8, ctx: ExtractContext, issues: *Issues, action: Next) std.meta.ArgsTuple(FnType(Impl.extract)) {
            var args: std.meta.ArgsTuple(FnType(Impl.extract)) = undefined;
            args[0] = ctx;
            args[1] = issues;
            inline for (comptime paramTypes(Impl.extract)[2..], 2..) |maybe_t, i| {
                const name = where ++ ": " ++ @typeName(Impl) ++ ".extract";
                const T = maybe_t orelse @compileError(name ++ ": parameter " ++ std.fmt.comptimePrint("{d}", .{i}) ++ " is anytype or generic");
                const k = comptime injectedIndex(Injected, T) orelse
                    @compileError(name ++ ": can't fill parameter " ++ std.fmt.comptimePrint("{d}", .{i}) ++ " of type " ++ @typeName(T) ++ "; only injected values can follow *Issues: add one to the server's .Injected");
                args[i] = injected(action)[k];
            }
            return args;
        }

        /// Extracts what `f` takes and `store` doesn't hold yet. Fails with a 400 or 422 listing
        /// every issue when any of those extractors rejects the request.
        fn extractFor(comptime f: anytype, comptime where: []const u8, comptime types: []const type, store: *Store(types), action: Next) !void {
            const response = next_mod.stateOf(action).response;
            const ctx: ExtractContext = .{
                .request = next_mod.stateOf(action).request,
                .arena = http_response.arenaAllocator(response),
                .io = next_mod.stateOf(action).io,
            };
            var all: IssueList = .{ .arena = ctx.arena };
            var rejected = false;
            inline for (types, 0..) |T, i| {
                const use = comptime useOf(f, T);
                if (use == .none) continue;
                const Impl = comptime ImplOf(T).?;
                var issues: Issues = .{
                    .all = &all,
                    .location = if (@hasDecl(Impl, "location")) Impl.location else "request",
                    .path = if (@hasDecl(Impl, "path")) Impl.path else "",
                };
                if (store[i] == .pending) {
                    const extraction = @call(.auto, Impl.extract, extractArgs(Impl, where, ctx, &issues, action)) catch |err| {
                        if (comptime @hasDecl(Impl, "accepted_header")) {
                            if (err == error.UnsupportedMediaType) try addAcceptHeader(ctx.request, response, Impl.accepted_header);
                        }
                        return err;
                    };
                    switch (extraction) {
                        .ok => |v| store[i] = .{ .value = if (comptime Impl == T) v else wrap(T, v) },
                        .missing => store[i] = .missing,
                        .invalid => rejected = true,
                    }
                }
                if (use == .required and store[i] == .missing) {
                    try issues.add("is required");
                    rejected = true;
                }
            }
            if (rejected) return all.reject(response);
        }

        fn argsFor(
            comptime f: anytype,
            comptime where: []const u8,
            comptime is_handler: bool,
            comptime types: []const type,
            store: *const Store(types),
            action: Next,
            io: std.Io,
        ) std.meta.ArgsTuple(FnType(f)) {
            var args: std.meta.ArgsTuple(FnType(f)) = undefined;
            inline for (comptime paramTypes(f), 0..) |maybe_t, i| {
                const T = maybe_t.?;
                if (comptime extractorOf(T)) |E| {
                    const extracted = store[comptime std.mem.indexOfScalar(type, types, E).?];
                    args[i] = if (comptime T == E) extracted.value else switch (extracted) {
                        .value => |v| v,
                        .missing => null,
                        .pending => unreachable,
                    };
                } else if (comptime T == std.Io) {
                    args[i] = io;
                } else if (comptime T == *Request or T == *const Request) {
                    args[i] = next_mod.stateOf(action).request;
                } else if (comptime T == *Response) {
                    args[i] = next_mod.stateOf(action).response;
                } else if (comptime T == std.mem.Allocator) {
                    args[i] = http_response.arenaAllocator(next_mod.stateOf(action).response);
                } else if (comptime injectedIndex(Injected, T)) |k| {
                    args[i] = injected(action)[k];
                } else if (comptime RequestContext != void and T == *RequestContext) {
                    args[i] = @ptrCast(@alignCast(next_mod.stateOf(action).chain.request_context));
                } else if (comptime T == Next) {
                    if (is_handler) @compileError(where ++ ": only middlewares can take an Next, to call next");
                    args[i] = action;
                } else {
                    @compileError(where ++ ": can't fill parameter " ++ std.fmt.comptimePrint("{d}", .{i}) ++ " of type " ++ @typeName(T));
                }
            }
            return args;
        }

        fn Caller(comptime f: anytype) type {
            return struct {
                fn call(args: std.meta.ArgsTuple(FnType(f))) anyerror!Payload(f) {
                    return @call(.auto, f, args);
                }
            };
        }

        pub fn endpoint(comptime f: anytype, comptime middlewares: anytype, comptime where: []const u8) Next.Fn {
            comptime checkConcrete(f, where);
            comptime checkReturn(f, where, true);
            inline for (0..middlewares.len) |k| {
                comptime checkConcrete(middlewares[k], where ++ " middleware");
                comptime checkReturn(middlewares[k], where ++ " middleware", false);
            }
            return struct {
                const types = extractorTypes(f, middlewares);
                const S = Store(types);

                fn run(action: Next) anyerror!void {
                    try next_mod.checkRoute(action);
                    var store = emptyStore(types);
                    var inner = next_mod.stateOf(action).*;
                    inner.chain.middleware_list = &.{};
                    inner.chain.index = 0;
                    inner.chain.extracted = @ptrCast(&store);
                    return step(0)(next_mod.of(&inner));
                }

                fn step(comptime k: usize) Next.Fn {
                    return struct {
                        fn run(action: Next) anyerror!void {
                            const store: *S = @ptrCast(@alignCast(next_mod.stateOf(action).chain.extracted.?));
                            if (k == middlewares.len) return finish(action, store);
                            const name = where ++ " middleware";
                            try extractFor(middlewares[k], name, types, store, action);
                            var next = next_mod.stateOf(action).*;
                            next.chain.endpoint = step(k + 1);
                            try Caller(middlewares[k]).call(argsFor(middlewares[k], name, false, types, store, next_mod.of(&next), next.io));
                        }
                    }.run;
                }

                fn finish(action: Next, store: *S) anyerror!void {
                    try extractFor(f, where, types, store, action);
                    const offloaded = next_mod.stateOf(action).chain.config.offload;
                    const io = if (offloaded) libuv_io.threadedIo(next_mod.stateOf(action).io) else next_mod.stateOf(action).io;
                    const args = argsFor(f, where, true, types, store, action, io);
                    const result = if (offloaded)
                        try libuv_io.offload(next_mod.stateOf(action).io, Caller(f).call, .{args})
                    else
                        try Caller(f).call(args);
                    try respond(Payload(f), result, next_mod.stateOf(action).response, next_mod.stateOf(action).request.method, next_mod.stateOf(action).request.path);
                    try http_response.setDefaultContentType(next_mod.stateOf(action).response);
                }
            }.run;
        }

        pub fn middleware(comptime f: anytype) Next.Fn {
            if (comptime FnType(f) == @typeInfo(Next.Fn).pointer.child) return f;
            const where = "middleware " ++ @typeName(FnType(f));
            comptime checkConcrete(f, where);
            comptime checkReturn(f, where, false);
            return struct {
                const types = extractorTypes(f, .{});

                fn run(next: Next) anyerror!void {
                    var store = emptyStore(types);
                    try extractFor(f, where, types, &store, next);
                    try Caller(f).call(argsFor(f, where, false, types, &store, next, next_mod.stateOf(next).io));
                }
            }.run;
        }
    };
}

const testing = std.testing;
const form_schema = @import("form_schema.zig");
const TestContext = struct { user: u32 = 0 };
const TestRequest = Request;
const TestAction = Next;
const TestInjector = Injector(@Tuple(&.{}), TestContext);

const Search = sv.Schema(.{
    .q = sv.String(.{ .min = 1 }),
    .page = sv.Number(u32, .{ .required = false, .min = 1 }),
}, .{});
const UserPath = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 5 }) }, .{});

const Harness = struct {
    arena: std.heap.ArenaAllocator,
    request_slot: http_request.Slot,
    response_slot: http_response.Slot,
    request: *TestRequest,
    response: *Response,
    context: TestContext,
    /// The error the request failed with; the response then holds `problemJson`'s answer.
    failed: ?anyerror = null,

    fn setup(self: *Harness, raw: []const u8) !void {
        self.failed = null;
        self.arena = .init(testing.allocator);
        const allocator = self.arena.allocator();
        self.response_slot = http_response.init(allocator);
        self.request_slot = http_request.init(allocator);
        self.response = &self.response_slot.response;
        self.request = &self.request_slot.request;
        self.context = .{};
        self.request.arena = http_response.arenaAllocator(self.response);
        try http_request.parseRequest(self.request, try allocator.dupe(u8, raw));
    }

    fn run(self: *Harness, endpoint: TestAction.Fn, raw: []const u8, id: ?[]const u8, body: ?[]const u8) !void {
        try self.setup(raw);
        if (id) |v| {
            self.request_slot.path_params.fields[0] = .{ .name = "id", .value = v };
            self.request_slot.path_params.len = 1;
            http_request.syncFields(self.request);
        }
        self.request.body = body;
        const state: next_mod.State = .{ .io = testing.io, .request = self.request, .response = self.response, .chain = .{ .request_context = &self.context, .middleware_list = &.{}, .endpoint = endpoint } };
        self.finish(next_mod.of(&state));
    }

    /// Runs the request, answering its error like the server does.
    fn finish(self: *Harness, action: Next) void {
        action.run() catch |err| {
            self.failed = err;
            failure.respond(failure.problemJson, failure.of(self.response, err), self.request, self.response);
        };
    }

    fn deinit(self: *Harness) void {
        self.arena.deinit();
    }
};

const Seen = struct { page: ?u32, id: u32, name: [5]u8, name_len: usize, user: u32 };

const Rename = struct {
    var seen: ?Seen = null;
    var seen_by_middleware = false;

    fn middleware(path: Path(UserPath), context: *TestContext, action: TestAction) !void {
        seen_by_middleware = true;
        context.user = path.id * 10;
        try action.run();
    }

    fn handler(query: Query(Search), path: Path(UserPath), body: Body(NewName), context: *TestContext) !void {
        var s: Seen = .{ .page = query.page, .id = path.id, .name = undefined, .name_len = body.name.len, .user = context.user };
        @memcpy(s.name[0..s.name_len], body.name);
        seen = s;
        try testing.expectEqualStrings("zig", query.q);
    }

    const endpoint = TestInjector.endpoint(handler, .{middleware}, "PUT /users/:id");

    fn run(h: *Harness, raw: []const u8, id: []const u8, body: ?[]const u8) !void {
        seen = null;
        seen_by_middleware = false;
        try h.run(endpoint, raw, id, body);
    }
};

const json_put = "PUT /users/7?q=zig&page=2 HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n";

test "extractors have the fields of their schema's type, and no more bytes" {
    try testing.expectEqual(u32, @FieldType(Path(UserPath), "id"));
    try testing.expectEqual(?u32, @FieldType(Query(Search), "page"));
    try testing.expectEqual(@sizeOf(UserPath.Type), @sizeOf(Path(UserPath)));
    try testing.expectEqual([]const u8, @FieldType(Header("X-Id"), "value"));
    try testing.expect(Path(UserPath) == Path(UserPath));
    try testing.expect(Path(UserPath) != Query(UserPath));
}

test "valid input reaches the route's middlewares, then the handler" {
    var h: Harness = undefined;
    try Rename.run(&h, json_put, "7", "{\"name\": \"Ana\"}");
    defer h.deinit();
    try testing.expect(Rename.seen_by_middleware);
    const seen = Rename.seen.?;
    try testing.expectEqual(@as(?u32, 2), seen.page);
    try testing.expectEqual(@as(u32, 7), seen.id);
    try testing.expectEqualStrings("Ana", seen.name[0..seen.name_len]);
    try testing.expectEqual(@as(u32, 70), seen.user);
    try testing.expectEqual(200, @backingInt(h.response.status));
}

test "every invalid part a handler takes is reported in one 400" {
    var h: Harness = undefined;
    try Rename.run(&h, "PUT /users/7?page=x HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n", "7", "{\"name\": \"too long\"}");
    defer h.deinit();
    try testing.expect(Rename.seen == null);
    try testing.expect(Rename.seen_by_middleware);
    try testing.expectEqual(400, @backingInt(h.response.status));
    try testing.expectEqualStrings("application/problem+json", h.response.headers.get("Content-Type").?);
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"query_params","path":"q","message":"is required"},{"location":"query_params","path":"page","message":"must be a number"},{"location":"body","path":"name","message":"must be at most 5 characters"}]}
    , h.response.body.?);
}

test "a route middleware's parameters are validated before it runs, and the handler's only after" {
    var h: Harness = undefined;
    try Rename.run(&h, json_put, "0", "{\"name\": \"too long\"}");
    try testing.expect(!Rename.seen_by_middleware);
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"path_params","path":"id","message":"must be at least 1"}]}
    , h.response.body.?);
    h.deinit();

    const S = struct {
        fn deny(_: Next) !void {
            return error.Forbidden;
        }
        fn handler(_: Body(NewName)) void {}
    };
    try h.run(TestInjector.endpoint(S.handler, .{S.deny}, "PUT /u"), json_put, null, "{\"name\": \"too long\"}");
    defer h.deinit();
    try testing.expectEqual(error.Forbidden, h.failed.?);
}

test "malformed JSON is a 422, even with other issues" {
    var h: Harness = undefined;
    try Rename.run(&h, json_put, "7", "{\"name\": ");
    try testing.expectEqual(422, @backingInt(h.response.status));
    try testing.expectEqualStrings(
        \\{"title":"Unprocessable Entity","status":422,"errors":[{"location":"body","path":"","message":"must be valid JSON"}]}
    , h.response.body.?);
    h.deinit();

    try Rename.run(&h, "PUT /users/7 HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n", "7", "{");
    defer h.deinit();
    try testing.expectEqual(422, @backingInt(h.response.status));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, h.response.body.?, "\"location\""));
}

test "valid JSON of the wrong shape is a 400" {
    var h: Harness = undefined;
    try Rename.run(&h, json_put, "7", "[1]");
    defer h.deinit();
    try testing.expectEqual(400, @backingInt(h.response.status));
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"body","path":"","message":"must be an object"}]}
    , h.response.body.?);
}

test "a missing required body or header is reported" {
    var h: Harness = undefined;
    try Rename.run(&h, json_put, "7", null);
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"body","path":"","message":"is required"}]}
    , h.response.body.?);
    h.deinit();

    const S = struct {
        fn handler(_: Header("X-Id")) void {}
    };
    try h.run(TestInjector.endpoint(S.handler, .{}, "GET /"), "GET / HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
    defer h.deinit();
    try testing.expectEqual(400, @backingInt(h.response.status));
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"headers","path":"X-Id","message":"is required"}]}
    , h.response.body.?);
}

test "a body that is not JSON is a 415" {
    var h: Harness = undefined;
    defer h.deinit();
    try Rename.run(&h, "PUT /users/7?q=zig HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n\r\n", "7", "{\"name\": \"Ana\"}");
    try testing.expectEqual(@as(?anyerror, HttpError.UnsupportedMediaType), h.failed);
}

test "optional extractors are null when their part is missing" {
    const S = struct {
        var body: ?NewName.Type = undefined;
        var nick: ?[]const u8 = undefined;
        var page: ?[]const u8 = null;
        fn handler(b: ?Body(NewName), n: ?Header("X-Nick"), request: *TestRequest) void {
            body = if (b) |v| .{ .name = v.name } else null;
            nick = if (n) |v| v.value else null;
            page = request.query_params.get("page");
        }
    };
    var h: Harness = undefined;
    defer h.deinit();
    try h.run(TestInjector.endpoint(S.handler, .{}, "GET /x"), "GET /x?page=3 HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
    try testing.expectEqual(@as(?NewName.Type, null), S.body);
    try testing.expectEqual(@as(?[]const u8, null), S.nick);
    try testing.expectEqualStrings("3", S.page.?);
}

const PlainUser = struct { id: u32, name: []const u8, role: enum { admin, member } = .member, nickname: ?[]const u8 };

test "extractors and Json take plain structs" {
    const Id = struct { id: u32 };
    const Page = struct { page: u32 = 1, size: ?u8 };
    const NewUser = struct { name: []const u8, role: @FieldType(PlainUser, "role") = .member };
    const S = struct {
        fn middleware(path: Path(Id), action: TestAction) !void {
            try testing.expectEqual(7, path.id);
            try action.run();
        }
        fn handler(path: Path(Id), query: Query(Page), body: Body(NewUser)) !Json(PlainUser) {
            try testing.expectEqualDeep(Page{ .page = 1, .size = 5 }, unwrap(query));
            const new: NewUser = unwrap(body);
            const user: PlainUser = .{ .id = path.id, .name = new.name, .role = new.role, .nickname = null };
            return .from(user);
        }
    };
    try testing.expect(Path(Id) == Path(Id));
    try testing.expect(Json(PlainUser) == Json(sv.Derive(PlainUser, .{})));

    const endpoint = TestInjector.endpoint(S.handler, .{S.middleware}, "PUT /users/:id");
    const raw = "PUT /users/7?size=5 HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n";
    {
        var h: Harness = undefined;
        defer h.deinit();
        try h.run(endpoint, raw, "7", "{\"name\": \"Ana\", \"role\": \"admin\"}");
        try testing.expectEqual(null, h.failed);
        try testing.expectEqualStrings("{\"id\":7,\"name\":\"Ana\",\"role\":\"admin\",\"nickname\":null}", h.response.body.?);
    }
    {
        var h: Harness = undefined;
        defer h.deinit();
        try h.run(TestInjector.endpoint(S.handler, .{}, "PUT /users/:id"), raw, "x", "{\"role\": \"root\"}");
        try testing.expectEqual(error.BadRequest, h.failed.?);
        try testing.expectEqualStrings("{\"title\":\"Bad Request\",\"status\":400,\"errors\":[" ++
            "{\"location\":\"path_params\",\"path\":\"id\",\"message\":\"must be a number\"}," ++
            "{\"location\":\"body\",\"path\":\"name\",\"message\":\"is required\"}," ++
            "{\"location\":\"body\",\"path\":\"role\",\"message\":\"must be one of \\\"admin\\\", \\\"member\\\"\"}]}", h.response.body.?);
    }
}

test "bodies and Json can be lists, of plain types or validators" {
    const S = struct {
        fn plain(arena: std.mem.Allocator, body: Body([]const u32)) !Json([]const PlainUser) {
            const ids: []const u32 = unwrap(body);
            try testing.expectEqualSlices(u32, body.value, ids);
            return .from(try arena.dupe(PlainUser, &.{.{ .id = ids[1], .name = "Ana", .nickname = "an" }}));
        }
        fn validated(body: Body(sv.Array(sv.Number(u32, .{ .max = 5 }), .{}))) Json(sv.Array(sv.Number(u32, .{}), .{})) {
            return .from(body.value);
        }
    };
    const raw = "POST /x HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n";
    {
        var h: Harness = undefined;
        defer h.deinit();
        try h.run(TestInjector.endpoint(S.plain, .{}, "POST /x"), raw, null, "[1, 2]");
        try testing.expectEqualStrings("[{\"id\":2,\"name\":\"Ana\",\"role\":\"member\",\"nickname\":\"an\"}]", h.response.body.?);
    }
    const validated = TestInjector.endpoint(S.validated, .{}, "POST /x");
    {
        var h: Harness = undefined;
        defer h.deinit();
        try h.run(validated, raw, null, "[1, 2]");
        try testing.expectEqualStrings("[1,2]", h.response.body.?);
    }
    {
        var h: Harness = undefined;
        defer h.deinit();
        try h.run(validated, raw, null, "[1, 9]");
        try testing.expectEqual(error.BadRequest, h.failed.?);
    }
}

test "unwrap returns the value of every extractor" {
    const Named = struct { value: u32 };
    const named: Body(Named) = wrap(Body(Named), Named{ .value = 3 });
    try testing.expectEqual(Named{ .value = 3 }, unwrap(named));
    const header: Header("X-User") = wrap(Header("X-User"), @as([]const u8, "ana"));
    try testing.expectEqualStrings("ana", unwrap(header));
    const schema: Path(UserPath) = wrap(Path(UserPath), UserPath.Type{ .id = 4 });
    try testing.expectEqual(UserPath.Type{ .id = 4 }, unwrap(schema));
}

test "a route middleware that does not call next ends the chain" {
    const S = struct {
        var called = false;
        fn stop(_: Path(UserPath), response: *Response) void {
            response.status = .forbidden;
        }
        fn handler(_: Path(UserPath)) void {
            called = true;
        }
    };
    var h: Harness = undefined;
    defer h.deinit();
    try h.run(TestInjector.endpoint(S.handler, .{S.stop}, "GET /u/:id"), "GET /u/1 HTTP/1.1\r\nHost: x\r\n\r\n", "1", null);
    try testing.expect(!S.called);
    try testing.expectEqual(403, @backingInt(h.response.status));
}

test "router middlewares extract their own parameters" {
    const S = struct {
        var id: u32 = 0;
        fn mw(path: Path(UserPath), action: TestAction) !void {
            id = path.id;
            try action.run();
        }
        fn handler() void {}
    };
    var h: Harness = undefined;
    defer h.deinit();
    try h.setup("GET /u/0 HTTP/1.1\r\nHost: x\r\n\r\n");
    h.request_slot.path_params.fields[0] = .{ .name = "id", .value = "0" };
    h.request_slot.path_params.len = 1;
    http_request.syncFields(h.request);
    const state: next_mod.State = .{ .io = testing.io, .request = h.request, .response = h.response, .chain = .{ .middleware_list = &.{TestInjector.middleware(S.mw)}, .endpoint = TestInjector.endpoint(S.handler, .{}, "GET /u/:id") } };
    const action = next_mod.of(&state);
    h.finish(action);
    try testing.expectEqual(400, @backingInt(h.response.status));

    h.request_slot.path_params.fields[0].value = "6";
    h.response.status = .ok;
    try action.run();
    try testing.expectEqual(@as(u32, 6), S.id);
}

test "a router middleware's Body answers a 415 with the types it accepts" {
    const S = struct {
        fn mw(_: Body(NewName), action: TestAction) !void {
            try action.run();
        }
        fn handler() void {}
    };
    var h: Harness = undefined;
    defer h.deinit();
    try h.setup("POST /u HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n\r\n");
    h.request.body = "x";
    const state: next_mod.State = .{ .io = testing.io, .request = h.request, .response = h.response, .chain = .{ .middleware_list = &.{TestInjector.middleware(S.mw)}, .endpoint = TestInjector.endpoint(S.handler, .{}, "POST /u") } };
    const action = next_mod.of(&state);
    try testing.expectError(HttpError.UnsupportedMediaType, action.run());
    try testing.expectEqualStrings("application/json", h.response.headers.get("Accept-Post").?);
}

const Counter = struct { hits: u32 = 0 };
const Step = struct { by: u32 };

test "handlers, middlewares and extractors get injected values" {
    const Doubled = struct {
        value: u32,

        pub fn extract(_: ExtractContext, _: *Issues, step: Step) !Extraction(@This()) {
            return .{ .ok = .{ .value = step.by * 2 } };
        }
    };
    const S = struct {
        fn mw(counter: *Counter, path: Path(UserPath), action: Next) !void {
            counter.hits += path.id;
            try action.run();
        }
        fn handler(path: Path(UserPath), step: Step, doubled: Doubled, counter: *Counter) void {
            counter.hits += path.id * step.by + doubled.value;
        }
    };
    var counter: Counter = .{};
    const injected: struct { *Counter, Step } = .{ &counter, .{ .by = 10 } };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var response_slot = http_response.init(arena.allocator());
    var request_slot = http_request.init(arena.allocator());
    const request = &request_slot.request;
    try http_request.parseRequest(request, try arena.allocator().dupe(u8, "GET /u/4 HTTP/1.1\r\nHost: x\r\n\r\n"));
    request_slot.path_params.fields[0] = .{ .name = "id", .value = "4" };
    request_slot.path_params.len = 1;
    http_request.syncFields(request);
    const endpoint = Injector(@TypeOf(injected), void).endpoint(S.handler, .{S.mw}, "GET /u/:id");
    const state: next_mod.State = .{ .io = testing.io, .request = request, .response = &response_slot.response, .chain = .{ .injected = &injected, .middleware_list = &.{}, .endpoint = endpoint } };
    try next_mod.of(&state).run();
    try testing.expectEqual(@as(u32, 4 + 40 + 20), counter.hits);
}

test "cookie extractors" {
    const signer: CookieSigner = try .init("a test key of at least 32 bytes!");
    const S = struct {
        var theme: ?[]const u8 = null;
        var session: ?[]const u8 = null;
        fn handler(t: ?Cookie("theme"), s: ?SignedCookie("session")) void {
            theme = if (t) |v| v.value else null;
            session = if (s) |v| v.value else null;
        }
        fn required(_: SignedCookie("session")) void {}

        fn run(h: *Harness, endpoint: TestAction.Fn, raw: []const u8, injected: *const struct { CookieSigner }) !void {
            try h.setup(raw);
            const state: next_mod.State = .{ .io = testing.io, .request = h.request, .response = h.response, .chain = .{ .injected = injected, .middleware_list = &.{}, .endpoint = endpoint } };
            h.finish(next_mod.of(&state));
        }
    };
    const injected: struct { CookieSigner } = .{signer};
    const I = Injector(@TypeOf(injected), void);

    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const set_cookie = try @import("../http/cookie.zig").formatSigned(scratch.allocator(), signer, std.Io.Clock.real.now(testing.io).toSeconds(), "session", "user:42", .{ .max_age = .fromSeconds(60), .path = null, .same_site = null });
    const signed = set_cookie["session=".len..std.mem.indexOfScalar(u8, set_cookie, ';').?];

    const raw = try std.fmt.allocPrint(scratch.allocator(), "GET / HTTP/1.1\r\nHost: x\r\nCookie: session=forged.AAAA; theme=dark; session={s}\r\n\r\n", .{signed});
    var h: Harness = undefined;
    try S.run(&h, I.endpoint(S.handler, .{}, "GET /"), raw, &injected);
    try testing.expectEqualStrings("dark", S.theme.?);
    try testing.expectEqualStrings("user:42", S.session.?);
    h.deinit();

    try S.run(&h, I.endpoint(S.handler, .{}, "GET /"), "GET / HTTP/1.1\r\nHost: x\r\nCookie: session=forged.AAAA\r\n\r\n", &injected);
    try testing.expectEqual(null, S.theme);
    try testing.expectEqual(null, S.session);
    h.deinit();

    try S.run(&h, I.endpoint(S.required, .{}, "GET /"), "GET / HTTP/1.1\r\nHost: x\r\nCookie: session=forged.AAAA\r\n\r\n", &injected);
    defer h.deinit();
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"cookies","path":"session","message":"is required"}]}
    , h.response.body.?);
}

const UserOut = sv.Schema(.{
    .id = sv.Number(u32, .{}),
    .name = sv.String(.{}),
    .nickname = sv.String(.{ .required = false }),
    .tags = sv.Array(sv.String(.{}), .{}),
}, .{});

fn runGet(comptime handler: anytype, h: *Harness) !void {
    try h.run(TestInjector.endpoint(handler, .{}, "GET /u"), "GET /u HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
}

test "a returned Json is sent as JSON, with the response's status and headers" {
    const S = struct {
        fn handler(response: *Response) !Json(UserOut) {
            response.status = .created;
            try response.addHeader("Location", "/u/7");
            return .from(.{ .id = 7, .name = "Ana", .tags = &.{ "a", "b" } });
        }
    };
    var h: Harness = undefined;
    defer h.deinit();
    try runGet(S.handler, &h);
    try testing.expectEqual(201, @backingInt(h.response.status));
    try testing.expectEqualStrings("/u/7", h.response.headers.get("Location").?);
    try testing.expectEqualStrings("application/json", h.response.headers.get("Content-Type").?);
    try testing.expectEqualStrings(
        \\{"id":7,"name":"Ana","nickname":null,"tags":["a","b"]}
    , h.response.body.?);
}

test "a returned null sends no body, and a returned slice is the body" {
    const S = struct {
        fn none(response: *Response) ?Json(UserOut) {
            response.status = .no_content;
            return null;
        }
        fn noText() ?[]const u8 {
            return null;
        }
        fn text() []const u8 {
            return "hello";
        }
        fn maybeText(request: *const Request) ?[]const u8 {
            return request.path;
        }
        fn printed(response: *Response) !void {
            try response.print("{d}", .{1});
        }
        fn html(response: *Response) !void {
            try response.setHeader("content-type", "text/html");
            response.body = "<p>";
        }
    };
    var h: Harness = undefined;
    try runGet(S.none, &h);
    try testing.expectEqual(204, @backingInt(h.response.status));
    try testing.expect(h.response.body == null);
    h.deinit();

    try runGet(S.noText, &h);
    try testing.expect(h.response.body == null);
    try testing.expectEqual(null, h.response.headers.get("Content-Type"));
    h.deinit();

    inline for (.{
        .{ S.text, "hello", "text/plain" },
        .{ S.maybeText, "/u", "text/plain" },
        .{ S.printed, "1", "text/plain" },
        .{ S.html, "<p>", "text/html" },
    }) |case| {
        try runGet(case[0], &h);
        defer h.deinit();
        try testing.expectEqualStrings(case[1], h.response.body.?);
        try testing.expectEqualStrings(case[2], h.response.headers.get("Content-Type").?);
        try testing.expectEqual(1, h.response.headers.count());
    }
}

test "a Header name is matched in any case and reported in canonical form" {
    const S = struct {
        var value: []const u8 = "";
        fn handler(id: Header("x-id")) void {
            value = id.value;
        }
    };
    const endpoint = TestInjector.endpoint(S.handler, .{}, "GET /");
    var h: Harness = undefined;
    try h.run(endpoint, "GET / HTTP/1.1\r\nHost: x\r\nX-ID: 3\r\n\r\n", null, null);
    try testing.expectEqualStrings("3", S.value);
    h.deinit();

    try h.run(endpoint, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
    defer h.deinit();
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"headers","path":"X-Id","message":"is required"}]}
    , h.response.body.?);
}

test "debug builds check a returned Json against the schema's constraints" {
    if (builtin.mode != .debug) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const Out = sv.Schema(.{
        .name = sv.String(.{ .min = 1 }),
        .items = sv.Array(sv.Number(u8, .{ .max = 9 }), .{}),
    }, .{});
    const S = struct {
        var name: []const u8 = "";
        fn handler() Json(Out) {
            const value: Out.Type = .{ .name = name, .items = &.{ 1, 2 } };
            return .from(value);
        }
    };
    var h: Harness = undefined;
    S.name = "";
    try runGet(S.handler, &h);
    try testing.expectEqual(@as(?anyerror, HttpError.InternalServerError), h.failed);
    h.deinit();
    S.name = "ok";
    try runGet(S.handler, &h);
    defer h.deinit();
    try testing.expectEqualStrings(
        \\{"name":"ok","items":[1,2]}
    , h.response.body.?);
}

test "a Json return makes the route produce JSON" {
    const S = struct {
        fn handler() ?Json(UserOut) {
            return null;
        }
        fn plain(_: *Response) void {}
    };
    const produces = comptime configFor(S.handler, .{}, .{}, "GET /u").produces.?;
    try testing.expectEqualSlices([]const u8, &.{"application/json"}, produces);
    try testing.expectEqual(@as(usize, 0), comptime configFor(S.handler, .{}, .{ .produces = &.{} }, "GET /u").produces.?.len);
    try testing.expect(comptime configFor(S.plain, .{}, .{}, "GET /u").produces == null);
}

const UploadForm = form_schema.Form(.{
    .title = sv.String(.{ .min = 1 }),
    .photo = form_schema.FormFile(.{ .types = &.{"image/*"} }),
}, .{});

const Upload = struct {
    var title: ?[]const u8 = null;
    var photo: ?[]const u8 = null;

    fn handler(form: Body(UploadForm)) void {
        title = form.title;
        photo = form.photo.data;
    }

    fn run(h: *Harness, head: []const u8, body: []const u8) !void {
        title = null;
        photo = null;
        try h.run(TestInjector.endpoint(handler, .{}, "POST /upload"), head, null, if (body.len > 0) body else null);
    }
};

const form_head = "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n";
const form_body =
    "--B\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nBeach\r\n" ++
    "--B\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"b.png\"\r\nContent-Type: image/png\r\n\r\nPNG\r\n" ++
    "--B--";

test "a form body reaches the handler" {
    var h: Harness = undefined;
    defer h.deinit();
    try Upload.run(&h, form_head, form_body);
    try testing.expectEqualStrings("Beach", Upload.title.?);
    try testing.expectEqualStrings("PNG", Upload.photo.?);
    try testing.expectEqual(200, @backingInt(h.response.status));
}

test "a plain struct form reaches the handler, and unwraps to the struct" {
    const Photo = struct { title: []const u8, photo: form_schema.File, extras: []const form_schema.File = &.{} };
    const S = struct {
        var got: ?Photo = null;
        fn handler(form: Body(form_schema.Form(Photo, .{}))) void {
            got = unwrap(form);
        }
    };
    var h: Harness = undefined;
    defer h.deinit();
    try h.run(TestInjector.endpoint(S.handler, .{}, "POST /upload"), form_head, null, form_body);
    try testing.expectEqualStrings("Beach", S.got.?.title);
    try testing.expectEqualStrings("PNG", S.got.?.photo.data);
    try testing.expectEqual(0, S.got.?.extras.len);
}

test "an invalid form is a 400 and a malformed one a 422" {
    var h: Harness = undefined;
    try Upload.run(&h, form_head, "--B\r\nContent-Disposition: form-data; name=\"photo\"\r\n\r\ntext\r\n--B--");
    try testing.expect(Upload.title == null);
    try testing.expectEqual(400, @backingInt(h.response.status));
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"body","path":"title","message":"is required"},{"location":"body","path":"photo","message":"must be a file"}]}
    , h.response.body.?);
    h.deinit();

    try Upload.run(&h, form_head, "--B\r\ngarbage");
    try testing.expectEqual(422, @backingInt(h.response.status));
    try testing.expectEqualStrings(
        \\{"title":"Unprocessable Entity","status":422,"errors":[{"location":"body","path":"","message":"must be valid multipart/form-data"}]}
    , h.response.body.?);
    h.deinit();

    try Upload.run(&h, form_head, "");
    try testing.expectEqual(400, @backingInt(h.response.status));
    h.deinit();
}

test "a form route rejects other media types and broken boundaries" {
    var h: Harness = undefined;
    try Upload.run(&h, "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\r\n", "{}");
    try testing.expectEqual(@as(?anyerror, HttpError.UnsupportedMediaType), h.failed);
    try testing.expectEqualStrings("multipart/form-data", h.response.headers.get("Accept-Post").?);
    h.deinit();

    // Files can only be sent as multipart.
    try Upload.run(&h, "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n", "title=x");
    try testing.expectEqual(@as(?anyerror, HttpError.UnsupportedMediaType), h.failed);
    h.deinit();

    try Upload.run(&h, "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data\r\n\r\n", form_body);
    try testing.expectEqual(@as(?anyerror, HttpError.BadRequest), h.failed);
    h.deinit();
}

test "a form body sets the route's consumes, and checks the one it is given" {
    try testing.expectEqualSlices([]const u8, &.{"multipart/form-data"}, comptime configFor(Upload.handler, .{}, .{}, "POST /u").consumes.?);
    const S = struct {
        fn handler(_: Body(form_schema.Form(.{ .q = sv.String(.{}) }, .{}))) void {}
    };
    try testing.expectEqual(@as(usize, 2), comptime configFor(S.handler, .{}, .{}, "POST /s").consumes.?.len);
    try testing.expectEqual(@as(usize, 1), comptime configFor(S.handler, .{}, .{ .consumes = &.{"application/x-www-form-urlencoded"} }, "POST /s").consumes.?.len);
}

const CurrentUser = struct {
    pub const location = "headers";
    pub const path = "Authorization";

    id: u32,

    pub fn extract(ctx: ExtractContext, issues: *Issues) !Extraction(CurrentUser) {
        const token = ctx.request.headers.get("Authorization") orelse return .missing;
        if (!std.mem.eql(u8, token, "secret")) {
            try issues.add("is not a valid token");
            return .invalid;
        }
        return .{ .ok = .{ .id = 42 } };
    }
};

test "custom extractors" {
    const S = struct {
        var id: u32 = 0;
        fn handler(user: CurrentUser) void {
            id = user.id;
        }
    };
    const endpoint = TestInjector.endpoint(S.handler, .{}, "GET /me");
    var h: Harness = undefined;
    try h.run(endpoint, "GET /me HTTP/1.1\r\nHost: x\r\nAuthorization: secret\r\n\r\n", null, null);
    try testing.expectEqual(@as(u32, 42), S.id);
    h.deinit();

    try h.run(endpoint, "GET /me HTTP/1.1\r\nHost: x\r\nAuthorization: nope\r\n\r\n", null, null);
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"headers","path":"Authorization","message":"is not a valid token"}]}
    , h.response.body.?);
    h.deinit();

    try h.run(endpoint, "GET /me HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
    defer h.deinit();
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"headers","path":"Authorization","message":"is required"}]}
    , h.response.body.?);
}

test "middlewares and the handler share one extraction, required or not" {
    const Token = struct {
        var extractions: u32 = 0;
        pub const location = "headers";
        pub const path = "X-Token";
        pub fn extract(ctx: ExtractContext, _: *Issues) !Extraction(@This()) {
            extractions += 1;
            return if (ctx.request.headers.get("X-Token") == null) .missing else .{ .ok = .{} };
        }
    };
    const S = struct {
        var middleware_got: ?bool = null;
        fn mw(token: ?Token, next: Next) !void {
            middleware_got = token != null;
            try next.run();
        }
        fn handler(_: Token) void {}
    };
    const endpoint = TestInjector.endpoint(S.handler, .{ S.mw, S.mw }, "GET /");
    var h: Harness = undefined;
    try h.run(endpoint, "GET / HTTP/1.1\r\nHost: x\r\nX-Token: t\r\n\r\n", null, null);
    try testing.expectEqual(null, h.failed);
    try testing.expectEqual(true, S.middleware_got);
    try testing.expectEqual(1, Token.extractions);
    h.deinit();

    try h.run(endpoint, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
    defer h.deinit();
    try testing.expectEqual(false, S.middleware_got);
    try testing.expectEqual(2, Token.extractions);
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"headers","path":"X-Token","message":"is required"}]}
    , h.response.body.?);
}

test "optional parameters still reject invalid parts" {
    const S = struct {
        var id: ?u32 = null;
        fn mw(_: ?Path(UserPath), _: Body(NewName), action: TestAction) !void {
            try action.run();
        }
        fn handler(path: ?Path(UserPath), _: ?Body(NewName)) void {
            id = if (path) |p| p.id else null;
        }
    };
    const endpoint = TestInjector.endpoint(S.handler, .{S.mw}, "PUT /u/:id");
    var h: Harness = undefined;
    try h.run(endpoint, json_put, "0", "{\"name\": \"\"}");
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"path_params","path":"id","message":"must be at least 1"},{"location":"body","path":"name","message":"must be at least 1 character"}]}
    , h.response.body.?);
    h.deinit();

    try h.run(endpoint, json_put, "7", null);
    try testing.expectEqualStrings(
        \\{"title":"Bad Request","status":400,"errors":[{"location":"body","path":"","message":"is required"}]}
    , h.response.body.?);
    h.deinit();

    try h.run(endpoint, json_put, "7", "{\"name\": \"Ana\"}");
    defer h.deinit();
    try testing.expectEqual(@as(?u32, 7), S.id);
}

test "custom extractors may declare any order" {
    const Last = struct {
        pub const order = 9;
        pub fn extract(_: ExtractContext, _: *Issues) !Extraction(@This()) {
            return .{ .ok = .{} };
        }
    };
    const S = struct {
        var ran = false;
        fn handler(_: Last) void {
            ran = true;
        }
    };
    var h: Harness = undefined;
    defer h.deinit();
    try h.run(TestInjector.endpoint(S.handler, .{}, "GET /"), "GET / HTTP/1.1\r\nHost: x\r\n\r\n", null, null);
    try testing.expect(S.ran);
}

test "a JSON body sets the route's consumes, and checks the one it is given" {
    const S = struct {
        fn handler(_: Body(NewName)) void {}
    };
    try testing.expectEqualSlices([]const u8, &.{"application/json"}, comptime configFor(S.handler, .{}, .{}, "PUT /s").consumes.?);
    try testing.expectEqualSlices([]const u8, &.{"*/*"}, comptime configFor(S.handler, .{}, .{ .consumes = &.{"*/*"} }, "PUT /s").consumes.?);
    try testing.expectEqual(@as(usize, 0), comptime configFor(S.handler, .{}, .{ .consumes = &.{} }, "PUT /s").consumes.?.len);
}
