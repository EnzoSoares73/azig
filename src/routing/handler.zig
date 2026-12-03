//! The function types of handlers and middlewares, and the adapters between them.

const std = @import("std");
const Response = @import("../http/response.zig").Response;
const GenericRequest = @import("../http/request.zig").GenericRequest;
const GenericAction = @import("action.zig").GenericAction;

pub fn Callback(comptime AppContext: type, comptime RequestContext: type) type {
    const Request = GenericRequest(RequestContext);
    if (AppContext == void) {
        return *const fn (std.Io, *Request, *Response) anyerror!void;
    }
    return *const fn (*AppContext, std.Io, *Request, *Response) anyerror!void;
}

pub fn Middleware(comptime AppContext: type, comptime RequestContext: type) type {
    const Request = GenericRequest(RequestContext);
    const Action = GenericAction(AppContext, RequestContext);
    if (AppContext == void)
        return *const fn (std.Io, *Request, *Response, Action) anyerror!void
    else
        return *const fn (*AppContext, std.Io, *Request, *Response, Action) anyerror!void;
}

pub fn Endpoint(comptime AppContext: type, comptime RequestContext: type) type {
    return *const fn (GenericAction(AppContext, RequestContext)) anyerror!void;
}

pub inline fn invoke(comptime AppContext: type, f: anytype, app_context: *AppContext, args: anytype) anyerror!void {
    return if (AppContext == void) @call(.auto, f, args) else @call(.auto, f, .{app_context} ++ args);
}

pub fn PlainMiddleware(comptime AppContext: type, comptime RequestContext: type) type {
    return fn (std.Io, *GenericRequest(RequestContext), *Response, GenericAction(AppContext, RequestContext)) anyerror!void;
}

pub fn wrapMiddleware(comptime AppContext: type, comptime RequestContext: type, comptime f: PlainMiddleware(AppContext, RequestContext)) Middleware(AppContext, RequestContext) {
    if (AppContext == void) return &f;
    return struct {
        fn wrapped(_: *AppContext, io: std.Io, request: *GenericRequest(RequestContext), response: *Response, action: GenericAction(AppContext, RequestContext)) anyerror!void {
            return f(io, request, response, action);
        }
    }.wrapped;
}

pub fn wrapCallback(comptime AppContext: type, comptime RequestContext: type, comptime f: fn (std.Io, *GenericRequest(RequestContext), *Response) anyerror!void) Callback(AppContext, RequestContext) {
    if (AppContext == void) return &f;
    return struct {
        fn wrapped(_: *AppContext, io: std.Io, request: *GenericRequest(RequestContext), response: *Response) anyerror!void {
            return f(io, request, response);
        }
    }.wrapped;
}

const testing = std.testing;

test "wrapped middlewares and handlers work with an app context" {
    const App = struct { value: u32 = 7 };
    const Request = GenericRequest(void);
    const Action = GenericAction(App, void);
    const plain = struct {
        fn middleware(_: std.Io, _: *Request, response: *Response, action: Action) anyerror!void {
            response.status_code = 201;
            try action.next();
        }
        fn handler(_: std.Io, _: *Request, response: *Response) anyerror!void {
            response.body = "done";
        }
    };

    var app: App = .{};
    var request = Request.init(testing.allocator);
    defer request.deinit();
    var response = Response.init(testing.allocator);
    defer response.deinit();
    const action: Action = .{
        .io = testing.io,
        .request = &request,
        .response = &response,
        .index = 0,
        .app_context = &app,
        .middleware_list = &.{@import("../azig.zig").Azig(App, void).wrapMiddleware(plain.middleware)},
        .endpoint = Action.fromCallback(wrapCallback(App, void, plain.handler)),
    };
    try action.next();
    try testing.expectEqual(@as(u16, 201), response.status_code);
    try testing.expectEqualStrings("done", response.body.?);
}
