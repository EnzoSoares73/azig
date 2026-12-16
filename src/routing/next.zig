const std = @import("std");
const http_request = @import("../http/request.zig");
const Request = http_request.Request;
const Response = @import("../http/response.zig").Response;
const negotiation = @import("../http/negotiation.zig");
const HttpError = @import("../http/http_error.zig").HttpError;
const ResolvedRouteConfig = @import("router.zig").ResolvedRouteConfig;

/// What continues a request: middlewares take it to call `run`.
pub const Next = struct {
    pub const Fn = *const fn (Next) anyerror!void;

    state: *const anyopaque,

    /// Runs the rest of the request: the next middleware, or the handler.
    pub fn run(self: Next) !void {
        const state = stateOf(self);
        const chain = state.chain;
        if (chain.index == chain.middleware_list.len) return chain.endpoint(self);
        var after = state.*;
        after.chain.index += 1;
        return chain.middleware_list[chain.index](of(&after));
    }
};

/// Valid while the call it is passed to runs.
pub fn of(state: *const State) Next {
    return .{ .state = state };
}

pub fn stateOf(next: Next) *const State {
    return @ptrCast(@alignCast(next.state));
}

pub const State = struct {
    io: std.Io,
    request: *Request,
    response: *Response,
    chain: Chain,
};

pub const Chain = struct {
    middleware_list: []const Next.Fn,
    /// Runs once every middleware has called `run`.
    endpoint: Next.Fn,
    index: u8 = 0,
    allow: []const u8 = "",
    /// Typed again where parameters are filled (see `inject.zig`).
    injected: *const anyopaque = undefined,
    request_context: *anyopaque = undefined,
    config: *const ResolvedRouteConfig = &ResolvedRouteConfig.default,
    /// What a route's own middlewares and handler have extracted so far, while they run.
    extracted: ?*anyopaque = null,
};

/// `consumes` and `produces` are checked after the router's middlewares, before the route's own
/// middlewares and handler.
pub fn checkRoute(action: Next) !void {
    const state = stateOf(action);
    if (state.chain.config.consumes.len > 0) try checkContentType(state);
    if (state.chain.config.produces.len > 0) try negotiate(state);
}

fn negotiate(state: *const State) !void {
    const produces = state.chain.config.produces;
    // Caches must not reuse a response for requests with another Accept.
    if (produces.len > 1) try state.response.addHeader("Vary", "Accept");
    const i = negotiation.select(produces, state.request.headers.getAll("Accept")) orelse
        return HttpError.NotAcceptable;
    try state.response.setHeader("Content-Type", produces[i]);
}

fn checkContentType(state: *const State) !void {
    const request = state.request;
    const config = state.chain.config;
    const body = request.body orelse return;
    if (body.len == 0) return;
    const value = try http_request.bodyContentType(request);
    request.content_type = negotiation.matchContentType(config.consumes, value) catch |err| switch (err) {
        error.Malformed => return HttpError.BadRequest,
        error.Unsupported => {
            try addAcceptHeader(request, state.response, config.consumes_header);
            return HttpError.UnsupportedMediaType;
        },
    };
}

/// Lists the media types a 415 would have accepted.
pub fn addAcceptHeader(request: *const Request, response: *Response, accepted: []const u8) !void {
    switch (request.method) {
        .POST => try response.addHeader("Accept-Post", accepted),
        .PATCH => try response.addHeader("Accept-Patch", accepted),
        else => {},
    }
}

const testing = std.testing;
const TestAction = Next;

const Trace = struct {
    var log: [8]u8 = undefined;
    var len: usize = 0;

    fn add(c: u8) void {
        log[len] = c;
        len += 1;
    }

    fn first(action: TestAction) anyerror!void {
        add('1');
        try action.run();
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
        const state: State = .{ .io = testing.io, .request = &request, .response = &response, .chain = .{ .middleware_list = middlewares, .endpoint = endpoint_fn } };
        try of(&state).run();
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
