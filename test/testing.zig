//! `azig.testing`, used as an application's own tests would.

const std = @import("std");
const azig = @import("azig");
const testing = std.testing;

const Db = struct { visits: u32 = 0 };
const Ctx = struct { user: ?[]const u8 = null };
const contexts: azig.Contexts = .{ .Injected = struct { *Db }, .RequestContext = Ctx };
const Client = azig.testing.Client(contexts);

const UserId = struct { id: u32 };
const NewUser = struct { name: []const u8 };
const User = struct { id: u32, name: []const u8 };

const signer: azig.CookieSigner = .{ .key = "0123456789abcdef0123456789abcdef" };

const router: azig.Router = .{
    .middlewares = .of(.{authenticate}),
    .routes = &.{
        .on(.GET, "/users/:id", getUser, .{}),
        .on(.PUT, "/users/:id", putUser, .{ .status = .created }),
        .on(.POST, "/form", postForm, .{}),
        .on(.POST, "/small", small, .{ .max_payload_size = 4 }),
        .on(.GET, "/broken", broken, .{}),
        .on(.GET, "/sign", sign, .{}),
        .on(.GET, "/signed", signed, .{}),
        .on(.GET, "/sleep", sleep, .{}),
        .on(.GET, "/echo", echo, .{}),
    },
};

fn authenticate(next: azig.Next, request: *azig.Request, ctx: *Ctx, db: *Db) !void {
    db.visits += 1;
    ctx.user = request.headers.get("X-User");
    try next.run();
}

fn getUser(path: azig.Path(UserId), ctx: *Ctx) azig.Json(User) {
    return .from(.{ .id = path.id, .name = ctx.user orelse "nobody" });
}

fn putUser(path: azig.Path(UserId), body: azig.Body(NewUser)) azig.Json(User) {
    return .from(.{ .id = path.id, .name = body.name });
}

fn postForm(request: *azig.Request, response: *azig.Response) !void {
    const form = try request.parseForm(.{});
    response.body = form.fields.get("q") orelse return response.fail(error.BadRequest, "{s} is missing", .{"q"});
}

fn small(request: *azig.Request, response: *azig.Response) void {
    response.body = request.body;
}

fn broken() !void {
    return error.DiskOnFire;
}

fn sign(io: std.Io, response: *azig.Response) !void {
    try response.setSignedCookie(io, signer, "session", "user 42", .{});
}

fn signed(io: std.Io, request: *azig.Request, response: *azig.Response) !void {
    response.body = try request.getSignedCookie(io, signer, "session") orelse return error.Unauthorized;
}

fn sleep(io: std.Io, response: *azig.Response) !void {
    try io.sleep(.fromMilliseconds(1), .awake);
    try azig.yield(io);
    response.body = try azig.offload(io, rested, .{});
}

fn rested() []const u8 {
    return "rested";
}

fn echo(request: *azig.Request, response: *azig.Response) void {
    response.body = request.query_params.get("q");
}

test "requests go through middlewares, extractors and typed responses" {
    var db: Db = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&db} });
    defer client.deinit();

    const got = try client.request(.GET, "/users/7", .{ .headers = &.{.{ .name = "X-User", .value = "Ana" }} });
    try testing.expectEqual(.ok, got.status);
    try testing.expectEqualStrings("application/json", got.headers.get("content-type").?);
    try testing.expectEqualDeep(User{ .id = 7, .name = "Ana" }, try got.json(User));

    const put = try client.requestJson(.PUT, "/users/8", NewUser{ .name = "Bob" }, .{});
    try testing.expectEqual(.created, put.status);
    try testing.expectEqualStrings("{\"id\":8,\"name\":\"Bob\"}", put.body);

    // The request context starts over, and earlier responses stay valid.
    try testing.expectEqualStrings("nobody", (try (try client.request(.GET, "/users/7", .{})).json(User)).name);
    try testing.expectEqualStrings("{\"id\":7,\"name\":\"Ana\"}", got.body);
    try testing.expectEqual(3, db.visits);
}

test "failures are answered like the server does" {
    var db: Db = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&db} });
    defer client.deinit();

    const invalid = try client.requestJson(.PUT, "/users/x", .{}, .{});
    try testing.expectEqual(.bad_request, invalid.status);
    try testing.expectEqual(2, (try invalid.json(struct { errors: []const azig.Issue })).errors.len);

    const no_body_type = try client.request(.PUT, "/users/1", .{ .body = "{}" });
    try testing.expectEqual(.unsupported_media_type, no_body_type.status);

    const broke = try client.request(.GET, "/broken", .{});
    try testing.expectEqual(.internal_server_error, broke.status);
    try testing.expectEqual(error.DiskOnFire, broke.err.?);

    try testing.expectEqual(.not_found, (try client.request(.GET, "/nope", .{})).status);
    const wrong_method = try client.request(.DELETE, "/users/1", .{});
    try testing.expectEqual(.method_not_allowed, wrong_method.status);
    try testing.expect(std.mem.find(u8, wrong_method.headers.get("Allow").?, "PUT") != null);

    // Rejected before routing, so the middleware does not run.
    const visits = db.visits;
    try testing.expectEqual(.bad_request, (try client.request(.GET, "/echo?q=%zz", .{})).status);
    try testing.expectEqual(.payload_too_large, (try client.request(.POST, "/small", .{ .body = "12345" })).status);
    try testing.expectEqual(visits, db.visits);
    try testing.expectEqualStrings("1234", (try client.request(.POST, "/small", .{ .body = "1234" })).body);
}

test "a request that cannot be sent is an error" {
    var client: azig.testing.Client(.{}) = .init(testing.allocator, .{ .routes = &.{.on(.GET, "/echo", echo, .{})} }, .{});
    defer client.deinit();
    try testing.expectError(error.InvalidTarget, client.request(.GET, "/echo?q=a b", .{}));
    try testing.expectError(error.InvalidTarget, client.request(.GET, "echo", .{}));
    try testing.expectError(error.InvalidHeader, client.request(.GET, "/echo", .{ .headers = &.{.{ .name = "X", .value = "a\r\nB: c" }} }));
    try testing.expectEqualStrings("a b", (try client.request(.GET, "/echo?q=a%20b", .{})).body);
}

fn textError(failure: azig.Failure, _: ?*const azig.Request, response: *azig.Response) !void {
    response.body = failure.message orelse "failed";
}

fn intercept(response: *azig.Response) void {
    response.body = "intercepted";
}

test "bodies from middlewares and error formatters default to text/plain, and fail formats" {
    var client: azig.testing.Client(.{}) = .init(testing.allocator, .{
        .on_error = textError,
        .routes = &.{
            .on(.GET, "/intercepted", echo, .{ .middlewares = .of(.{intercept}) }),
            .on(.POST, "/form", postForm, .{}),
        },
    }, .{});
    defer client.deinit();
    for ([_]struct { std.http.Method, []const u8, []const u8 }{
        .{ .GET, "/intercepted", "intercepted" },
        .{ .POST, "/form", "q is missing" },
        .{ .GET, "/nope", "failed" },
        .{ .GET, "/%zz", "failed" },
    }) |case| {
        const response = try client.request(case[0], case[1], .{});
        try testing.expectEqualStrings(case[2], response.body);
        try testing.expectEqualStrings("text/plain", response.headers.get("Content-Type").?);
    }
}

test "ANY answers every method" {
    var client: azig.testing.Client(.{}) = .init(testing.allocator, .{ .routes = &.{.on(.ANY, "/echo", echo, .{})} }, .{});
    defer client.deinit();
    for (std.enums.values(std.http.Method)) |method| {
        try testing.expectEqual(.ok, (try client.request(method, "/echo", .{})).status);
    }
}

test "HEAD has the headers without the body, and the config's payload limit applies" {
    var client: azig.testing.Client(.{}) = .init(testing.allocator, .{ .routes = &.{
        .on(.HEAD, "/echo", echo, .{}),
        .on(.POST, "/echo", echo, .{}),
    } }, .{ .config = .{ .limits = .{ .max_payload_size = 2 } } });
    defer client.deinit();
    try testing.expectEqualStrings("", (try client.request(.HEAD, "/echo?q=a", .{})).body);
    try testing.expectEqual(.payload_too_large, (try client.request(.POST, "/echo", .{ .body = "abc" })).status);
    try testing.expectEqual(.method_not_allowed, (try client.request(.GET, "/echo", .{})).status);
}

test "handlers can wait, yield, offload, and read forms and signed cookies" {
    var db: Db = .{};
    var client: Client = .init(testing.allocator, router, .{ .inject = .{&db} });
    defer client.deinit();

    try testing.expectEqualStrings("rested", (try client.request(.GET, "/sleep", .{})).body);

    const form = try client.request(.POST, "/form", .{
        .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .body = "q=a+b",
    });
    try testing.expectEqualStrings("a b", form.body);

    const set_cookie = (try client.request(.GET, "/sign", .{})).headers.get("Set-Cookie").?;
    const cookie = set_cookie[0..std.mem.findScalar(u8, set_cookie, ';').?];
    const verified = try client.request(.GET, "/signed", .{ .headers = &.{.{ .name = "Cookie", .value = cookie }} });
    try testing.expectEqualStrings("user 42", verified.body);
    try testing.expectEqual(.unauthorized, (try client.request(.GET, "/signed", .{})).status);
}
