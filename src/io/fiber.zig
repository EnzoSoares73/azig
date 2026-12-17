//! The fibers the libuv `Io` runs its tasks on (see `libuv.zig`), and the lists they wait in.

const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Libuv = @import("libuv.zig").Libuv;
const max_task_align = @import("libuv.zig").max_task_align;
const OffloadPool = @import("offload_pool.zig").OffloadPool;

const is_windows = builtin.os.tag == .windows;

/// Fibers waiting for something (a futex, a connection), oldest first. `wake` removes a fiber.
pub const WaitList = struct {
    list: std.DoublyLinkedList = .{},

    pub fn insert(w: *WaitList, fiber: *Fiber) void {
        assert(fiber.wait_list == null);
        fiber.wait_list = w;
        w.list.append(&fiber.wait_node);
    }

    pub fn remove(w: *WaitList, fiber: *Fiber) void {
        assert(fiber.wait_list == w);
        w.list.remove(&fiber.wait_node);
        fiber.wait_node = .{};
        fiber.wait_list = null;
    }

    pub fn oldest(w: *const WaitList) ?*Fiber {
        const node = w.list.first orelse return null;
        return @as(*Fiber, @fieldParentPtr("wait_node", node));
    }
};

/// Saves the running context in `old` and resumes `new`.
///
/// On x86_64, std's inline `contextSwitch` is unsafe: LLVM ignores its `zmm` clobbers without
/// AVX-512, so values kept in `xmm` registers across the switch come back as garbage, and its
/// input register is also declared clobbered. There it is a C call instead, which has the caller
/// save every `xmm` register.
pub inline fn switchContext(old: *Io.fiber.Context, new: *Io.fiber.Context) void {
    if (builtin.cpu.arch == .x86_64) {
        const call: *const fn (old: *Io.fiber.Context, new: *Io.fiber.Context) callconv(.c) void = @ptrCast(&switchX86_64);
        call(old, new);
    } else {
        _ = Io.fiber.contextSwitch(&.{ .old = old, .new = new });
    }
}

/// System V ABI: `old` in rdi, `new` in rsi; rbx, rbp and r12-r15 belong to the caller.
fn switchX86_64() callconv(.naked) void {
    comptime {
        const Context = Io.fiber.Context;
        assert(@offsetOf(Context, "rsp") == 0 and @offsetOf(Context, "rbp") == 8 and @offsetOf(Context, "rip") == 16);
    }
    asm volatile (
        \\ pushq %%rbx
        \\ pushq %%r12
        \\ pushq %%r13
        \\ pushq %%r14
        \\ pushq %%r15
        \\ leaq 0f(%%rip), %%rax
        \\ movq %%rsp, 0(%%rdi)
        \\ movq %%rbp, 8(%%rdi)
        \\ movq %%rax, 16(%%rdi)
        \\ movq 0(%%rsi), %%rsp
        \\ movq 8(%%rsi), %%rbp
        \\ jmpq *16(%%rsi)
        \\0:
        \\ popq %%r15
        \\ popq %%r14
        \\ popq %%r13
        \\ popq %%r12
        \\ popq %%rbx
        \\ retq
    );
}

pub const Fiber = struct {
    lio: *Libuv,
    allocator: Allocator,
    platform: Platform,
    /// Used by `sleep` and futex timeouts. Initialized for the fiber's whole lifetime.
    timer: uv.uv_timer_t,
    timer_active: bool = false,

    state: State = .idle,
    kind: Kind = .detached,

    /// The task's arguments, followed by its result.
    buffer: []align(max_task_align.toByteUnits()) u8 = &.{},
    result_offset: usize = 0,
    start_future: ?*const fn (context: *const anyopaque, result: *anyopaque) void = null,
    start_group: ?*const fn (context: *const anyopaque) void = null,
    detached_start: ?*const fn (arg: *anyopaque) void = null,
    detached_finish: ?*const fn (arg: *anyopaque) void = null,
    detached_arg: ?*anyopaque = null,
    /// The `arg` of the detached task this task descends from; null for tasks started
    /// outside of any task.
    owner: ?*anyopaque = null,
    /// The job `offload` is waiting for, while it waits.
    offload_job: ?*OffloadPool.Job = null,

    /// The fiber waiting for this future to finish.
    awaiter: ?*Fiber = null,
    group: ?*Io.Group = null,
    group_prev: ?*Fiber = null,
    group_next: ?*Fiber = null,

    cancel: CancelStatus = .none,
    protection: Io.CancelProtection = .unblocked,

    wait: Wait = .none,
    wait_cancelable: bool = false,
    woke: Woke = .normal,
    futex_address: usize = 0,
    /// The list the fiber is waiting in (a futex bucket, a socket's accept queue), if any.
    wait_list: ?*WaitList = null,
    wait_node: std.DoublyLinkedList.Node = .{},

    /// Ready queue or idle list.
    queue_node: std.DoublyLinkedList.Node = .{},
    /// Completion stack filled by worker threads.
    remote_next: ?*Fiber = null,

    pub const State = enum { idle, ready, running, waiting, finished };
    pub const Kind = enum { future, group, detached };
    const CancelStatus = enum { none, requested, acknowledged };
    pub const Wait = enum { none, futex, sleep, await, group_await, offload, offload_pool, yield, socket, dns };
    /// `closed`: the socket the fiber was waiting on was closed.
    pub const Woke = enum { normal, timeout, canceled, closed };

    const Platform = if (is_windows) *anyopaque else struct {
        context: Io.fiber.Context,
        stack: []align(std.heap.page_size_min) u8,
    };

    pub fn fromQueueNode(node: ?*std.DoublyLinkedList.Node) ?*Fiber {
        const n = node orelse return null;
        return @as(*Fiber, @fieldParentPtr("queue_node", n));
    }

    pub fn create(lio: *Libuv) error{OutOfMemory}!*Fiber {
        const fiber = try lio.allocator.create(Fiber);
        errdefer lio.allocator.destroy(fiber);
        fiber.* = .{
            .lio = lio,
            .allocator = lio.allocator,
            .platform = undefined,
            .timer = undefined,
        };

        if (is_windows) {
            fiber.platform = win.CreateFiberEx(0, lio.options.stack_size, win.FIBER_FLAG_FLOAT_SWITCH, windowsEntry, fiber) orelse
                return error.OutOfMemory;
        } else {
            const stack = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), lio.options.stack_size);
            protectGuardPage(stack);
            fiber.platform = .{ .context = initialContext(stack, fiber), .stack = stack };
        }
        errdefer fiber.freeStack();

        if (uv.uv_timer_init(lio.loop, &fiber.timer) != 0) return error.OutOfMemory;
        fiber.timer.data = fiber;
        return fiber;
    }

    /// Frees the fiber. Its memory is released once its timer has finished closing.
    pub fn destroy(fiber: *Fiber) void {
        fiber.freeStack();
        if (fiber.buffer.len > 0) fiber.allocator.free(fiber.buffer);
        fiber.buffer = &.{};
        uv.uv_close(@ptrCast(&fiber.timer), onTimerClosed);
    }

    fn onTimerClosed(handle: [*c]uv.uv_handle_t) callconv(.c) void {
        const fiber: *Fiber = @ptrCast(@alignCast(handle.*.data));
        fiber.allocator.destroy(fiber);
    }

    fn freeStack(fiber: *Fiber) void {
        if (is_windows) {
            win.DeleteFiber(fiber.platform);
        } else {
            // In debug builds `free` overwrites the whole slice with 0xAA, which faults on the
            // PROT_NONE guard page: make it writable again first.
            setGuardPage(fiber.platform.stack, .{ .READ = true, .WRITE = true });
            std.heap.page_allocator.free(fiber.platform.stack);
        }
    }

    pub fn prepareTask(fiber: *Fiber, context: []const u8, result_len: usize) error{OutOfMemory}!void {
        const result_offset = max_task_align.forward(context.len);
        const total = result_offset + result_len;
        if (fiber.buffer.len < total) {
            if (fiber.buffer.len > 0) fiber.allocator.free(fiber.buffer);
            fiber.buffer = &.{};
            fiber.buffer = try fiber.allocator.alignedAlloc(u8, max_task_align, total);
        }
        @memcpy(fiber.buffer[0..context.len], context);
        fiber.result_offset = result_offset;
    }

    fn contextPointer(fiber: *Fiber) *const anyopaque {
        return fiber.buffer.ptr;
    }

    pub fn resultBytes(fiber: *Fiber, len: usize) []u8 {
        return fiber.buffer[fiber.result_offset..][0..len];
    }

    pub fn checkCancel(fiber: *Fiber) Io.Cancelable!void {
        if (fiber.protection == .blocked) return;
        if (fiber.cancel == .requested) {
            fiber.cancel = .acknowledged;
            return error.Canceled;
        }
    }

    /// Body of every fiber. A fiber is reused for one task after another: after a task, it
    /// switches back to the loop, and resumes here once it is given a new task.
    fn main(fiber: *Fiber) noreturn {
        while (true) {
            switch (fiber.kind) {
                .future => fiber.start_future.?(fiber.contextPointer(), fiber.buffer[fiber.result_offset..].ptr),
                .group => fiber.start_group.?(fiber.contextPointer()),
                .detached => fiber.detached_start.?(fiber.detached_arg.?),
            }
            fiber.state = .finished;
            fiber.lio.yieldToMain(fiber);
        }
    }

    fn windowsEntry(param: ?*anyopaque) callconv(.winapi) void {
        main(@ptrCast(@alignCast(param.?)));
    }

    /// The first switch to a new fiber jumps to `posixEntry` with the stack pointer just
    /// below a slot holding the fiber's address (the same layout std's evented Io uses).
    fn initialContext(stack: []align(std.heap.page_size_min) u8, fiber: *Fiber) Io.fiber.Context {
        const top = @intFromPtr(stack.ptr) + stack.len;
        const slot = std.mem.alignBackward(usize, top - 2 * @sizeOf(usize), 16);
        @as(**Fiber, @ptrFromInt(slot)).* = fiber;
        return switch (builtin.cpu.arch) {
            .x86_64 => blk: {
                // Fake return address slot, so the entry sees the usual call-site alignment.
                @as(*usize, @ptrFromInt(slot - 8)).* = 0;
                break :blk .{ .rsp = slot - 8, .rbp = 0, .rip = @intFromPtr(&posixEntry) };
            },
            .aarch64, .riscv64 => .{ .sp = slot, .fp = 0, .pc = @intFromPtr(&posixEntry) },
            else => |arch| @compileError("unsupported architecture: " ++ @tagName(arch)),
        };
    }

    fn posixEntry() callconv(.naked) void {
        switch (builtin.cpu.arch) {
            .aarch64 => asm volatile (
                \\ mov x0, sp
                \\ b %[call]
                :
                : [call] "X" (&posixCall),
            ),
            .riscv64 => asm volatile (
                \\ mv a0, sp
                \\ tail %[call]@plt
                :
                : [call] "X" (&posixCall),
            ),
            .x86_64 => asm volatile (
                \\ leaq 8(%%rsp), %%rdi
                \\ jmp %[call:P]
                :
                : [call] "X" (&posixCall),
            ),
            else => |arch| @compileError("unsupported architecture: " ++ @tagName(arch)),
        }
    }

    fn posixCall(slot: *const *Fiber) callconv(.withStackAlign(.c, 16)) noreturn {
        main(slot.*);
    }

    fn protectGuardPage(stack: []align(std.heap.page_size_min) u8) void {
        // The stack grows down: an overflow hits the lowest page and faults instead of
        // corrupting whatever memory comes before the stack.
        setGuardPage(stack, .{});
    }

    fn setGuardPage(stack: []align(std.heap.page_size_min) u8, prot: std.posix.PROT) void {
        if (builtin.link_libc) {
            _ = std.c.mprotect(@ptrCast(stack.ptr), std.heap.pageSize(), prot);
        } else if (builtin.os.tag == .linux) {
            _ = std.os.linux.mprotect(stack.ptr, std.heap.pageSize(), prot);
        }
    }
};

pub const win = struct {
    pub const FIBER_FLAG_FLOAT_SWITCH: u32 = 0x1;
    const StartRoutine = *const fn (?*anyopaque) callconv(.winapi) void;

    pub extern "kernel32" fn CreateFiberEx(commit_size: usize, reserve_size: usize, flags: u32, start: StartRoutine, parameter: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn DeleteFiber(fiber: *anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn SwitchToFiber(fiber: *anyopaque) callconv(.winapi) void;
    pub extern "kernel32" fn ConvertThreadToFiberEx(parameter: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) c_int;
    pub extern "kernel32" fn IsThreadAFiber() callconv(.winapi) c_int;

    pub fn getCurrentFiber() *anyopaque {
        return std.os.windows.teb().NtTib.DUMMYUNIONNAME.FiberData;
    }
};
