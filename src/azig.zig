/// The schema-validator library used by `Route`: https://github.com/EnzoSoares73/schema-validator
pub const schema_validator = @import("schema_validator");

pub fn Azig(comptime AppContext: type, comptime RequestContext: type) type {
    return struct {
        pub const Server = @import("server/server.zig").Server(AppContext, RequestContext);
        pub const Request = @import("http/request.zig").GenericRequest(RequestContext);
        pub const Response = @import("http/response.zig").Response;
        pub const Config = @import("config.zig").Config;
        pub const Action = @import("routing/action.zig").GenericAction(AppContext, RequestContext);
        pub const Router = @import("routing/router.zig").GenericRouter(AppContext, RequestContext);
        /// Per-route settings for `Router` and `Router.Handler`.
        pub const RouteConfig = @import("routing/router.zig").RouteConfig;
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
        pub fn cors(comptime opts: CorsOptions) @import("routing/handler.zig").Middleware(AppContext, RequestContext) {
            return @import("middlewares/cors.zig").CorsMiddleware(AppContext, RequestContext, opts);
        }

        /// A schema-validator schema for each part of a request a `Route` validates.
        pub const Schemas = @import("routing/route.zig").Schemas;

        pub const Form = @import("routing/form_schema.zig").Form;
        pub const FormFile = @import("routing/form_schema.zig").FormFile;
        pub const FormFiles = @import("routing/form_schema.zig").FormFiles;

        pub fn Route(comptime schemas: Schemas) type {
            return @import("routing/route.zig").Route(AppContext, RequestContext, schemas);
        }

        /// Adapts a middleware that ignores the app context, for any `AppContext`.
        pub fn wrapMiddleware(comptime f: @import("routing/handler.zig").PlainMiddleware(AppContext, RequestContext)) @import("routing/handler.zig").Middleware(AppContext, RequestContext) {
            return @import("routing/handler.zig").wrapMiddleware(AppContext, RequestContext, f);
        }
    };
}
