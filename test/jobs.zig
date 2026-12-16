//! End-to-end tests of user-defined jobs on a running server.

const std = @import("std");
const testing = std.testing;
const azig = @import("azig");
const support = @import("support.zig");

/// The threads a job ran on.
const Runs = struct {
    ids: [512]std.Thread.Id = undefined,
    len: std.atomic.Value(usize) = .init(0),

    fn record(runs: *Runs) void {
        const i = runs.len.fetchAdd(1, .monotonic);
        if (i < runs.ids.len) runs.ids[i] = std.Thread.getCurrentId();
    }

    /// Only once the server has stopped.
    fn threads(runs: *const Runs) []const std.Thread.Id {
        return runs.ids[0..@min(runs.len.raw, runs.ids.len)];
    }

    fn distinct(runs: *const Runs) usize {
        const ids = runs.threads();
        var count: usize = 0;
        for (ids, 0..) |id, i| count += @intFromBool(std.mem.indexOfScalar(std.Thread.Id, ids[0..i], id) == null);
        return count;
    }
};

const Each = struct { loop: *Runs, process: *Runs, server: *Runs, canceled: *std.atomic.Value(bool) };

const Server = azig.Server(.{ .Injected = struct { Each } });

fn eachLoop(each: Each) void {
    each.loop.record();
}

fn eachProcess(arena: std.mem.Allocator, each: Each) !void {
    _ = try arena.alloc(u8, 1024);
    each.process.record();
}

fn onceEach(each: Each, _: std.Io) void {
    each.server.record();
}

fn forever(io: std.Io, each: Each) !void {
    std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromSeconds(60) }, io) catch |err| {
        each.canceled.store(true, .monotonic);
        return err;
    };
}

fn ok(_: std.Io, _: *azig.Request, _: *azig.Response) !void {}

test "jobs run on the event loops their scope names, and stop with the server" {
    var loop_runs: Runs = .{};
    var process_runs: Runs = .{};
    var server_runs: Runs = .{};
    var canceled: std.atomic.Value(bool) = .init(false);
    const each: Each = .{ .loop = &loop_runs, .process = &process_runs, .server = &server_runs, .canceled = &canceled };

    var server = Server.init(testing.allocator, .{ .routes = &.{.on(.GET, "/", ok, .{})} }, .{
        .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 2 } },
        .inject = .{each},
        .jobs = &.{
            .every("each loop", .fromMilliseconds(10), eachLoop, .{ .scope = .per_loop }),
            .every("each process", .fromMilliseconds(10), eachProcess, .{ .scope = .per_process }),
            .every("once", .fromMilliseconds(10), onceEach, .{}),
            .every("forever", .fromMilliseconds(10), forever, .{}),
        },
    });
    defer server.deinit();
    var running = try support.startServer(&server);
    support.raw_client.sleep(200);
    running.stop();

    try testing.expectEqual(@as(usize, 2), loop_runs.distinct());
    try testing.expectEqual(@as(usize, 1), process_runs.distinct());
    try testing.expectEqual(@as(usize, 1), server_runs.distinct());
    // One process: its first loop is also the server's.
    try testing.expectEqual(process_runs.threads()[0], server_runs.threads()[0]);
    try testing.expect(canceled.load(.monotonic));
}

test "a job with an interval of 0 keeps the server from starting" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;

    var server = azig.Server(.{}).init(testing.allocator, .{ .routes = &.{.on(.GET, "/", ok, .{})} }, .{
        .config = .{ .listen = .{ .port = 0 }, .workers = .{ .threads = 1 } },
        .jobs = &.{.every("never", .zero, struct {
            fn run() void {}
        }.run, .{})},
    });
    defer server.deinit();
    try testing.expectError(error.InvalidJobInterval, server.start());
}
