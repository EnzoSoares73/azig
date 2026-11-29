const std = @import("std");
const uv = @import("uv");
const logger = std.log.scoped(.server);

pub fn comptimeJoin(comptime list: anytype, comptime separator: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "";
        for (list, 0..) |item, i| out = out ++ (if (i == 0) "" else separator) ++ item;
        break :blk out;
    };
}

pub fn shrinkOrClear(list: anytype, allocator: std.mem.Allocator, max_capacity: usize) void {
    if (list.capacity > max_capacity) {
        list.clearAndFree(allocator);
    } else {
        list.clearRetainingCapacity();
    }
}

/// Logs a failed libuv call and returns `err`. A warning rather than an error: the caller
/// decides how serious it is.
pub fn uvCheck(result: c_int, comptime action: []const u8, err: anytype) @TypeOf(err)!void {
    if (result < 0) {
        logger.warn("Failed to " ++ action ++ ": {s}", .{uv.uv_strerror(result)});
        return err;
    }
}

pub fn initLoop(loop: *uv.uv_loop_t) error{LoopInitFailed}!void {
    try uvCheck(uv.uv_loop_init(loop), "initialize the event loop", error.LoopInitFailed);
}

pub fn closeLoop(loop: *uv.uv_loop_t) void {
    uv.uv_walk(loop, struct {
        fn cb(handle: [*c]uv.uv_handle_t, _: ?*anyopaque) callconv(.c) void {
            closeIfOpen(handle, null);
        }
    }.cb, null);
    _ = uv.uv_run(loop, uv.UV_RUN_DEFAULT);

    const status = uv.uv_loop_close(loop);
    if (status != 0) {
        logger.err("Failed to close the event loop: {s}", .{uv.uv_strerror(status)});
    }
}

pub fn closeIfOpen(handle: [*c]uv.uv_handle_t, callback: uv.uv_close_cb) void {
    if (uv.uv_is_closing(handle) == 0) uv.uv_close(handle, callback);
}

const testing = std.testing;

test "comptimeJoin" {
    try testing.expectEqualStrings("", comptimeJoin(&[_][]const u8{}, ", "));
    try testing.expectEqualStrings("a", comptimeJoin(&[_][]const u8{"a"}, ", "));
    try testing.expectEqualStrings("a, , b", comptimeJoin(&[_][]const u8{ "a", "", "b" }, ", "));
    try testing.expectEqualStrings("GET|HEAD", comptimeJoin(@typeInfo(enum { GET, HEAD }).@"enum".field_names, "|"));
}

test "shrinkOrClear keeps a small capacity and frees a large one" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);

    try list.appendSlice(testing.allocator, "abc");
    shrinkOrClear(&list, testing.allocator, 1024);
    try testing.expectEqual(@as(usize, 0), list.items.len);
    try testing.expect(list.capacity > 0);

    try list.appendNTimes(testing.allocator, 'x', 2048);
    shrinkOrClear(&list, testing.allocator, 1024);
    try testing.expectEqual(@as(usize, 0), list.capacity);
}
