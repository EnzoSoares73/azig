/// https://github.com/EnzoSoares73/schema-validator
pub const sv = @import("schema_validator");

const inject = @import("routing/inject.zig");
const form_schema = @import("routing/form_schema.zig");

pub const Contexts = struct {
    /// A tuple type, like `struct { *Db, Config }`.
    Injected: type = @Tuple(&.{}),
    /// One per request. Handlers take `*RequestContext`.
    RequestContext: type = void,
};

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
pub const HttpError = @import("http/http_error.zig").HttpError;
pub const Failure = @import("http/failure.zig").Failure;
pub const Issue = @import("http/failure.zig").Issue;
pub const problemJson = @import("http/failure.zig").problemJson;
pub const WebSocket = @import("websocket/websocket.zig").WebSocket;
pub const Topic = @import("websocket/websocket.zig").Topic;
pub const WebSocketMessage = @import("websocket/frame.zig").Message;
pub const CloseCode = @import("websocket/frame.zig").CloseCode;
pub const JobScope = @import("jobs/scheduler.zig").Scope;
pub const offload = @import("io/libuv.zig").offload;
pub const yield = @import("io/libuv.zig").yield;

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
/// The plain value behind a `Path`, `Query`, `Body`, ...
pub const unwrap = inject.unwrap;
/// Custom extractors declare `extract(ExtractContext, *Issues, injected...)`, returning an
/// `Extraction(T)`.
pub const ExtractContext = inject.ExtractContext;
pub const Issues = inject.Issues;
pub const Extraction = inject.Extraction;

pub const testing = @import("testing.zig");

pub const Form = form_schema.Form;
pub const FormFile = form_schema.FormFile;
pub const FormFiles = form_schema.FormFiles;
