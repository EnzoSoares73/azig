//! Setting, signing, reading and clearing cookies. The signer is injected like any other value.
//! Run it with `zig build run-cookies`, then:
//! curl -c jar -X POST localhost:2500/login && curl -b jar localhost:2500/me

const std = @import("std");
const azig = @import("azig");

const Server = azig.Server(.{ .Injected = struct { azig.CookieSigner } });

const session_cookie: azig.CookieOptions = .{ .http_only = true, .same_site = .strict, .max_age = .fromSeconds(3600) };

pub fn main(init: std.process.Init) !void {
    // Load the key from a secret store in a real application.
    const signer: azig.CookieSigner = try .init("an example key of at least 32 bytes");

    try Server.run(init.gpa, .{ .routes = &.{
        .on(.POST, "/login", login, .{}),
        .on(.POST, "/logout", logout, .{}),
        .on(.GET, "/me", me, .{}),
    } }, .{ .inject = .{signer} });
}

fn login(io: std.Io, signer: azig.CookieSigner, response: *azig.Response) !void {
    try response.setSignedCookie(io, signer, "session", "user:42", session_cookie);
    try response.setCookie("theme", "dark", .{});
}

/// A missing, forged or expired session is `null`: answer 401 rather than the extractor's 400.
fn me(session: ?azig.SignedCookie("session"), theme: ?azig.Cookie("theme"), response: *azig.Response) !void {
    const user = session orelse return error.Unauthorized;
    try response.print("{s} (theme: {s})", .{ user.value, if (theme) |t| t.value else "light" });
}

fn logout(response: *azig.Response) !void {
    try response.clearCookie("session", session_cookie);
}
