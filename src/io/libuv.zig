//! An `std.Io` whose tasks run as fibers on a libuv event loop.
//!
//! TCP and DNS use libuv, files use std's implementation on libuv's thread pool, and everything
//! else falls back to `Io.Threaded`.
//!
//! Use the `Io` only from its own tasks. Code that blocks without going through it blocks the whole
//! loop: move it to other threads with `offload`.

const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const util = @import("../util.zig");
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

pub const max_task_align: Alignment = .@"64";
const futex_bucket_count = 64;

pub const Options = struct {
    stack_size: usize,
    /// 0 disables the check.
    stall_threshold_ns: u64 = 0,
    /// Called on the loop's own context, with the task's owner (see `spawnDetached`).
    on_stall: ?*const fn (owner: ?*anyopaque, duration_ns: u64) void = null,
    offload_pool: ?*OffloadPool = null,
};

pub fn yield(io: Io) Io.Cancelable!void {
    const lio = Libuv.fromIo(io) orelse return io.checkCancel();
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

/// An `Io` that works from any thread, for code `offload` runs.
pub fn threadedIo(io: Io) Io {
    const lio = Libuv.fromIo(io) orelse return io;
    return lio.fallback.io();
}

pub fn Offloaded(comptime Func: type) type {
    const R = @typeInfo(Func).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |eu| (eu.error_set || Io.Cancelable)!eu.payload,
        else => Io.Cancelable!R,
    };
}

/// Runs `func(args)` on the offload pool, suspending only the calling task. `func` must be
/// thread-safe and must not use `io`. Once started, it can't be canceled.
pub fn offload(io: Io, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) Offloaded(@TypeOf(func)) {
    const lio = Libuv.fromIo(io) orelse return @call(.auto, func, args);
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
            // `self` may be gone once the fiber resumes.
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

pub const InitError = error{IoInitFailed};

/// Only valid until its finish callback has run.
pub const Task = *Fiber;

pub const Libuv = struct {
    allocator: Allocator,
    loop: *uv.uv_loop_t,
    options: Options,
    fallback: Io.Threaded,
    offload_group: Io.Group = .init,
    loop_thread: std.Thread.Id,

    main: MainContext,
    converted_thread: bool = false,
    current: ?*Fiber = null,

    ready: std.DoublyLinkedList = .{},
    draining: bool = false,
    /// Active while fibers are ready, so the loop does not block in its poll phase.
    idle: uv.uv_idle_t = undefined,
    idle_active: bool = false,
    /// Referenced while tasks are alive, to keep the loop running.
    wake_signal: uv.uv_async_t = undefined,
    remote_head: ?*Fiber = null,
    live: usize = 0,
    offloads_in_flight: usize = 0,
    /// Resumed in the check phase, after the loop has polled for I/O.
    yielded: WaitList = .{},
    check: uv.uv_check_t = undefined,
    check_active: bool = false,

    idle_fibers: std.DoublyLinkedList = .{},
    idle_count: usize = 0,
    busy_count: usize = 0,
    busy_peak: usize = 0,
    futex_buckets: [futex_bucket_count]WaitList = @splat(.{}),
    sockets: std.AutoHashMapUnmanaged(usize, *TcpSocket) = .empty,

    const MainContext = if (is_windows) *anyopaque else Io.fiber.Context;

    /// Must be called on the loop's thread. The instance must not move afterwards.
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

    /// Every task must have finished. The loop must run once more to close the handles.
    pub fn deinit(lio: *Libuv) void {
        if (lio.live != 0) {
            logger.err("{d} task(s) still running at shutdown; their memory is leaked", .{lio.live});
        }

        // A worker's last step uses `wake_signal`: keep it open until all are done.
        lio.offload_group.await(lio.fallback.io()) catch {};
        // Same for offload pool threads, which may still be in `postRemote`.
        while (@atomicLoad(usize, &lio.offloads_in_flight, .acquire) != 0) std.Thread.yield() catch {};

        uv.uv_close(@ptrCast(&lio.idle), null);
        uv.uv_close(@ptrCast(&lio.check), null);
        uv.uv_close(@ptrCast(&lio.wake_signal), null);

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

    fn fromIo(io_: Io) ?*Libuv {
        return if (io_.vtable == &vtable) fromUserdata(io_.userdata) else null;
    }

    fn fromUserdata(userdata: ?*anyopaque) *Libuv {
        return @ptrCast(@alignCast(userdata));
    }

    /// Runs `start(arg)` as a task, then `finish(arg)` on the loop's own context. Loop thread only.
    /// `owner` is what `on_stall` reports for this task and its descendants.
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

    pub fn cancelTask(lio: *Libuv, task: Task) void {
        lio.requestCancel(task);
    }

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

    /// Same policy as `ReusePool.prune`.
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

    /// Runs ready fibers now instead of in the next idle phase. Loop context only.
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
            // Must precede onFinished, which may free the owner.
            if (check_stalls) {
                const ran = uv.uv_hrtime() -| started;
                if (ran >= lio.options.stall_threshold_ns) lio.options.on_stall.?(fiber.owner, ran);
            }
            if (fiber.state == .finished) lio.onFinished(fiber);
        }

        if (lio.yielded.oldest() == null) {
            if (lio.idle_active) {
                _ = uv.uv_idle_stop(&lio.idle);
                lio.idle_active = false;
            }
            // An active check handle would keep the loop blocked in its poll.
            if (lio.check_active) {
                _ = uv.uv_check_stop(&lio.check);
                lio.check_active = false;
            }
        }
    }

    fn onFinished(lio: *Libuv, fiber: *Fiber) void {
        lio.liveDec();
        switch (fiber.kind) {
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
            fiber_file.switchContext(&lio.main, &fiber.platform.context);
        }
    }

    pub fn yieldToMain(lio: *Libuv, fiber: *Fiber) void {
        if (is_windows) {
            win.SwitchToFiber(lio.main);
        } else {
            fiber_file.switchContext(&fiber.platform.context, &lio.main);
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
        _ = uv.uv_timer_start(&fiber.timer, onTimer, util.milliseconds(duration), 0);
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
            // A started job can't be abandoned: the cancelation stays pending until it is done.
            if (lio.options.offload_pool.?.remove(fiber.offload_job.?)) lio.wake(fiber, .canceled);
            return;
        }
        if (fiber.state == .waiting and fiber.wait_cancelable and fiber.protection == .unblocked) {
            lio.wake(fiber, .canceled);
        }
    }

    fn offloadDone(lio: *Libuv) void {
        _ = @atomicRmw(usize, &lio.offloads_in_flight, .Sub, 1, .release);
    }

    fn postRemote(lio: *Libuv, fiber: *Fiber) void {
        var head = @atomicLoad(?*Fiber, &lio.remote_head, .monotonic);
        while (true) {
            fiber.remote_next = head;
            head = @cmpxchgWeak(?*Fiber, &lio.remote_head, head, fiber, .release, .monotonic) orelse break;
        }
        _ = uv.uv_async_send(&lio.wake_signal);
    }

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
        // The stack is LIFO; wake fibers in completion order.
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

    // Groups. `Io.Group.state` holds the first running task. `Io.Group.token` is null when none is
    // running, otherwise the waiting fiber, or the instance if none waits.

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

    // TCP sockets. Those not in `sockets` (UDP, Unix) are left to the fallback.

    pub fn findSocket(lio: *Libuv, handle: net.Socket.Handle) ?*TcpSocket {
        return lio.sockets.get(socketKey(handle));
    }

    /// `family` is `AF_UNSPEC` for a socket `uv_accept` will fill in.
    fn tcpCreate(lio: *Libuv, comptime E: type, family: c_int) E!*TcpSocket {
        const s = lio.allocator.create(TcpSocket) catch return uvError(E, uv.UV_ENOMEM);
        errdefer lio.allocator.destroy(s);
        s.* = .{ .lio = lio, .allocator = lio.allocator };
        const r = uv.uv_tcp_init_ex(lio.loop, &s.tcp, @intCast(family));
        if (r != 0) return uvError(E, r);
        s.tcp.data = s;
        return s;
    }

    fn tcpRegister(lio: *Libuv, s: *TcpSocket) c_int {
        var fd: uv.uv_os_fd_t = undefined;
        const r = uv.uv_fileno(@ptrCast(&s.tcp), &fd);
        if (r != 0) return r;
        s.os_handle = socketHandleFromUv(fd);
        lio.sockets.put(lio.allocator, socketKey(s.os_handle), s) catch return uv.UV_ENOMEM;
        s.registered = true;
        return 0;
    }

    /// Waiting fibers wake up with `closed`. Memory is freed once libuv has closed it.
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
        assert(s.read_op == null);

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

    const WriteBuffers = struct {
        items: [max_write_buffers]uv.uv_buf_t = undefined,
        count: c_uint = 0,
        total: usize = 0,

        fn add(b: *WriteBuffers, bytes: []const u8) void {
            if (bytes.len == 0 or b.count == b.items.len) return;
            const len: c_uint = @intCast(@min(bytes.len, std.math.maxInt(c_uint)));
            b.items[b.count] = uv.uv_buf_init(@constCast(bytes.ptr), len);
            b.count += 1;
            b.total += len;
        }
    };

    fn tcpWrite(lio: *Libuv, s: *TcpSocket, o: Io.Operation.NetWrite) Io.Cancelable!Io.Operation.NetWrite.Result {
        const Result = Io.Operation.NetWrite.Result;
        var bufs: WriteBuffers = .{};
        bufs.add(o.header);
        if (o.data.len > 0) {
            for (o.data[0 .. o.data.len - 1]) |bytes| bufs.add(bytes);
            const last = o.data[o.data.len - 1];
            // Short writes are allowed: the caller writes the rest later.
            if (last.len > 0) for (0..o.splat) |_| {
                if (bufs.count == bufs.items.len) break;
                bufs.add(last);
            };
        }
        if (bufs.total == 0) return 0;

        const tried = uv.uv_try_write(s.stream(), &bufs.items, bufs.count);
        if (tried > 0) return @as(usize, @intCast(tried));
        if (tried < 0 and tried != uv.UV_EAGAIN and tried != uv.UV_ENOSYS) {
            return @as(Result, uvError(Io.Operation.NetWrite.Error, tried));
        }

        const fiber = lio.currentFiber();
        var op: TcpSocket.WriteOp = .{ .fiber = fiber };
        op.req.data = &op;
        const r = uv.uv_write(&op.req, s.stream(), &bufs.items, bufs.count, TcpSocket.onWrite);
        if (r != 0) return @as(Result, uvError(Io.Operation.NetWrite.Error, r));
        // libuv uses the buffers until the write completes, so it can't be canceled.
        while (op.status == null) _ = lio.suspendCurrent(.socket, false);
        if (op.status.? != 0) return @as(Result, uvError(Io.Operation.NetWrite.Error, op.status.?));
        return bufs.total;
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

    // Natively implemented `Io.VTable` functions

    pub const native = struct {
        pub fn async(
            userdata: ?*anyopaque,
            result: []u8,
            result_alignment: Alignment,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ) ?*Io.AnyFuture {
            return concurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
                start(context.ptr, result.ptr);
                return null;
            };
        }

        pub fn concurrent(
            userdata: ?*anyopaque,
            result_len: usize,
            result_alignment: Alignment,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ) Io.ConcurrentError!*Io.AnyFuture {
            const lio = fromUserdata(userdata);
            const fiber = lio.spawn(.future, context, context_alignment, result_len, result_alignment) catch
                return error.ConcurrencyUnavailable;
            fiber.start_future = start;
            lio.schedule(fiber);
            return @ptrCast(fiber);
        }

        pub fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
            _ = result_alignment;
            const lio = fromUserdata(userdata);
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
            const lio = fromUserdata(userdata);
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
            groupConcurrent(userdata, group, context, context_alignment, start) catch start(context.ptr);
        }

        pub fn groupConcurrent(
            userdata: ?*anyopaque,
            group: *Io.Group,
            context: []const u8,
            context_alignment: Alignment,
            start: *const fn (context: *const anyopaque) void,
        ) Io.ConcurrentError!void {
            const lio = fromUserdata(userdata);
            const fiber = lio.spawn(.group, context, context_alignment, 0, .@"1") catch
                return error.ConcurrencyUnavailable;
            fiber.start_group = start;
            lio.groupAdd(group, fiber);
            lio.schedule(fiber);
        }

        pub fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
            _ = token;
            const lio = fromUserdata(userdata);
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
            const lio = fromUserdata(userdata);
            if (groupHead(group) == null) {
                group.token.store(null, .monotonic);
                return;
            }
            lio.groupCancelMembers(group);
            group.token.store(lio.currentFiber(), .monotonic);
            while (groupHead(group) != null) _ = lio.suspendCurrent(.group_await, false);
        }

        pub fn recancel(userdata: ?*anyopaque) void {
            const lio = fromUserdata(userdata);
            const fiber = lio.currentFiber();
            assert(fiber.cancel == .acknowledged);
            fiber.cancel = .requested;
        }

        pub fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
            const lio = fromUserdata(userdata);
            const fiber = lio.current orelse return .unblocked;
            const old = fiber.protection;
            fiber.protection = new;
            return old;
        }

        pub fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
            const lio = fromUserdata(userdata);
            const fiber = lio.current orelse return;
            return fiber.checkCancel();
        }

        pub fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
            const lio = fromUserdata(userdata);
            return lio.futexWaitInner(ptr, expected, timeout, true);
        }

        pub fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
            const lio = fromUserdata(userdata);
            lio.futexWaitInner(ptr, expected, .none, false) catch unreachable;
        }

        pub fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
            const lio = fromUserdata(userdata);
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
            const lio = fromUserdata(userdata);
            const fiber = lio.current orelse {
                // Not in a task: block the thread.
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
            const lio = fromUserdata(userdata);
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
            const lio = fromUserdata(userdata);
            if (options.mode != .stream or options.protocol != .tcp) {
                return Forward("netListenIp").call(userdata, .{ address, options });
            }
            lio.assertLoopThread();
            if (lio.current) |fiber| try fiber.checkCancel();

            const s = try lio.tcpCreate(net.IpAddress.ListenError, addressFamily(address));
            var storage: Io.Threaded.PosixAddress = undefined;
            // libuv always sets SO_REUSEADDR; SO_REUSEPORT needs a flag.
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
            const lio = fromUserdata(userdata);
            const s = lio.findSocket(server) orelse return Forward("netAccept").call(userdata, .{ server, options });
            const fiber = lio.currentFiber();
            try fiber.checkCancel();

            while (true) {
                if (s.pending > 0) {
                    const client = try lio.tcpCreate(net.Server.AcceptError, uv.AF_UNSPEC);
                    const r = uv.uv_accept(s.stream(), client.stream());
                    if (r == uv.UV_EAGAIN) {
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
            const lio = fromUserdata(userdata);
            if (options.mode != .stream or (options.protocol orelse .tcp) != .tcp) {
                return Forward("netConnectIp").call(userdata, .{ address, options });
            }
            const fiber = lio.currentFiber();
            try fiber.checkCancel();

            const s = try lio.tcpCreate(net.IpAddress.ConnectError, addressFamily(address));
            var storage: Io.Threaded.PosixAddress = undefined;
            var op: TcpSocket.ConnectOp = .{ .fiber = fiber };
            op.req.data = &op;
            const r = uv.uv_tcp_connect(&op.req, &s.tcp, uvAddress(address, &storage), TcpSocket.onConnect);
            if (r != 0) {
                lio.tcpClose(s);
                return uvError(net.IpAddress.ConnectError, r);
            }
            if (options.timeout.toDurationFromNow(lio.io())) |d| startTimer(fiber, d.raw);

            // Interrupting closes the socket; `op` must stay alive until libuv reports
            // UV_ECANCELED, and then `s` is gone.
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
            const lio = fromUserdata(userdata);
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
            const lio = fromUserdata(userdata);
            // Makes the writer fall back to read + write.
            if (lio.findSocket(handle) != null) return error.Unimplemented;
            return Forward("netWriteFile").call(userdata, .{ handle, header, file_reader, limit });
        }

        pub fn netLookup(
            userdata: ?*anyopaque,
            host_name: net.HostName,
            resolved: *Io.Queue(net.HostName.LookupResult),
            options: net.HostName.LookupOptions,
        ) net.HostName.LookupError!void {
            const lio = fromUserdata(userdata);
            const fiber = lio.current orelse return Forward("netLookup").call(userdata, .{ host_name, resolved, options });
            defer resolved.close(lio.io());
            lio.lookup(fiber, host_name, resolved, options) catch |err| switch (err) {
                error.Closed => unreachable, // `resolved` must not be closed until `netLookup` returns
                else => |e| return e,
            };
        }
    };

    // Operations performed by the fallback `Io.Threaded`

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
        uv_pool,
        /// May block indefinitely: `Io.Threaded`'s pool grows, libuv's does not.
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
        return (E || error{Canceled}) == E;
    }

    fn Forward(comptime name: []const u8) type {
        const Fn = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
        const info = @typeInfo(Fn).@"fn";
        const R = info.return_type.?;
        const P = info.param_types;
        const backend = backendOf(name);
        const cancelable = canReturnCanceled(R);

        return struct {
            fn call(userdata: ?*anyopaque, args: anytype) R {
                const lio = fromUserdata(userdata);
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
                        // `job` may be gone once the fiber resumes.
                        l.postRemote(f);
                    }
                };
                var job: Job = .{ .lio = lio, .fiber = fiber, .args = args };
                const job_ptr: *Job = &job;
                fallback.vtable.groupConcurrent(fallback.userdata, &lio.offload_group, @ptrCast(&job_ptr), .of(*Job), Job.run) catch {
                    // No worker available: block the loop.
                    return @call(.auto, target, .{fallback.userdata} ++ args);
                };
                _ = lio.suspendCurrent(.offload, false);
                return job.result;
            }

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
                        // Fails if already started: the request stays pending for the next
                        // cancelation point.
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
