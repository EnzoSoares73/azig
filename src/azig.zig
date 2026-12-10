/// The schema-validator library the extractors and `Json` use: https://github.com/EnzoSoares73/schema-validator
pub const sv = @import("schema_validator");

const std = @import("std");
const inject = @import("routing/inject.zig");
const form_schema = @import("routing/form_schema.zig");

/// The types a server's handlers, middlewares and extractors can take beyond the built-in ones.
/// See `Server`.
pub const Contexts = struct {
    /// A tuple type, like `struct { *Db, Config }`; `Server.init` takes its value as `.inject`.
    /// A parameter of one of these types gets that value.
    Injected: type = @Tuple(&.{}),
    /// One per request, usually filled in by middlewares. Handlers take `*RequestContext`.
    RequestContext: type = void,
};

/// `azig.Server(.{})`, or `azig.Server(.{ .Injected = struct { *Db }, .RequestContext = Ctx })`.
pub fn Server(comptime contexts: Contexts) type {
    return @import("server/server.zig").Server(contexts.Injected, contexts.RequestContext);
}

/// Runs a server until it is stopped. Every option is optional:
/// `.{ .config = .{...}, .inject = .{ &db, config }, .RequestContext = Ctx }`. To stop the
/// server, use `Server` instead.
pub fn run(allocator: std.mem.Allocator, comptime router: Router, options: anytype) !void {
    const O = @TypeOf(options);
    if (@typeInfo(O) != .@"struct") @compileError("azig.run takes a struct literal: .{ .config = ..., .inject = ..., .RequestContext = ... }, got " ++ @typeName(O));
    comptime for (@typeInfo(O).@"struct".field_names) |name| {
        if (!std.mem.eql(u8, name, "config") and !std.mem.eql(u8, name, "inject") and !std.mem.eql(u8, name, "RequestContext"))
            @compileError("azig.run: unknown option ." ++ name ++ "; expected .config, .inject or .RequestContext");
    };

    const S = Server(.{
        .Injected = if (@hasField(O, "inject")) InjectedOf(@TypeOf(options.inject)) else @Tuple(&.{}),
        .RequestContext = if (@hasField(O, "RequestContext")) options.RequestContext else void,
    });
    return S.run(allocator, router, .{
        .config = if (@hasField(O, "config")) options.config else .{},
        .inject = if (@hasField(O, "inject")) options.inject else .{},
    });
}

/// A literal's comptime-known values make comptime fields; a plain tuple stores them all.
fn InjectedOf(comptime T: type) type {
    const info = @typeInfo(T);
    if (info != .@"struct" or !info.@"struct".is_tuple)
        @compileError("azig.run: .inject takes a tuple, like .{ &db, config }, got " ++ @typeName(T));
    return @Tuple(info.@"struct".field_types);
}

pub const Request = @import("http/request.zig").Request;
pub const Response = @import("http/response.zig").Response;
pub const Config = @import("config.zig").Config;
pub const Next = @import("routing/next.zig").Next;
pub const Router = @import("routing/router.zig").Router;
pub const FormData = @import("http/form.zig").FormData;
pub const File = @import("http/form.zig").File;
/// Errors handlers and middlewares return to send the matching status code.
pub const HttpError = @import("http/http_error.zig").HttpError;
/// Runs a function on the offload pool's threads, off the event loop.
pub const offload = @import("io/libuv.zig").offload;
/// Lets the event loop serve other requests during a long computation.
pub const yield = @import("io/libuv.zig").yield;

/// CORS middleware; register it first on the root router.
pub fn cors(comptime opts: @import("middlewares/cors.zig").CorsOptions) Next.Fn {
    return @import("middlewares/cors.zig").CorsMiddleware(opts);
}

pub const Path = inject.Path;
pub const Query = inject.Query;
pub const Body = inject.Body;
pub const Header = inject.Header;
pub const Json = inject.Json;
/// For custom extractors: `extract(ExtractContext, *Issues, injected...)` returns an `Extraction(T)`.
pub const ExtractContext = inject.ExtractContext;
pub const Issues = inject.Issues;
pub const Extraction = inject.Extraction;

pub const Form = form_schema.Form;
pub const FormFile = form_schema.FormFile;
pub const FormFiles = form_schema.FormFiles;
