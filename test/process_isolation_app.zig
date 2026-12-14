const std = @import("std");
const uv = @import("uv");
const azig = @import("azig");

pub const std_options: std.Options = .{ .log_level = .warn };

var marker: []const u8 = "";

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.InvalidArguments;

    const router: azig.Router = comptime .{ .handlers = &.{.on(.GET, "", whoAmI, .{})} };
    var server = azig.Server(.{}).init(std.heap.smp_allocator, router, .{ .config = .{ .listen = .{ .address = "127.0.0.1" }, .workers = .{ .processes = 2, .threads = 1 } } });
    defer server.deinit();
    server.config.listen.port = try std.fmt.parseInt(u16, args[1], 10);
    server.config.listen.reuse_port = std.mem.eql(u8, args[2], "1");
    marker = args[3];
    try server.start();
}

fn whoAmI(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    try response.print("{d} {s}", .{ uv.uv_os_getpid(), marker });
}
