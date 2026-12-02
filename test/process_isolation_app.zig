const std = @import("std");
const uv = @import("uv");
const azig = @import("azig").Azig(void, void);

pub const std_options: std.Options = .{ .log_level = .warn };

var marker: []const u8 = "";

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.InvalidArguments;

    const router: azig.Router = comptime .{ .handlers = &.{.get("", whoAmI)} };
    var server = try azig.Server.init(std.heap.smp_allocator, .{ .listen_address = "127.0.0.1", .num_workers = 2, .threads = 1 }, router, {});
    defer server.deinit();
    server.config.port = try std.fmt.parseInt(u16, args[1], 10);
    server.config.reuse_port = std.mem.eql(u8, args[2], "1");
    marker = args[3];
    try server.start();
}

fn whoAmI(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{d} {s}", .{ uv.uv_os_getpid(), marker });
}
