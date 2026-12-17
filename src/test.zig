//! Every source file must be listed here. End-to-end tests are in `test/`.

const std = @import("std");

test {
    _ = @import("azig.zig");
    _ = @import("config.zig");
    _ = @import("testing.zig");
    _ = @import("constants.zig");
    _ = @import("util.zig");

    _ = @import("http/cookie.zig");
    _ = @import("http/fields.zig");
    _ = @import("http/form.zig");
    _ = @import("http/header.zig");
    _ = @import("http/http_error.zig");
    _ = @import("http/failure.zig");
    _ = @import("http/multipart.zig");
    _ = @import("http/negotiation.zig");
    _ = @import("http/percent.zig");
    _ = @import("http/request.zig");
    _ = @import("http/request_test.zig");
    _ = @import("http/response.zig");

    _ = @import("io/fiber.zig");
    _ = @import("io/libuv.zig");
    _ = @import("io/libuv_test.zig");
    _ = @import("io/offload_pool.zig");
    _ = @import("io/sync.zig");
    _ = @import("io/tcp.zig");

    _ = @import("jobs/job.zig");
    _ = @import("jobs/scheduler.zig");

    _ = @import("middlewares/cors.zig");

    _ = @import("pools/reuse_pool.zig");

    _ = @import("routing/dispatch.zig");
    _ = @import("routing/next.zig");
    _ = @import("routing/form_schema.zig");
    _ = @import("routing/inject.zig");
    _ = @import("routing/router.zig");

    _ = @import("server/connection.zig");
    _ = @import("server/deadlines.zig");
    _ = @import("server/plan.zig");
    _ = @import("server/route_log.zig");
    _ = @import("server/server.zig");
    _ = @import("server/sockets.zig");
    _ = @import("server/supervisor.zig");
    _ = @import("server/worker.zig");

    _ = @import("websocket/frame.zig");
    _ = @import("websocket/handshake.zig");
    _ = @import("websocket/session.zig");
    _ = @import("websocket/topics.zig");
    _ = @import("websocket/websocket.zig");

    std.testing.refAllDecls(@This());
}
