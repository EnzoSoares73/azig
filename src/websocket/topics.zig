//! Messages to every WebSocket subscribed to a topic, on any event loop of the process.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const frame = @import("frame.zig");
const sync = @import("../io/sync.zig");
const Session = @import("session.zig").Session;

/// One per type of socket.
pub const Id = *const anyopaque;
const id_len = @sizeOf(Id);

pub const Hub = struct {
    allocator: mem.Allocator,
    mutex: Io.Mutex = .init,
    inboxes: std.DoublyLinkedList = .{},
    sequence: u64 = 0,

    pub fn connect(hub: *Hub, inbox: *Inbox) void {
        hub.lock();
        defer hub.unlock();
        hub.inboxes.append(&inbox.node);
    }

    pub fn disconnect(hub: *Hub, inbox: *Inbox) void {
        hub.lock();
        defer hub.unlock();
        hub.inboxes.remove(&inbox.node);
    }

    /// From any thread.
    pub fn publish(hub: *Hub, id: Id, name: []const u8, content: frame.Message, except: ?*const Session) mem.Allocator.Error!void {
        const message = try Message.create(hub.allocator, id, name, content);
        defer message.release();
        message.except = except;

        hub.lock();
        defer hub.unlock();
        var it = hub.inboxes.first;
        while (it) |node| : (it = node.next) try Inbox.of(node).queue.ensureUnusedCapacity(hub.allocator, 1);

        hub.sequence += 1;
        message.sequence = hub.sequence;
        it = hub.inboxes.first;
        while (it) |node| : (it = node.next) {
            const inbox = Inbox.of(node);
            if (!inbox.topics.contains(message.key)) continue;
            const wake = inbox.wake orelse {
                inbox.deliver(message);
                continue;
            };
            message.retain();
            inbox.queue.appendAssumeCapacity(message);
            wake.func(wake.context);
        }
    }

    fn lock(hub: *Hub) void {
        hub.mutex.lockUncancelable(sync.io());
    }

    fn unlock(hub: *Hub) void {
        hub.mutex.unlock(sync.io());
    }
};

/// The subscribers of one event loop. Its loop can read `topics` without the lock, as nothing else
/// changes them.
pub const Inbox = struct {
    hub: *Hub,
    /// Makes the loop call `drain`. Null delivers from the publishing thread.
    wake: ?Session.Hook = null,
    topics: std.StringHashMapUnmanaged(std.DoublyLinkedList) = .empty,
    queue: std.ArrayList(*Message) = .empty,
    node: std.DoublyLinkedList.Node = .{},

    pub fn deinit(self: *Inbox) void {
        std.debug.assert(self.topics.count() == 0);
        for (self.queue.items) |message| message.release();
        self.queue.deinit(self.hub.allocator);
        self.topics.deinit(self.hub.allocator);
        self.* = undefined;
    }

    pub fn subscribe(self: *Inbox, id: Id, name: []const u8, session: *Session) mem.Allocator.Error!*Subscriber {
        const allocator = self.hub.allocator;
        const subscriber = try allocator.create(Subscriber);
        errdefer allocator.destroy(subscriber);
        const key = try mem.concat(allocator, u8, &.{ mem.asBytes(&id), name });
        errdefer allocator.free(key);

        self.hub.lock();
        defer self.hub.unlock();
        const entry = try self.topics.getOrPut(allocator, key);
        if (entry.found_existing) allocator.free(key) else entry.value_ptr.* = .{};
        subscriber.* = .{ .inbox = self, .session = session, .key = entry.key_ptr.*, .since = self.hub.sequence };
        entry.value_ptr.append(&subscriber.node);
        session.subscribers.append(&subscriber.session_node);
        return subscriber;
    }

    pub fn drain(self: *Inbox) void {
        self.hub.lock();
        var messages = self.queue;
        self.queue = .empty;
        self.hub.unlock();

        defer messages.deinit(self.hub.allocator);
        for (messages.items) |message| {
            self.deliver(message);
            message.release();
        }
    }

    fn deliver(self: *Inbox, message: *const Message) void {
        const subscribers = self.topics.get(message.key) orelse return;
        var it = subscribers.first;
        while (it) |node| : (it = node.next) {
            const subscriber: *Subscriber = @fieldParentPtr("node", node);
            if (message.sequence <= subscriber.since or subscriber.session == message.except) continue;
            subscriber.session.push(message.frame);
        }
    }

    fn of(node: *std.DoublyLinkedList.Node) *Inbox {
        return @fieldParentPtr("node", node);
    }
};

pub const Subscriber = struct {
    inbox: *Inbox,
    session: *Session,
    /// Owned by `inbox.topics`.
    key: []const u8,
    since: u64,
    node: std.DoublyLinkedList.Node = .{},
    session_node: std.DoublyLinkedList.Node = .{},

    pub fn topicName(self: *const Subscriber) []const u8 {
        return self.key[id_len..];
    }

    pub fn leaveAll(session: *Session) void {
        while (session.subscribers.first) |node| {
            const self: *Subscriber = @fieldParentPtr("session_node", node);
            self.leave();
        }
    }

    pub fn leave(self: *Subscriber) void {
        self.session.subscribers.remove(&self.session_node);
        const inbox = self.inbox;
        const allocator = inbox.hub.allocator;
        {
            inbox.hub.lock();
            defer inbox.hub.unlock();
            const entry = inbox.topics.getEntry(self.key).?;
            entry.value_ptr.remove(&self.node);
            if (entry.value_ptr.first == null) {
                inbox.topics.removeByPtr(entry.key_ptr);
                allocator.free(self.key);
            }
        }
        allocator.destroy(self);
    }
};

const Message = struct {
    allocator: mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    sequence: u64 = 0,
    except: ?*const Session = null,
    bytes: []const u8,
    key: []const u8,
    frame: []const u8,

    fn create(allocator: mem.Allocator, id: Id, name: []const u8, content: frame.Message) mem.Allocator.Error!*Message {
        var buffer: [frame.max_server_header_len]u8 = undefined;
        const data = content.bytes();
        const header = frame.encodeHeader(&buffer, content.opcode(), data.len);
        const bytes = try mem.concat(allocator, u8, &.{ mem.asBytes(&id), name, header, data });
        errdefer allocator.free(bytes);
        const self = try allocator.create(Message);
        const key_len = id_len + name.len;
        self.* = .{ .allocator = allocator, .bytes = bytes, .key = bytes[0..key_len], .frame = bytes[key_len..] };
        return self;
    }

    fn retain(self: *Message) void {
        _ = self.references.fetchAdd(1, .monotonic);
    }

    fn release(self: *Message) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        self.allocator.free(self.bytes);
        self.allocator.destroy(self);
    }
};

const testing = std.testing;

const TestLoop = struct {
    inbox: Inbox,
    wakes: usize = 0,

    fn connect(self: *TestLoop, hub: *Hub) void {
        self.* = .{ .inbox = .{ .hub = hub, .wake = .{ .context = self, .func = wake } } };
        hub.connect(&self.inbox);
    }

    fn wake(context: *anyopaque) void {
        const self: *TestLoop = @ptrCast(@alignCast(context));
        self.wakes += 1;
    }
};

fn testSession() Session {
    return .init(testing.io, testing.allocator, .{ .max_message_size = 16, .max_backlog = 8 }, null);
}

fn expectOutput(expected: []const u8, session: *Session) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    session.takeOutput(&out);
    try testing.expectEqualSlices(u8, expected, out.items);
}

test "a message reaches the topic's subscribers, waking only their loops" {
    const a_id: u8 = 0;
    var b_id: u8 = 0;
    var hub: Hub = .{ .allocator = testing.allocator };
    var loops: [3]TestLoop = undefined;
    for (&loops) |*loop| loop.connect(&hub);
    defer for (&loops) |*loop| loop.inbox.deinit();
    var sessions: [4]Session = undefined;
    for (&sessions) |*session| session.* = testSession();
    defer for (&sessions) |*session| session.deinit();

    const subscribers = [_]*Subscriber{
        try loops[0].inbox.subscribe(&a_id, "x", &sessions[0]),
        try loops[0].inbox.subscribe(&a_id, "x", &sessions[1]),
        try loops[1].inbox.subscribe(&a_id, "x", &sessions[2]),
        try loops[2].inbox.subscribe(&b_id, "x", &sessions[3]),
    };
    try testing.expectEqualStrings("x", subscribers[0].topicName());

    try hub.publish(&a_id, "x", .{ .text = "1" }, null);
    try hub.publish(&a_id, "x", .{ .binary = "2" }, &sessions[1]);
    try hub.publish(&a_id, "y", .{ .text = "3" }, null);
    try testing.expectEqual(2, loops[0].wakes);
    try testing.expectEqual(0, loops[2].wakes);
    for (&loops) |*loop| loop.inbox.drain();
    try expectOutput("\x81\x011\x82\x012", &sessions[0]);
    try expectOutput("\x81\x011", &sessions[1]);
    try expectOutput("\x81\x011\x82\x012", &sessions[2]);
    try expectOutput("", &sessions[3]);

    for (subscribers) |subscriber| subscriber.leave();
    for (&loops) |*loop| hub.disconnect(&loop.inbox);
}

test "only messages published while subscribed are delivered" {
    const id: u8 = 0;
    var hub: Hub = .{ .allocator = testing.allocator };
    var loop: TestLoop = undefined;
    loop.connect(&hub);
    defer loop.inbox.deinit();
    defer hub.disconnect(&loop.inbox);
    var sessions: [2]Session = .{ testSession(), testSession() };
    defer for (&sessions) |*session| session.deinit();

    const early = try loop.inbox.subscribe(&id, "x", &sessions[0]);
    try hub.publish(&id, "x", .{ .text = "1" }, null);
    const late = try loop.inbox.subscribe(&id, "x", &sessions[1]);
    try hub.publish(&id, "x", .{ .text = "2" }, null);
    early.leave();
    loop.inbox.drain();
    try expectOutput("", &sessions[0]);
    try expectOutput("\x81\x012", &sessions[1]);

    // Left in the queue for `deinit`.
    try hub.publish(&id, "x", .{ .text = "3" }, null);
    late.leave();
}

test "subscribing and publishing survive running out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: mem.Allocator) !void {
            const id: u8 = 0;
            var hub: Hub = .{ .allocator = allocator };
            var loop: TestLoop = undefined;
            loop.connect(&hub);
            defer loop.inbox.deinit();
            defer hub.disconnect(&loop.inbox);
            var session = testSession();
            defer session.deinit();
            const subscriber = try loop.inbox.subscribe(&id, "x", &session);
            defer subscriber.leave();
            try hub.publish(&id, "x", .{ .text = "1" }, null);
        }
    }.run, .{});
}
