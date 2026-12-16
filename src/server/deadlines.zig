//! The timeouts of one event loop, all driven by a single libuv timer.

const std = @import("std");
const uv = @import("uv");
const util = @import("../util.zig");
const List = std.DoublyLinkedList;

pub const Kind = enum {
    /// Nothing received while reading.
    idle,
    /// A handler taking too long.
    handler,
    /// A rejected client that keeps sending.
    linger,
};

/// Embedded in what times out, which must not move or be freed while it is armed.
pub const Deadline = struct {
    /// Null while disarmed.
    kind: ?Kind = null,
    /// Loop time (uv_now) of expiry; valid while armed.
    at: u64 = 0,
    node: List.Node = .{},

    fn of(node: *List.Node) *Deadline {
        return @fieldParentPtr("node", node);
    }
};

/// One sorted list per kind. Re-arming moves a deadline to the tail, which is O(1) without libuv
/// (except past deadlines of the same kind armed for longer), and the timer only tracks the
/// earliest head. Overdue deadlines expire by kind, then by time.
pub const Deadlines = struct {
    timer: uv.uv_timer_t,
    /// Loop time `timer` is due, null if stopped. May precede every deadline (its own was
    /// disarmed); it then just reschedules.
    due: ?u64,
    lists: std.EnumArray(Kind, List),
    /// Called once the deadline is disarmed, so it may arm it again or free its owner.
    on_expired: *const fn (*Deadline, Kind) void,

    /// The timer never keeps the loop alive by itself: it is stopped while nothing is armed.
    /// `self` must not move until the loop is closed.
    pub fn init(self: *Deadlines, loop: *uv.uv_loop_t, on_expired: *const fn (*Deadline, Kind) void) error{LoopInitFailed}!void {
        self.* = .{ .timer = undefined, .due = null, .lists = .initFill(.{}), .on_expired = on_expired };
        try util.uvCheck(uv.uv_timer_init(loop, &self.timer), "initialize the deadline timer", error.LoopInitFailed);
        self.timer.data = self;
    }

    /// Sets the deadline to now + `duration` (milliseconds), replacing any previous one. Hot path
    /// (every read): libuv is called only when the timer is idle or due later.
    pub fn arm(self: *Deadlines, deadline: *Deadline, kind: Kind, duration: u64) void {
        self.disarm(deadline);

        const now = uv.uv_now(self.timer.loop);
        deadline.at = now + duration;
        deadline.kind = kind;
        // Keeps the list sorted. uv_now never goes back, so only a deadline armed for less than
        // an earlier one of its kind can make this look past the tail.
        const list = self.lists.getPtr(kind);
        var previous = list.last;
        while (previous) |node| : (previous = node.prev) {
            if (Deadline.of(node).at <= deadline.at) break;
        }
        if (previous) |node| list.insertAfter(node, &deadline.node) else list.prepend(&deadline.node);

        if (self.due == null or deadline.at < self.due.?) self.schedule(now, deadline.at);
    }

    pub fn disarm(self: *Deadlines, deadline: *Deadline) void {
        const kind = deadline.kind orelse return;
        self.lists.getPtr(kind).remove(&deadline.node);
        deadline.kind = null;
        deadline.node = .{};

        // Don't let a timer with nothing to do keep the loop alive (e.g. during shutdown).
        if (self.due != null and self.earliest() == null) self.stopTimer();
    }

    fn earliest(self: *const Deadlines) ?u64 {
        var at: ?u64 = null;
        for (self.lists.values) |list| {
            const head = Deadline.of(list.first orelse continue).at;
            if (at == null or head < at.?) at = head;
        }
        return at;
    }

    fn schedule(self: *Deadlines, now: u64, due: u64) void {
        self.due = due;
        _ = uv.uv_timer_start(&self.timer, onTimer, due -| now, 0);
    }

    fn stopTimer(self: *Deadlines) void {
        _ = uv.uv_timer_stop(&self.timer);
        self.due = null;
    }

    fn onTimer(timer: [*c]uv.uv_timer_t) callconv(.c) void {
        const self: *Deadlines = @ptrCast(@alignCast(timer.*.data));
        self.due = null;
        const now = uv.uv_now(timer.*.loop);

        for (std.enums.values(Kind)) |kind| self.expire(kind, now);

        // `on_expired` may have armed deadlines, never earlier than the remaining heads.
        if (self.earliest()) |due| {
            if (self.due != due) self.schedule(now, due);
        } else if (self.due != null) self.stopTimer();
    }

    fn expire(self: *Deadlines, kind: Kind, now: u64) void {
        while (self.lists.getPtr(kind).first) |node| {
            const deadline = Deadline.of(node);
            if (deadline.at > now) break;
            self.disarm(deadline);
            self.on_expired(deadline, kind);
        }
    }
};

const testing = std.testing;

const Probe = struct {
    deadline: Deadline = .{},
    id: u8,
    /// Armed again for this long when it expires.
    again: ?u64 = null,

    var deadlines: Deadlines = undefined;
    var log: [8]u8 = undefined;
    var len: usize = 0;

    fn onExpired(deadline: *Deadline, kind: Kind) void {
        const probe: *Probe = @fieldParentPtr("deadline", deadline);
        log[len] = probe.id;
        len += 1;
        if (probe.again) |duration| {
            probe.again = null;
            deadlines.arm(deadline, kind, duration);
        }
    }
};

fn initProbes(loop: *uv.uv_loop_t) !void {
    Probe.len = 0;
    try util.initLoop(loop);
    try Probe.deadlines.init(loop, Probe.onExpired);
}

test "deadlines of a kind expire in order, whatever order they were armed in" {
    var loop: uv.uv_loop_t = undefined;
    try initProbes(&loop);
    defer util.closeLoop(&loop);

    var a: Probe = .{ .id = 'a' };
    var b: Probe = .{ .id = 'b' };
    var c: Probe = .{ .id = 'c', .again = 90 };
    var d: Probe = .{ .id = 'd' };
    Probe.deadlines.arm(&d.deadline, .idle, 1);
    Probe.deadlines.arm(&a.deadline, .handler, 80);
    Probe.deadlines.arm(&b.deadline, .handler, 40);
    Probe.deadlines.arm(&c.deadline, .handler, 1);
    Probe.deadlines.arm(&d.deadline, .handler, 60);
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);

    try testing.expectEqualStrings("cbdac", Probe.log[0..Probe.len]);
    try testing.expectEqual(null, Probe.deadlines.due);
}

test "the timer stops with the last deadline, and survives the one it was set for" {
    var loop: uv.uv_loop_t = undefined;
    try initProbes(&loop);
    defer util.closeLoop(&loop);

    var a: Probe = .{ .id = 'a' };
    var b: Probe = .{ .id = 'b' };
    Probe.deadlines.arm(&a.deadline, .idle, 60_000);
    Probe.deadlines.disarm(&a.deadline);
    Probe.deadlines.disarm(&a.deadline);
    try testing.expectEqual(null, Probe.deadlines.due);
    // Returns right away: nothing is armed.
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);

    Probe.deadlines.arm(&a.deadline, .idle, 5);
    Probe.deadlines.arm(&b.deadline, .linger, 30);
    Probe.deadlines.disarm(&a.deadline);
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
    try testing.expectEqualStrings("b", Probe.log[0..Probe.len]);
}
