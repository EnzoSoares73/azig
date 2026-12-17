//! Tests handlers, middlewares and routers without a server or sockets.

const std = @import("std");
const Contexts = @import("azig.zig").Contexts;
const Config = @import("config.zig").Config;
const http_request = @import("http/request.zig");
const http_response = @import("http/response.zig");
const View = @import("http/fields.zig").View;
const Field = @import("http/fields.zig").Field;
const http_header = @import("http/header.zig");
const http_error = @import("http/http_error.zig");
const HttpError = http_error.HttpError;
const failure = @import("http/failure.zig");
const routing = @import("routing/router.zig");
const Dispatch = @import("routing/dispatch.zig").Dispatch;
const frame = @import("websocket/frame.zig");
const Session = @import("websocket/session.zig").Session;
const Upgrade = @import("websocket/session.zig").Upgrade;
const topics = @import("websocket/topics.zig");
const checkRequestContext = @import("routing/dispatch.zig").checkRequestContext;

pub const Header = Field;

pub const RequestOptions = struct {
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
};

/// Valid until the `Client`'s `deinit`.
pub const Response = struct {
    status: std.http.Status,
    headers: View,
    body: []const u8,
    /// The error behind the response, which a client never sees.
    err: ?anyerror,
    arena: std.mem.Allocator,

    fn of(arena: std.mem.Allocator, response: *const http_response.Response, err: ?anyerror) Response {
        return .{ .status = response.status, .headers = response.headers, .body = response.body orelse "", .err = err, .arena = arena };
    }

    /// Ignores fields `T` does not have.
    pub fn json(self: Response, comptime T: type) !T {
        return std.json.parseFromSliceLeaky(T, self.arena, self.body, .{ .ignore_unknown_fields = true });
    }
};

/// The client's side of a WebSocket. Valid until the `Client`'s `deinit`.
pub const WebSocket = struct {
    /// A 101, or the error response to a refused handshake.
    response: Response,
    /// What the server closed with, once `receive` has returned null.
    close_code: ?frame.CloseCode = null,
    close_reason: []const u8 = "",

    arena: std.heap.ArenaAllocator,
    /// Null if the handshake was refused.
    session: ?Session = null,
    incoming: std.ArrayList(u8) = .empty,
    read_len: usize = 0,
    answered: std.Io.Event = .unset,
    handler: std.Io.Future(?anyerror),

    const io = std.testing.io;
    const timeout: std.Io.Duration = .fromSeconds(5);

    pub fn send(self: *WebSocket, message: frame.Message) !void {
        try self.sendFrame(message.opcode(), message.bytes());
    }

    pub fn sendJson(self: *WebSocket, value: anytype) !void {
        try self.send(.{ .text = try std.json.Stringify.valueAlloc(self.arena.allocator(), value, .{}) });
    }

    /// Null once the server has closed the connection. Waits for at most 5 seconds.
    pub fn receive(self: *WebSocket) !?frame.Message {
        while (true) {
            const opcode, const payload = try self.receiveFrame() orelse return null;
            switch (opcode) {
                .text => return .{ .text = payload },
                .binary => return .{ .binary = payload },
                .close => {
                    if (payload.len >= 2) {
                        self.close_code = @fromBackingInt(std.mem.readInt(u16, payload[0..2], .big));
                        self.close_reason = payload[2..];
                    }
                    self.sendFrame(.close, payload[0..@min(payload.len, 2)]) catch {};
                    return null;
                },
                else => {},
            }
        }
    }

    /// Ignores fields `T` does not have.
    pub fn receiveJson(self: *WebSocket, comptime T: type) !T {
        const message = try self.receive() orelse return error.ConnectionClosed;
        return std.json.parseFromSliceLeaky(T, self.arena.allocator(), message.bytes(), .{ .ignore_unknown_fields = true });
    }

    /// Closes the connection, waits for the handler to return, and returns its error, if any.
    pub fn close(self: *WebSocket) anyerror!void {
        self.sendFrame(.close, "\x03\xe8") catch {};
        while (try self.receive()) |_| {}
        if (self.handler.await(io)) |err| return err;
    }

    fn sendFrame(self: *WebSocket, opcode: frame.Opcode, payload: []const u8) !void {
        const session = if (self.session) |*session| session else return error.ConnectionClosed;
        const status = session.status();
        if (status.lost or status.closed) return error.ConnectionClosed;
        const arena = self.arena.allocator();
        var buffer: [frame.max_server_header_len]u8 = undefined;
        const header_len = frame.encodeHeader(&buffer, opcode, payload.len).len;
        buffer[1] |= 0x80;
        const no_mask: [4]u8 = @splat(0);
        session.feed(try std.mem.concat(arena, u8, &.{ buffer[0..header_len], &no_mask, payload }));
    }

    fn receiveFrame(self: *WebSocket) !?struct { frame.Opcode, []const u8 } {
        const session = if (self.session) |*session| session else return null;
        if (self.close_code != null) return null;
        if (self.read_len == self.incoming.items.len) {
            // Not reused: messages point into it.
            self.incoming = .empty;
            self.read_len = 0;
            try session.waitForOutput(.{ .duration = .{ .clock = .awake, .raw = timeout } });
            session.takeOutput(&self.incoming);
            if (self.incoming.items.len == 0) return null;
        }
        const bytes = self.incoming.items[self.read_len..];
        const header_len: usize, const payload_len: usize = switch (bytes[1]) {
            126 => .{ 4, std.mem.readInt(u16, bytes[2..4], .big) },
            127 => .{ 10, @intCast(std.mem.readInt(u64, bytes[2..10], .big)) },
            else => |len| .{ 2, len },
        };
        self.read_len += header_len + payload_len;
        return .{ @fromBackingInt(@as(u4, @truncate(bytes[0]))), bytes[header_len..][0..payload_len] };
    }

    fn start(context: *anyopaque, args: Upgrade.Start) anyerror!*Session {
        const self: *WebSocket = @ptrCast(@alignCast(context));
        const arena = self.arena.allocator();
        self.session = .init(io, arena, .{ .max_message_size = args.max_message_size, .max_backlog = args.config.websocket.max_backlog }, null);
        self.response = .of(arena, args.response, null);
        self.answered.set(io);
        return &self.session.?;
    }

    fn run(self: *WebSocket, prepared: Dispatch) ?anyerror {
        var upgrade: Upgrade = .{ .context = self, .startFn = start };
        var dispatch = prepared;
        dispatch.state.chain.upgrade = &upgrade;
        const err = dispatch.run();
        if (!upgrade.started) {
            self.response = .of(self.arena.allocator(), dispatch.state.response, err);
            self.answered.set(io);
        }
        return err;
    }

    fn deinit(self: *WebSocket) void {
        if (self.session) |*session| session.lose();
        _ = self.handler.cancel(io);
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// Handlers run on `std.testing.io`, one request at a time. Timeouts and jobs do not run.
///
/// ```
/// var client: azig.testing.Client(.{}) = .init(std.testing.allocator, router, .{});
/// defer client.deinit();
/// const response = try client.request(.GET, "/users/7", .{});
/// try std.testing.expectEqual(.ok, response.status);
/// ```
pub fn Client(comptime contexts: Contexts) type {
    const Injected = contexts.Injected;
    const RequestContext = contexts.RequestContext;
    comptime checkRequestContext(RequestContext);

    return struct {
        arena: std.heap.ArenaAllocator,
        table: routing.Table,
        injected: Injected,
        max_payload_size: u64,
        websockets: std.ArrayList(*WebSocket) = .empty,
        hub: topics.Hub,
        /// Set on the first request, once the client has its final address.
        inbox: ?topics.Inbox = null,

        const Self = @This();

        pub const Options = if (@typeInfo(Injected).@"struct".field_types.len == 0) struct {
            /// Only `limits.max_payload_size` has an effect.
            config: Config = .{},
            inject: Injected = .{},
        } else struct {
            /// Only `limits.max_payload_size` has an effect.
            config: Config = .{},
            inject: Injected,
        };

        pub fn init(allocator: std.mem.Allocator, comptime router: routing.Router, options: Options) Self {
            return .{
                .arena = .init(allocator),
                .table = routing.Compiled(Injected, RequestContext, router).table,
                .injected = options.inject,
                .max_payload_size = options.config.limits.max_payload_size,
                .hub = .{ .allocator = allocator },
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.websockets.items) |socket| socket.deinit();
            if (self.inbox) |*inbox| inbox.deinit();
            self.arena.deinit();
            self.* = undefined;
        }

        /// `target` must be percent-encoded. `Host` and `Content-Length` are added unless given. A
        /// handler's error is in the response, not returned.
        pub fn request(self: *Self, method: std.http.Method, target: []const u8, options: RequestOptions) !Response {
            const arena = self.arena.allocator();
            const raw = try writeHead(arena, method, target, options);

            const request_slot = try arena.create(http_request.Slot);
            request_slot.* = http_request.init(arena);
            const response_slot = try arena.create(http_response.Slot);
            response_slot.* = http_response.init(arena);
            const response = &response_slot.response;

            const err: ?anyerror = if (self.read(&request_slot.request, raw, options.body)) |_| blk: {
                var request_context: RequestContext = if (RequestContext == void) {} else .{};
                break :blk self.dispatchOf(&request_slot.request, response, &request_context).run();
            } else |err| blk: {
                failure.respond(self.table.on_error, .{ .status = failure.statusOf(err), .err = err }, null, response);
                break :blk err;
            };

            var out: Response = .of(arena, response, err);
            // It may point into something the next request changes.
            out.body = if (method == .HEAD) "" else try arena.dupe(u8, out.body);
            return out;
        }

        /// Check `response.status`: the handshake may have been refused. The handler runs in another
        /// thread.
        pub fn websocket(self: *Self, target: []const u8, options: struct { headers: []const Header = &.{} }) !*WebSocket {
            const allocator = self.arena.child_allocator;
            try self.websockets.ensureUnusedCapacity(self.arena.allocator(), 1);
            const socket = try allocator.create(WebSocket);
            errdefer allocator.destroy(socket);
            socket.* = .{ .response = undefined, .arena = .init(allocator), .handler = undefined };
            errdefer socket.arena.deinit();

            const arena = socket.arena.allocator();
            const headers = try std.mem.concat(arena, Header, &.{ options.headers, &.{
                .{ .name = "Connection", .value = "Upgrade" },
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Sec-WebSocket-Version", .value = "13" },
                .{ .name = "Sec-WebSocket-Key", .value = "dGhlIHNhbXBsZSBub25jZQ==" },
            } });
            const request_slot = try arena.create(http_request.Slot);
            request_slot.* = http_request.init(arena);
            const response_slot = try arena.create(http_response.Slot);
            response_slot.* = http_response.init(arena);
            const request_context = try arena.create(RequestContext);
            request_context.* = if (RequestContext == void) {} else .{};
            try self.read(&request_slot.request, try writeHead(arena, .GET, target, .{ .headers = headers }), null);

            const dispatch = self.dispatchOf(&request_slot.request, &response_slot.response, request_context);
            socket.handler = try WebSocket.io.concurrent(WebSocket.run, .{ socket, dispatch });
            socket.answered.waitUncancelable(WebSocket.io);
            self.websockets.appendAssumeCapacity(socket);
            return socket;
        }

        pub fn requestJson(self: *Self, method: std.http.Method, target: []const u8, value: anytype, options: struct { headers: []const Header = &.{} }) !Response {
            const arena = self.arena.allocator();
            const body = try std.json.Stringify.valueAlloc(arena, value, .{});
            const headers = if (hasHeader(options.headers, "Content-Type"))
                options.headers
            else
                try std.mem.concat(arena, Header, &.{ options.headers, &.{.{ .name = "Content-Type", .value = "application/json" }} });
            return self.request(method, target, .{ .headers = headers, .body = body });
        }

        fn dispatchOf(self: *Self, parsed: *http_request.Request, response: *http_response.Response, request_context: *RequestContext) Dispatch {
            if (self.inbox == null) {
                self.inbox = .{ .hub = &self.hub };
                self.hub.connect(&self.inbox.?);
            }
            var dispatch: Dispatch = .init(self.table, std.testing.io, &self.injected, request_context, parsed, response);
            dispatch.state.chain.inbox = &self.inbox.?;
            return dispatch;
        }

        fn read(self: *Self, parsed: *http_request.Request, raw: []u8, body: ?[]const u8) HttpError!void {
            http_request.parseRequest(parsed, raw) catch |err|
                return http_error.toHttpError(err, HttpError.BadRequest);
            const content = body orelse return;
            if (content.len == 0) return;
            if (content.len > self.table.payloadLimit(parsed, self.max_payload_size)) return HttpError.PayloadTooLarge;
            parsed.body = content;
        }
    };
}

fn writeHead(arena: std.mem.Allocator, method: std.http.Method, target: []const u8, options: RequestOptions) ![]u8 {
    if (target.len == 0 or target[0] != '/') return error.InvalidTarget;
    for (target) |c| if (c <= ' ' or c == 0x7f) return error.InvalidTarget;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("{t} {s} HTTP/1.1\r\n", .{ method, target });
    if (!hasHeader(options.headers, "Host")) try w.writeAll("Host: localhost\r\n");
    for (options.headers) |h| {
        if (!http_header.isValidName(h.name) or !http_header.isValidValue(h.value)) return error.InvalidHeader;
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (options.body) |body| {
        if (!hasHeader(options.headers, "Content-Length")) try w.print("Content-Length: {d}\r\n", .{body.len});
    }
    try w.writeAll("\r\n");
    return out.written();
}

fn hasHeader(headers: []const Header, name: []const u8) bool {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}
