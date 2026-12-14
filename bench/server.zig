//! The server `bench/wrk.sh` benchmarks: an empty 200 on every path. The worker layout comes
//! from build options (`zig build bench -Dbench-workers=4 ...`).

const std = @import("std");
const azig = @import("azig");
const options = @import("bench_options");

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main() !void {
    const router: azig.Router = comptime .{
        .handlers = &.{.on(.GET, "", onResponse, .{})},
    };
    const config: azig.Config = .{
        .listen = .{ .reuse_port = options.reuse_port },
        .workers = .{ .processes = options.num_workers, .threads = options.threads },
    };

    try azig.Server(.{}).run(std.heap.smp_allocator, router, .{ .config = config });
}

fn onResponse(_: std.Io, _: *azig.Request, _: *azig.Response) !void {}
