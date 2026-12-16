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

/// The index of the first field of type `T` in the tuple `Tuple`.
pub fn fieldIndexOfType(comptime Tuple: type, comptime T: type) ?usize {
    return std.mem.indexOfScalar(type, @typeInfo(Tuple).@"struct".field_types, T);
}

pub fn shrinkOrClear(list: anytype, allocator: std.mem.Allocator, max_capacity: usize) void {
    if (list.capacity > max_capacity) {
        list.clearAndFree(allocator);
    } else {
        list.clearRetainingCapacity();
    }
}

/// `d` in whole milliseconds, for libuv. Rounds up, so a short duration never becomes 0; negative
/// ones are 0. Capped so that adding it to a loop's time cannot overflow.
pub fn milliseconds(d: std.Io.Duration) u64 {
    return wholeUnits(d, std.time.ns_per_ms, std.math.maxInt(i64));
}

/// Like `milliseconds`, for `Max-Age` attributes and headers.
pub fn seconds(d: std.Io.Duration) u32 {
    return @intCast(wholeUnits(d, std.time.ns_per_s, std.math.maxInt(u32)));
}

fn wholeUnits(d: std.Io.Duration, unit: i96, max: i96) u64 {
    if (d.nanoseconds <= 0) return 0;
    return @intCast(@min(@divFloor(d.nanoseconds - 1, unit) + 1, max));
}

/// Logs a failed libuv call (as a warning: the caller decides how serious it is), returns `err`.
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

test "durations convert to whole units, rounded up and capped" {
    try testing.expectEqual(@as(u64, 1500), milliseconds(.fromMilliseconds(1500)));
    try testing.expectEqual(@as(u64, 1), milliseconds(.fromNanoseconds(1)));
    try testing.expectEqual(@as(u64, 0), milliseconds(.zero));
    try testing.expectEqual(@as(u64, 0), milliseconds(.fromSeconds(-1)));
    try testing.expectEqual(@as(u64, std.math.maxInt(i64)), milliseconds(.max));
    try testing.expectEqual(@as(u32, 2), seconds(.fromMilliseconds(1001)));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), seconds(.max));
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
