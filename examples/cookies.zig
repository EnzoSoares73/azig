//! Setting, signing and clearing cookies. The signer is injected like any other value.
//! Run it with `zig build run-cookies`, then: curl -i -X POST localhost:2500/login

const std = @import("std");
const azig = @import("azig");

const Server = azig.Server(.{ .Injected = struct { azig.CookieSigner } });

const session_cookie: azig.CookieOptions = .{ .http_only = true, .same_site = .strict, .max_age = 3600 };

pub fn main(init: std.process.Init) !void {
    // Load the key from a secret store in a real application.
    const signer: azig.CookieSigner = try .init("an example key of at least 32 bytes");

    try Server.run(init.gpa, .{ .handlers = &.{
        .on(.POST, "/login", login, .{}),
        .on(.POST, "/logout", logout, .{}),
    } }, .{ .inject = .{signer} });
}

fn login(io: std.Io, signer: azig.CookieSigner, response: *azig.Response) !void {
    try response.setSignedCookie(io, signer, "session", "user:42", session_cookie);
    try response.setCookie("theme", "dark", .{});
}

fn logout(response: *azig.Response) !void {
    try response.clearCookie("session", session_cookie);
}
