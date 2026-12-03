const std = @import("std");

/// The `Io` for `std.Io.Mutex`es shared between threads (the pools, the server's stop
/// signalling). They are taken outside any task (the loop's own context, the thread calling
/// `stop()`), so they need a futex that works from every thread: `Io.Threaded`'s is the OS's.
/// Locking uses only its futex, never its thread pool.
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
