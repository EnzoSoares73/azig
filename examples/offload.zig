//! Long computations without blocking the other requests: yielding to the event loop, and
//! moving work to the offload pool. Run it with `zig build run-offload`, then:
//!   curl localhost:2500/checksum --data-binary @build.zig
//!   curl "localhost:2500/primes?below=5000000"
//!   curl localhost:2500/blocking

const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const Below = sv.Schema(.{ .below = sv.Number(u64, .{ .required = false, .max = 100_000_000 }) }, .{});

const router: azig.Router = .{
    .handlers = &.{
        .post("/checksum", checksum),
        .get("/primes", primes),
        .on(.GET, "/blocking", blocking, .{ .config = .{ .offload = true } }),
    },
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, router, {});
    defer server.deinit();
    try server.start();
}

/// Stays on the event loop, but lets it serve other requests every 64 KiB.
fn checksum(io: std.Io, request: *azig.Request, response: *azig.Response) !void {
    var sum: u64 = 0;
    for (request.body orelse "", 0..) |byte, i| {
        sum +%= byte;
        if (i % 65536 == 0) try azig.yield(io);
    }
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{d}", .{sum});
}

/// Moves only the CPU-heavy part to the offload pool.
fn primes(io: std.Io, query: azig.Query(Below), response: *azig.Response) !void {
    const count = try azig.offload(io, countPrimes, .{query.below orelse 100_000});
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{d}", .{count});
}

fn countPrimes(below: u64) u64 {
    var count: u64 = 0;
    var n: u64 = 2;
    while (n < below) : (n += 1) {
        var d: u64 = 2;
        const prime = while (d * d <= n) : (d += 1) {
            if (n % d == 0) break false;
        } else true;
        if (prime) count += 1;
    }
    return count;
}

/// Runs on a pool thread, with a `std.Io.Threaded`: blocking here does not hold up the loop.
fn blocking(io: std.Io, response: *azig.Response) !void {
    try std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(500) }, io);
    response.body = "done";
}
