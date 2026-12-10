/// The schema-validator library the extractors and `Json` use: https://github.com/EnzoSoares73/schema-validator
pub const schema_validator = @import("schema_validator");

const std = @import("std");
const inject = @import("routing/inject.zig");
const form_schema = @import("routing/form_schema.zig");

/// The context types a server's handlers and middlewares can take. See `Server`.
pub const Contexts = struct {
    /// Shared by every request; `Server.init` takes a pointer to it. Handlers take `*AppContext`.
    AppContext: type = void,
    /// One per request, usually filled in by middlewares. Handlers take `*RequestContext`.
    RequestContext: type = void,
};

/// `azig.Server(.{})`, or `azig.Server(.{ .AppContext = App, .RequestContext = Ctx })`.
pub fn Server(comptime contexts: Contexts) type {
    return @import("server/server.zig").Server(contexts.AppContext, contexts.RequestContext);
}

/// Runs a server without contexts until it is stopped. See `Server` for the others.
pub fn run(allocator: std.mem.Allocator, comptime router: Router, config: Config) !void {
    return Server(.{}).run(allocator, router, .{ .config = config });
}

pub const Request = @import("http/request.zig").Request;
pub const Response = @import("http/response.zig").Response;
pub const Config = @import("config.zig").Config;
pub const Next = @import("routing/next.zig").Next;
pub const Router = @import("routing/router.zig").Router;
pub const FormData = @import("http/form.zig").FormData;
pub const FormOptions = @import("http/form.zig").Options;
pub const File = @import("http/form.zig").File;
/// Errors handlers and middlewares return to send the matching status code.
pub const HttpError = @import("http/http_error.zig").HttpError;
pub const CorsOptions = @import("middlewares/cors.zig").CorsOptions;
/// Runs a function on the offload pool's threads, off the event loop.
pub const offload = @import("io/libuv.zig").offload;
/// Lets the event loop serve other requests during a long computation.
pub const yield = @import("io/libuv.zig").yield;

/// CORS middleware; register it first on the root router. See `CorsOptions`.
pub fn cors(comptime opts: CorsOptions) Next.Fn {
    return @import("middlewares/cors.zig").CorsMiddleware(opts);
}

pub const Path = inject.Path;
pub const Query = inject.Query;
pub const Body = inject.Body;
pub const Header = inject.Header;
pub const Json = inject.Json;
/// For custom extractors: `extract(Next, *Issues)` returns an `Extraction(T)`.
pub const Issues = inject.Issues;
pub const Extraction = inject.Extraction;

pub const Form = form_schema.Form;
pub const FormFile = form_schema.FormFile;
pub const FormFiles = form_schema.FormFiles;
