const std = @import("std");
const uv = @import("uv");
const azig = @import("azig");

pub const std_options: std.Options = .{ .log_level = .warn };

var marker: []const u8 = "";

/// Where the jobs leave `<scope>-<pid>` files; "-" for nowhere.
const JobsDir = struct { path: []const u8 };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.InvalidArguments;

    const router: azig.Router = comptime .{ .routes = &.{.on(.GET, "", whoAmI, .{})} };
    var server = azig.Server(.{ .Injected = struct { JobsDir } }).init(std.heap.smp_allocator, router, .{
        .config = .{ .listen = .{ .address = "127.0.0.1" }, .workers = .{ .processes = 2, .threads = 2 } },
        .inject = .{JobsDir{ .path = args[4] }},
        .jobs = &.{
            .every("mark once", .fromMilliseconds(20), markOnce, .{}),
            .every("mark per process", .fromMilliseconds(20), markPerProcess, .{ .scope = .per_process }),
        },
    });
    defer server.deinit();
    server.config.listen.port = try std.fmt.parseInt(u16, args[1], 10);
    server.config.listen.reuse_port = std.mem.eql(u8, args[2], "1");
    marker = args[3];
    try server.start();
}

fn markOnce(io: std.Io, dir: JobsDir) !void {
    try mark(io, dir, "once");
}

fn markPerProcess(io: std.Io, dir: JobsDir) !void {
    try mark(io, dir, "per_process");
}

fn mark(io: std.Io, dir: JobsDir, scope: []const u8) !void {
    if (std.mem.eql(u8, dir.path, "-")) return;
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}-{d}", .{ dir.path, scope, uv.uv_os_getpid() });
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    file.close(io);
}

fn whoAmI(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    try response.print("{d} {s}", .{ uv.uv_os_getpid(), marker });
}
