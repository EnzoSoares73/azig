//! A bounded pool of threads for work that must not run on an event loop.
const std = @import("std");
const sync = @import("sync.zig");

pub const OffloadPool = struct {
    allocator: std.mem.Allocator,
    max_threads: usize,
    mutex: std.Io.Mutex = .init,
    work_available: std.Io.Condition = .init,
    queue: std.DoublyLinkedList = .{},
    queued: usize = 0,
    threads: std.ArrayList(std.Thread) = .empty,
    idle: usize = 0,
    stopping: bool = false,

    pub const Job = struct {
        node: std.DoublyLinkedList.Node = .{},
        /// Runs on one of the pool's threads.
        run: *const fn (job: *Job) void,
        queued: bool = false,
    };

    pub const SubmitError = error{ThreadSpawnFailed};

    pub fn init(allocator: std.mem.Allocator, max_threads: usize) OffloadPool {
        return .{ .allocator = allocator, .max_threads = @max(1, max_threads) };
    }

    pub fn deinit(pool: *OffloadPool) void {
        pool.lock();
        pool.stopping = true;
        pool.work_available.broadcast(sync.io());
        pool.unlock();
        for (pool.threads.items) |thread| thread.join();
        pool.threads.deinit(pool.allocator);
        pool.* = undefined;
    }

    pub fn submit(pool: *OffloadPool, job: *Job) SubmitError!void {
        pool.lock();
        defer pool.unlock();
        std.debug.assert(!pool.stopping);

        if (pool.queued + 1 > pool.idle and pool.threads.items.len < pool.max_threads) {
            pool.spawnThread() catch |err| {
                if (pool.threads.items.len == 0) return err;
            };
        }
        job.queued = true;
        pool.queue.append(&job.node);
        pool.queued += 1;
        pool.work_available.signal(sync.io());
    }

    pub fn remove(pool: *OffloadPool, job: *Job) bool {
        pool.lock();
        defer pool.unlock();
        if (!job.queued) return false;
        pool.queue.remove(&job.node);
        pool.queued -= 1;
        job.queued = false;
        return true;
    }

    pub fn threadCount(pool: *OffloadPool) usize {
        pool.lock();
        defer pool.unlock();
        return pool.threads.items.len;
    }

    fn spawnThread(pool: *OffloadPool) SubmitError!void {
        pool.threads.ensureUnusedCapacity(pool.allocator, 1) catch return error.ThreadSpawnFailed;
        const thread = std.Thread.spawn(.{}, threadMain, .{pool}) catch return error.ThreadSpawnFailed;
        pool.threads.appendAssumeCapacity(thread);
    }

    fn threadMain(pool: *OffloadPool) void {
        pool.lock();
        defer pool.unlock();
        while (true) {
            while (pool.queued == 0 and !pool.stopping) {
                pool.idle += 1;
                pool.work_available.waitUncancelable(sync.io(), &pool.mutex);
                pool.idle -= 1;
            }
            const node = pool.queue.popFirst() orelse return; // Stopping, and nothing left.
            pool.queued -= 1;
            const job: *Job = @fieldParentPtr("node", node);
            job.queued = false;

            pool.unlock();
            job.run(job);
            pool.lock();
        }
    }

    fn lock(pool: *OffloadPool) void {
        pool.mutex.lockUncancelable(sync.io());
    }

    fn unlock(pool: *OffloadPool) void {
        pool.mutex.unlock(sync.io());
    }
};

const testing = std.testing;

const CountingJob = struct {
    job: OffloadPool.Job = .{ .run = run },
    done: std.atomic.Value(bool) = .init(false),
    counter: *std.atomic.Value(usize),

    fn run(job: *OffloadPool.Job) void {
        const self: *CountingJob = @fieldParentPtr("job", job);
        _ = self.counter.fetchAdd(1, .monotonic);
        self.done.store(true, .release);
    }
};

test "every submitted job runs, on at most max_threads threads" {
    var pool: OffloadPool = .init(testing.allocator, 2);
    var counter: std.atomic.Value(usize) = .init(0);
    var jobs: [50]CountingJob = undefined;
    for (&jobs) |*job| {
        job.* = .{ .counter = &counter };
        try pool.submit(&job.job);
    }
    try testing.expect(pool.threadCount() <= 2);
    pool.deinit(); // Runs whatever is still queued first.
    try testing.expectEqual(@as(usize, jobs.len), counter.load(.monotonic));
}

test "a job not started yet can be taken back, and then never runs" {
    var pool: OffloadPool = .init(testing.allocator, 1);

    const Blocker = struct {
        job: OffloadPool.Job = .{ .run = run },
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn run(job: *OffloadPool.Job) void {
            const self: *@This() = @fieldParentPtr("job", job);
            self.started.store(true, .release);
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var blocker: Blocker = .{};
    try pool.submit(&blocker.job);
    while (!blocker.started.load(.acquire)) std.atomic.spinLoopHint();

    var counter: std.atomic.Value(usize) = .init(0);
    var queued: CountingJob = .{ .counter = &counter };
    try pool.submit(&queued.job);
    try testing.expect(pool.remove(&queued.job));
    try testing.expect(!pool.remove(&blocker.job));

    blocker.release.store(true, .release);
    pool.deinit();
    try testing.expectEqual(@as(usize, 0), counter.load(.monotonic));
}
