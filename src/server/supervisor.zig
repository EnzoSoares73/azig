const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const util = @import("../util.zig");
const sockets = @import("sockets.zig");
const logger = std.log.scoped(.server);

pub const supported = switch (builtin.os.tag) {
    .linux, .windows, .macos, .freebsd => true,
    else => false,
};

const env_name = "AZIG_WORKER";
/// Worker thread i of a worker process gets its IPC channel on fd `first_channel_fd + i`.
pub const first_channel_fd = 3;
const min_lifetime_ms: u64 = 1000;
const clean_exit_delay_ms: u64 = 1000;
const max_backoff_ms: u64 = 10_000;

/// This process's slot when a supervisor started it, null otherwise. Clears the flag, so the
/// process's own children don't inherit it.
pub fn workerSlot() ?usize {
    var buf: [24]u8 = undefined;
    var len: usize = buf.len;
    if (uv.uv_os_getenv(env_name, &buf, &len) != 0) return null;
    _ = uv.uv_os_unsetenv(env_name);
    return std.fmt.parseInt(usize, buf[0..len], 10) catch {
        // Still a worker: falling back to supervising would spawn processes without end.
        logger.warn("Invalid {s} value '{s}': this worker process runs no .once job", .{ env_name, buf[0..len] });
        return std.math.maxInt(usize);
    };
}

/// Process isolation: re-runs the executable (same arguments) once per worker process and
/// restarts any that dies. It owns the listening sockets and hands one to each worker thread over
/// its IPC channel, so queued connections survive a crash. Closing the channels means stop.
pub fn Supervisor(comptime internals: anytype) type {
    const Server = internals.Server;
    return struct {
        const Self = @This();

        const Slot = struct {
            sup: *Self,
            /// One per worker thread.
            listeners: []*uv.uv_tcp_t,
            channels: []uv.uv_pipe_t,
            write_reqs: []uv.uv_write_t,
            process: uv.uv_process_t = undefined,
            timer: uv.uv_timer_t = undefined,
            running: bool = false,
            /// Handles of the last process still closing; the slot is reused once it is 0.
            closing: usize = 0,
            spawned_at: u64 = 0,
            failures: u6 = 0,
            next_delay: u64 = 0,
            /// `AZIG_WORKER=<slot index>`, put in `env` before each spawn.
            env_entry: [*:0]u8,
        };

        server: *Server,
        processes: usize,
        threads: usize,
        loop: uv.uv_loop_t = undefined,
        slots: []Slot = &.{},
        options: uv.uv_process_options_t = .{},
        /// `options.env`; its last entry is set per slot.
        env: [:null]?[*:0]u8 = undefined,
        stdio: []uv.uv_stdio_container_t = &.{},
        interrupt_signal: uv.uv_signal_t = undefined,
        terminate_signal: uv.uv_signal_t = undefined,
        stopping: bool = false,
        /// Guarded by `server.mutex`. Non-null while the supervisor runs.
        stop_signal: ?*uv.uv_async_t = null,

        pub fn run(sup: *Self) internals.Error!void {
            const self = sup.server;
            const allocator = self.allocator;
            const config = self.config;

            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const reuse_port = sockets.usesReusePort(config);
            const listeners = try arena.alloc(sockets.Socket, if (reuse_port) sup.processes * sup.threads else 1);
            const port = try sockets.listen(allocator, config, listeners, reuse_port);
            var opened: usize = 0;
            defer for (listeners[opened..]) |socket| sockets.close(socket);

            const loop = &sup.loop;
            try util.initLoop(loop);
            defer util.closeLoop(loop);

            // Only sent to the workers, never watched here.
            const handles = try arena.alloc(uv.uv_tcp_t, listeners.len);
            for (handles, listeners) |*tcp, socket| {
                try util.uvCheck(uv.uv_tcp_init(loop, tcp), "initialize the server handle", error.ServerInitFailed);
                try util.uvCheck(uv.uv_tcp_open(tcp, socket), "open the listening socket", error.ServerInitFailed);
                opened += 1;
            }

            try sup.prepareSpawn(arena);
            sup.slots = try arena.alloc(Slot, sup.processes);
            for (sup.slots, 0..) |*slot, i| {
                slot.* = .{
                    .sup = sup,
                    .listeners = try arena.alloc(*uv.uv_tcp_t, sup.threads),
                    .channels = try arena.alloc(uv.uv_pipe_t, sup.threads),
                    .write_reqs = try arena.alloc(uv.uv_write_t, sup.threads),
                    .env_entry = try std.fmt.allocPrintSentinel(arena, env_name ++ "={d}", .{i}, 0),
                };
                for (slot.listeners, 0..) |*listener, t| listener.* = &handles[if (reuse_port) i * sup.threads + t else 0];
                try util.uvCheck(uv.uv_timer_init(loop, &slot.timer), "initialize a timer", error.LoopInitFailed);
                slot.timer.data = slot;
            }

            var stop_signal: uv.uv_async_t = undefined;
            try util.uvCheck(uv.uv_async_init(loop, &stop_signal, onStopSignal), "initialize the stop signal", error.StopSignalInitFailed);
            stop_signal.data = sup;
            _ = try internals.watchStopSignals(self, loop, &sup.interrupt_signal, &sup.terminate_signal, internals.onInterrupt);

            internals.lock(self);
            self.bound_port = port;
            internals.unlock(self);
            internals.publishStopSignal(self, &sup.stop_signal, &stop_signal);
            defer internals.unpublishStopSignal(self, &sup.stop_signal);

            if (!internals.isStopping(self)) for (sup.slots) |*slot| spawn(slot);
            logger.info("Server listening on {s}:{d} with {d} worker processes of {d} threads", .{ config.listen.address, port, sup.processes, sup.threads });
            internals.logRoutes(allocator, self.routes.list);
            _ = uv.uv_run(loop, uv.UV_RUN_DEFAULT);
        }

        fn prepareSpawn(sup: *Self, arena: std.mem.Allocator) internals.Error!void {
            var path_buf: [4096]u8 = undefined;
            var path_len: usize = path_buf.len;
            try util.uvCheck(uv.uv_exepath(&path_buf, &path_len), "find the executable", error.WorkerSpawnFailed);
            const file = try arena.dupeSentinel(u8, path_buf[0..path_len], 0);

            var items: [*c]uv.uv_env_item_t = undefined;
            var item_count: c_int = 0;
            try util.uvCheck(uv.uv_os_environ(&items, &item_count), "read the environment", error.WorkerSpawnFailed);
            defer uv.uv_os_free_environ(items, item_count);
            const env = try arena.allocSentinel(?[*:0]u8, @intCast(item_count + 1), null);
            for (items[0..@intCast(item_count)], env[0..@intCast(item_count)]) |item, *entry| {
                entry.* = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ std.mem.span(item.name), std.mem.span(item.value) }, 0);
            }
            sup.env = env;

            sup.stdio = try arena.alloc(uv.uv_stdio_container_t, first_channel_fd + sup.threads);
            for (sup.stdio[0..first_channel_fd], 0..) |*io, fd| io.* = .{ .flags = uv.UV_INHERIT_FD, .data = .{ .fd = @intCast(fd) } };
            sup.options = .{
                .exit_cb = onExit,
                .file = file.ptr,
                .args = @ptrCast((try processArgs(arena, &sup.loop)).ptr),
                .env = @ptrCast(env.ptr),
                .stdio_count = @intCast(sup.stdio.len),
                .stdio = sup.stdio.ptr,
                // Windows gets the original command line as is (see processArgs).
                .flags = if (builtin.os.tag == .windows) uv.UV_PROCESS_WINDOWS_VERBATIM_ARGUMENTS else 0,
            };
        }

        fn spawn(slot: *Slot) void {
            const sup = slot.sup;
            for (slot.channels, sup.stdio[first_channel_fd..], 0..) |*channel, *io, i| {
                if (uv.uv_pipe_init(&sup.loop, channel, 1) != 0) {
                    logger.err("Failed to create a worker channel", .{});
                    slot.next_delay = backoff(slot, true);
                    slot.closing = i;
                    for (slot.channels[0..i]) |*open| uv.uv_close(@ptrCast(open), onSlotHandleClosed);
                    if (i == 0) scheduleRespawn(slot);
                    return;
                }
                channel.data = slot;
                io.* = .{ .flags = uv.UV_CREATE_PIPE | uv.UV_READABLE_PIPE | uv.UV_WRITABLE_PIPE, .data = .{ .stream = @ptrCast(channel) } };
            }
            // uv_spawn copies the environment before returning.
            sup.env[sup.env.len - 1] = slot.env_entry;
            const result = uv.uv_spawn(&sup.loop, &slot.process, &sup.options);
            slot.process.data = slot;
            slot.closing = slot.channels.len + 1;
            if (result != 0) {
                logger.err("Failed to start a worker process: {s}", .{uv.uv_strerror(result)});
                slot.next_delay = backoff(slot, true);
                uv.uv_close(@ptrCast(&slot.process), onSlotHandleClosed);
                for (slot.channels) |*channel| uv.uv_close(@ptrCast(channel), onSlotHandleClosed);
                return;
            }
            slot.running = true;
            slot.spawned_at = uv.uv_now(&sup.loop);

            const buf = uv.uv_buf_init(@constCast("."), 1);
            for (slot.channels, slot.write_reqs, slot.listeners) |*channel, *req, listener| {
                if (uv.uv_write2(req, @ptrCast(channel), &buf, 1, @ptrCast(listener), onListenerSent) != 0) {
                    logger.err("Failed to send the listener to a worker process", .{});
                }
            }
        }

        fn onListenerSent(_: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
            if (status < 0 and status != uv.UV_ECANCELED and status != uv.UV_EPIPE) {
                logger.err("Failed to send the listener to a worker process: {s}", .{uv.uv_strerror(status)});
            }
        }

        fn onExit(process: [*c]uv.uv_process_t, exit_status: i64, term_signal: c_int) callconv(.c) void {
            const slot: *Slot = @ptrCast(@alignCast(process.*.data));
            slot.running = false;
            const clean = exit_status == 0 and term_signal == 0;
            if (!slot.sup.stopping) {
                const pid = uv.uv_process_get_pid(process);
                if (term_signal != 0) {
                    logger.err("Worker process {d} was killed by signal {d}", .{ pid, term_signal });
                } else if (!clean) {
                    logger.err("Worker process {d} exited with status {d}", .{ pid, exit_status });
                }
            }
            slot.next_delay = backoff(slot, !clean);
            uv.uv_close(@ptrCast(process), onSlotHandleClosed);
            for (slot.channels) |*channel| util.closeIfOpen(@ptrCast(channel), onSlotHandleClosed);
        }

        fn onSlotHandleClosed(handle: [*c]uv.uv_handle_t) callconv(.c) void {
            const slot: *Slot = @ptrCast(@alignCast(handle.*.data));
            slot.closing -= 1;
            if (slot.closing == 0) scheduleRespawn(slot);
        }

        fn scheduleRespawn(slot: *Slot) void {
            if (slot.sup.stopping) return;
            if (slot.next_delay > 0) logger.warn("Restarting the worker process in {d}ms", .{slot.next_delay});
            _ = uv.uv_timer_start(&slot.timer, onRespawnTimer, slot.next_delay, 0);
        }

        /// A crash right after starting backs off; a clean exit (the worker got Ctrl+C before
        /// the supervisor) waits long enough for the shutdown to begin.
        fn backoff(slot: *Slot, crashed: bool) u64 {
            return nextDelay(&slot.failures, crashed, uv.uv_now(&slot.sup.loop) -| slot.spawned_at);
        }

        fn onRespawnTimer(timer: [*c]uv.uv_timer_t) callconv(.c) void {
            const slot: *Slot = @ptrCast(@alignCast(timer.*.data));
            if (!slot.sup.stopping) spawn(slot);
        }

        fn onStopSignal(handle: [*c]uv.uv_async_t) callconv(.c) void {
            const sup: *Self = @ptrCast(@alignCast(handle.*.data));
            const self = sup.server;
            internals.unpublishStopSignal(self, &sup.stop_signal);
            sup.stopping = true;
            uv.uv_close(@ptrCast(handle), null);
            util.closeIfOpen(@ptrCast(&sup.interrupt_signal), null);
            if (builtin.os.tag != .windows) util.closeIfOpen(@ptrCast(&sup.terminate_signal), null);
            for (sup.slots) |*slot| {
                _ = uv.uv_timer_stop(&slot.timer);
                // The workers read EOF and shut down; the exit closes the process handle.
                if (slot.running) {
                    for (slot.channels) |*channel| util.closeIfOpen(@ptrCast(channel), onSlotHandleClosed);
                }
            }
            logger.info("Server stopping", .{});
        }
    };
}

/// Restart delay for a worker process that ran `lifetime_ms`. `failures` counts consecutive
/// crashes soon after a restart.
fn nextDelay(failures: *u6, crashed: bool, lifetime_ms: u64) u64 {
    if (!crashed) return clean_exit_delay_ms;
    if (lifetime_ms >= min_lifetime_ms) failures.* = 0;
    const delay: u64 = if (failures.* == 0) 0 else @min(@as(u64, 100) << @min(failures.* - 1, 7), max_backoff_ms);
    failures.* +|= 1;
    return delay;
}

/// This process's arguments, null-terminated for uv_spawn. Zig only hands them to `main`, so
/// they are read back from the OS.
fn processArgs(arena: std.mem.Allocator, loop: *uv.uv_loop_t) ![:null]?[*:0]u8 {
    switch (builtin.os.tag) {
        // Passed verbatim: the whole command line as a single argument.
        .windows => {
            const line = std.os.windows.peb().ProcessParameters.CommandLine;
            const utf8 = try std.unicode.wtf16LeToWtf8AllocZ(arena, line.Buffer.?[0 .. line.Length / 2]);
            const args = try arena.allocSentinel(?[*:0]u8, 1, null);
            args[0] = utf8.ptr;
            return args;
        },
        .macos => {
            const argv = _NSGetArgv().*;
            const argc: usize = @intCast(_NSGetArgc().*);
            const args = try arena.allocSentinel(?[*:0]u8, argc, null);
            for (args, argv[0..argc]) |*arg, src| arg.* = try arena.dupeSentinel(u8, std.mem.span(src), 0);
            return args;
        },
        .linux => return splitNul(arena, try readFile(arena, loop, "/proc/self/cmdline")),
        .freebsd => {
            const mib = [_]c_int{ 1, 14, 7, -1 }; // CTL_KERN, KERN_PROC, KERN_PROC_ARGS, this process
            var len: usize = 0;
            if (std.c.sysctl(&mib, mib.len, null, &len, null, 0) != 0) return error.WorkerSpawnFailed;
            const buf = try arena.alloc(u8, len);
            if (std.c.sysctl(&mib, mib.len, buf.ptr, &len, null, 0) != 0) return error.WorkerSpawnFailed;
            return splitNul(arena, buf[0..len]);
        },
        else => @compileError("unsupported"),
    }
}

extern "c" fn _NSGetArgv() *[*][*:0]u8;
extern "c" fn _NSGetArgc() *c_int;

fn splitNul(arena: std.mem.Allocator, bytes: []u8) ![:null]?[*:0]u8 {
    const trimmed = std.mem.trimEnd(u8, bytes, "\x00");
    const count = std.mem.countScalar(u8, trimmed, 0) + 1;
    const args = try arena.allocSentinel(?[*:0]u8, count, null);
    var it = std.mem.splitScalar(u8, trimmed, 0);
    for (args) |*arg| arg.* = try arena.dupeSentinel(u8, it.next().?, 0);
    return args;
}

fn readFile(arena: std.mem.Allocator, loop: *uv.uv_loop_t, path: [*:0]const u8) ![]u8 {
    var req: uv.uv_fs_t = undefined;
    const fd = uv.uv_fs_open(loop, &req, path, uv.UV_FS_O_RDONLY, 0, null);
    uv.uv_fs_req_cleanup(&req);
    if (fd < 0) return error.WorkerSpawnFailed;
    defer {
        _ = uv.uv_fs_close(loop, &req, fd, null);
        uv.uv_fs_req_cleanup(&req);
    }
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        try out.ensureUnusedCapacity(arena, 4096);
        const spare = out.unusedCapacitySlice();
        var buf = uv.uv_buf_init(spare.ptr, @intCast(spare.len));
        const n = uv.uv_fs_read(loop, &req, fd, &buf, 1, -1, null);
        uv.uv_fs_req_cleanup(&req);
        if (n < 0) return error.WorkerSpawnFailed;
        if (n == 0) return out.items;
        out.items.len += @intCast(n);
    }
}

const testing = std.testing;

test "crashes right after a restart back off exponentially, up to the maximum" {
    var failures: u6 = 0;
    const expected = [_]u64{ 0, 100, 200, 400, 800, 1600, 3200, 6400, max_backoff_ms, max_backoff_ms };
    for (expected) |delay| try testing.expectEqual(delay, nextDelay(&failures, true, 10));
}

test "a worker that ran long enough restarts at once, and a clean exit waits" {
    var failures: u6 = 0;
    _ = nextDelay(&failures, true, 10);
    _ = nextDelay(&failures, true, 10);
    try testing.expectEqual(@as(u64, 0), nextDelay(&failures, true, min_lifetime_ms));
    try testing.expectEqual(@as(u64, 100), nextDelay(&failures, true, 10));

    const before = failures;
    try testing.expectEqual(clean_exit_delay_ms, nextDelay(&failures, false, 10));
    try testing.expectEqual(before, failures);
}

test "failures saturate instead of overflowing" {
    var failures: u6 = std.math.maxInt(u6);
    try testing.expectEqual(max_backoff_ms, nextDelay(&failures, true, 10));
    try testing.expectEqual(@as(u6, std.math.maxInt(u6)), failures);
}

test "splitNul splits NUL-separated arguments and ignores trailing NULs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try splitNul(arena, try arena.dupe(u8, "./azig\x00--flag\x00\x00value\x00\x00"));
    try testing.expectEqual(@as(usize, 4), args.len);
    const expected = [_][]const u8{ "./azig", "--flag", "", "value" };
    for (expected, args) |e, arg| try testing.expectEqualStrings(e, std.mem.span(arg.?));
    try testing.expectEqual(@as(?[*:0]u8, null), args.ptr[args.len]);

    const single = try splitNul(arena, try arena.dupe(u8, "azig"));
    try testing.expectEqual(@as(usize, 1), single.len);
    try testing.expectEqualStrings("azig", std.mem.span(single[0].?));
}

test "processArgs reads back this process's arguments" {
    if (!supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var loop: uv.uv_loop_t = undefined;
    try testing.expectEqual(@as(c_int, 0), uv.uv_loop_init(&loop));
    defer _ = uv.uv_loop_close(&loop);

    const args = try processArgs(arena_state.allocator(), &loop);
    try testing.expect(args.len >= 1);
    // On Windows the whole command line is one argument; it starts with the executable.
    try testing.expect(std.mem.indexOf(u8, std.mem.span(args[0].?), "test") != null);
}

test "readFile reads a whole file through libuv" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var loop: uv.uv_loop_t = undefined;
    try testing.expectEqual(@as(c_int, 0), uv.uv_loop_init(&loop));
    defer _ = uv.uv_loop_close(&loop);

    // Bigger than one 4096-byte read (`/proc/self/maps` of the static test binary may not be).
    const path = "/proc/self/exe";
    var stat_req: uv.uv_fs_t = undefined;
    try testing.expectEqual(@as(c_int, 0), uv.uv_fs_stat(&loop, &stat_req, path, null));
    const size = stat_req.statbuf.st_size;
    uv.uv_fs_req_cleanup(&stat_req);
    try testing.expect(size > 4096);
    const contents = try readFile(arena_state.allocator(), &loop, path);
    try testing.expectEqual(size, contents.len);
    try testing.expect(std.mem.startsWith(u8, contents, "\x7fELF"));
    try testing.expectError(error.WorkerSpawnFailed, readFile(arena_state.allocator(), &loop, "/nonexistent/azig"));
}

test "workerSlot reads and clears the worker flag" {
    try testing.expectEqual(null, workerSlot());
    try testing.expectEqual(@as(c_int, 0), uv.uv_os_setenv(env_name, "3"));
    try testing.expectEqual(@as(?usize, 3), workerSlot());
    try testing.expectEqual(null, workerSlot());
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    try testing.expectEqual(@as(c_int, 0), uv.uv_os_setenv(env_name, "x"));
    try testing.expectEqual(@as(?usize, std.math.maxInt(usize)), workerSlot());
}
