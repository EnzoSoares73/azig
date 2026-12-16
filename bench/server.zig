//! The server `bench/wrk.sh` benchmarks, with one route per scenario. The worker layout comes
//! from build options (`zig build bench -Dbench-workers=4 ...`).

const std = @import("std");
const azig = @import("azig");
const options = @import("bench_options");

pub const std_options: std.Options = .{ .log_level = .info };

const payload: [1024 * 1024]u8 = @splat('x');

pub fn main() !void {
    const router: azig.Router = comptime .{
        .routes = &.{
            .on(.GET, "/", empty, .{}),
            .on(.GET, "/json", json, .{}),
            .on(.GET, "/bytes/:size", bytes, .{}),
            .on(.POST, "/upload", upload, .{ .max_payload_size = payload.len }),
            .on(.GET, "/sleep/:ms", sleep, .{}),
        },
    };
    const config: azig.Config = .{
        .listen = .{ .reuse_port = options.reuse_port },
        .workers = .{ .processes = options.num_workers, .threads = options.threads },
    };

    try azig.Server(.{}).run(std.heap.smp_allocator, router, .{ .config = config });
}

fn empty() void {}

const User = struct { id: u32, name: []const u8, email: []const u8, active: bool };

fn json() azig.Json([]const User) {
    return .from(&.{
        .{ .id = 1, .name = "Ana", .email = "ana@example.com", .active = true },
        .{ .id = 2, .name = "Bo", .email = "bo@example.com", .active = false },
        .{ .id = 3, .name = "Cy", .email = "cy@example.com", .active = true },
    });
}

/// Static memory, so only sending the body is measured.
fn bytes(path: azig.Path(struct { size: u32 })) []const u8 {
    return payload[0..@min(path.size, payload.len)];
}

fn upload(request: *const azig.Request, response: *azig.Response) !void {
    try response.print("{d}", .{if (request.body) |body| body.len else 0});
}

fn sleep(io: std.Io, path: azig.Path(struct { ms: u16 })) !void {
    try std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(path.ms) }, io);
}
