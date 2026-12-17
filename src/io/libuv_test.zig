const std = @import("std");
const builtin = @import("builtin");
const util = @import("../util.zig");
const Fiber = @import("fiber.zig").Fiber;
const uv = @import("uv");
const Io = std.Io;
const net = Io.net;
const libuv = @import("libuv.zig");
const Libuv = libuv.Libuv;
const yield = libuv.yield;
const offload = libuv.offload;
const OffloadPool = @import("offload_pool.zig").OffloadPool;

const testing = std.testing;

fn runOnLoop(comptime func: fn (Io) anyerror!void) !void {
    return runOnLoopWith(.{}, func);
}

const TestOptions = struct {
    stall_threshold_ns: u64 = 0,
    on_stall: ?*const fn (owner: ?*anyopaque, duration_ns: u64) void = null,
    offload_pool: ?*OffloadPool = null,
};

fn runOnLoopWith(test_options: TestOptions, comptime func: fn (Io) anyerror!void) !void {
    var gpa = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = gpa.deinit();

    var loop: uv.uv_loop_t = undefined;
    try testing.expectEqual(@as(c_int, 0), uv.uv_loop_init(&loop));

    var lio: Libuv = undefined;
    // `testing.tmpDir` and co. need more than 256 KiB of stack in Windows debug builds.
    try lio.init(gpa.allocator(), &loop, .{
        .stack_size = 4 * 1024 * 1024,
        .stall_threshold_ns = test_options.stall_threshold_ns,
        .on_stall = test_options.on_stall,
        .offload_pool = test_options.offload_pool,
    });

    const Root = struct {
        lio: *Libuv,
        result: anyerror!void = {},
        finished: bool = false,

        fn start(arg: *anyopaque) void {
            const root: *@This() = @ptrCast(@alignCast(arg));
            root.result = func(root.lio.io());
        }

        fn finish(arg: *anyopaque) void {
            const root: *@This() = @ptrCast(@alignCast(arg));
            root.finished = true;
        }
    };
    var root: Root = .{ .lio = &lio };
    _ = try lio.spawnDetached(Root.start, Root.finish, &root, &root);
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);

    lio.deinit();
    uv.uv_walk(&loop, struct {
        fn cb(handle: [*c]uv.uv_handle_t, _: ?*anyopaque) callconv(.c) void {
            @import("../util.zig").closeIfOpen(handle, null);
        }
    }.cb, null);
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
    try testing.expectEqual(@as(c_int, 0), uv.uv_loop_close(&loop));

    try testing.expect(root.finished);
    return root.result;
}

fn sleepMs(io: Io, ms: i64) Io.Cancelable!void {
    return Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(ms) }, io);
}

fn elapsedMs(io: Io, since: Io.Clock.Timestamp) i64 {
    return since.untilNow(io).raw.toMilliseconds();
}

fn spinMs(ms: u64) void {
    const start = uv.uv_hrtime();
    while (uv.uv_hrtime() - start < ms * std.time.ns_per_ms) std.atomic.spinLoopHint();
}

const StallLog = struct {
    var count: usize = 0;
    var owners: [8]?*anyopaque = @splat(null);
    var durations: [8]u64 = @splat(0);

    fn reset() void {
        count = 0;
        owners = @splat(null);
        durations = @splat(0);
    }

    fn record(owner: ?*anyopaque, duration_ns: u64) void {
        if (count < owners.len) {
            owners[count] = owner;
            durations[count] = duration_ns;
        }
        count += 1;
    }
};

test "idle fibers are kept until a window goes by that didn't need them" {
    try runOnLoop(struct {
        fn run(io: Io) anyerror!void {
            const lio: *Libuv = @ptrCast(@alignCast(io.userdata));
            const task_count = 300;
            for (0..2) |_| {
                var group: Io.Group = .init;
                for (0..task_count) |_| group.async(io, nap, .{io});
                try group.await(io);
                try testing.expectEqual(task_count, lio.idle_count);
            }

            // Nothing goes in the window that saw the peak, which counts this task too.
            try testing.expectEqual(0, lio.pruneIdle(10));
            try testing.expectEqual(task_count - 9, lio.pruneIdle(10));
            try testing.expectEqual(9, lio.idle_count);

            var group: Io.Group = .init;
            for (0..20) |_| group.async(io, nap, .{io});
            try group.await(io);
            try testing.expectEqual(20, lio.idle_count);
        }

        fn nap(io: Io) Io.Cancelable!void {
            try sleepMs(io, 1);
        }
    }.run);
}

test "a task that runs too long without waiting is reported, with its owner" {
    StallLog.reset();
    try runOnLoopWith(.{ .stall_threshold_ns = 20 * std.time.ns_per_ms, .on_stall = StallLog.record }, struct {
        fn busy(io: Io) Io.Cancelable!void {
            try sleepMs(io, 1); // so the stall is its own run, not its parent's
            spinMs(40);
        }

        fn run(io: Io) anyerror!void {
            var child = io.async(busy, .{io});
            try child.await(io);
            spinMs(40);
        }
    }.run);

    // The child's run and the root's last run, both reported with the root's owner.
    try testing.expectEqual(@as(usize, 2), StallLog.count);
    for (StallLog.owners[0..2], StallLog.durations[0..2]) |owner, duration| {
        try testing.expect(owner != null);
        try testing.expectEqual(StallLog.owners[0], owner);
        try testing.expect(duration >= 40 * std.time.ns_per_ms);
    }
}

test "waiting through the Io is not a stall" {
    StallLog.reset();
    try runOnLoopWith(.{ .stall_threshold_ns = 20 * std.time.ns_per_ms, .on_stall = StallLog.record }, struct {
        fn run(io: Io) anyerror!void {
            for (0..3) |_| {
                spinMs(5);
                try sleepMs(io, 40);
            }
        }
    }.run);
    try testing.expectEqual(@as(usize, 0), StallLog.count);
}

test "a zero threshold turns the stall check off" {
    StallLog.reset();
    try runOnLoopWith(.{ .on_stall = StallLog.record }, struct {
        fn run(_: Io) anyerror!void {
            spinMs(30);
        }
    }.run);
    try testing.expectEqual(@as(usize, 0), StallLog.count);
}

fn spinYieldingMs(io: Io, ms: u64) Io.Cancelable!void {
    const start = uv.uv_hrtime();
    while (uv.uv_hrtime() - start < ms * std.time.ns_per_ms) {
        spinMs(1);
        try yield(io);
    }
}

test "yield lets the other tasks run in the middle of a computation" {
    try runOnLoop(struct {
        fn tick(io: Io, ticks: *usize) Io.Cancelable!void {
            while (true) {
                try sleepMs(io, 10);
                ticks.* += 1;
            }
        }

        fn run(io: Io) anyerror!void {
            var ticks: usize = 0;
            var ticker = io.async(tick, .{ io, &ticks });
            defer ticker.cancel(io) catch {};
            try spinYieldingMs(io, 100);
            try testing.expect(ticks >= 3);
        }
    }.run);
}

test "yield lets the loop serve I/O in the middle of a computation" {
    try runOnLoop(struct {
        fn serve(io: Io, server: *net.Server) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var buf: [1]u8 = undefined;
            var reader = stream.reader(io, &buf);
            _ = try reader.interface.takeByte();
        }

        fn client(io: Io, address: net.IpAddress, done: *bool) !void {
            const stream = try address.connect(io, .{ .mode = .stream });
            defer stream.close(io);
            var buf: [8]u8 = undefined;
            var writer = stream.writer(io, &buf);
            try writer.interface.writeAll("x");
            try writer.interface.flush();
            done.* = true;
        }

        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            defer server.deinit(io);

            var done = false;
            var server_task = io.async(serve, .{ io, &server });
            defer server_task.cancel(io) catch {};
            var client_task = io.async(client, .{ io, server.socket.address, &done });
            defer client_task.cancel(io) catch {};

            const start = uv.uv_hrtime();
            while (!done and uv.uv_hrtime() - start < 2 * std.time.ns_per_s) {
                spinMs(1);
                try yield(io);
            }
            try testing.expect(done);
            try server_task.await(io);
        }
    }.run);
}

test "yield is a cancelation point" {
    try runOnLoop(struct {
        fn compute(io: Io) Io.Cancelable!void {
            while (true) {
                spinMs(1);
                try yield(io);
            }
        }

        fn run(io: Io) anyerror!void {
            var task = io.async(compute, .{io});
            try sleepMs(io, 20);
            try testing.expectError(error.Canceled, task.cancel(io));
        }
    }.run);
}

test "a computation that yields is not a stall" {
    StallLog.reset();
    try runOnLoopWith(.{ .stall_threshold_ns = 20 * std.time.ns_per_ms, .on_stall = StallLog.record }, struct {
        fn run(io: Io) anyerror!void {
            try spinYieldingMs(io, 100);
        }
    }.run);
    try testing.expectEqual(@as(usize, 0), StallLog.count);
}

test "outside of this Io, yield only checks for cancelation" {
    try yield(testing.io);
}

fn runWithPool(threads: usize, comptime func: fn (Io) anyerror!void) !void {
    var pool: OffloadPool = .init(testing.allocator, threads);
    defer pool.deinit();
    try runOnLoopWith(.{ .offload_pool = &pool }, func);
}

test "offload runs the function on another thread while the loop keeps running" {
    try runWithPool(2, struct {
        fn busy(loop_thread: std.Thread.Id, ms: u64) u64 {
            std.debug.assert(std.Thread.getCurrentId() != loop_thread);
            spinMs(ms);
            return ms * 2;
        }

        fn tick(io: Io, ticks: *usize) Io.Cancelable!void {
            while (true) {
                try sleepMs(io, 10);
                ticks.* += 1;
            }
        }

        fn run(io: Io) anyerror!void {
            var ticks: usize = 0;
            var ticker = io.async(tick, .{ io, &ticks });
            defer ticker.cancel(io) catch {};

            try testing.expectEqual(@as(u64, 200), try offload(io, busy, .{ std.Thread.getCurrentId(), 100 }));
            try testing.expect(ticks >= 3);
        }
    }.run);
}

test "offload returns the function's errors" {
    try runWithPool(1, struct {
        fn fail(value: u32) error{Odd}!u32 {
            return if (value % 2 == 1) error.Odd else value;
        }

        fn run(io: Io) anyerror!void {
            try testing.expectEqual(@as(u32, 4), try offload(io, fail, .{4}));
            try testing.expectError(error.Odd, offload(io, fail, .{3}));
        }
    }.run);
}

test "canceling takes back an offloaded function no thread has started" {
    const Shared = struct {
        var release: std.atomic.Value(bool) = .init(false);
        var started: std.atomic.Value(bool) = .init(false);
        var queued_ran: std.atomic.Value(bool) = .init(false);
    };
    Shared.release.store(false, .monotonic);
    Shared.started.store(false, .monotonic);
    Shared.queued_ran.store(false, .monotonic);

    try runWithPool(1, struct {
        fn block() void {
            Shared.started.store(true, .release);
            while (!Shared.release.load(.acquire)) std.atomic.spinLoopHint();
        }

        fn queued() void {
            Shared.queued_ran.store(true, .release);
        }

        fn offloadBlock(io: Io) Io.Cancelable!void {
            return offload(io, block, .{});
        }

        fn offloadQueued(io: Io) Io.Cancelable!void {
            return offload(io, queued, .{});
        }

        fn run(io: Io) anyerror!void {
            var first = io.async(offloadBlock, .{io}); // occupies the pool's only thread
            while (!Shared.started.load(.acquire)) try sleepMs(io, 1);

            var second = io.async(offloadQueued, .{io});
            try sleepMs(io, 10);
            try testing.expectError(error.Canceled, second.cancel(io));

            Shared.release.store(true, .release);
            first.cancel(io) catch {};
        }
    }.run);
    try testing.expect(!Shared.queued_ran.load(.acquire));
}

test "without a pool, or outside of this Io, offload runs the function in place" {
    const Add = struct {
        fn add(a: u32, b: u32) u32 {
            return a + b;
        }

        fn run(io: Io) anyerror!void {
            try testing.expectEqual(@as(u32, 7), try offload(io, add, .{ 3, 4 }));
        }
    };
    try testing.expectEqual(@as(u32, 5), try offload(testing.io, Add.add, .{ 2, 3 }));
    try runOnLoop(Add.run);
}

test "natively implemented functions are the ones in the vtable" {
    // A non-`pub` native function would be silently forwarded to the fallback.
    inline for (@typeInfo(Libuv.native).@"struct".decl_names) |name| {
        try testing.expect(@field(Libuv.vtable, name) == &@field(Libuv.native, name));
    }
    try testing.expect(Libuv.vtable.async == &Libuv.native.async);
    try testing.expect(Libuv.vtable.futexWait == &Libuv.native.futexWait);
}

test "async tasks run concurrently and await returns their results" {
    try runOnLoop(struct {
        fn double(io: Io, x: u32) Io.Cancelable!u32 {
            try sleepMs(io, 100);
            return x * 2;
        }

        fn run(io: Io) anyerror!void {
            const start = Io.Clock.Timestamp.now(io, .awake);
            var a = io.async(double, .{ io, 1 });
            var b = io.async(double, .{ io, 20 });
            var c = try io.concurrent(double, .{ io, 300 });
            try testing.expectEqual(@as(u32, 2), try a.await(io));
            try testing.expectEqual(@as(u32, 40), try b.await(io));
            try testing.expectEqual(@as(u32, 600), try c.await(io));
            // Sequential sleeps would take 300 ms.
            try testing.expect(elapsedMs(io, start) < 250);
        }
    }.run);
}

test "canceling a future interrupts its wait" {
    try runOnLoop(struct {
        fn sleepLong(io: Io) Io.Cancelable!void {
            try sleepMs(io, 60_000);
        }

        fn run(io: Io) anyerror!void {
            const start = Io.Clock.Timestamp.now(io, .awake);
            var future = io.async(sleepLong, .{io});
            try sleepMs(io, 10);
            try testing.expectError(error.Canceled, future.cancel(io));
            try testing.expect(elapsedMs(io, start) < 1000);
        }
    }.run);
}

test "cancelation is reported once, can be re-armed, and respects protection" {
    try runOnLoop(struct {
        fn task(io: Io, saw_protected_sleep: *bool) Io.Cancelable!void {
            {
                const old = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(old);
                sleepMs(io, 50) catch unreachable;
                saw_protected_sleep.* = true;
            }
            if (io.checkCancel()) |_| return error.Canceled else |_| {}
            io.checkCancel() catch unreachable;
            io.recancel();
            sleepMs(io, 60_000) catch |err| return err;
            unreachable;
        }

        fn run(io: Io) anyerror!void {
            var saw_protected_sleep = false;
            const start = Io.Clock.Timestamp.now(io, .awake);
            var future = io.async(task, .{ io, &saw_protected_sleep });
            try sleepMs(io, 10);
            try testing.expectError(error.Canceled, future.cancel(io));
            try testing.expect(saw_protected_sleep);
            try testing.expect(elapsedMs(io, start) < 1000);
        }
    }.run);
}

test "group runs every task and await waits for all of them" {
    try runOnLoop(struct {
        fn add(io: Io, counter: *u32, delay: i64) Io.Cancelable!void {
            try sleepMs(io, delay);
            counter.* += 1;
        }

        fn run(io: Io) anyerror!void {
            var counter: u32 = 0;
            var group: Io.Group = .init;
            for (0..20) |i| group.async(io, add, .{ io, &counter, @as(i64, @intCast(i % 5)) * 10 });
            try group.await(io);
            try testing.expectEqual(@as(u32, 20), counter);
            try testing.expect(group.token.raw == null);
        }
    }.run);
}

test "group cancel interrupts every task" {
    try runOnLoop(struct {
        fn wait(io: Io, canceled: *u32) Io.Cancelable!void {
            sleepMs(io, 60_000) catch |err| {
                canceled.* += 1;
                return err;
            };
        }

        fn run(io: Io) anyerror!void {
            var canceled: u32 = 0;
            var group: Io.Group = .init;
            for (0..5) |_| try group.concurrent(io, wait, .{ io, &canceled });
            try sleepMs(io, 10);
            group.cancel(io);
            try testing.expectEqual(@as(u32, 5), canceled);
        }
    }.run);
}

test "queue and mutex work between tasks" {
    try runOnLoop(struct {
        fn produce(io: Io, queue: *Io.Queue(u32)) !void {
            for (1..101) |i| try queue.putOne(io, @intCast(i));
            queue.close(io);
        }

        fn consume(io: Io, queue: *Io.Queue(u32), mutex: *Io.Mutex, sum: *u64) !void {
            while (true) {
                const item = queue.getOne(io) catch |err| switch (err) {
                    error.Closed => return,
                    else => |e| return e,
                };
                try mutex.lock(io);
                defer mutex.unlock(io);
                const before = sum.*;
                try sleepMs(io, 1); // waits while holding the lock: without exclusion, updates would be lost
                sum.* = before + item;
            }
        }

        fn run(io: Io) anyerror!void {
            var buffer: [4]u32 = undefined;
            var queue: Io.Queue(u32) = .init(&buffer);
            var mutex: Io.Mutex = .init;
            var sum: u64 = 0;
            var producer = io.async(produce, .{ io, &queue });
            var consumer1 = io.async(consume, .{ io, &queue, &mutex, &sum });
            var consumer2 = io.async(consume, .{ io, &queue, &mutex, &sum });
            try producer.await(io);
            try consumer1.await(io);
            try consumer2.await(io);
            try testing.expectEqual(@as(u64, 5050), sum);
        }
    }.run);
}

test "file operations are performed by the fallback Io" {
    try runOnLoop(struct {
        fn run(io: Io) anyerror!void {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "Hello from a fiber" });
            const data = try tmp.dir.readFileAlloc(io, "hello.txt", testing.allocator, .limited(1024));
            defer testing.allocator.free(data);
            try testing.expectEqualStrings("Hello from a fiber", data);
        }
    }.run);
}

fn listenLocal(io: Io) !net.Server {
    const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
    return address.listen(io, .{});
}

test "TCP sockets are managed by libuv" {
    try runOnLoop(struct {
        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            defer server.deinit(io);
            const lio: *Libuv = @ptrCast(@alignCast(io.userdata));
            try testing.expect(lio.findSocket(server.socket.handle) != null);
            try testing.expect(server.socket.address.getPort() != 0);

            const client = try server.socket.address.connect(io, .{ .mode = .stream });
            const accepted = try server.accept(io);
            try testing.expect(lio.findSocket(client.socket.handle) != null);
            try testing.expect(lio.findSocket(accepted.socket.handle) != null);
            client.close(io);
            accepted.close(io);
            try testing.expect(lio.findSocket(client.socket.handle) == null);
        }
    }.run);
}

test "TCP echo of a large payload between tasks" {
    try runOnLoop(struct {
        fn echo(io: Io, server: *net.Server) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var read_buffer: [4096]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            var writer = stream.writer(io, &write_buffer);
            _ = try reader.interface.streamRemaining(&writer.interface);
            try writer.interface.flush();
        }

        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            defer server.deinit(io);
            var echoing = io.async(echo, .{ io, &server });
            defer echoing.cancel(io) catch {};

            // Larger than the socket buffers, so writes must wait for the peer.
            const payload = try testing.allocator.alloc(u8, 4 * 1024 * 1024);
            defer testing.allocator.free(payload);
            for (payload, 0..) |*byte, i| byte.* = @truncate(i *% 7);

            const stream = try server.socket.address.connect(io, .{ .mode = .stream });
            defer stream.close(io);

            const Sender = struct {
                fn send(io_: Io, s: net.Stream, data: []const u8) !void {
                    var buffer: [8192]u8 = undefined;
                    var writer = s.writer(io_, &buffer);
                    try writer.interface.writeAll(data);
                    try writer.interface.flush();
                    try s.shutdown(io_, .send);
                }
            };
            var sending = io.async(Sender.send, .{ io, stream, payload });
            defer sending.cancel(io) catch {};

            var buffer: [8192]u8 = undefined;
            var reader = stream.reader(io, &buffer);
            const received = try reader.interface.allocRemaining(testing.allocator, .unlimited);
            defer testing.allocator.free(received);

            try sending.await(io);
            try echoing.await(io);
            try testing.expectEqualSlices(u8, payload, received);
        }
    }.run);
}

test "accept and read can be canceled, and the socket stays usable" {
    try runOnLoop(struct {
        fn acceptOne(io: Io, server: *net.Server) !net.Stream {
            return server.accept(io);
        }

        fn readSome(io: Io, stream: net.Stream, buffer: []u8) !usize {
            var bufs = [_][]u8{buffer};
            return stream.read(io, &bufs);
        }

        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            defer server.deinit(io);

            var accepting = io.async(acceptOne, .{ io, &server });
            try sleepMs(io, 10);
            try testing.expectError(error.Canceled, accepting.cancel(io));

            const client = try server.socket.address.connect(io, .{ .mode = .stream });
            defer client.close(io);
            const accepted = try server.accept(io);
            defer accepted.close(io);

            var buffer: [16]u8 = undefined;
            var reading = io.async(readSome, .{ io, accepted, &buffer });
            try sleepMs(io, 10);
            try testing.expectError(error.Canceled, reading.cancel(io));

            var writer = client.writer(io, &.{});
            try writer.interface.writeAll("ping");
            try testing.expectEqual(@as(usize, 4), try readSome(io, accepted, &buffer));
            try testing.expectEqualStrings("ping", buffer[0..4]);
        }
    }.run);
}

test "closing a socket wakes the task reading from it" {
    try runOnLoop(struct {
        fn readSome(io: Io, stream: net.Stream) !usize {
            var buffer: [16]u8 = undefined;
            var bufs = [_][]u8{&buffer};
            return stream.read(io, &bufs);
        }

        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            defer server.deinit(io);
            const client = try server.socket.address.connect(io, .{ .mode = .stream });
            defer client.close(io);
            const accepted = try server.accept(io);

            var reading = io.async(readSome, .{ io, accepted });
            try sleepMs(io, 10);
            accepted.close(io);
            try testing.expectError(error.SocketUnconnected, reading.await(io));
        }
    }.run);
}

test "connecting to a port nobody listens on fails" {
    try runOnLoop(struct {
        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            const address = server.socket.address;
            server.deinit(io);
            try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
        }
    }.run);
}

test "host names are resolved with libuv" {
    try runOnLoop(struct {
        fn run(io: Io) anyerror!void {
            const host = try net.HostName.init("localhost");
            var buffer: [16]net.HostName.LookupResult = undefined;
            var results: Io.Queue(net.HostName.LookupResult) = .init(&buffer);
            try host.lookup(io, &results, .{ .port = 80, .family = .ip4 });

            var addresses: usize = 0;
            while (results.getOne(io)) |result| switch (result) {
                .address => |address| {
                    addresses += 1;
                    try testing.expectEqual(@as(u16, 80), address.getPort());
                    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, address.ip4.bytes);
                },
                .canonical_name => {},
            } else |err| try testing.expectEqual(error.Closed, err);
            try testing.expect(addresses > 0);

            try testing.expectError(error.UnknownHostName, (try net.HostName.init("does-not-exist.invalid")).lookup(io, &results, .{ .port = 80 }));
        }
    }.run);
}

test "connecting by host name goes through lookup and connect" {
    try runOnLoop(struct {
        fn run(io: Io) anyerror!void {
            const address = try net.IpAddress.parseIp4("127.0.0.1", 0);
            var server = try address.listen(io, .{});
            defer server.deinit(io);
            const host = try net.HostName.init("localhost");
            const stream = try host.connect(io, server.socket.address.getPort(), .{ .mode = .stream });
            defer stream.close(io);
            const accepted = try server.accept(io);
            accepted.close(io);
        }
    }.run);
}

test "waiting for a connection does not block other tasks" {
    try runOnLoop(struct {
        fn acceptOne(io: Io, server: *net.Server) !void {
            const stream = try server.accept(io);
            stream.close(io);
        }

        fn run(io: Io) anyerror!void {
            var server = try listenLocal(io);
            defer server.deinit(io);

            var accepting = io.async(acceptOne, .{ io, &server });

            const start = Io.Clock.Timestamp.now(io, .awake);
            for (0..10) |_| try sleepMs(io, 10);
            try testing.expect(elapsedMs(io, start) < 1000);

            const stream = try server.socket.address.connect(io, .{ .mode = .stream });
            stream.close(io);
            try accepting.await(io);
        }
    }.run);
}

test "a blocking fallback operation (UDP) does not block other tasks" {
    try runOnLoop(struct {
        fn receiveOne(io: Io, socket: *const net.Socket, buffer: []u8) ![]u8 {
            const message = try socket.receive(io, buffer);
            return message.data;
        }

        fn run(io: Io) anyerror!void {
            const local = try net.IpAddress.parseIp4("127.0.0.1", 0);
            const receiver = try local.bind(io, .{ .mode = .dgram });
            defer receiver.close(io);
            const sender = try local.bind(io, .{ .mode = .dgram });
            defer sender.close(io);

            var buffer: [64]u8 = undefined;
            var receiving = io.async(receiveOne, .{ io, &receiver, &buffer });

            const start = Io.Clock.Timestamp.now(io, .awake);
            for (0..10) |_| try sleepMs(io, 10);
            try testing.expect(elapsedMs(io, start) < 1000);

            try sender.send(io, &receiver.address, "datagram");
            try testing.expectEqualStrings("datagram", try receiving.await(io));
        }
    }.run);
}

test "a new task's stack is only committed as it is used" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var loop: uv.uv_loop_t = undefined;
    try util.initLoop(&loop);
    defer util.closeLoop(&loop);
    var lio: Libuv = undefined;
    try lio.init(testing.allocator, &loop, .{ .stack_size = 256 * 1024 });
    defer lio.deinit();

    const fiber = try Fiber.create(&lio);
    defer fiber.destroy();
    const stack = fiber.platform.stack;
    var pages: [256 * 1024 / std.heap.page_size_min]u8 = undefined;
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.mincore(stack.ptr, stack.len, &pages)));
    var resident: usize = 0;
    for (pages[0 .. stack.len / std.heap.pageSize()]) |page| resident += page & 1;
    try testing.expect(resident <= 2);
}
