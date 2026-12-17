const std = @import("std");
const builtin = @import("builtin");
const sv = @import("schema_validator");
const frame = @import("frame.zig");
const handshake = @import("handshake.zig");
const Session = @import("session.zig").Session;
const topics = @import("topics.zig");
const isValidName = @import("../http/header.zig").isValidName;
const inject = @import("../routing/inject.zig");
const State = @import("../routing/next.zig").State;
const HttpError = @import("../http/http_error.zig").HttpError;
const Issue = @import("../http/failure.zig").Issue;

const retained_arena_bytes = 16 * 1024;

pub const Spec = struct {
    /// A plain struct or a validator, such as `sv.Union`, read from JSON. Null receives a `WebSocketMessage`.
    Receive: ?type = null,
    /// A plain struct or a validator, such as `sv.Union`, sent as JSON. Null sends a `WebSocketMessage`.
    Send: ?type = null,
    /// Most preferred first.
    protocols: []const []const u8 = &.{},
    /// In bytes. Larger messages close the connection.
    max_message_size: usize = 1024 * 1024,
};

/// Handlers take a pointer to it. Only for use inside the handler, on its event loop.
pub fn WebSocket(comptime spec: Spec) type {
    for (spec.protocols) |protocol| {
        if (!isValidName(protocol))
            @compileError("WebSocket: \"" ++ protocol ++ "\" is not a valid subprotocol name");
    }
    const ReceiveSchema = if (spec.Receive) |T| inject.SchemaOf(T, "WebSocket's Receive") else void;
    const SendSchema = if (spec.Send) |T| inject.SchemaOf(T, "WebSocket's Send") else void;

    return struct {
        protocol: ?[]const u8,
        internal: Internal,

        const Self = @This();

        pub const websocket_spec = spec;
        pub const Received = if (spec.Receive == null) frame.Message else ReceiveSchema.Type;
        pub const ReceiveError = Session.ReceiveError || (if (spec.Receive == null) error{} else error{ InvalidMessage, OutOfMemory });
        pub const SendError = Session.SendError || (if (spec.Send == null) error{} else error{SchemaMismatch});
        pub const PublishError = error{OutOfMemory} || (if (spec.Send == null) error{InvalidUtf8} else error{SchemaMismatch});
        pub const Sent = if (spec.Send == null) frame.Message else SendSchema.Type;
        /// Not const, as equal constants may share an address.
        var topic_id: u8 = 0;

        const Internal = struct {
            session: *Session,
            inbox: *topics.Inbox,
            /// Reset for each message.
            arena: std.heap.ArenaAllocator,
            issues: []const Issue = &.{},
        };

        /// Waits for a message, valid until the next call. Null once the connection is closed, and
        /// `error.ConnectionClosed` if it was lost.
        pub fn receive(self: *Self) ReceiveError!?Received {
            const message = try self.internal.session.receive() orelse return null;
            if (spec.Receive == null) return message;

            const internal = &self.internal;
            _ = internal.arena.reset(.{ .retain_with_limit = retained_arena_bytes });
            internal.issues = &.{};
            const arena = internal.arena.allocator();
            if (message != .text) {
                internal.issues = &.{.{ .location = "message", .path = "", .message = "must be text" }};
                return error.InvalidMessage;
            }
            switch (try sv.parseJsonLeaky(ReceiveSchema, arena, message.text)) {
                .ok => |value| return value,
                .invalid => |found| {
                    internal.issues = try inject.issuesOf(arena, "message", found);
                    return error.InvalidMessage;
                },
            }
        }

        /// What made `receive` return `error.InvalidMessage`, valid until its next call.
        pub fn issues(self: *const Self) []const Issue {
            return self.internal.issues;
        }

        /// Returns once the message is queued. Waits while the client is slow to read.
        pub fn send(self: *Self, value: Sent) SendError!void {
            const session = self.internal.session;
            if (spec.Send == null) return session.send(value);
            var json = try jsonOf(session.allocator, value);
            defer json.deinit();
            return session.send(.{ .text = json.written() });
        }

        fn jsonOf(allocator: std.mem.Allocator, value: Sent) PublishError!std.Io.Writer.Allocating {
            if (comptime builtin.mode == .debug) try checkConstraints(allocator, value);
            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            sv.stringify(SendSchema, value, .{}, &out.writer) catch return error.OutOfMemory;
            return out;
        }

        fn checkConstraints(allocator: std.mem.Allocator, value: Sent) PublishError!void {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            if (!try inject.matchesSchema(SendSchema, arena.allocator(), value, "a WebSocket message", .{})) return error.SchemaMismatch;
        }

        /// To a topic, until the handler returns.
        pub fn subscribe(self: *Self, name: []const u8) error{OutOfMemory}!Subscription(Self) {
            return .{ .subscriber = try self.internal.inbox.subscribe(&topic_id, name, self.internal.session) };
        }

        fn publish(hub: *topics.Hub, name: []const u8, value: Sent, except: ?*const Session) PublishError!void {
            if (spec.Send == null) {
                try value.validate();
                return hub.publish(&topic_id, name, value, except);
            }
            var json = try jsonOf(hub.allocator, value);
            defer json.deinit();
            return hub.publish(&topic_id, name, .{ .text = json.written() }, except);
        }

        /// `reason` must be UTF-8, and is cut to 123 bytes. `receive` returns null from then on.
        pub fn close(self: *Self, code: frame.CloseCode, reason: []const u8) void {
            self.internal.session.close(code, reason);
        }
    };
}

/// For handlers, middlewares and jobs. Reaches the sockets of this process.
pub fn Topic(comptime Socket: type) type {
    if (of(*Socket) == null) @compileError("Topic takes an azig.WebSocket type, got " ++ @typeName(Socket));
    return struct {
        hub: *topics.Hub,

        const Self = @This();
        pub const TopicSocket = Socket;

        pub fn publish(self: Self, name: []const u8, value: Socket.Sent) Socket.PublishError!void {
            return Socket.publish(self.hub, name, value, null);
        }
    };
}

fn Subscription(comptime Socket: type) type {
    return struct {
        subscriber: *topics.Subscriber,

        const Self = @This();

        /// This socket gets it too.
        pub fn publish(self: Self, value: Socket.Sent) Socket.PublishError!void {
            return Socket.publish(self.subscriber.inbox.hub, self.subscriber.topicName(), value, null);
        }

        pub fn publishToOthers(self: Self, value: Socket.Sent) Socket.PublishError!void {
            return Socket.publish(self.subscriber.inbox.hub, self.subscriber.topicName(), value, self.subscriber.session);
        }

        /// The subscription can't be used afterwards.
        pub fn leave(self: Self) void {
            self.subscriber.leave();
        }
    };
}

pub fn isTopic(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "TopicSocket");
}

pub fn open(comptime W: type, state: *const State) !W {
    // Null for the test client's plain requests.
    const upgrade = state.chain.upgrade orelse return HttpError.UpgradeRequired;
    const spec = W.websocket_spec;
    const protocol = handshake.selectProtocol(state.request, spec.protocols);
    try handshake.accept(state.request, state.response, protocol);
    const session = try upgrade.start(.{
        .response = state.response,
        .config = state.chain.config,
        .max_message_size = spec.max_message_size,
    });
    return .{ .protocol = protocol, .internal = .{ .session = session, .inbox = state.chain.inbox.?, .arena = .init(session.allocator) } };
}

/// Closes `ws`, whose handler returned `result`.
pub fn finish(ws: anytype, result: anyerror!void) anyerror!void {
    defer ws.internal.arena.deinit();
    topics.Subscriber.leaveAll(ws.internal.session);
    result catch |err| {
        const status = ws.internal.session.status();
        const is_over = status.lost or status.close_queued;
        if (is_over and (err == error.ConnectionClosed or err == error.Canceled)) return;
        if (err == error.InvalidMessage) ws.close(.policy_violation, "invalid message") else ws.close(.internal_error, "");
        return err;
    };
    ws.close(.normal, "");
}

pub fn of(comptime T: type) ?type {
    const info = @typeInfo(T);
    if (info != .pointer or @typeInfo(info.pointer.child) != .@"struct") return null;
    return if (@hasDecl(info.pointer.child, "websocket_spec")) info.pointer.child else null;
}
