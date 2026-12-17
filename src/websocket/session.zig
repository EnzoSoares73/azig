//! One open WebSocket, between its handler and whatever moves its bytes.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const frame = @import("frame.zig");
const http_response = @import("../http/response.zig");
const Message = frame.Message;
const ResolvedRouteConfig = @import("../routing/router.zig").ResolvedRouteConfig;

/// Each way. Past it, senders wait and the client is not read.
const max_queued: usize = 64 * 1024;

/// How an endpoint takes its connection over from HTTP.
pub const Upgrade = struct {
    context: *anyopaque,
    startFn: *const fn (context: *anyopaque, args: Start) anyerror!*Session,
    started: bool = false,

    pub const Start = struct {
        /// The 101 to send.
        response: *http_response.Response,
        config: *const ResolvedRouteConfig,
        max_message_size: usize,
    };

    pub fn start(self: *Upgrade, args: Start) !*Session {
        const session = try self.startFn(self.context, args);
        self.started = true;
        return session;
    }
};

pub const Session = struct {
    io: Io,
    allocator: mem.Allocator,
    /// Called after the handler has changed the session, outside its lock.
    hook: ?Hook,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,

    decoder: frame.Decoder,
    max_backlog: usize,
    inbox: std.Deque(Message) = .empty,
    inbox_size: usize = 0,
    /// Last returned by `receive`.
    current: ?Message = null,
    input: enum { open, closed, failed } = .open,

    output: std.ArrayList(u8) = .empty,
    close_queued: bool = false,
    peer_closed: bool = false,
    lost: bool = false,

    /// Only for the handler.
    subscribers: std.DoublyLinkedList = .{},

    pub const Hook = struct {
        context: *anyopaque,
        func: *const fn (context: *anyopaque) void,
    };

    pub const Limits = struct {
        max_message_size: usize,
        max_backlog: usize,
    };

    pub const ReceiveError = error{ConnectionClosed} || Io.Cancelable;
    pub const SendError = error{ ConnectionClosed, InvalidUtf8 } || mem.Allocator.Error || Io.Cancelable;

    pub fn init(io: Io, allocator: mem.Allocator, limits: Limits, hook: ?Hook) Session {
        return .{ .io = io, .allocator = allocator, .hook = hook, .decoder = .init(allocator, limits.max_message_size), .max_backlog = limits.max_backlog };
    }

    pub fn deinit(self: *Session) void {
        self.clearInbox();
        self.inbox.deinit(self.allocator);
        if (self.current) |message| self.allocator.free(message.bytes());
        self.decoder.deinit();
        self.output.deinit(self.allocator);
        self.* = undefined;
    }

    /// Valid until the next call. Null once the connection was closed properly.
    pub fn receive(self: *Session) ReceiveError!?Message {
        const message = try self.nextMessage();
        self.callHook();
        return message;
    }

    fn nextMessage(self: *Session) ReceiveError!?Message {
        self.lock();
        defer self.unlock();
        if (self.current) |message| self.allocator.free(message.bytes());
        self.current = null;
        while (true) {
            if (self.inbox.popFront()) |message| {
                self.inbox_size -= costOf(message);
                self.current = message;
                return message;
            }
            switch (self.input) {
                .open => try self.changed.wait(self.io, &self.mutex),
                .closed => return null,
                .failed => return error.ConnectionClosed,
            }
        }
    }

    pub fn send(self: *Session, message: Message) SendError!void {
        try message.validate();
        {
            self.lock();
            defer self.unlock();
            while (!self.isEnding() and self.output.items.len >= max_queued) try self.changed.wait(self.io, &self.mutex);
            if (self.isEnding()) return error.ConnectionClosed;
            try self.appendFrame(message.opcode(), message.bytes());
            self.changed.broadcast(self.io);
        }
        self.callHook();
    }

    /// Queues a whole frame, without waiting for a slow client.
    pub fn push(self: *Session, bytes: []const u8) void {
        {
            self.lock();
            defer self.unlock();
            if (self.isEnding()) return;
            if (self.output.items.len >= self.max_backlog) {
                self.fail(.try_again_later, "too slow");
            } else {
                self.output.appendSlice(self.allocator, bytes) catch self.drop();
            }
            self.changed.broadcast(self.io);
        }
        self.callHook();
    }

    /// Does nothing if the connection is already closing.
    pub fn close(self: *Session, code: frame.CloseCode, reason: []const u8) void {
        {
            self.lock();
            defer self.unlock();
            if (self.isEnding()) return;
            self.clearInbox();
            self.input = .closed;
            self.queueClose(code, reason);
        }
        self.callHook();
    }

    pub fn feed(self: *Session, bytes: []const u8) void {
        self.lock();
        defer self.unlock();
        self.decode(bytes) catch |err| self.fail(frame.closeCodeOf(err), "");
        self.changed.broadcast(self.io);
    }

    fn decode(self: *Session, bytes: []const u8) frame.Error!void {
        var rest = bytes;
        while (!self.lost and !self.peer_closed and self.input != .failed) {
            switch (try self.decoder.next(&rest) orelse return) {
                .message => |decoded| if (!self.close_queued) {
                    const message: Message = .of(decoded, try self.allocator.dupe(u8, decoded.bytes()));
                    errdefer self.allocator.free(message.bytes());
                    try self.inbox.pushBack(self.allocator, message);
                    self.inbox_size += costOf(message);
                },
                .ping => |data| if (!self.close_queued and self.output.items.len < max_queued) try self.appendFrame(.pong, data),
                .pong => {},
                .close => |close_frame| {
                    self.peer_closed = true;
                    self.input = .closed;
                    if (!self.close_queued) self.queueClose(close_frame.code, "");
                },
            }
        }
    }

    pub fn ping(self: *Session) void {
        self.lock();
        defer self.unlock();
        if (!self.isEnding()) self.appendFrame(.ping, "") catch self.drop();
    }

    /// For a connection that is gone.
    pub fn lose(self: *Session) void {
        self.lock();
        defer self.unlock();
        self.drop();
    }

    /// Swaps what is to be written into `out`, which must be empty.
    pub fn takeOutput(self: *Session, out: *std.ArrayList(u8)) void {
        std.debug.assert(out.items.len == 0);
        self.lock();
        defer self.unlock();
        mem.swap(std.ArrayList(u8), &self.output, out);
        self.changed.broadcast(self.io);
    }

    pub fn waitForOutput(self: *Session, timeout: Io.Timeout) Io.Condition.WaitTimeoutError!void {
        self.lock();
        defer self.unlock();
        while (self.output.items.len == 0 and !self.lost) try self.changed.waitTimeout(self.io, &self.mutex, timeout);
    }

    pub const Status = struct {
        lost: bool,
        /// Both sides sent their close frame, or will once the output is written.
        closed: bool,
        close_queued: bool,
        failed: bool,
        has_output: bool,
        is_full: bool,
    };

    pub fn status(self: *Session) Status {
        self.lock();
        defer self.unlock();
        return .{
            .lost = self.lost,
            .closed = self.close_queued and self.peer_closed,
            .close_queued = self.close_queued,
            .failed = self.input == .failed,
            .has_output = self.output.items.len > 0,
            .is_full = !self.close_queued and self.inbox_size >= max_queued,
        };
    }

    fn callHook(self: *Session) void {
        if (self.hook) |hook| hook.func(hook.context);
    }

    fn isEnding(self: *const Session) bool {
        return self.close_queued or self.lost;
    }

    fn drop(self: *Session) void {
        self.lost = true;
        if (self.input == .open) self.input = .failed;
        self.output.clearRetainingCapacity();
        self.changed.broadcast(self.io);
    }

    fn fail(self: *Session, code: frame.CloseCode, reason: []const u8) void {
        self.input = .failed;
        self.decoder.message.clearAndFree(self.allocator);
        if (!self.close_queued) self.queueClose(code, reason);
    }

    fn queueClose(self: *Session, code: ?frame.CloseCode, reason: []const u8) void {
        var buffer: [frame.max_control_len]u8 = undefined;
        self.close_queued = true;
        self.appendFrame(.close, if (code) |c| frame.encodeClose(&buffer, c, reason) else "") catch self.drop();
        self.changed.broadcast(self.io);
    }

    fn appendFrame(self: *Session, opcode: frame.Opcode, payload: []const u8) mem.Allocator.Error!void {
        var buffer: [frame.max_server_header_len]u8 = undefined;
        const header = frame.encodeHeader(&buffer, opcode, payload.len);
        try self.output.ensureUnusedCapacity(self.allocator, header.len + payload.len);
        self.output.appendSliceAssumeCapacity(header);
        self.output.appendSliceAssumeCapacity(payload);
    }

    fn clearInbox(self: *Session) void {
        while (self.inbox.popFront()) |message| self.allocator.free(message.bytes());
        self.inbox_size = 0;
    }

    fn costOf(message: Message) usize {
        return message.bytes().len + @sizeOf(Message);
    }

    fn lock(self: *Session) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Session) void {
        self.mutex.unlock(self.io);
    }
};

const testing = std.testing;

fn testSession(max_message_size: usize) Session {
    return .init(testing.io, testing.allocator, .{ .max_message_size = max_message_size, .max_backlog = 8 }, null);
}

fn expectOutput(expected: []const u8, session: *Session) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    session.takeOutput(&out);
    try testing.expectEqualSlices(u8, expected, out.items);
}

test "messages are received in order, and null follows a proper close" {
    var session = testSession(16);
    defer session.deinit();
    session.feed("\x81\x81\x00\x00\x00\x00a\x89\x81\x00\x00\x00\x00p\x82\x81\x00\x00\x00\x00b\x88\x82\x00\x00\x00\x00\x03\xe8");
    session.feed("ignored");

    try testing.expectEqualDeep(Message{ .text = "a" }, (try session.receive()).?);
    try testing.expectEqualDeep(Message{ .binary = "b" }, (try session.receive()).?);
    try testing.expectEqual(null, try session.receive());
    try testing.expectError(error.ConnectionClosed, session.send(.{ .text = "late" }));
    try expectOutput("\x8a\x01p\x88\x02\x03\xe8", &session);
    try testing.expect(session.status().closed);
}

test "a protocol error closes with its code, after the messages before it" {
    var session = testSession(4);
    defer session.deinit();
    session.feed("\x81\x81\x00\x00\x00\x00a\x81\x85\x00\x00\x00\x00");
    try testing.expectEqualStrings("a", (try session.receive()).?.bytes());
    try testing.expectError(error.ConnectionClosed, session.receive());
    try expectOutput("\x88\x02\x03\xf1", &session);
    try testing.expect(!session.status().closed);
}

test "closing first drops what was not received and waits for the client's close" {
    var session = testSession(16);
    defer session.deinit();
    session.feed("\x81\x81\x00\x00\x00\x00a");
    session.close(.normal, "bye");
    session.close(.internal_error, "");
    try testing.expectEqual(null, try session.receive());
    try expectOutput("\x88\x05\x03\xe8bye", &session);
    session.feed("\x81\x81\x00\x00\x00\x00b");
    try testing.expect(!session.status().closed);
    session.feed("\x88\x80\x00\x00\x00\x00");
    try testing.expect(session.status().closed);
    try expectOutput("", &session);
}

test "a lost connection ends receive and send with an error" {
    var session = testSession(16);
    defer session.deinit();
    session.feed("\x81\x81\x00\x00\x00\x00a");
    session.lose();
    try testing.expectEqualStrings("a", (try session.receive()).?.bytes());
    try testing.expectError(error.ConnectionClosed, session.receive());
    try testing.expectError(error.ConnectionClosed, session.send(.{ .binary = "x" }));
}

test "queues are bounded" {
    var session = testSession(16);
    defer session.deinit();
    const ping = "\x89\x80\x00\x00\x00\x00";
    for (0..max_queued) |_| session.feed(ping);
    try testing.expect(session.output.items.len <= max_queued + 1);

    try testing.expect(!session.status().is_full);
    for (0..max_queued / @sizeOf(Message) + 1) |_| session.feed("\x82\x80\x00\x00\x00\x00");
    try testing.expect(session.status().is_full);
    for (0..2) |_| _ = try session.receive();
    try testing.expect(!session.status().is_full);
}

test "a client too far behind on pushed frames is disconnected" {
    var session = testSession(16);
    defer session.deinit();
    for (0..5) |_| session.push("\x81\x02hi");
    try testing.expectError(error.ConnectionClosed, session.receive());
    try expectOutput("\x81\x02hi\x81\x02hi\x88\x0a\x03\xf5too slow", &session);
}

test "text that is not UTF-8 is not sent" {
    var session = testSession(16);
    defer session.deinit();
    try testing.expectError(error.InvalidUtf8, session.send(.{ .text = "\xff" }));
    try session.send(.{ .binary = "\xff" });
    try expectOutput("\x82\x01\xff", &session);
}
