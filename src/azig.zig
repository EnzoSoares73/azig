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

        /// CORS middleware; register it first on the root router. See `CorsOptions`.
        pub fn cors(comptime opts: CorsOptions) @import("handler.zig").Middleware(AppContext, RequestContext) {
            return @import("middlewares/cors.zig").CorsMiddleware(AppContext, RequestContext, opts);
        }

        /// Adapts a middleware that does not use the app context, so it can be registered whatever `AppContext` is.
        pub fn wrapMiddleware(comptime f: @import("handler.zig").PlainMiddleware(AppContext, RequestContext)) @import("handler.zig").Middleware(AppContext, RequestContext) {
            return @import("handler.zig").wrapMiddleware(AppContext, RequestContext, f);
        }
    };
}
