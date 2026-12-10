const std = @import("std");
const GenericRequest = @import("../http/request.zig").GenericRequest;
const Response = @import("../http/response.zig").Response;
const negotiation = @import("../http/negotiation.zig");
const HttpError = @import("../http/http_error.zig").HttpError;
const ResolvedRouteConfig = @import("router.zig").ResolvedRouteConfig;

pub fn GenericAction(comptime AppContext: type, comptime RequestContext: type) type {
    const Request = GenericRequest(RequestContext);

    return struct {
        const Self = @This();

        pub const Fn = *const fn (Self) anyerror!void;

        io: std.Io,
        request: *Request,
        response: *Response,
        index: u8 = 0,
        allow: []const u8 = "",
        app_context: *AppContext,
        middleware_list: []const Fn,
        /// Runs once every middleware has called `next`.
        endpoint: Fn,
        /// `consumes` and `produces` are checked after the router's middlewares, before the route's
        /// parameters are validated.
        config: *const ResolvedRouteConfig = &ResolvedRouteConfig.default,
        /// Internal: a route's extracted parameters, while its own middlewares run.
        extracted: ?*anyopaque = null,

        pub fn next(self: Self) !void {
            if (self.index == self.middleware_list.len) return self.endpoint(self);
            var action = self;
            action.index += 1;
            return self.middleware_list[self.index](action);
        }

        pub fn checkRoute(self: Self) !void {
            if (self.config.consumes.len > 0) try self.checkContentType();
            if (self.config.produces.len > 0) try self.negotiate();
        }

        fn negotiate(self: Self) !void {
            const produces = self.config.produces;
            // Caches must not reuse a response for requests with another Accept.
            if (produces.len > 1) try self.response.addHeader("Vary", "Accept");
            const i = negotiation.select(produces, self.request.getHeaders("Accept")) orelse
                return HttpError.NotAcceptable;
            self.response.content_type = produces[i];
        }

        fn checkContentType(self: Self) !void {
            const body = self.request.body orelse return;
            if (body.len == 0) return;
            const value = try self.request.bodyContentType();
            self.request.content_type = negotiation.matchContentType(self.config.consumes, value) catch |err| switch (err) {
                error.Malformed => return HttpError.BadRequest,
                error.Unsupported => {
                    const method = self.request.method;
                    if (std.mem.eql(u8, method, "POST")) try self.response.addHeader("Accept-Post", self.config.consumes_header);
                    if (std.mem.eql(u8, method, "PATCH")) try self.response.addHeader("Accept-Patch", self.config.consumes_header);
                    return HttpError.UnsupportedMediaType;
                },
            };
        }
    };
}

const testing = std.testing;
const TestAction = GenericAction(void, void);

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
        var request: GenericRequest(void) = undefined;
        var response: Response = undefined;
        const action: TestAction = .{ .io = testing.io, .request = &request, .response = &response, .app_context = undefined, .middleware_list = middlewares, .endpoint = endpoint_fn };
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
