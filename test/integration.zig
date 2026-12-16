//! End-to-end tests over TCP against the public `azig` module; unit tests live in `src/`.

test {
    _ = @import("http.zig");
    _ = @import("routing.zig");
    _ = @import("concurrency.zig");
    _ = @import("jobs.zig");
    _ = @import("process_isolation.zig");
    _ = @import("testing.zig");
}
