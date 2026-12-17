//! The timeouts of one event loop, driven by a single libuv timer.

const std = @import("std");
const uv = @import("uv");
const util = @import("../util.zig");
const List = std.DoublyLinkedList;

pub const Kind = enum {
    idle,
    handler,
    linger,
    ping,
    send,
};

/// Must not move or be freed while armed.
pub const Deadline = struct {
    kind: ?Kind = null,
    /// Loop time (uv_now).
    at: u64 = 0,
    node: List.Node = .{},

    fn of(node: *List.Node) *Deadline {
        return @fieldParentPtr("node", node);
    }
};

/// One sorted list per kind, so re-arming is usually an O(1) move to the tail.
pub const Deadlines = struct {
    timer: uv.uv_timer_t,
    /// null if stopped. May precede every deadline; it then just reschedules.
    due: ?u64,
    lists: std.EnumArray(Kind, List),
    /// Called once the deadline is disarmed, so it may arm it again or free its owner.
    on_expired: *const fn (*Deadline, Kind) void,

    /// `self` must not move until the loop is closed.
    pub fn init(self: *Deadlines, loop: *uv.uv_loop_t, on_expired: *const fn (*Deadline, Kind) void) error{LoopInitFailed}!void {
        self.* = .{ .timer = undefined, .due = null, .lists = .initFill(.{}), .on_expired = on_expired };
        try util.uvCheck(uv.uv_timer_init(loop, &self.timer), "initialize the deadline timer", error.LoopInitFailed);
        self.timer.data = self;
    }

    /// `duration` is in milliseconds. Hot path: avoids calling libuv when possible.
    pub fn arm(self: *Deadlines, deadline: *Deadline, kind: Kind, duration: u64) void {
        self.disarm(deadline);

        const now = uv.uv_now(self.timer.loop);
        deadline.at = now + duration;
        deadline.kind = kind;
        // Only a deadline armed for less than an earlier one looks past the tail.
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

        // Don't let an idle timer keep the loop alive.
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
