/// The schema-validator library the extractors and `Json` use: https://github.com/EnzoSoares73/schema-validator
pub const sv = @import("schema_validator");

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
/// `run(allocator, router, .{ .config = ..., .inject = ... })` serves until stopped; `init`,
/// `start`, `stop` and `deinit` control it.
pub fn Server(comptime contexts: Contexts) type {
    return @import("server/server.zig").Server(contexts.Injected, contexts.RequestContext);
}

pub const Request = @import("http/request.zig").Request;
pub const Response = @import("http/response.zig").Response;
pub const Config = @import("config.zig").Config;
pub const CookieOptions = @import("http/cookie.zig").Options;
pub const SameSite = @import("http/cookie.zig").SameSite;
pub const CookieSigner = @import("http/cookie.zig").Signer;
pub const Next = @import("routing/next.zig").Next;
pub const Router = @import("routing/router.zig").Router;
pub const FormData = @import("http/form.zig").FormData;
pub const File = @import("http/form.zig").File;
/// Errors handlers and middlewares return to send the matching status code.
pub const HttpError = @import("http/http_error.zig").HttpError;
/// Why a request failed, for `Router.on_error`.
pub const Failure = @import("http/failure.zig").Failure;
pub const Issue = @import("http/failure.zig").Issue;
/// The default error formatter: an `application/problem+json` body (RFC 9457).
pub const problemJson = @import("http/failure.zig").problemJson;
/// Which event loops run a job: `.once` (the default), `.per_process` or `.per_loop`. Jobs are
/// made with `Server.Job.every` and passed to the server as `.jobs`.
pub const JobScope = @import("jobs/scheduler.zig").Scope;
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
pub const Cookie = inject.Cookie;
pub const SignedCookie = inject.SignedCookie;
pub const Json = inject.Json;
/// The plain value behind a `Path`, `Query`, `Body`, ...: `azig.unwrap(body)` is the `NewUser` of an
/// `azig.Body(NewUser)`.
pub const unwrap = inject.unwrap;
/// For custom extractors: `extract(ExtractContext, *Issues, injected...)` returns an `Extraction(T)`.
pub const ExtractContext = inject.ExtractContext;
pub const Issues = inject.Issues;
pub const Extraction = inject.Extraction;

/// For your own tests: requests to a router, without a server.
pub const testing = @import("testing.zig");

pub const Form = form_schema.Form;
pub const FormFile = form_schema.FormFile;
pub const FormFiles = form_schema.FormFiles;
