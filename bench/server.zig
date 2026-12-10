//! The server `bench/wrk.sh` benchmarks: an empty 200 on every path. The worker layout comes
//! from build options (`zig build bench -Dbench-workers=4 ...`), since `Config` is comptime.

const std = @import("std");
const azig = @import("azig");
const options = @import("bench_options");

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main() !void {
    const router: azig.Router = comptime .{
        .handlers = &.{.get("", onResponse)},
    };
    const config: azig.Config = .{
        .listen = .{ .reuse_port = options.reuse_port },
        .workers = .{ .processes = options.num_workers, .threads = options.threads },
    };

    var server = try azig.Server(.{}).init(std.heap.smp_allocator, config, router, {});
    defer server.deinit();
    try server.start();
}

fn onResponse(_: std.Io, _: *azig.Request, _: *azig.Response) !void {}
