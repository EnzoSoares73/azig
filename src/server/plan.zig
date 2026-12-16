const std = @import("std");
const Config = @import("../config.zig").Config;
const supervisor = @import("supervisor.zig");
const logger = std.log.scoped(.server);

pub const Mode = enum { threads, processes, worker_process };

/// How many processes and threads a server runs on.
pub const Plan = struct {
    mode: Mode,
    processes: usize,
    threads: usize,
    /// The supervisor's slot of this worker process; 0 without a supervisor.
    slot: usize = 0,

    pub fn of(config: Config) Plan {
        const processes = config.workers.processes orelse cpuCount();
        const threads = @max(1, config.workers.threads orelse cpuCount() / @max(1, processes));
        if (processes == 0) return .{ .mode = .threads, .processes = 0, .threads = threads };
        if (!supervisor.supported) {
            logger.warn("Worker processes are not supported on this platform, running every worker as a thread", .{});
            return .{ .mode = .threads, .processes = 0, .threads = processes * threads };
        }
        if (supervisor.workerSlot()) |slot| return .{ .mode = .worker_process, .processes = 1, .threads = threads, .slot = slot };
        return .{ .mode = .processes, .processes = processes, .threads = threads };
    }
};

pub fn cpuCount() usize {
    return std.Thread.getCpuCount() catch |err| {
        logger.warn("Failed to get the CPU count, using 1: {}", .{err});
        return 1;
    };
}

const testing = std.testing;

test "workers.processes and workers.threads select the mode" {
    const cpus = try std.Thread.getCpuCount();
    try testing.expectEqual(Plan{ .mode = .threads, .processes = 0, .threads = 1 }, Plan.of(.{ .workers = .{ .threads = 1 } }));
    try testing.expectEqual(Plan{ .mode = .threads, .processes = 0, .threads = 1 }, Plan.of(.{ .workers = .{ .processes = 0, .threads = 0 } }));
    try testing.expectEqual(Plan{ .mode = .threads, .processes = 0, .threads = cpus }, Plan.of(.{}));
    try testing.expectEqual(Plan{ .mode = .processes, .processes = 4, .threads = 2 }, Plan.of(.{ .workers = .{ .processes = 4, .threads = 2 } }));
    try testing.expectEqual(Plan{ .mode = .processes, .processes = cpus, .threads = 1 }, Plan.of(.{ .workers = .{ .processes = null } }));
    try testing.expectEqual(Plan{ .mode = .processes, .processes = 2, .threads = @max(1, cpus / 2) }, Plan.of(.{ .workers = .{ .processes = 2 } }));
}
