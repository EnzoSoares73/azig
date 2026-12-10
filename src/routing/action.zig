const std = @import("std");
const http_request = @import("../http/request.zig");
const Request = http_request.Request;
const Response = @import("../http/response.zig").Response;
const negotiation = @import("../http/negotiation.zig");
const HttpError = @import("../http/http_error.zig").HttpError;
const ResolvedRouteConfig = @import("router.zig").ResolvedRouteConfig;

/// What continues a request: middlewares take it to call `next`.
pub const Action = struct {
    pub const Fn = *const fn (Action) anyerror!void;

    io: std.Io,
    request: *Request,
    response: *Response,
    chain: Chain,

    pub fn next(self: Action) !void {
        if (self.chain.index == self.chain.middleware_list.len) return self.chain.endpoint(self);
        var action = self;
        action.chain.index += 1;
        return self.chain.middleware_list[self.chain.index](action);
    }
};

pub const Chain = struct {
    middleware_list: []const Action.Fn,
    /// Runs once every middleware has called `next`.
    endpoint: Action.Fn,
    index: u8 = 0,
    allow: []const u8 = "",
    /// Typed again where parameters are filled (see `inject.zig`).
    app_context: *anyopaque = undefined,
    request_context: *anyopaque = undefined,
    config: *const ResolvedRouteConfig = &ResolvedRouteConfig.default,
    /// A route's extracted parameters, while its own middlewares run.
    extracted: ?*anyopaque = null,
};

/// `consumes` and `produces` are checked after the router's middlewares, before the route's
/// parameters are validated.
pub fn checkRoute(action: Action) !void {
    if (action.chain.config.consumes.len > 0) try checkContentType(action);
    if (action.chain.config.produces.len > 0) try negotiate(action);
}

fn negotiate(action: Action) !void {
    const produces = action.chain.config.produces;
    // Caches must not reuse a response for requests with another Accept.
    if (produces.len > 1) try action.response.addHeader("Vary", "Accept");
    const i = negotiation.select(produces, action.request.getHeaders("Accept")) orelse
        return HttpError.NotAcceptable;
    action.response.content_type = produces[i];
}

fn checkContentType(action: Action) !void {
    const config = action.chain.config;
    const body = action.request.body orelse return;
    if (body.len == 0) return;
    const value = try http_request.bodyContentType(action.request);
    action.request.content_type = negotiation.matchContentType(config.consumes, value) catch |err| switch (err) {
        error.Malformed => return HttpError.BadRequest,
        error.Unsupported => {
            const method = action.request.method;
            if (std.mem.eql(u8, method, "POST")) try action.response.addHeader("Accept-Post", config.consumes_header);
            if (std.mem.eql(u8, method, "PATCH")) try action.response.addHeader("Accept-Patch", config.consumes_header);
            return HttpError.UnsupportedMediaType;
        },
    };
}

const testing = std.testing;
const TestAction = Action;

const Trace = struct {
    var log: [8]u8 = undefined;
    var len: usize = 0;

    fn add(c: u8) void {
        log[len] = c;
        len += 1;
    }

    fn first(action: TestAction) anyerror!void {
        add('1');
        try action.next();
        add('3');
    }

    fn stop(_: TestAction) anyerror!void {
        add('s');
    }

    fn endpoint(_: TestAction) anyerror!void {
        add('e');
    }

    fn failing(_: TestAction) anyerror!void {
        return HttpError.Forbidden;
    }

    fn run(middlewares: []const TestAction.Fn, endpoint_fn: TestAction.Fn) ![]const u8 {
        len = 0;
        var request: Request = undefined;
        var response: Response = undefined;
        const action: TestAction = .{ .io = testing.io, .request = &request, .response = &response, .chain = .{ .middleware_list = middlewares, .endpoint = endpoint_fn } };
        try action.next();
        return log[0..len];
    }
};

test "next runs the middlewares in order, then the endpoint" {
    try testing.expectEqualStrings("e", try Trace.run(&.{}, Trace.endpoint));
    try testing.expectEqualStrings("11e33", try Trace.run(&.{ Trace.first, Trace.first }, Trace.endpoint));
}

test "a middleware that does not call next ends the chain" {
    try testing.expectEqualStrings("1s3", try Trace.run(&.{ Trace.first, Trace.stop }, Trace.endpoint));
}

test "errors from the endpoint reach the caller through the middlewares" {
    try testing.expectError(HttpError.Forbidden, Trace.run(&.{Trace.first}, Trace.failing));
    try testing.expectEqualStrings("1", Trace.log[0..Trace.len]);
}
