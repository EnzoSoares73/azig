//! Jobs: functions the server runs at fixed intervals, with the same injected values as handlers.
//! Run it with `zig build run-jobs`, then: curl localhost:2500/

const std = @import("std");
const azig = @import("azig");

const Stats = struct {
    requests: std.atomic.Value(u64) = .init(0),
    /// Written by the `.once` job, read by handlers.
    per_minute: std.atomic.Value(u64) = .init(0),
};

const Server = azig.Server(.{ .Injected = struct { *Stats } });

pub fn main(init: std.process.Init) !void {
    var stats: Stats = .{};

    try Server.run(init.gpa, .{ .routes = &.{.on(.GET, "/", show, .{})} }, .{
        .inject = .{&stats},
        .jobs = &.{
            .every("request rate", .fromSeconds(60), measure, .{}),
            .every("heartbeat", .fromSeconds(10), heartbeat, .{ .scope = .per_process }),
        },
    });
}

fn measure(stats: *Stats) void {
    stats.per_minute.store(stats.requests.swap(0, .monotonic), .monotonic);
}

fn heartbeat(arena: std.mem.Allocator, stats: *Stats) !void {
    const line = try std.fmt.allocPrint(arena, "{d} requests in the last minute", .{stats.per_minute.load(.monotonic)});
    std.log.info("{s}", .{line});
}

fn show(stats: *Stats, response: *azig.Response) !void {
    _ = stats.requests.fetchAdd(1, .monotonic);
    try response.print("{d} requests in the last minute\n", .{stats.per_minute.load(.monotonic)});
}
