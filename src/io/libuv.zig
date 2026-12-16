//! An `std.Io` whose tasks run as fibers on a libuv event loop.
//!
//! Every task (`io.async`, `io.concurrent`, `Group.async`, ...) has its own stack and runs on
//! the loop thread. Waiting (`await`, `sleep`, the futex behind `Io.Mutex`, `Io.Condition`,
//! `Io.Queue`, ...) switches back to the loop, so waiting tasks cost memory, not threads.
//!
//! Where operations run:
//! - Tasks, groups, cancelation, futexes, sleeping: on the loop.
//! - TCP (listen, accept, connect, read, write, close): on the loop, with `uv_tcp_t`.
//! - DNS (`HostName.lookup`, so also `HostName.connect`): `uv_getaddrinfo`.
//! - Files and directories: std's own (`Io.Threaded`) implementation, run on libuv's thread
//!   pool. `uv_fs_*` is unusable: it takes C runtime descriptors on Windows and has no
//!   directory-relative operations.
//! - Everything else (UDP, Unix sockets, child processes, pipes, terminals, ...): on
//!   `Io.Threaded`'s growable pool, so operations that may block indefinitely cannot exhaust
//!   libuv's small pool. Quick ones (clocks, random, closing files) run inline.
//! The task is suspended until the operation completes; the loop thread never blocks.
//!
//! Rules:
//! - Use the `Io` only from its own tasks (all on the loop thread).
//! - Code that blocks without going through the `Io` (a C library calling `recv`,
//!   `std.Thread.sleep`, a long CPU-bound loop) blocks the whole loop. `Options.on_stall`
//!   reports it; `offload` moves it to other threads.
//! - Cancelation does not interrupt an operation already running on a thread pool (a queued
//!   one is dequeued); it takes effect at the task's next cancelation point. TCP reads,
//!   accepts, connects, unstarted DNS lookups, sleeps and waits are interrupted immediately;
//!   TCP writes are not (libuv uses the caller's buffers until they complete).
//! - libuv's pool, shared by file operations and DNS, has 4 threads unless
//!   `UV_THREADPOOL_SIZE` says otherwise (read when the pool starts; at most 1024).
//!
//! Fibers use `std.Io.fiber` context switches on POSIX and Win32 fibers on Windows, where
//! switching stacks also requires updating the thread information block.

const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;
const logger = std.log.scoped(.libuv_io);
const OffloadPool = @import("offload_pool.zig").OffloadPool;
const fiber_file = @import("fiber.zig");
const Fiber = fiber_file.Fiber;
const WaitList = fiber_file.WaitList;
const win = fiber_file.win;
const tcp = @import("tcp.zig");
const TcpSocket = tcp.TcpSocket;
const LookupOp = tcp.LookupOp;
const max_write_buffers = tcp.max_write_buffers;
const socketKey = tcp.socketKey;
const socketHandleFromUv = tcp.socketHandleFromUv;
const uvAddress = tcp.uvAddress;
const addressFamily = tcp.addressFamily;
const uvError = tcp.uvError;

const is_windows = builtin.os.tag == .windows;

comptime {
    if (!is_windows and !Io.fiber.supported) {
        @compileError("azig's Io needs fibers, which std does not support on " ++ @tagName(builtin.cpu.arch));
    }
}

/// Largest alignment supported for task arguments and results.
pub const max_task_align: Alignment = .@"64";
const futex_bucket_count = 64;

pub const Options = struct {
    /// Stack size of each task. On POSIX it is reserved up front and committed as used; on
    /// Windows it is the fiber's reserved size.
    stack_size: usize,
    /// A task running this long without waiting (blocking every other task) triggers
    /// `on_stall`. 0 disables the check.
    stall_threshold_ns: u64 = 0,
    /// Called on the loop's own context after the stalling run, before the task's finish
    /// callback, with the task's owner (see `spawnDetached`) and the run's duration.
    on_stall: ?*const fn (owner: ?*anyopaque, duration_ns: u64) void = null,
    /// Where `offload` runs its functions. Without one they run on the calling task.
    offload_pool: ?*OffloadPool = null,
};

/// Lets the loop handle pending I/O and run other tasks before the calling task continues.
pub fn yield(io: Io) Io.Cancelable!void {
    if (io.vtable != &Libuv.vtable) return io.checkCancel();
    const lio: *Libuv = @ptrCast(@alignCast(io.userdata));
    const fiber = lio.current orelse return;
    try fiber.checkCancel();

    lio.yielded.insert(fiber);
    if (!lio.idle_active) {
        _ = uv.uv_idle_start(&lio.idle, Libuv.onIdle);
        lio.idle_active = true;
    }
    if (!lio.check_active) {
        _ = uv.uv_check_start(&lio.check, Libuv.onCheck);
        lio.check_active = true;
    }
    if (lio.suspendCurrent(.yield, true) == .canceled) return error.Canceled;
}

/// An `Io` that works from any thread, for code `offload` runs: the instance's own
/// `std.Io.Threaded` when `io` is this module's, `io` itself otherwise.
pub fn threadedIo(io: Io) Io {
    if (io.vtable != &Libuv.vtable) return io;
    const lio: *Libuv = @ptrCast(@alignCast(io.userdata));
    return lio.fallback.io();
}

/// What `offload(io, func, args)` returns: `func`'s result, or `error.Canceled`.
pub fn Offloaded(comptime Func: type) type {
    const R = @typeInfo(Func).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |eu| (eu.error_set || Io.Cancelable)!eu.payload,
        else => Io.Cancelable!R,
    };
}

/// Runs `func(args)` on the offload pool, suspending only the calling task until it returns.
/// For CPU-heavy work and code that blocks without going through the `Io`.
///
/// `func` runs in parallel with the loop: it must not use `io`, and anything it shares must be
/// thread-safe. Cancelation takes back a `func` no thread has started (`error.Canceled`); a
/// started one runs to completion and the cancel applies at the next cancelation point.
///
/// When `io` is not this module's `Io` or no pool is configured, `func` runs in place.
pub fn offload(io: Io, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) Offloaded(@TypeOf(func)) {
    if (io.vtable != &Libuv.vtable) return @call(.auto, func, args);
    const lio: *Libuv = @ptrCast(@alignCast(io.userdata));
    const pool = lio.options.offload_pool orelse return @call(.auto, func, args);
    const fiber = lio.current orelse return @call(.auto, func, args);
    try fiber.checkCancel();

    const Job = struct {
        job: OffloadPool.Job = .{ .run = run },
        lio: *Libuv,
        fiber: *Fiber,
        args: std.meta.ArgsTuple(@TypeOf(func)),
        result: @typeInfo(@TypeOf(func)).@"fn".return_type.? = undefined,

        fn run(job: *OffloadPool.Job) void {
            const self: *@This() = @fieldParentPtr("job", job);
            const l = self.lio;
            const f = self.fiber;
            self.result = @call(.auto, func, self.args);
            // `self` lives on the fiber's stack: it may be gone once the fiber resumes.
            l.postRemote(f);
            l.offloadDone();
        }
    };
    var job: Job = .{ .lio = lio, .fiber = fiber, .args = args };
    _ = @atomicRmw(usize, &lio.offloads_in_flight, .Add, 1, .monotonic);
    pool.submit(&job.job) catch {
        lio.offloadDone();
        logger.warn("No offload thread could be started; running the function on the event loop", .{});
        return @call(.auto, func, args);
    };

    fiber.offload_job = &job.job;
    defer fiber.offload_job = null;
    // Not cancelable as such: `requestCancel` wakes it only if it takes the job back.
    if (lio.suspendCurrent(.offload_pool, false) == .canceled) {
        lio.offloadDone();
        return error.Canceled;
    }
    return job.result;
}

pub const InitError = error{ IoInitFailed, OutOfMemory };

/// A task started with `spawnDetached`. Only valid until its finish callback has run.
pub const Task = *Fiber;

pub const Libuv = struct {
    allocator: Allocator,
    loop: *uv.uv_loop_t,
    options: Options,
    /// Performs every operation that is not implemented natively.
    fallback: Io.Threaded,
    /// Fallback tasks running operations on behalf of fibers.
    offload_group: Io.Group = .init,
    loop_thread: std.Thread.Id,

    /// The loop's own context, which runs libuv callbacks and resumes fibers.
    main: MainContext,
    /// Windows: whether `init` turned the loop thread into a fiber (and `deinit` must undo it).
    converted_thread: bool = false,
    /// The fiber that is running, or null while the loop's own context runs.
    current: ?*Fiber = null,

    ready: std.DoublyLinkedList = .{},
    draining: bool = false,
    /// Active while fibers are ready to run, so the loop does not block in its poll phase.
    idle: uv.uv_idle_t = undefined,
    idle_active: bool = false,
    /// Wakes the loop when another thread completes an operation for a fiber. Referenced
    /// while tasks are alive, so the loop keeps running until every task has finished.
    wake_signal: uv.uv_async_t = undefined,
    /// Fibers whose offloaded operation has completed, pushed by worker threads.
    remote_head: ?*Fiber = null,
    /// Started, unfinished tasks.
    live: usize = 0,
    /// Offload jobs whose thread has not finished waking the loop yet. Atomic.
    offloads_in_flight: usize = 0,
    /// Tasks that called `yield`. They resume in the loop's check phase, after it has polled
    /// for I/O; `idle` stays active meanwhile, so that poll does not block.
    yielded: WaitList = .{},
    check: uv.uv_check_t = undefined,
    check_active: bool = false,

    /// Fibers of finished tasks, kept with their stacks for reuse (see `pruneIdle`), the most
    /// recently used first.
    idle_fibers: std.DoublyLinkedList = .{},
    idle_count: usize = 0,
    busy_count: usize = 0,
    /// The most busy fibers at once since the last `pruneIdle`.
    busy_peak: usize = 0,
    futex_buckets: [futex_bucket_count]WaitList = @splat(.{}),
    /// TCP sockets managed by libuv, by OS handle.
    sockets: std.AutoHashMapUnmanaged(usize, *TcpSocket) = .empty,

    const MainContext = if (is_windows) *anyopaque else Io.fiber.Context;

    /// Must be called on the thread that runs `loop`, and the instance must not move
    /// afterwards. Call `deinit` once the loop has stopped running, before it is closed.
    pub fn init(lio: *Libuv, allocator: Allocator, loop: *uv.uv_loop_t, options: Options) InitError!void {
        lio.* = .{
            .allocator = allocator,
            .loop = loop,
            .options = options,
            .fallback = Io.Threaded.init(allocator, .{}),
            .loop_thread = std.Thread.getCurrentId(),
            .main = undefined,
        };
        errdefer lio.fallback.deinit();

        if (uv.uv_idle_init(loop, &lio.idle) != 0) return error.IoInitFailed;
        lio.idle.data = lio;
        errdefer uv.uv_close(@ptrCast(&lio.idle), null);

        if (uv.uv_check_init(loop, &lio.check) != 0) return error.IoInitFailed;
        lio.check.data = lio;
        errdefer uv.uv_close(@ptrCast(&lio.check), null);

        if (uv.uv_async_init(loop, &lio.wake_signal, onWake) != 0) return error.IoInitFailed;
        lio.wake_signal.data = lio;
        uv.uv_unref(@ptrCast(&lio.wake_signal));
        errdefer uv.uv_close(@ptrCast(&lio.wake_signal), null);

        if (is_windows) {
            if (win.IsThreadAFiber() != 0) {
                lio.main = win.getCurrentFiber();
            } else {
                lio.main = win.ConvertThreadToFiberEx(null, win.FIBER_FLAG_FLOAT_SWITCH) orelse return error.IoInitFailed;
                lio.converted_thread = true;
            }
        }
    }

    /// Closes the instance's libuv handles; the loop must run once more (and then be closed)
    /// for them to finish closing. Every task must have finished.
    pub fn deinit(lio: *Libuv) void {
        if (lio.live != 0) {
            logger.err("{d} task(s) still running at shutdown; their memory is leaked", .{lio.live});
        }

        // A worker's last step is waking the loop through `wake_signal`: keep it open until
        // every worker is done.
        lio.offload_group.await(lio.fallback.io()) catch {};
        // Same for offload pool threads, which may still be in `postRemote`.
        while (@atomicLoad(usize, &lio.offloads_in_flight, .acquire) != 0) std.Thread.yield() catch {};

        uv.uv_close(@ptrCast(&lio.idle), null);
        uv.uv_close(@ptrCast(&lio.check), null);
        uv.uv_close(@ptrCast(&lio.wake_signal), null);

        // Sockets the application left open.
        var sockets = lio.sockets.valueIterator();
        while (sockets.next()) |s| {
            s.*.closing = true;
            uv.uv_close(@ptrCast(&s.*.tcp), TcpSocket.onClosed);
        }
        lio.sockets.deinit(lio.allocator);

        while (Fiber.fromQueueNode(lio.idle_fibers.popFirst())) |fiber| fiber.destroy();
        lio.idle_count = 0;

        lio.fallback.deinit();

        if (is_windows and lio.converted_thread) {
            _ = win.ConvertFiberToThread();
        }
    }

    pub fn io(lio: *Libuv) Io {
        return .{ .userdata = lio, .vtable = &vtable };
    }

    /// Starts `start(arg)` as a task. Once it returns, `finish(arg)` runs on the loop's own
    /// context (not on the task's stack). Must be called on the loop thread.
    ///
    /// `owner` is what `on_stall` reports for this task and every task it starts (`io.async`,
    /// groups, ...).
    pub fn spawnDetached(
        lio: *Libuv,
        start: *const fn (arg: *anyopaque) void,
        finish: *const fn (arg: *anyopaque) void,
        arg: *anyopaque,
        owner: ?*anyopaque,
    ) error{OutOfMemory}!Task {
        const fiber = try lio.spawn(.detached, &.{}, .@"1", 0, .@"1");
        fiber.detached_start = start;
        fiber.detached_finish = finish;
        fiber.detached_arg = arg;
        fiber.owner = owner;
        lio.schedule(fiber);
        return fiber;
    }

    /// Requests cancelation of a task started with `spawnDetached`: its next cancelation
    /// point (or the one it is waiting in) returns `error.Canceled`.
    pub fn cancelTask(lio: *Libuv, task: Task) void {
        lio.requestCancel(task);
    }

    // ---------------------------------------------------------------------------------------
    // Scheduling

    fn spawn(
        lio: *Libuv,
        kind: Fiber.Kind,
        context: []const u8,
        context_alignment: Alignment,
        result_len: usize,
        result_alignment: Alignment,
    ) error{OutOfMemory}!*Fiber {
        lio.assertLoopThread();
        if (context_alignment.compare(.gt, max_task_align) or result_alignment.compare(.gt, max_task_align)) {
            return error.OutOfMemory;
        }

        const fiber = try lio.acquireFiber();
        errdefer lio.releaseFiber(fiber);
        try fiber.prepareTask(context, result_len);

        fiber.kind = kind;
        fiber.cancel = .none;
        fiber.protection = .unblocked;
        fiber.awaiter = null;
        fiber.owner = if (lio.current) |parent| parent.owner else null;
        lio.liveInc();
        return fiber;
    }

    fn acquireFiber(lio: *Libuv) error{OutOfMemory}!*Fiber {
        const fiber = if (Fiber.fromQueueNode(lio.idle_fibers.popFirst())) |idle| blk: {
            lio.idle_count -= 1;
            break :blk idle;
        } else try Fiber.create(lio);
        lio.busy_count += 1;
        lio.busy_peak = @max(lio.busy_peak, lio.busy_count);
        return fiber;
    }

    fn releaseFiber(lio: *Libuv, fiber: *Fiber) void {
        fiber.state = .idle;
        fiber.group = null;
        fiber.detached_start = null;
        fiber.detached_finish = null;
        fiber.detached_arg = null;
        fiber.owner = null;
        lio.idle_fibers.prepend(&fiber.queue_node);
        lio.idle_count += 1;
        lio.busy_count -= 1;
    }

    /// Frees the idle fibers the busiest moment since the last call didn't need, keeping at least
    /// `floor` fibers in all. Returns how many were freed. Same policy as `ReusePool.prune`.
    pub fn pruneIdle(lio: *Libuv, floor: usize) usize {
        lio.assertLoopThread();
        const keep = @max(floor, lio.busy_peak) -| lio.busy_count;
        lio.busy_peak = lio.busy_count;
        const freed = lio.idle_count -| keep;
        for (0..freed) |_| Fiber.fromQueueNode(lio.idle_fibers.pop()).?.destroy();
        lio.idle_count -= freed;
        return freed;
    }

    fn liveInc(lio: *Libuv) void {
        if (lio.live == 0) uv.uv_ref(@ptrCast(&lio.wake_signal));
        lio.live += 1;
    }

    fn liveDec(lio: *Libuv) void {
        lio.live -= 1;
        if (lio.live == 0) uv.uv_unref(@ptrCast(&lio.wake_signal));
    }

    fn schedule(lio: *Libuv, fiber: *Fiber) void {
        fiber.state = .ready;
        lio.ready.append(&fiber.queue_node);
        if (!lio.idle_active) {
            _ = uv.uv_idle_start(&lio.idle, onIdle);
            lio.idle_active = true;
        }
    }

    /// Runs ready fibers until none is left; loop context only. Tasks started from a libuv
    /// callback otherwise wait for the next iteration's idle phase, so hot paths (one task
    /// per request) call this to run them now.
    pub fn drain(lio: *Libuv) void {
        if (lio.draining) return;
        assert(lio.current == null);
        lio.draining = true;
        defer lio.draining = false;

        const check_stalls = lio.options.stall_threshold_ns != 0 and lio.options.on_stall != null;
        while (Fiber.fromQueueNode(lio.ready.popFirst())) |fiber| {
            lio.current = fiber;
            fiber.state = .running;
            const started = if (check_stalls) uv.uv_hrtime() else 0;
            lio.switchTo(fiber);
            lio.current = null;
            // Before onFinished, which releases the fiber (and whose finish callback may free
            // the owner).
            if (check_stalls) {
                const ran = uv.uv_hrtime() -| started;
                if (ran >= lio.options.stall_threshold_ns) lio.options.on_stall.?(fiber.owner, ran);
            }
            if (fiber.state == .finished) lio.onFinished(fiber);
        }

        // Yielded tasks keep the poll from blocking until the check phase resumes them.
        if (lio.yielded.oldest() == null) {
            if (lio.idle_active) {
                _ = uv.uv_idle_stop(&lio.idle);
                lio.idle_active = false;
            }
            // Nothing to resume (a yielded task may have been canceled): an active check
            // handle would keep the loop blocked in its poll.
            if (lio.check_active) {
                _ = uv.uv_check_stop(&lio.check);
                lio.check_active = false;
            }
        }
    }

    fn onFinished(lio: *Libuv, fiber: *Fiber) void {
        lio.liveDec();
        switch (fiber.kind) {
            // Kept (with its result) until it is awaited or canceled.
            .future => if (fiber.awaiter) |awaiter| lio.wake(awaiter, .normal),
            .group => {
                lio.groupRemove(fiber);
                lio.releaseFiber(fiber);
            },
            .detached => {
                const finish = fiber.detached_finish.?;
                const arg = fiber.detached_arg.?;
                lio.releaseFiber(fiber);
                finish(arg);
            },
        }
    }

    fn switchTo(lio: *Libuv, fiber: *Fiber) void {
        if (is_windows) {
            win.SwitchToFiber(fiber.platform);
        } else {
            _ = Io.fiber.contextSwitch(&.{ .old = &lio.main, .new = &fiber.platform.context });
        }
    }

    pub fn yieldToMain(lio: *Libuv, fiber: *Fiber) void {
        if (is_windows) {
            win.SwitchToFiber(lio.main);
        } else {
            _ = Io.fiber.contextSwitch(&.{ .old = &fiber.platform.context, .new = &lio.main });
        }
    }

    fn currentFiber(lio: *Libuv) *Fiber {
        lio.assertLoopThread();
        return lio.current orelse @panic("a blocking std.Io operation was called outside of a task of azig's Io");
    }

    fn assertLoopThread(lio: *Libuv) void {
        if (std.debug.runtime_safety and std.Thread.getCurrentId() != lio.loop_thread) {
            @panic("azig's Io was used from a thread other than its event loop's");
        }
    }

    /// Suspends the current fiber until `wake` is called for it.
    fn suspendCurrent(lio: *Libuv, wait: Fiber.Wait, cancelable: bool) Fiber.Woke {
        const fiber = lio.currentFiber();
        fiber.wait = wait;
        fiber.wait_cancelable = cancelable;
        fiber.state = .waiting;
        lio.yieldToMain(fiber);
        fiber.wait = .none;
        if (fiber.woke == .canceled) fiber.cancel = .acknowledged;
        return fiber.woke;
    }

    pub fn wake(lio: *Libuv, fiber: *Fiber, reason: Fiber.Woke) void {
        if (fiber.state != .waiting) return;
        if (fiber.wait_list) |list| list.remove(fiber);
        if (fiber.timer_active) {
            _ = uv.uv_timer_stop(&fiber.timer);
            fiber.timer_active = false;
        }
        fiber.woke = reason;
        lio.schedule(fiber);
    }

    fn startTimer(fiber: *Fiber, duration: Io.Duration) void {
        const ns = duration.toNanoseconds();
        const ms: u64 = if (ns <= 0) 0 else @intCast(@min(
            @divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms),
            std.math.maxInt(u64),
        ));
        _ = uv.uv_timer_start(&fiber.timer, onTimer, ms, 0);
        fiber.timer_active = true;
    }

    fn requestCancel(lio: *Libuv, fiber: *Fiber) void {
        switch (fiber.state) {
            .idle, .finished => return,
            .ready, .running, .waiting => {},
        }
        if (fiber.cancel != .none) return;
        fiber.cancel = .requested;
        if (fiber.state == .waiting and fiber.wait == .offload_pool and fiber.protection == .unblocked) {
            // Only a job no thread has started can be abandoned; a started one wakes the fiber
            // once it is done, and the cancelation stays pending until then.
            if (lio.options.offload_pool.?.remove(fiber.offload_job.?)) lio.wake(fiber, .canceled);
            return;
        }
        if (fiber.state == .waiting and fiber.wait_cancelable and fiber.protection == .unblocked) {
            lio.wake(fiber, .canceled);
        }
    }

    /// Called by an offload pool thread once it no longer touches the instance.
    fn offloadDone(lio: *Libuv) void {
        _ = @atomicRmw(usize, &lio.offloads_in_flight, .Sub, 1, .release);
    }

    /// Called from worker threads once an offloaded operation has completed.
    fn postRemote(lio: *Libuv, fiber: *Fiber) void {
        var head = @atomicLoad(?*Fiber, &lio.remote_head, .monotonic);
        while (true) {
            fiber.remote_next = head;
            head = @cmpxchgWeak(?*Fiber, &lio.remote_head, head, fiber, .release, .monotonic) orelse break;
        }
        _ = uv.uv_async_send(&lio.wake_signal);
    }

    /// Runs after the loop has polled for I/O: resumes the tasks that yielded before it, in
    /// order. Tasks that yield again while they run wait for the next iteration.
    fn onCheck(handle: [*c]uv.uv_check_t) callconv(.c) void {
        const lio: *Libuv = @ptrCast(@alignCast(handle.*.data));
        // `wake` only schedules: nothing runs (and yields again) until `drain`.
        while (lio.yielded.oldest()) |fiber| lio.wake(fiber, .normal);
        _ = uv.uv_check_stop(&lio.check);
        lio.check_active = false;
        lio.drain();
    }

    fn onIdle(handle: [*c]uv.uv_idle_t) callconv(.c) void {
        const lio: *Libuv = @ptrCast(@alignCast(handle.*.data));
        lio.drain();
    }

    fn onWake(handle: [*c]uv.uv_async_t) callconv(.c) void {
        const lio: *Libuv = @ptrCast(@alignCast(handle.*.data));
        var node = @atomicRmw(?*Fiber, &lio.remote_head, .Xchg, null, .acquire);
        // The stack holds the most recent completion first; wake fibers in completion order.
        var reversed: ?*Fiber = null;
        while (node) |fiber| {
            node = fiber.remote_next;
            fiber.remote_next = reversed;
            reversed = fiber;
        }
        while (reversed) |fiber| {
            reversed = fiber.remote_next;
            fiber.remote_next = null;
            lio.wake(fiber, .normal);
        }
        lio.drain();
    }

    fn onTimer(handle: [*c]uv.uv_timer_t) callconv(.c) void {
        const fiber: *Fiber = @ptrCast(@alignCast(handle.*.data));
        fiber.timer_active = false;
        fiber.lio.wake(fiber, .timeout);
        fiber.lio.drain();
    }

    // ---------------------------------------------------------------------------------------
    // Groups. `Io.Group.state` holds the first member of an intrusive list of the group's
    // running tasks. `Io.Group.token` is null when no task is running; otherwise it points
    // to the fiber waiting in `groupAwait`/`groupCancel`, or to the instance if none is.

    fn groupHead(g: *Io.Group) ?*Fiber {
        return @ptrFromInt(g.state);
    }

    fn groupAdd(lio: *Libuv, g: *Io.Group, fiber: *Fiber) void {
        fiber.group = g;
        fiber.group_prev = null;
        fiber.group_next = groupHead(g);
        if (groupHead(g)) |head| head.group_prev = fiber;
        g.state = @intFromPtr(fiber);
        if (g.token.load(.monotonic) == null) g.token.store(lio, .monotonic);
    }

    fn groupRemove(lio: *Libuv, fiber: *Fiber) void {
        const g = fiber.group.?;
        if (fiber.group_prev) |prev| prev.group_next = fiber.group_next else g.state = @intFromPtr(fiber.group_next);
        if (fiber.group_next) |next| next.group_prev = fiber.group_prev;
        fiber.group_prev = null;
        fiber.group_next = null;
        fiber.group = null;

        if (g.state == 0) {
            const token = g.token.load(.monotonic);
            g.token.store(null, .monotonic);
            if (token) |t| {
                if (t != @as(*anyopaque, lio)) lio.wake(@ptrCast(@alignCast(t)), .normal);
            }
        }
    }

    fn groupCancelMembers(lio: *Libuv, g: *Io.Group) void {
        var member = groupHead(g);
        while (member) |fiber| : (member = fiber.group_next) lio.requestCancel(fiber);
    }

    // ---------------------------------------------------------------------------------------
    // Futex

    fn futexBucket(lio: *Libuv, address: usize) *WaitList {
        return &lio.futex_buckets[(address >> 2) % futex_bucket_count];
    }

    fn futexWaitInner(lio: *Libuv, ptr: *const u32, expected: u32, timeout: Io.Timeout, cancelable: bool) Io.Cancelable!void {
        const fiber = lio.currentFiber();
        if (cancelable) try fiber.checkCancel();
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;

        const duration: ?Io.Clock.Duration = timeout.toDurationFromNow(lio.io());
        if (duration) |d| {
            if (d.raw.toNanoseconds() <= 0) return;
        }

        fiber.futex_address = @intFromPtr(ptr);
        lio.futexBucket(fiber.futex_address).insert(fiber);
        if (duration) |d| startTimer(fiber, d.raw);
        switch (lio.suspendCurrent(.futex, cancelable)) {
            .normal, .timeout, .closed => {},
            .canceled => return error.Canceled,
        }
    }

    // ---------------------------------------------------------------------------------------
    // TCP sockets, on `uv_tcp_t`. std refers to sockets by their OS handle; `sockets` maps the
    // handles of the sockets created here to their libuv handle. Sockets that are not in the
    // map (UDP, Unix domain sockets) are left to the fallback.

    pub fn findSocket(lio: *Libuv, handle: net.Socket.Handle) ?*TcpSocket {
        return lio.sockets.get(socketKey(handle));
    }

    /// Returns null (with the libuv error in `status`) if the socket cannot be created.
    /// `family` is `AF_UNSPEC` for a socket that will be filled in by `uv_accept`.
    fn tcpCreate(lio: *Libuv, family: c_int, status: *c_int) ?*TcpSocket {
        const s = lio.allocator.create(TcpSocket) catch {
            status.* = uv.UV_ENOMEM;
            return null;
        };
        s.* = .{ .lio = lio, .allocator = lio.allocator };
        const r = uv.uv_tcp_init_ex(lio.loop, &s.tcp, @intCast(family));
        if (r != 0) {
            lio.allocator.destroy(s);
            status.* = r;
            return null;
        }
        s.tcp.data = s;
        return s;
    }

    /// Makes the socket known by its OS handle. Returns a libuv error code.
    fn tcpRegister(lio: *Libuv, s: *TcpSocket) c_int {
        var fd: uv.uv_os_fd_t = undefined;
        const r = uv.uv_fileno(@ptrCast(&s.tcp), &fd);
        if (r != 0) return r;
        s.os_handle = socketHandleFromUv(fd);
        lio.sockets.put(lio.allocator, socketKey(s.os_handle), s) catch return uv.UV_ENOMEM;
        s.registered = true;
        return 0;
    }

    /// Closes the socket. Fibers waiting on it wake up with `closed`; its memory is freed once
    /// libuv has finished closing it.
    fn tcpClose(lio: *Libuv, s: *TcpSocket) void {
        if (s.closing) return;
        s.closing = true;
        if (s.registered) _ = lio.sockets.remove(socketKey(s.os_handle));
        if (s.read_op) |op| {
            s.read_op = null;
            lio.wake(op.fiber, .closed);
        }
        while (s.accept_waiters.oldest()) |fiber| lio.wake(fiber, .closed);
        uv.uv_close(@ptrCast(&s.tcp), TcpSocket.onClosed);
    }

    fn tcpRead(lio: *Libuv, s: *TcpSocket, o: Io.Operation.NetRead) Io.Cancelable!Io.Operation.NetRead.Result {
        const Result = Io.Operation.NetRead.Result;
        const fiber = lio.currentFiber();
        try fiber.checkCancel();
        const buffer = for (o.data) |b| {
            if (b.len > 0) break b;
        } else return .{ .data_len = 0 };
        assert(s.read_op == null); // one read at a time per socket

        // libuv asks for a buffer (onAlloc) only once data has arrived, on every platform, so
        // the caller's buffer is never used after the read is stopped.
        var op: TcpSocket.ReadOp = .{ .fiber = fiber, .buffer = buffer };
        s.read_op = &op;
        const r = uv.uv_read_start(s.stream(), TcpSocket.onAlloc, TcpSocket.onRead);
        if (r != 0) {
            s.read_op = null;
            return @as(Result, uvError(Io.Operation.NetRead.Error, r));
        }
        while (op.result == null) {
            switch (lio.suspendCurrent(.socket, true)) {
                .normal, .timeout => {},
                // The socket is gone: do not touch it.
                .closed => return @as(Result, error.SocketUnconnected),
                .canceled => {
                    if (op.result != null) {
                        fiber.cancel = .requested; // data arrived as well: report that first
                        break;
                    }
                    _ = uv.uv_read_stop(s.stream());
                    s.read_op = null;
                    return error.Canceled;
                },
            }
        }
        const n = op.result.?;
        if (n >= 0) return .{ .data_len = @intCast(n) };
        if (n == uv.UV_EOF) return .{ .data_len = 0 };
        return @as(Result, uvError(Io.Operation.NetRead.Error, @intCast(n)));
    }

    fn tcpWrite(lio: *Libuv, s: *TcpSocket, o: Io.Operation.NetWrite) Io.Cancelable!Io.Operation.NetWrite.Result {
        const Result = Io.Operation.NetWrite.Result;
        var bufs: [max_write_buffers]uv.uv_buf_t = undefined;
        var count: usize = 0;
        var total: usize = 0;
        const Add = struct {
            fn add(b: *[max_write_buffers]uv.uv_buf_t, c: *usize, t: *usize, bytes: []const u8) void {
                if (bytes.len == 0 or c.* == b.len) return;
                const len: c_uint = @intCast(@min(bytes.len, std.math.maxInt(c_uint)));
                b[c.*] = uv.uv_buf_init(@constCast(bytes.ptr), len);
                c.* += 1;
                t.* += len;
            }
        };
        Add.add(&bufs, &count, &total, o.header);
        if (o.data.len > 0) {
            for (o.data[0 .. o.data.len - 1]) |bytes| Add.add(&bufs, &count, &total, bytes);
            const last = o.data[o.data.len - 1];
            // Writing fewer bytes than asked is allowed: the caller writes the rest later.
            if (last.len > 0) for (0..o.splat) |_| {
                if (count == bufs.len) break;
                Add.add(&bufs, &count, &total, last);
            };
        }
        if (total == 0) return 0;

        // Most writes complete right away, without suspending.
        const tried = uv.uv_try_write(s.stream(), &bufs, @intCast(count));
        if (tried > 0) return @as(usize, @intCast(tried));
        if (tried < 0 and tried != uv.UV_EAGAIN and tried != uv.UV_ENOSYS) {
            return @as(Result, uvError(Io.Operation.NetWrite.Error, tried));
        }

        const fiber = lio.currentFiber();
        var op: TcpSocket.WriteOp = .{ .fiber = fiber };
        op.req.data = &op;
        const r = uv.uv_write(&op.req, s.stream(), &bufs, @intCast(count), TcpSocket.onWrite);
        if (r != 0) return @as(Result, uvError(Io.Operation.NetWrite.Error, r));
        // A write cannot be aborted (libuv uses the buffers until it completes), so this wait is
        // not a cancelation point. Closing the socket completes it with an error.
        while (op.status == null) _ = lio.suspendCurrent(.socket, false);
        if (op.status.? != 0) return @as(Result, uvError(Io.Operation.NetWrite.Error, op.status.?));
        return total;
    }

    fn lookup(
        lio: *Libuv,
        fiber: *Fiber,
        host_name: net.HostName,
        resolved: *Io.Queue(net.HostName.LookupResult),
        options: net.HostName.LookupOptions,
    ) (net.HostName.LookupError || Io.QueueClosedError)!void {
        try fiber.checkCancel();
        const io_ = lio.io();
        const name = host_name.bytes;
        assert(name.len <= net.HostName.max_len);

        var name_buffer: [net.HostName.max_len:0]u8 = undefined;
        @memcpy(name_buffer[0..name.len], name);
        name_buffer[name.len] = 0;
        var port_buffer: [8]u8 = undefined;
        const port = std.mem.printSentinel(&port_buffer, "{d}", .{options.port}, 0) catch unreachable;

        var hints: uv.struct_addrinfo = .{};
        hints.ai_flags = uv.AI_NUMERICSERV | @as(c_int, if (options.canonical_name_buffer != null) uv.AI_CANONNAME else 0);
        hints.ai_family = if (options.family) |family| switch (family) {
            .ip4 => uv.AF_INET,
            .ip6 => uv.AF_INET6,
        } else uv.AF_UNSPEC;
        hints.ai_socktype = uv.SOCK_STREAM;
        hints.ai_protocol = uv.IPPROTO_TCP;

        var op: LookupOp = .{ .fiber = fiber };
        op.req.data = &op;
        const r = uv.uv_getaddrinfo(lio.loop, &op.req, LookupOp.onResolved, &name_buffer, port.ptr, &hints);
        if (r != 0) return lookupError(r);

        // Runs on libuv's pool: only a lookup not yet started can be canceled.
        var cancel_tried = false;
        while (op.status == null) {
            if (lio.suspendCurrent(.dns, !cancel_tried) == .canceled) {
                cancel_tried = true;
                if (uv.uv_cancel(@ptrCast(&op.req)) != 0) fiber.cancel = .requested;
            }
        }
        if (op.status.? == uv.UV_ECANCELED) return error.Canceled;
        if (op.status.? != 0) return lookupError(op.status.?);
        defer uv.uv_freeaddrinfo(op.res);

        var canonical_name: ?[*:0]const u8 = null;
        var it: [*c]uv.struct_addrinfo = op.res;
        while (it != null) : (it = it.*.ai_next) {
            const info = it.*;
            if (info.ai_addr == null) continue;
            try resolved.putOne(io_, .{ .address = Io.Threaded.addressFromPosix(@ptrCast(@alignCast(info.ai_addr))) });
            if (canonical_name == null and info.ai_canonname != null) canonical_name = info.ai_canonname;
        }
        if (canonical_name) |canon| {
            if (options.canonical_name_buffer) |buffer| {
                const bytes = std.mem.sliceTo(canon, 0);
                const len = @min(bytes.len, buffer.len);
                @memcpy(buffer[0..len], bytes[0..len]);
                try resolved.putOne(io_, .{ .canonical_name = .{ .bytes = buffer[0..len] } });
            }
        }
    }

    fn lookupError(code: c_int) net.HostName.LookupError {
        return switch (code) {
            uv.UV_EAI_NONAME, uv.UV_EAI_NODATA => error.UnknownHostName,
            uv.UV_EAI_AGAIN, uv.UV_EAI_FAIL => error.NameServerFailure,
            uv.UV_EAI_FAMILY, uv.UV_EAI_ADDRFAMILY => error.AddressFamilyUnsupported,
            uv.UV_EAI_MEMORY, uv.UV_ENOMEM => error.SystemResources,
            else => error.Unexpected,
        };
    }

    // ---------------------------------------------------------------------------------------
    // Natively implemented `Io.VTable` functions.

    pub const native = struct {
        pub fn async(
            userdata: ?*anyopaque,
            result: []u8,
            result_alignment: Alignment,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ) ?*Io.AnyFuture {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.spawn(.future, context, context_alignment, result.len, result_alignment) catch {
                start(context.ptr, result.ptr);
                return null;
            };
            fiber.start_future = start;
            lio.schedule(fiber);
            return @ptrCast(fiber);
        }

        pub fn concurrent(
            userdata: ?*anyopaque,
            result_len: usize,
            result_alignment: Alignment,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ) Io.ConcurrentError!*Io.AnyFuture {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.spawn(.future, context, context_alignment, result_len, result_alignment) catch
                return error.ConcurrencyUnavailable;
            fiber.start_future = start;
            lio.schedule(fiber);
            return @ptrCast(fiber);
        }

        pub fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
            _ = result_alignment;
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const target: *Fiber = @ptrCast(@alignCast(any_future));

            if (target.state != .finished) {
                const self = lio.currentFiber();
                target.awaiter = self;
                var propagated = false;
                while (target.state != .finished) {
                    if (lio.suspendCurrent(.await, !propagated) == .canceled) {
                        // The awaiting task was canceled: the cancelation goes to the awaited one.
                        propagated = true;
                        lio.requestCancel(target);
                    }
                }
                // If the awaited task never acknowledged the cancelation, it is still ours.
                if (propagated and target.cancel != .acknowledged) self.cancel = .requested;
            }

            @memcpy(result, target.resultBytes(result.len));
            lio.releaseFiber(target);
        }

        pub fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
            _ = result_alignment;
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const target: *Fiber = @ptrCast(@alignCast(any_future));

            if (target.state != .finished) {
                lio.requestCancel(target);
                target.awaiter = lio.currentFiber();
                while (target.state != .finished) _ = lio.suspendCurrent(.await, false);
            }

            @memcpy(result, target.resultBytes(result.len));
            lio.releaseFiber(target);
        }

        pub fn groupAsync(
            userdata: ?*anyopaque,
            group: *Io.Group,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque) void,
        ) void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.spawn(.group, context, context_alignment, 0, .@"1") catch return start(context.ptr);
            fiber.start_group = start;
            lio.groupAdd(group, fiber);
            lio.schedule(fiber);
        }

        pub fn groupConcurrent(
            userdata: ?*anyopaque,
            group: *Io.Group,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque) void,
        ) Io.ConcurrentError!void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.spawn(.group, context, context_alignment, 0, .@"1") catch
                return error.ConcurrencyUnavailable;
            fiber.start_group = start;
            lio.groupAdd(group, fiber);
            lio.schedule(fiber);
        }

        pub fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
            _ = token;
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            if (groupHead(group) == null) {
                group.token.store(null, .monotonic);
                return;
            }
            const self = lio.currentFiber();
            group.token.store(self, .monotonic);
            var canceled = false;
            while (groupHead(group) != null) {
                if (lio.suspendCurrent(.group_await, !canceled) == .canceled) {
                    canceled = true;
                    lio.groupCancelMembers(group);
                }
            }
            if (canceled) return error.Canceled;
        }

        pub fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
            _ = token;
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            if (groupHead(group) == null) {
                group.token.store(null, .monotonic);
                return;
            }
            lio.groupCancelMembers(group);
            group.token.store(lio.currentFiber(), .monotonic);
            while (groupHead(group) != null) _ = lio.suspendCurrent(.group_await, false);
        }

        pub fn recancel(userdata: ?*anyopaque) void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.currentFiber();
            assert(fiber.cancel == .acknowledged); // called `recancel` but was not canceled
            fiber.cancel = .requested;
        }

        pub fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.current orelse return .unblocked;
            const old = fiber.protection;
            fiber.protection = new;
            return old;
        }

        pub fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.current orelse return;
            return fiber.checkCancel();
        }

        pub fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            return lio.futexWaitInner(ptr, expected, timeout, true);
        }

        pub fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            lio.futexWaitInner(ptr, expected, .none, false) catch unreachable;
        }

        pub fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            lio.assertLoopThread();
            const address = @intFromPtr(ptr);
            var woken: u32 = 0;
            var node = lio.futexBucket(address).list.first;
            while (node) |n| {
                if (woken == max_waiters) break;
                node = n.next;
                const fiber: *Fiber = @fieldParentPtr("wait_node", n);
                if (fiber.futex_address == address) {
                    lio.wake(fiber, .normal);
                    woken += 1;
                }
            }
        }

        pub fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.current orelse {
                // Not in a task (e.g. setup code on the loop thread): block the thread.
                return lio.fallback.io().vtable.sleep(lio.fallback.io().userdata, timeout);
            };
            try fiber.checkCancel();
            const duration = timeout.toDurationFromNow(lio.io());
            if (duration) |d| {
                if (d.raw.toNanoseconds() <= 0) return;
                startTimer(fiber, d.raw);
            }
            switch (lio.suspendCurrent(.sleep, true)) {
                .normal, .timeout, .closed => {},
                .canceled => return error.Canceled,
            }
        }

        pub fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            switch (operation) {
                .net_read => |o| if (lio.findSocket(o.socket_handle)) |s| return .{ .net_read = try lio.tcpRead(s, o) },
                .net_write => |o| if (lio.findSocket(o.socket_handle)) |s| return .{ .net_write = try lio.tcpWrite(s, o) },
                else => {},
            }
            return Forward("operate").call(userdata, .{operation});
        }

        pub fn netListenIp(
            userdata: ?*anyopaque,
            address: *const net.IpAddress,
            options: net.IpAddress.ListenOptions,
        ) net.IpAddress.ListenError!net.Socket {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            if (options.mode != .stream or options.protocol != .tcp) {
                return Forward("netListenIp").call(userdata, .{ address, options });
            }
            lio.assertLoopThread();
            if (lio.current) |fiber| try fiber.checkCancel();

            var status: c_int = 0;
            const s = lio.tcpCreate(addressFamily(address), &status) orelse
                return uvError(net.IpAddress.ListenError, status);
            var storage: Io.Threaded.PosixAddress = undefined;
            // libuv always sets SO_REUSEADDR on POSIX systems; SO_REUSEPORT needs a flag.
            const flags: c_uint = if (options.reuse_address and builtin.os.tag == .linux) uv.UV_TCP_REUSEPORT else 0;
            var r = uv.uv_tcp_bind(&s.tcp, uvAddress(address, &storage), flags);
            if (r == 0) r = uv.uv_listen(s.stream(), @intCast(options.kernel_backlog), TcpSocket.onConnection);
            if (r == 0) r = lio.tcpRegister(s);
            if (r != 0) {
                lio.tcpClose(s);
                return uvError(net.IpAddress.ListenError, r);
            }
            return .{ .handle = s.os_handle, .address = s.localAddress() };
        }

        pub fn netAccept(
            userdata: ?*anyopaque,
            server: net.Socket.Handle,
            options: net.Server.AcceptOptions,
        ) net.Server.AcceptError!net.Socket {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const s = lio.findSocket(server) orelse return Forward("netAccept").call(userdata, .{ server, options });
            const fiber = lio.currentFiber();
            try fiber.checkCancel();

            while (true) {
                if (s.pending > 0) {
                    var status: c_int = 0;
                    const client = lio.tcpCreate(uv.AF_UNSPEC, &status) orelse
                        return uvError(net.Server.AcceptError, status);
                    const r = uv.uv_accept(s.stream(), client.stream());
                    if (r == uv.UV_EAGAIN) {
                        // The reported connection is gone (or was already taken).
                        s.pending = 0;
                        lio.tcpClose(client);
                        continue;
                    }
                    s.pending -= 1;
                    const registered = if (r == 0) lio.tcpRegister(client) else r;
                    if (registered != 0) {
                        lio.tcpClose(client);
                        return uvError(net.Server.AcceptError, registered);
                    }
                    return .{ .handle = client.os_handle, .address = client.peerAddress() };
                }
                if (s.listen_status != 0) {
                    const status = s.listen_status;
                    s.listen_status = 0;
                    return uvError(net.Server.AcceptError, status);
                }
                s.accept_waiters.insert(fiber);
                switch (lio.suspendCurrent(.socket, true)) {
                    .normal, .timeout => {},
                    .canceled => return error.Canceled,
                    // The listening socket was closed: do not touch it.
                    .closed => return error.SocketNotListening,
                }
            }
        }

        pub fn netConnectIp(
            userdata: ?*anyopaque,
            address: *const net.IpAddress,
            options: net.IpAddress.ConnectOptions,
        ) net.IpAddress.ConnectError!net.Socket {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            if (options.mode != .stream or (options.protocol orelse .tcp) != .tcp) {
                return Forward("netConnectIp").call(userdata, .{ address, options });
            }
            const fiber = lio.currentFiber();
            try fiber.checkCancel();

            var status: c_int = 0;
            const s = lio.tcpCreate(addressFamily(address), &status) orelse
                return uvError(net.IpAddress.ConnectError, status);
            var storage: Io.Threaded.PosixAddress = undefined;
            var op: TcpSocket.ConnectOp = .{ .fiber = fiber };
            op.req.data = &op;
            const r = uv.uv_tcp_connect(&op.req, &s.tcp, uvAddress(address, &storage), TcpSocket.onConnect);
            if (r != 0) {
                lio.tcpClose(s);
                return uvError(net.IpAddress.ConnectError, r);
            }
            if (options.timeout.toDurationFromNow(lio.io())) |d| startTimer(fiber, d.raw);

            // Canceling or timing out closes the socket; libuv then completes the request with
            // UV_ECANCELED. Until then `op` must stay alive, and afterwards `s` is gone.
            var interrupted: ?enum { canceled, timeout } = null;
            var closed = false;
            while (op.status == null) {
                switch (lio.suspendCurrent(.socket, interrupted == null)) {
                    .normal, .closed => continue,
                    .canceled => interrupted = .canceled,
                    .timeout => interrupted = .timeout,
                }
                if (op.status == null and !closed) {
                    lio.tcpClose(s);
                    closed = true;
                }
            }
            if (closed) {
                return switch (interrupted orelse .canceled) {
                    .canceled => error.Canceled,
                    .timeout => error.Timeout,
                };
            }
            // Connected (or failed) before the interruption could take effect.
            if (interrupted == .canceled) fiber.cancel = .requested;

            const registered = if (op.status.? == 0) lio.tcpRegister(s) else op.status.?;
            if (registered != 0) {
                lio.tcpClose(s);
                return uvError(net.IpAddress.ConnectError, registered);
            }
            return .{ .handle = s.os_handle, .address = address.* };
        }

        pub fn netClose(userdata: ?*anyopaque, sockets: []const net.Socket) void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            for (sockets) |*socket| {
                if (lio.findSocket(socket.handle)) |s| {
                    lio.tcpClose(s);
                } else {
                    Forward("netClose").call(userdata, .{socket[0..1]});
                }
            }
        }

        pub fn netWriteFile(
            userdata: ?*anyopaque,
            handle: net.Socket.Handle,
            header: []const u8,
            file_reader: *Io.File.Reader,
            limit: Io.Limit,
        ) net.Stream.Writer.WriteFileError!usize {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            // No zero-copy path for libuv sockets: the writer falls back to read + write.
            if (lio.findSocket(handle) != null) return error.Unimplemented;
            return Forward("netWriteFile").call(userdata, .{ handle, header, file_reader, limit });
        }

        pub fn netLookup(
            userdata: ?*anyopaque,
            host_name: net.HostName,
            resolved: *Io.Queue(net.HostName.LookupResult),
            options: net.HostName.LookupOptions,
        ) net.HostName.LookupError!void {
            const lio: *Libuv = @ptrCast(@alignCast(userdata));
            const fiber = lio.current orelse return Forward("netLookup").call(userdata, .{ host_name, resolved, options });
            defer resolved.close(lio.io());
            lio.lookup(fiber, host_name, resolved, options) catch |err| switch (err) {
                error.Closed => unreachable, // `resolved` must not be closed until `netLookup` returns
                else => |e| return e,
            };
        }
    };

    // ---------------------------------------------------------------------------------------
    // Operations performed by the fallback `Io.Threaded`.

    /// Operations that never block for long, run on the calling thread.
    const run_inline = [_][]const u8{
        "crashHandler",         "now",                         "clockResolution",
        "random",               "randomSecure",                "lockStderr",
        "tryLockStderr",        "unlockStderr",                "processExecutablePath",
        "processCurrentPath",   "processSetCurrentDir",        "processSetCurrentPath",
        "processReplace",       "progressParentFile",          "inheritParentDir",
        "inheritParentFile",    "fileClose",                   "dirClose",
        "netClose",             "netShutdown",                 "childKill",
        "fileMemoryMapDestroy", "netInterfaceName",            "netInterfaceNameResolve",
        "fileIsTty",            "fileSupportsAnsiEscapeCodes", "fileEnableAnsiEscapeCodes",
    };

    fn runsInline(comptime name: []const u8) bool {
        for (run_inline) |inline_name| {
            if (std.mem.eql(u8, inline_name, name)) return true;
        }
        return false;
    }

    const Backend = enum {
        run_inline,
        /// File system operations.
        uv_pool,
        /// Operations that may block indefinitely; `Io.Threaded`'s pool grows, libuv's does not.
        threaded,
    };

    fn backendOf(comptime name: []const u8) Backend {
        if (runsInline(name)) return .run_inline;
        if (std.mem.startsWith(u8, name, "dir") or std.mem.startsWith(u8, name, "file")) return .uv_pool;
        return .threaded;
    }

    fn canReturnCanceled(comptime R: type) bool {
        const E = switch (@typeInfo(R)) {
            .error_union => |eu| eu.error_set,
            else => return false,
        };
        const names = @typeInfo(E).error_set.error_names orelse return true;
        for (names) |err_name| {
            if (std.mem.eql(u8, err_name, "Canceled")) return true;
        }
        return false;
    }

    /// Generates a `VTable` function that forwards `name` to the fallback `Io.Threaded`,
    /// either on the calling thread or on one of its workers.
    fn Forward(comptime name: []const u8) type {
        const Fn = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
        const info = @typeInfo(Fn).@"fn";
        const R = info.return_type.?;
        const P = info.param_types;
        const backend = backendOf(name);
        const cancelable = canReturnCanceled(R);

        return struct {
            fn call(userdata: ?*anyopaque, args: anytype) R {
                const lio: *Libuv = @ptrCast(@alignCast(userdata));
                const fallback = lio.fallback.io();
                const target = @field(fallback.vtable, name);
                if (backend == .run_inline) return @call(.auto, target, .{fallback.userdata} ++ args);

                const fiber = lio.current orelse return @call(.auto, target, .{fallback.userdata} ++ args);
                if (cancelable) {
                    fiber.checkCancel() catch return error.Canceled;
                }

                if (backend == .uv_pool) return callOnUvPool(lio, fiber, args);

                const Job = struct {
                    lio: *Libuv,
                    fiber: *Fiber,
                    args: @TypeOf(args),
                    result: R = undefined,

                    fn run(context: *const anyopaque) void {
                        const job: *@This() = @as(*const *@This(), @ptrCast(@alignCast(context))).*;
                        const l = job.lio;
                        const f = job.fiber;
                        const fb = l.fallback.io();
                        job.result = @call(.auto, @field(fb.vtable, name), .{fb.userdata} ++ job.args);
                        // `job` lives on the fiber's stack: it may be gone once the fiber resumes.
                        l.postRemote(f);
                    }
                };
                var job: Job = .{ .lio = lio, .fiber = fiber, .args = args };
                const job_ptr: *Job = &job;
                fallback.vtable.groupConcurrent(fallback.userdata, &lio.offload_group, @ptrCast(&job_ptr), .of(*Job), Job.run) catch {
                    // No worker available: perform the operation here, blocking the loop.
                    return @call(.auto, target, .{fallback.userdata} ++ args);
                };
                _ = lio.suspendCurrent(.offload, false);
                return job.result;
            }

            /// Performs the operation on libuv's thread pool. While it is still queued, a
            /// cancel request removes it from the queue.
            fn callOnUvPool(lio: *Libuv, fiber: *Fiber, args: anytype) R {
                const Job = struct {
                    req: uv.uv_work_t = undefined,
                    lio: *Libuv,
                    fiber: *Fiber,
                    args: @TypeOf(args),
                    result: R = undefined,
                    status: ?c_int = null,

                    fn work(req: [*c]uv.uv_work_t) callconv(.c) void {
                        const job: *@This() = @alignCast(@fieldParentPtr("req", @as(*uv.uv_work_t, req)));
                        const fb = job.lio.fallback.io();
                        job.result = @call(.auto, @field(fb.vtable, name), .{fb.userdata} ++ job.args);
                    }

                    fn after(req: [*c]uv.uv_work_t, status: c_int) callconv(.c) void {
                        const job: *@This() = @alignCast(@fieldParentPtr("req", @as(*uv.uv_work_t, req)));
                        job.status = status;
                        job.lio.wake(job.fiber, .normal);
                        job.lio.drain();
                    }
                };
                var job: Job = .{ .lio = lio, .fiber = fiber, .args = args };
                if (uv.uv_queue_work(lio.loop, &job.req, Job.work, Job.after) != 0) {
                    const fallback = lio.fallback.io();
                    return @call(.auto, @field(fallback.vtable, name), .{fallback.userdata} ++ args);
                }

                var cancel_tried = false;
                while (job.status == null) {
                    if (lio.suspendCurrent(.offload, cancelable and !cancel_tried) == .canceled) {
                        cancel_tried = true;
                        // Succeeds only if no thread has started it; otherwise the request stays
                        // pending for the next cancelation point.
                        if (uv.uv_cancel(@ptrCast(&job.req)) != 0) fiber.cancel = .requested;
                    }
                }
                if (cancelable and job.status.? == uv.UV_ECANCELED) return error.Canceled;
                return job.result;
            }

            const function = switch (P.len) {
                1 => struct {
                    fn f(ud: ?*anyopaque) R {
                        return call(ud, .{});
                    }
                }.f,
                2 => struct {
                    fn f(ud: ?*anyopaque, a: P[1].?) R {
                        return call(ud, .{a});
                    }
                }.f,
                3 => struct {
                    fn f(ud: ?*anyopaque, a: P[1].?, b: P[2].?) R {
                        return call(ud, .{ a, b });
                    }
                }.f,
                4 => struct {
                    fn f(ud: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?) R {
                        return call(ud, .{ a, b, c });
                    }
                }.f,
                5 => struct {
                    fn f(ud: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?) R {
                        return call(ud, .{ a, b, c, d });
                    }
                }.f,
                6 => struct {
                    fn f(ud: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?, e: P[5].?) R {
                        return call(ud, .{ a, b, c, d, e });
                    }
                }.f,
                7 => struct {
                    fn f(ud: ?*anyopaque, a: P[1].?, b: P[2].?, c: P[3].?, d: P[4].?, e: P[5].?, g: P[6].?) R {
                        return call(ud, .{ a, b, c, d, e, g });
                    }
                }.f,
                else => @compileError("unsupported number of parameters in Io.VTable." ++ name),
            };
        };
    }

    pub const vtable: Io.VTable = blk: {
        @setEvalBranchQuota(100_000);
        var vt: Io.VTable = undefined;
        for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
            @field(vt, name) = if (@hasDecl(native, name)) // must be `pub` to be seen
                &@field(native, name)
            else
                &Forward(name).function;
        }
        break :blk vt;
    };
};
