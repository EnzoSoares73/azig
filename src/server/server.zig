const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const uv = @import("uv");
const Config = @import("../config.zig").Config;
const routing = @import("../routing/router.zig");
const Router = routing.Router;
const checkRequestContext = @import("../routing/dispatch.zig").checkRequestContext;
const util = @import("../util.zig");

const sync = @import("../io/sync.zig");
const Libuv = @import("../io/libuv.zig").Libuv;
const OffloadPool = @import("../io/offload_pool.zig").OffloadPool;
const GenericWorker = @import("worker.zig").Worker;
const scheduler = @import("../jobs/scheduler.zig");
const job_mod = @import("../jobs/job.zig");
const supervisor = @import("supervisor.zig");
const sockets = @import("sockets.zig");
const GenericConnection = @import("connection.zig").Connection;
const TaskOwner = @import("connection.zig").TaskOwner;
const Hub = @import("../websocket/topics.zig").Hub;
const Plan = @import("plan.zig").Plan;
const Mode = @import("plan.zig").Mode;
const cpuCount = @import("plan.zig").cpuCount;
const logger = std.log.scoped(.server);

const pool_prune_interval_ms: u64 = 60_000;

pub fn Server(comptime Injected: type, comptime RequestContext: type) type {
    comptime checkRequestContext(RequestContext);

    return struct {
        allocator: mem.Allocator,
        config: Config = .{},
        injected: Injected,
        routes: routing.Table,

        // Guards the fields below and every `stop_signal`, so stop() never sends on a closed
        // handle.
        mutex: std.Io.Mutex = .init,
        stop_requested: bool = false,
        workers: []Worker = &.{},
        supervisor: ?*Supervisor = null,
        /// The bound port while listening (resolves port 0).
        bound_port: u16 = 0,
        offload_pool: ?*OffloadPool = null,
        /// Must outlive the server.
        jobs: []const Job = &.{},
        job_runs: []JobRun = &.{},
        hub: Hub,

        const Self = @This();
        const Connection = GenericConnection(RequestContext);
        const Context = Connection.Context;

        pub const StartError = error{
            InvalidJobInterval,
            LoopInitFailed,
            ServerInitFailed,
            InvalidListenAddress,
            BindFailed,
            ListenFailed,
            StopSignalInitFailed,
            InterruptSignalInitFailed,
            IoInitFailed,
            WorkerSpawnFailed,
            WorkerChannelFailed,
        };

        const WorkerError = StartError || mem.Allocator.Error;

        const internals = .{
            .Server = Self,
            .Context = Context,
            .Error = WorkerError,
            .serverJobs = serverJobs,
            .watchStopSignals = watchStopSignals,
            .publishStopSignal = publishStopSignal,
            .unpublishStopSignal = unpublishStopSignal,
            .onInterrupt = onInterrupt,
            .onTerminate = onTerminate,
            .setBoundPort = setBoundPort,
            .closeConnectionHandle = Connection.closeHandle,
            .onDeadline = Connection.onDeadline,
            .onConnection = Connection.onConnection,
            .onStall = onStall,
            .isStopping = isStopping,
        };
        const Worker = GenericWorker(internals);
        const Supervisor = supervisor.Supervisor(internals);
        const Source = Worker.Source;

        pub const Job = job_mod.Job(Injected);

        const JobRun = struct {
            server: *Self,
            job: *const Job,
            owner: TaskOwner,
        };

        pub const Options = if (@typeInfo(Injected).@"struct".field_types.len == 0) struct {
            config: Config = .{},
            inject: Injected = .{},
            /// Must outlive the server.
            jobs: []const Job = &.{},
        } else struct {
            config: Config = .{},
            inject: Injected,
            /// Must outlive the server.
            jobs: []const Job = &.{},
        };

        /// Call `deinit` after `start()` has returned.
        pub fn init(allocator: mem.Allocator, comptime router: Router, options: Options) Self {
            return .{
                .allocator = allocator,
                .config = options.config,
                .injected = options.inject,
                .jobs = options.jobs,
                .hub = .{ .allocator = allocator },
                .routes = routing.Compiled(Injected, RequestContext, router).table,
            };
        }

        /// `init`, `start` and `deinit`.
        pub fn run(allocator: mem.Allocator, comptime router: Router, options: Options) WorkerError!void {
            var server = init(allocator, router, options);
            defer server.deinit();
            try server.start();
        }

        pub fn deinit(self: *Self) void {
            self.* = undefined;
        }

        /// Blocks until `stop()` is called and every connection has wound down.
        pub fn start(self: *Self) WorkerError!void {
            const plan = Plan.of(self.config);
            if (plan.mode != .worker_process) logger.info("Starting server", .{});

            for (self.jobs) |job| {
                if (job.interval.nanoseconds <= 0) {
                    logger.warn("Job '{s}' has an interval of {f}; it must be positive", .{ job.name, job.interval });
                    return error.InvalidJobInterval;
                }
            }
            const job_runs = try self.allocator.alloc(JobRun, self.jobs.len);
            defer self.allocator.free(job_runs);
            for (job_runs, self.jobs) |*job_run, *job| job_run.* = .{ .server = self, .job = job, .owner = .{ .job = job.name } };
            self.job_runs = job_runs;
            defer self.job_runs = &.{};

            const workers = try self.allocator.alloc(Worker, if (plan.mode == .processes) 0 else plan.threads);
            defer self.allocator.free(workers);
            for (workers, 0..) |*worker, index| worker.* = .{ .server = self, .index = index, .slot = plan.slot };

            var process_supervisor: Supervisor = .{ .server = self, .processes = plan.processes, .threads = plan.threads };
            {
                self.lock();
                defer self.unlock();
                self.workers = workers;
                if (plan.mode == .processes) self.supervisor = &process_supervisor;
            }
            defer {
                self.lock();
                self.workers = &.{};
                self.supervisor = null;
                self.bound_port = 0;
                self.stop_requested = false;
                self.unlock();
            }

            var offload_pool: OffloadPool = .init(self.allocator, self.config.workers.offload_threads orelse cpuCount());
            defer offload_pool.deinit();
            self.offload_pool = &offload_pool;
            defer self.offload_pool = null;

            const result = switch (plan.mode) {
                .processes => if (comptime supervisor.supported) process_supervisor.run() else unreachable,
                .threads, .worker_process => self.runWorkers(workers, plan.mode),
            };
            for (workers) |*worker| {
                if (worker.thread) |thread| thread.join();
            }
            try result;
            for (workers) |*worker| {
                if (worker.start_error) |err| return err;
            }
            if (plan.mode != .worker_process) logger.info("Server stopped", .{});
        }

        fn runWorkers(self: *Self, workers: []Worker, mode: Mode) WorkerError!void {
            var listeners: []sockets.Socket = &.{};
            defer self.allocator.free(listeners);
            if (mode == .threads) {
                listeners = try self.allocator.alloc(sockets.Socket, workers.len);
                const port = sockets.listen(self.allocator, self.config, listeners) catch |err| {
                    self.allocator.free(listeners);
                    listeners = &.{};
                    return err;
                };
                setBoundPort(self, port);
            }
            const Sources = struct {
                sockets: []sockets.Socket,
                fn get(sources: @This(), index: usize) Source {
                    if (sources.sockets.len > 0) return .{ .socket = sources.sockets[index] };
                    return .{ .supervisor = @intCast(supervisor.first_channel_fd + index) };
                }
            };
            const sources: Sources = .{ .sockets = listeners };

            for (workers[1..], 1..) |*worker, index| {
                worker.thread = std.Thread.spawn(.{}, Worker.threadMain, .{ worker, sources.get(index) }) catch |err| {
                    logger.warn("Failed to spawn a worker thread: {}", .{err});
                    if (listeners.len > 0) for (listeners[index..]) |socket| sockets.close(socket);
                    worker.fail(error.WorkerSpawnFailed);
                    break;
                };
            }
            try workers[0].run(sources.get(0));
        }

        fn lock(self: *Self) void {
            self.mutex.lockUncancelable(sync.io());
        }

        fn unlock(self: *Self) void {
            self.mutex.unlock(sync.io());
        }

        fn isStopping(self: *Self) bool {
            self.lock();
            defer self.unlock();
            return self.stop_requested;
        }

        fn setBoundPort(self: *Self, port: u16) void {
            self.lock();
            defer self.unlock();
            self.bound_port = port;
        }

        /// Returns the SIGTERM watcher, if any.
        fn watchStopSignals(self: *Self, loop: *uv.uv_loop_t, interrupt: *uv.uv_signal_t, terminate: *uv.uv_signal_t, callback: uv.uv_signal_cb) StartError!?*uv.uv_signal_t {
            try watchSignal(self, loop, interrupt, uv.SIGINT, callback);
            if (builtin.os.tag == .windows) return null;
            try watchSignal(self, loop, terminate, uv.SIGTERM, callback);
            return terminate;
        }

        /// If stop() already ran, sends the signal now.
        fn publishStopSignal(self: *Self, slot: *?*uv.uv_async_t, signal: *uv.uv_async_t) void {
            self.lock();
            defer self.unlock();
            slot.* = signal;
            if (self.stop_requested) _ = uv.uv_async_send(signal);
        }

        /// From then on stop() won't touch the signal, so it can be closed.
        fn unpublishStopSignal(self: *Self, slot: *?*uv.uv_async_t) void {
            self.lock();
            defer self.unlock();
            slot.* = null;
        }

        /// One-shot: a second Ctrl+C kills the process.
        fn watchSignal(self: *Self, loop: *uv.uv_loop_t, signal: *uv.uv_signal_t, signum: c_int, callback: uv.uv_signal_cb) StartError!void {
            try util.uvCheck(uv.uv_signal_init(loop, signal), "initialize the interrupt signal", error.InterruptSignalInitFailed);
            signal.data = self;
            try util.uvCheck(uv.uv_signal_start_oneshot(signal, callback, signum), "watch for interrupts", error.InterruptSignalInitFailed);
        }

        /// null if not ready to serve. Safe to call from any thread.
        pub fn listeningPort(self: *Self) ?u16 {
            self.lock();
            defer self.unlock();
            if (self.supervisor) |active| return if (active.stop_signal != null) self.bound_port else null;
            if (self.workers.len == 0 or self.bound_port == 0) return null;
            for (self.workers) |*worker| {
                if (worker.stop_signal == null) return null;
            }
            return self.bound_port;
        }

        /// Safe to call from any thread, before or during `start()`. Returns immediately.
        pub fn stop(self: *Self) void {
            self.lock();
            defer self.unlock();

            self.stop_requested = true;
            if (self.supervisor) |active| {
                if (active.stop_signal) |signal| _ = uv.uv_async_send(signal);
            }
            for (self.workers) |*worker| {
                if (worker.stop_signal) |signal| _ = uv.uv_async_send(signal);
            }
        }

        fn onInterrupt(handle: [*c]uv.uv_signal_t, _: c_int) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(handle.*.data));
            logger.info("Interrupt received", .{});
            self.stop();
        }

        fn onTerminate(handle: [*c]uv.uv_signal_t, _: c_int) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(handle.*.data));
            self.stop();
        }

        fn onStall(owner: ?*anyopaque, duration_ns: u64) void {
            const ms = duration_ns / std.time.ns_per_ms;
            if (owner) |arg| switch (@as(*const TaskOwner, @ptrCast(@alignCast(arg))).*) {
                .connection => |opaque_state| {
                    const state: *Connection = @ptrCast(@alignCast(opaque_state));
                    if (state.request) |request| {
                        logger.warn("{t} {s} blocked the event loop for {d}ms without waiting through its Io (every other request of this worker waited); consider azig.yield, azig.offload or `.offload = true`", .{ request.method, request.path, ms });
                        return;
                    }
                },
                .job => |name| {
                    logger.warn("Job '{s}' blocked the event loop for {d}ms without waiting through its Io; consider azig.yield or azig.offload", .{ name, ms });
                    return;
                },
            };
            logger.warn("A task blocked the event loop for {d}ms without waiting through its Io", .{ms});
        }

        /// Each job's `owner` must point to a `TaskOwner`.
        fn serverJobs(ctx: *Context, job_runs: []JobRun) mem.Allocator.Error![]scheduler.Job {
            const internal = internalJobs(ctx);
            const jobs = try ctx.allocator.alloc(scheduler.Job, internal.len + job_runs.len);
            @memcpy(jobs[0..internal.len], &internal);
            for (jobs[internal.len..], job_runs) |*job, *job_run| job.* = .{
                .name = job_run.job.name,
                .scope = job_run.job.scope,
                .interval = util.milliseconds(job_run.job.interval),
                .run = runUserJob,
                .arg = job_run,
                .owner = &job_run.owner,
            };
            return jobs;
        }

        fn runUserJob(io: std.Io, arg: ?*anyopaque) anyerror!void {
            const job_run: *JobRun = @ptrCast(@alignCast(arg.?));
            var arena: std.heap.ArenaAllocator = .init(job_run.server.allocator);
            defer arena.deinit();
            return job_run.job.run(io, &job_run.server.injected, arena.allocator(), &job_run.server.hub);
        }

        fn internalJobs(ctx: *Context) [1]scheduler.Job {
            return .{
                .{
                    .name = prune_pools_owner.job,
                    .scope = .per_loop,
                    .interval = pool_prune_interval_ms,
                    .run = runPrunePools,
                    .arg = ctx,
                    .owner = @constCast(&prune_pools_owner),
                },
            };
        }

        const prune_pools_owner: TaskOwner = .{ .job = "prune pools" };

        fn runPrunePools(_: std.Io, arg: ?*anyopaque) anyerror!void {
            const ctx: *Context = @ptrCast(@alignCast(arg.?));
            ctx.prunePools();
            const freed = ctx.lio.pruneIdle(ctx.pool_size);
            if (freed > 0) logger.debug("Freed {d} idle task stacks", .{freed});
        }
    };
}

const testing = std.testing;

test "the loop's prune job trims the pools and the idle task stacks" {
    const TestServer = Server(@Tuple(&.{}), void);
    var ctx: TestServer.Context = undefined;
    ctx.pool_size = 1;
    ctx.allocator = testing.allocator;
    try ctx.initPools();
    defer ctx.deinitPools();

    var states: [3]*TestServer.Connection = undefined;
    for (&states) |*state| state.* = try ctx.state_allocator.acquire();
    for (states) |state| ctx.state_allocator.release(state);

    var loop: uv.uv_loop_t = undefined;
    try util.initLoop(&loop);
    defer util.closeLoop(&loop);
    var lio: Libuv = undefined;
    try lio.init(testing.allocator, &loop, .{ .stack_size = 256 * 1024 });
    defer lio.deinit();
    ctx.lio = &lio;
    const noop = struct {
        fn f(_: *anyopaque) void {}
    }.f;
    for (0..3) |_| _ = try lio.spawnDetached(noop, noop, &ctx, null);
    _ = uv.uv_run(&loop, uv.UV_RUN_DEFAULT);
    try testing.expectEqual(3, lio.idle_count);

    const jobs = TestServer.internalJobs(&ctx);
    for (0..2) |_| try jobs[0].run(testing.io, jobs[0].arg);
    try testing.expectEqual(@as(usize, 1), ctx.state_allocator.all.len());
    try testing.expectEqual(1, lio.idle_count);
}
