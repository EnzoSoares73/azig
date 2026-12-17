const std = @import("std");

/// For mutexes taken outside any task: `Io.Threaded`'s futex works from every thread.
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

test "std.Io.Mutex with this Io provides mutual exclusion between threads" {
    const Shared = struct {
        mutex: std.Io.Mutex = .init,
        counter: usize = 0,

        fn work(shared: *@This()) void {
            for (0..10_000) |_| {
                shared.mutex.lockUncancelable(io());
                defer shared.mutex.unlock(io());
                shared.counter += 1;
            }
        }
    };

    var shared: Shared = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Shared.work, .{&shared});
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(usize, 40_000), shared.counter);
}
