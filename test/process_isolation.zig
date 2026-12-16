const std = @import("std");
const builtin = @import("builtin");
const uv = @import("uv");
const options = @import("options");

const testing = std.testing;

const app_path = (options.app_path ++ "\x00")[0..options.app_path.len :0];
const marker = "with space \"and\" quotes";
const timeout_ms = 10_000;
const request_timeout_ms = 3_000;
const poll_ms = 20;

const supported = switch (builtin.os.tag) {
    .linux, .windows, .macos, .freebsd => true,
    else => false,
};

const Supervisor = struct {
    loop: uv.uv_loop_t = undefined,
    process: uv.uv_process_t = undefined,
    port: u16 = 0,
    spawned: bool = false,
    exited: bool = false,
    exit_status: i64 = 0,
    term_signal: c_int = 0,

    /// `jobs_dir`: where the app's jobs leave their files, "-" for nowhere.
    fn start(self: *Supervisor, reuse_port: bool, jobs_dir: [:0]const u8) !void {
        self.* = .{};
        try expectOk(uv.uv_loop_init(&self.loop));
        errdefer _ = uv.uv_loop_close(&self.loop);
        self.port = try freePort(&self.loop);

        var port_buf: [8]u8 = undefined;
        const port_arg = try std.fmt.bufPrintSentinel(&port_buf, "{d}", .{self.port}, 0);
        var args = [_:null]?[*:0]const u8{ app_path, port_arg, if (reuse_port) "1" else "0", marker, jobs_dir };
        var stdio = [_]uv.uv_stdio_container_t{
            .{ .flags = uv.UV_IGNORE },
            .{ .flags = uv.UV_IGNORE },
            if (showServerLogs()) .{ .flags = uv.UV_INHERIT_FD, .data = .{ .fd = 2 } } else .{ .flags = uv.UV_IGNORE },
        };
        var process_options: uv.uv_process_options_t = .{
            .exit_cb = onExit,
            .file = app_path,
            .args = @ptrCast(&args),
            .stdio_count = stdio.len,
            .stdio = &stdio,
        };
        try expectOk(uv.uv_spawn(&self.loop, &self.process, &process_options));
        self.process.data = self;
        self.spawned = true;
    }

    fn deinit(self: *Supervisor) void {
        if (self.spawned) {
            if (!self.exited) {
                _ = uv.uv_process_kill(&self.process, uv.SIGKILL);
                self.waitForExit() catch {};
            }
            uv.uv_close(@ptrCast(&self.process), null);
        }
        _ = uv.uv_run(&self.loop, uv.UV_RUN_DEFAULT);
        _ = uv.uv_loop_close(&self.loop);
    }

    fn onExit(process: [*c]uv.uv_process_t, exit_status: i64, term_signal: c_int) callconv(.c) void {
        const self: *Supervisor = @ptrCast(@alignCast(process.*.data));
        self.exited = true;
        self.exit_status = exit_status;
        self.term_signal = term_signal;
    }

    fn tick(self: *Supervisor) void {
        _ = uv.uv_run(&self.loop, uv.UV_RUN_NOWAIT);
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(poll_ms) }, testing.io) catch {};
    }

    fn waitForWorker(self: *Supervisor, excluded: []const c_int) !c_int {
        const deadline = Deadline.start();
        while (!deadline.passed()) {
            if (self.exited) return error.SupervisorExited;
            if (self.whoAnswers()) |pid| {
                if (std.mem.indexOfScalar(c_int, excluded, pid) != null) return error.KilledWorkerAnswered;
                return pid;
            } else |err| switch (err) {
                error.WrongMarker => return err,
                else => {},
            }
            self.tick();
        }
        return error.NoWorkerAnswered;
    }

    fn whoAnswers(self: *Supervisor) !c_int {
        var exchange: Exchange = .{};
        const received = try exchange.run(&self.loop, self.port);
        if (!std.mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n")) return error.UnexpectedResponse;
        const body_start = (std.mem.indexOf(u8, received, "\r\n\r\n") orelse return error.UnexpectedResponse) + 4;
        const body = received[body_start..];
        const space = std.mem.indexOfScalar(u8, body, ' ') orelse return error.UnexpectedResponse;
        if (!std.mem.eql(u8, body[space + 1 ..], marker)) {
            std.debug.print("the worker got the argument {s}, expected {s}\n", .{ body[space + 1 ..], marker });
            return error.WrongMarker;
        }
        return std.fmt.parseInt(c_int, body[0..space], 10);
    }

    fn killWorker(self: *Supervisor, pid: c_int) !void {
        try expectOk(uv.uv_kill(pid, uv.SIGKILL));
        try self.waitUntilDead(pid);
    }

    fn waitUntilDead(self: *Supervisor, pid: c_int) !void {
        const deadline = Deadline.start();
        while (uv.uv_kill(pid, 0) == 0) {
            if (deadline.passed()) return error.WorkerStillAlive;
            self.tick();
        }
    }

    fn stop(self: *Supervisor) !void {
        try expectOk(uv.uv_process_kill(&self.process, uv.SIGTERM));
        try self.waitForExit();
        if (builtin.os.tag != .windows) {
            try testing.expectEqual(@as(c_int, 0), self.term_signal);
            try testing.expectEqual(@as(i64, 0), self.exit_status);
        }
    }

    fn waitForExit(self: *Supervisor) !void {
        const deadline = Deadline.start();
        while (!self.exited) {
            if (deadline.passed()) return error.SupervisorDidNotExit;
            self.tick();
        }
    }

    fn waitUntilNotListening(self: *Supervisor) !void {
        const deadline = Deadline.start();
        while (!deadline.passed()) {
            var exchange: Exchange = .{};
            _ = exchange.run(&self.loop, self.port) catch |err| switch (err) {
                error.ConnectFailed => return,
                else => {},
            };
            self.tick();
        }
        return error.StillListening;
    }
};

const Deadline = struct {
    end_ns: u64,

    fn start() Deadline {
        return .{ .end_ns = uv.uv_hrtime() + timeout_ms * std.time.ns_per_ms };
    }

    fn passed(self: Deadline) bool {
        return uv.uv_hrtime() >= self.end_ns;
    }
};

const Exchange = struct {
    tcp: uv.uv_tcp_t = undefined,
    timer: uv.uv_timer_t = undefined,
    connect_req: uv.uv_connect_t = undefined,
    write_req: uv.uv_write_t = undefined,
    buffer: [4096]u8 = undefined,
    len: usize = 0,
    outcome: ?anyerror!void = null,
    open: usize = 0,

    const request = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";

    fn run(self: *Exchange, loop: *uv.uv_loop_t, port: u16) ![]const u8 {
        var addr: uv.struct_sockaddr_in = undefined;
        try expectOk(uv.uv_ip4_addr("127.0.0.1", port, &addr));
        try expectOk(uv.uv_tcp_init(loop, &self.tcp));
        self.tcp.data = self;
        self.open += 1;
        defer self.close(loop);
        try expectOk(uv.uv_timer_init(loop, &self.timer));
        self.timer.data = self;
        self.open += 1;
        try expectOk(uv.uv_timer_start(&self.timer, onTimeout, request_timeout_ms, 0));
        self.connect_req.data = self;
        if (uv.uv_tcp_connect(&self.connect_req, &self.tcp, @ptrCast(&addr), onConnect) != 0) return error.ConnectFailed;

        while (self.outcome == null) _ = uv.uv_run(loop, uv.UV_RUN_ONCE);
        try self.outcome.?;
        return self.buffer[0..self.len];
    }

    fn close(self: *Exchange, loop: *uv.uv_loop_t) void {
        if (self.open == 0) return;
        uv.uv_close(@ptrCast(&self.timer), onClosed);
        uv.uv_close(@ptrCast(&self.tcp), onClosed);
        while (self.open > 0) _ = uv.uv_run(loop, uv.UV_RUN_ONCE);
    }

    fn finish(self: *Exchange, outcome: anyerror!void) void {
        if (self.outcome == null) self.outcome = outcome;
    }

    fn onClosed(handle: [*c]uv.uv_handle_t) callconv(.c) void {
        const self: *Exchange = @ptrCast(@alignCast(handle.*.data));
        self.open -= 1;
    }

    fn onTimeout(timer: [*c]uv.uv_timer_t) callconv(.c) void {
        const self: *Exchange = @ptrCast(@alignCast(timer.*.data));
        self.finish(error.RequestTimedOut);
    }

    fn onConnect(req: [*c]uv.uv_connect_t, status: c_int) callconv(.c) void {
        const self: *Exchange = @ptrCast(@alignCast(req.*.data));
        if (status < 0) return self.finish(error.ConnectFailed);
        var buf = uv.uv_buf_init(@constCast(request.ptr), request.len);
        self.write_req.data = self;
        if (uv.uv_write(&self.write_req, @ptrCast(&self.tcp), &buf, 1, onWrite) != 0) return self.finish(error.WriteFailed);
        if (uv.uv_read_start(@ptrCast(&self.tcp), onAlloc, onRead) != 0) self.finish(error.ReadFailed);
    }

    fn onWrite(req: [*c]uv.uv_write_t, status: c_int) callconv(.c) void {
        const self: *Exchange = @ptrCast(@alignCast(req.*.data));
        if (status < 0) self.finish(error.WriteFailed);
    }

    fn onAlloc(handle: [*c]uv.uv_handle_t, _: usize, buf: [*c]uv.uv_buf_t) callconv(.c) void {
        const self: *Exchange = @ptrCast(@alignCast(handle.*.data));
        const spare = self.buffer[self.len..];
        buf.* = uv.uv_buf_init(spare.ptr, @intCast(spare.len));
    }

    fn onRead(stream: [*c]uv.uv_stream_t, nread: isize, _: [*c]const uv.uv_buf_t) callconv(.c) void {
        const self: *Exchange = @ptrCast(@alignCast(stream.*.data));
        if (nread == uv.UV_EOF) return self.finish({});
        if (nread < 0) return self.finish(error.ReadFailed);
        self.len += @intCast(nread);
        if (self.len == self.buffer.len) self.finish(error.ResponseTooLarge);
    }
};

fn showServerLogs() bool {
    var buf: [8]u8 = undefined;
    var len: usize = buf.len;
    const status = uv.uv_os_getenv("AZIG_TEST_SERVER_LOGS", &buf, &len);
    return status == 0 or status == uv.UV_ENOBUFS;
}

fn freePort(loop: *uv.uv_loop_t) !u16 {
    var tcp: uv.uv_tcp_t = undefined;
    try expectOk(uv.uv_tcp_init(loop, &tcp));
    defer {
        uv.uv_close(@ptrCast(&tcp), null);
        _ = uv.uv_run(loop, uv.UV_RUN_DEFAULT);
    }
    var addr: uv.struct_sockaddr_in = undefined;
    try expectOk(uv.uv_ip4_addr("127.0.0.1", 0, &addr));
    try expectOk(uv.uv_tcp_bind(&tcp, @ptrCast(&addr), 0));
    var len: c_int = @sizeOf(uv.struct_sockaddr_in);
    try expectOk(uv.uv_tcp_getsockname(&tcp, @ptrCast(&addr), &len));
    return std.mem.bigToNative(u16, addr.sin_port);
}

fn expectOk(status: c_int) !void {
    if (status != 0) {
        std.debug.print("libuv error: {s}\n", .{uv.uv_strerror(status)});
        return error.LibuvError;
    }
}

fn expectWorkersReplaced(reuse_port: bool) !void {
    var supervisor: Supervisor = undefined;
    try supervisor.start(reuse_port, "-");
    defer supervisor.deinit();

    var killed: [3]c_int = undefined;
    for (&killed, 0..) |*pid, i| {
        pid.* = try supervisor.waitForWorker(killed[0..i]);
        try supervisor.killWorker(pid.*);
    }
    const survivor = try supervisor.waitForWorker(&killed);

    try supervisor.stop();
    try supervisor.waitUntilNotListening();
    try supervisor.waitUntilDead(survivor);
}

test "killed worker processes are replaced, and stop with the supervisor (shared socket)" {
    if (!supported) return error.SkipZigTest;
    try expectWorkersReplaced(false);
}

test "killed worker processes are replaced, and stop with the supervisor (reuse_port)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try expectWorkersReplaced(true);
}

/// The pids of the `<scope>-<pid>` files in `dir`.
fn markedPids(dir: std.Io.Dir, scope: []const u8, pids: *[8]c_int) ![]const c_int {
    var len: usize = 0;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, scope) or entry.name.len <= scope.len or entry.name[scope.len] != '-') continue;
        if (len == pids.len) return error.TooManyMarks;
        pids[len] = try std.fmt.parseInt(c_int, entry.name[scope.len + 1 ..], 10);
        len += 1;
    }
    return pids[0..len];
}

fn waitForMarks(supervisor: *Supervisor, dir: std.Io.Dir, scope: []const u8, count: usize, pids: *[8]c_int) ![]const c_int {
    const deadline = Deadline.start();
    while (!deadline.passed()) {
        const marked = try markedPids(dir, scope, pids);
        if (marked.len >= count) return marked;
        supervisor.tick();
    }
    return error.JobsDidNotRun;
}

test ".once jobs run in one worker process, and move to the replacement of a killed one" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const jobs_dir = ".zig-cache/tmp/" ++ tmp.sub_path ++ "\x00";

    var supervisor: Supervisor = undefined;
    try supervisor.start(false, jobs_dir[0 .. jobs_dir.len - 1 :0]);
    defer supervisor.deinit();

    var pids: [8]c_int = undefined;
    _ = try waitForMarks(&supervisor, tmp.dir, "per_process", 2, &pids);
    // Many intervals: a second process running it would have left its mark.
    for (0..10) |_| supervisor.tick();
    var once_pids: [8]c_int = undefined;
    const once = try markedPids(tmp.dir, "once", &once_pids);
    try testing.expectEqual(@as(usize, 1), once.len);

    const first = once[0];
    try supervisor.killWorker(first);
    const after = try waitForMarks(&supervisor, tmp.dir, "once", 2, &once_pids);
    try testing.expectEqual(@as(usize, 2), after.len);
    try testing.expect(after[0] != after[1]);

    try supervisor.stop();
}
