//! Runs jobs at fixed intervals on one event loop, each run as a task of the loop's Io.

const std = @import("std");
const uv = @import("uv");
const Io = std.Io;
const util = @import("../util.zig");
const libuv = @import("../io/libuv.zig");
const Libuv = libuv.Libuv;
const Task = libuv.Task;
const logger = std.log.scoped(.jobs);

pub const Job = struct {
    name: []const u8,
    /// Milliseconds between the starts of two runs; the first starts one interval in.
    interval: u64,
    run: *const fn (io: Io, arg: ?*anyopaque) anyerror!void,
    arg: ?*anyopaque = null,
    /// What `on_stall` reports for the job's tasks.
    owner: ?*anyopaque = null,

    scheduler: *Scheduler = undefined,
    /// Loop time (uv_now) of the next run.
    due: u64 = 0,
    task: ?Task = null,
};

/// Never keeps the loop alive: once nothing else does, the loop ends with the jobs not due yet.
/// A run still going when its next one is due delays it: runs of a job never overlap, and the
/// runs it overran are skipped, not caught up.
pub const Scheduler = struct {
    lio: *Libuv,
    jobs: []Job,
    timer: uv.uv_timer_t,
    stopped: bool,

    /// `jobs` must outlive the scheduler. Must be called on the loop thread.
    pub fn start(s: *Scheduler, loop: *uv.uv_loop_t, lio: *Libuv, jobs: []Job) error{TimerInitFailed}!void {
        s.* = .{ .lio = lio, .jobs = jobs, .timer = undefined, .stopped = jobs.len == 0 };
        if (s.stopped) return;

        try util.uvCheck(uv.uv_timer_init(loop, &s.timer), "initialize the job timer", error.TimerInitFailed);
        s.timer.data = s;
        uv.uv_unref(@ptrCast(&s.timer));

        const now = uv.uv_now(loop);
        for (jobs) |*job| {
            std.debug.assert(job.interval > 0);
            job.scheduler = s;
            job.due = now + job.interval;
            job.task = null;
        }
        s.arm(now);
    }

    /// Runs no more jobs and cancels the running ones; the loop ends once they have returned.
    /// Must be called on the loop thread.
    pub fn stop(s: *Scheduler) void {
        if (s.stopped) return;
        s.stopped = true;
        util.closeIfOpen(@ptrCast(&s.timer), null);
        for (s.jobs) |*job| {
            if (job.task) |task| s.lio.cancelTask(task);
        }
    }

    pub fn running(s: *const Scheduler) usize {
        var count: usize = 0;
        for (s.jobs) |job| count += @intFromBool(job.task != null);
        return count;
    }

    /// Wakes up for the earliest job that isn't running; a running one is rescheduled when it
    /// finishes.
    fn arm(s: *Scheduler, now: u64) void {
        var due: ?u64 = null;
        for (s.jobs) |job| {
            if (job.task == null and (due == null or job.due < due.?)) due = job.due;
        }
        if (due) |d| {
            _ = uv.uv_timer_start(&s.timer, onTimer, d -| now, 0);
        } else {
            _ = uv.uv_timer_stop(&s.timer);
        }
    }

    fn onTimer(handle: [*c]uv.uv_timer_t) callconv(.c) void {
        const s: *Scheduler = @ptrCast(@alignCast(handle.*.data));
        const now = uv.uv_now(handle.*.loop);
        for (s.jobs) |*job| {
            if (job.task != null or job.due > now) continue;
            // A late wake-up (a busy loop, a coarse timer) passes over slots silently: the stall
            // check reports busy loops.
            _ = advance(job, now);
            job.task = s.lio.spawnDetached(runJob, finishJob, job, job.owner) catch {
                logger.err("Failed to start job '{s}': out of memory", .{job.name});
                continue;
            };
        }
        s.arm(now);
    }

    fn runJob(arg: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(arg));
        const s = job.scheduler;
        job.run(s.lio.io(), job.arg) catch |err| {
            if (err == error.Canceled and s.stopped) return;
            logger.warn("Job '{s}' failed: {t}", .{ job.name, err });
        };
    }

    fn finishJob(arg: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(arg));
        const s = job.scheduler;
        job.task = null;
        if (s.stopped) return;
        const now = uv.uv_now(s.lio.loop);
        const skipped = advance(job, now);
        if (skipped > 0) logger.warn("Job '{s}' ran longer than its interval: {d} run(s) skipped", .{ job.name, skipped });
        s.arm(now);
    }

    /// Moves `job.due` to its first slot after `now`. Returns how many slots that passes over.
    fn advance(job: *Job, now: u64) u64 {
        if (job.due > now) return 0;
        const passed = (now - job.due) / job.interval + 1;
        job.due += passed * job.interval;
        return passed;
    }
};

const testing = std.testing;

/// Runs `jobs` on a fresh loop until `stop_after_ms`, then stops the scheduler and drains the
/// loop.
fn runJobs(jobs: []Job, stop_after_ms: u64) !void {
    var loop: uv.uv_loop_t = undefined;
    try util.initLoop(&loop);
    defer util.closeLoop(&loop);

    var lio: Libuv = undefined;
    try lio.init(testing.allocator, &loop, .{ .stack_size = 256 * 1024 });
    defer lio.deinit();

    var scheduler: Scheduler = undefined;
    try scheduler.start(&loop, &lio, jobs);

    var stopper: uv.uv_timer_t = undefined;
    _ = uv.uv_timer_init(&loop, &stopper);
    stopper.data = &scheduler;
    _ = uv.uv_timer_start(&stopper, struct {
        fn cb(handle: [*c]uv.uv_timer_t) callconv(.c) void {
            const sched: *Scheduler = @ptrCast(@alignCast(handle.*.data));
            sched.stop();
            uv.uv_close(@ptrCast(handle), null);
        }
    }.cb, stop_after_ms, 0);

    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
    try testing.expectEqual(@as(usize, 0), scheduler.running());
}

const Counter = struct {
    runs: usize = 0,
    canceled: bool = false,

    fn count(_: Io, arg: ?*anyopaque) anyerror!void {
        const c: *Counter = @ptrCast(@alignCast(arg.?));
        c.runs += 1;
    }

    fn countSlowly(io: Io, arg: ?*anyopaque) anyerror!void {
        const c: *Counter = @ptrCast(@alignCast(arg.?));
        c.runs += 1;
        Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(10_000) }, io) catch |err| {
            c.canceled = true;
            return err;
        };
    }

    fn fail(_: Io, arg: ?*anyopaque) anyerror!void {
        const c: *Counter = @ptrCast(@alignCast(arg.?));
        c.runs += 1;
        return error.Boom;
    }
};

test "jobs run every interval, each on its own schedule" {
    var fast: Counter = .{};
    var slow: Counter = .{};
    var jobs = [_]Job{
        .{ .name = "fast", .interval = 10, .run = Counter.count, .arg = &fast },
        .{ .name = "slow", .interval = 40, .run = Counter.count, .arg = &slow },
    };
    try runJobs(&jobs, 105);
    try testing.expect(fast.runs >= 2 and fast.runs <= 10);
    try testing.expect(slow.runs >= 1 and slow.runs <= 2);
}

test "a failing job keeps its schedule" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var counter: Counter = .{};
    var jobs = [_]Job{.{ .name = "failing", .interval = 10, .run = Counter.fail, .arg = &counter }};
    try runJobs(&jobs, 55);
    try testing.expect(counter.runs >= 3);
}

test "runs of a job never overlap, and stop cancels the running one" {
    var counter: Counter = .{};
    var jobs = [_]Job{.{ .name = "slow", .interval = 10, .run = Counter.countSlowly, .arg = &counter }};
    // The first run is still sleeping when the stop comes.
    try runJobs(&jobs, 60);
    try testing.expectEqual(@as(usize, 1), counter.runs);
    try testing.expect(counter.canceled);
}

test "the scheduler doesn't keep the loop alive" {
    var loop: uv.uv_loop_t = undefined;
    try util.initLoop(&loop);
    defer util.closeLoop(&loop);

    var lio: Libuv = undefined;
    try lio.init(testing.allocator, &loop, .{ .stack_size = 256 * 1024 });
    defer lio.deinit();

    var counter: Counter = .{};
    var jobs = [_]Job{.{ .name = "never", .interval = 60_000, .run = Counter.count, .arg = &counter }};
    var scheduler: Scheduler = undefined;
    try scheduler.start(&loop, &lio, &jobs);
    defer scheduler.stop();

    // Returns right away: nothing but the scheduler's timer is active.
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
    try testing.expectEqual(@as(usize, 0), counter.runs);
}

test "advance moves past every slot up to now" {
    var job: Job = .{ .name = "", .interval = 10, .run = Counter.count, .due = 100 };
    try testing.expectEqual(@as(u64, 1), Scheduler.advance(&job, 105));
    try testing.expectEqual(@as(u64, 110), job.due);
    try testing.expectEqual(@as(u64, 0), Scheduler.advance(&job, 109));
    try testing.expectEqual(@as(u64, 110), job.due);
    try testing.expectEqual(@as(u64, 3), Scheduler.advance(&job, 130));
    try testing.expectEqual(@as(u64, 140), job.due);
}
