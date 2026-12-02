/// The schema-validator library, used by `validate`: https://github.com/EnzoSoares73/schema-validator
pub const schema_validator = @import("schema_validator");

pub fn Azig(comptime AppContext: type, comptime RequestContext: type) type {
    return struct {
        pub const Server = @import("server/server.zig").Server(AppContext, RequestContext);
        pub const Request = @import("http/request.zig").GenericRequest(RequestContext);
        pub const Response = @import("http/response.zig").Response;
        pub const Config = @import("config.zig").Config;
        pub const Action = @import("action.zig").GenericAction(AppContext, RequestContext);
        pub const Router = @import("router.zig").GenericRouter(AppContext, RequestContext);
        /// Per-route settings for `Router` and `Router.Handler`.
        pub const RouteConfig = @import("router.zig").RouteConfig;
        /// Errors that handlers and middlewares can return to send the matching status code.
        pub const HttpError = @import("http/http_error.zig").HttpError;
        pub const CorsOptions = @import("middlewares/cors.zig").CorsOptions;
        /// Runs a function on the offload pool's threads, off the event loop. See `offload`.
        pub const offload = @import("libuv_io.zig").offload;
        /// Lets the event loop serve other requests in the middle of a long computation. See `yield`.
        pub const yield = @import("libuv_io.zig").yield;

        /// CORS middleware; register it first on the root router. See `CorsOptions`.
        pub fn cors(comptime opts: CorsOptions) @import("handler.zig").Middleware(AppContext, RequestContext) {
            return @import("middlewares/cors.zig").CorsMiddleware(AppContext, RequestContext, opts);
        }

        pub const Schemas = @import("middlewares/validate.zig").Schemas;

        pub fn Input(comptime schemas: Schemas) type {
            return @import("middlewares/validate.zig").Input(schemas);
        }

        pub fn validate(comptime schemas: Schemas) @import("handler.zig").Middleware(AppContext, RequestContext) {
            return @import("middlewares/validate.zig").ValidateMiddleware(AppContext, RequestContext, schemas);
        }

        /// Adapts a middleware that does not use the app context, so it can be registered whatever `AppContext` is.
        pub fn wrapMiddleware(comptime f: @import("handler.zig").PlainMiddleware(AppContext, RequestContext)) @import("handler.zig").Middleware(AppContext, RequestContext) {
            return @import("handler.zig").wrapMiddleware(AppContext, RequestContext, f);
        }
    };
}
