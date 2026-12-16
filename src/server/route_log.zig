const std = @import("std");
const mem = std.mem;
const routing = @import("../routing/router.zig");
const logger = std.log.scoped(.server);

pub fn logRoutes(allocator: mem.Allocator, list: []const routing.RouteInfo) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    formatRoutes(allocator, &buf, list) catch {
        logger.warn("Could not list the routes: out of memory", .{});
        return;
    };
    logger.info("{s}", .{buf.items});
}

fn formatRoutes(allocator: mem.Allocator, buf: *std.ArrayList(u8), list: []const routing.RouteInfo) !void {
    try buf.appendSlice(allocator, "\n\tRoutes:");
    for (list) |route| {
        const method = if (route.method) |m| @tagName(m) else "ANY";
        try buf.print(allocator, "\n\t\t{s: <7} {s}", .{ method, route.path });
    }
}

const testing = std.testing;
const Router = routing.Router;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

fn routeListHandler(_: std.Io, _: *Request, _: *Response) !void {}

test "routes are formatted as one message, without a trailing newline" {
    const router: Router = comptime .{
        .routes = &.{
            .on(.GET, "/users", routeListHandler, .{}),
            .on(.POST, "/users", routeListHandler, .{}),
            .on(.GET, "/users/:id", routeListHandler, .{}),
        },
        .routers = &.{.{
            .path = "/jobs",
            .routes = &.{ .on(.POST, "", routeListHandler, .{}), .on(.PUT, "", routeListHandler, .{}) },
        }},
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try formatRoutes(testing.allocator, &buf, routing.Compiled(@Tuple(&.{}), void, router).list ++ &[_]routing.RouteInfo{
        .{ .method = null, .path = "/any" },
    });
    try testing.expectEqualStrings(
        "\n\tRoutes:\n\t\tGET     /users\n\t\tPOST    /users\n\t\tGET     /users/:id\n\t\tPOST    /jobs\n\t\tPUT     /jobs\n\t\tANY     /any",
        buf.items,
    );
}
