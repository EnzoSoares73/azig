//! Runs a parsed request through its route: shared by the server and `azig.testing`.

const std = @import("std");
const http_request = @import("../http/request.zig");
const Request = http_request.Request;
const http_response = @import("../http/response.zig");
const Response = http_response.Response;
const failure = @import("../http/failure.zig");
const next_mod = @import("next.zig");
const routing = @import("router.zig");

pub const Dispatch = struct {
    state: next_mod.State,
    on_error: failure.Formatter,
    /// The `Allow` header of a 405.
    allow: []const u8 = "",
    /// The route's own, in milliseconds.
    handler_timeout: ?u64 = null,

    /// Finds the request's route. `injected` and `request_context` must have the types `table`
    /// was compiled with.
    pub fn init(
        table: routing.Table,
        io: std.Io,
        injected: *const anyopaque,
        request_context: *anyopaque,
        request: *Request,
        response: *Response,
    ) Dispatch {
        request.arena = http_response.arenaAllocator(response);
        const matched = table.match(request.method, request.path, &http_request.slotOf(request).path_params);
        http_request.syncFields(request);

        var chain: next_mod.Chain = .{
            .injected = injected,
            .request_context = request_context,
            .middleware_list = undefined,
            .endpoint = undefined,
        };
        if (matched) |entry| {
            chain.middleware_list = entry.middlewares;
            chain.endpoint = entry.endpoint;
            chain.allow = entry.allow;
            chain.config = &entry.config;
            response.status = entry.config.status;
            return .{
                .state = .{ .io = io, .request = request, .response = response, .chain = chain },
                .on_error = entry.config.on_error,
                .handler_timeout = entry.config.handler_timeout,
            };
        } else |err| {
            // The middlewares still run.
            const miss = table.miss(request.path);
            chain.middleware_list = miss.middlewares;
            chain.allow = miss.allow;
            chain.endpoint = routing.failWith(err);
            return .{
                .state = .{ .io = io, .request = request, .response = response, .chain = chain },
                .on_error = miss.on_error,
                .allow = if (err == error.MethodNotAllowed) miss.allow else "",
            };
        }
    }

    /// Fills in the response. Returns the error it answers, if any.
    pub fn run(self: *const Dispatch) ?anyerror {
        const request = self.state.request;
        const response = self.state.response;
        self.respond() catch |err| {
            failure.respond(self.on_error, failure.of(response, err), request, response);
            if (self.allow.len > 0 and response.status == .method_not_allowed) {
                response.addHeader("Allow", self.allow) catch http_response.setResponseError(response, .internal_server_error);
            }
            return err;
        };
        return null;
    }

    fn respond(self: *const Dispatch) !void {
        try next_mod.of(&self.state).run();
        // For a body a middleware set; the endpoint has done it for the handler's.
        try http_response.setDefaultContentType(self.state.response);
    }
};

pub fn checkRequestContext(comptime T: type) void {
    if (T == void) return;
    const info = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        else => @compileError("RequestContext must be a struct, got " ++ @typeName(T)),
    };
    for (info.field_names, info.field_attrs) |name, attrs| {
        if (attrs.default_value_ptr == null)
            @compileError("RequestContext field '" ++ name ++ "' needs a default value: each request starts with " ++ @typeName(T) ++ "{}");
    }
}
