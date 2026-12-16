//! End-to-end tests of routing: routers, middlewares, injected parameters, and content negotiation.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const testing = std.testing;
const uv = @import("uv");
const azig_lib = @import("azig");
const azig = azig_lib;
const Config = azig.Config;
const Request = azig.Request;
const Response = azig.Response;
const Next = azig.Next;
const Router = azig.Router;
const HttpError = azig.HttpError;
const support = @import("support.zig");
const startServer = support.startServer;
const localUri = support.localUri;
const raw_client = support.raw_client;
const echoPathAndBody = support.echoPathAndBody;
const sleepMs = support.sleepMs;
const msSince = support.msSince;

test "should call middlewares in order" {
    const RequestContext = struct {
        counter: u8 = 0,
    };
    const TestServer = azig.Server(.{ .RequestContext = RequestContext });

    const allocator = testing.allocator;

    const onResponse = struct {
        fn onResponse(_: std.Io, context: *RequestContext, _: *Response) !void {
            try testing.expectEqual(context.counter, 3);
            context.counter = 4;
        }
    }.onResponse;

    const mid1 = struct {
        fn mid(_: std.Io, context: *RequestContext, _: *Response, next: Next) !void {
            context.counter = 1;
            try next.run();
            try testing.expectEqual(context.counter, 6);
            context.counter = 7;
        }
    }.mid;

    const mid2 = struct {
        fn mid(_: std.Io, context: *RequestContext, _: *Response, next: Next) !void {
            try testing.expectEqual(context.counter, 1);
            context.counter = 2;
            try next.run();
            try testing.expectEqual(context.counter, 5);
            context.counter = 6;
        }
    }.mid;

    const mid3 = struct {
        fn mid(_: std.Io, context: *RequestContext, _: *Response, next: Next) !void {
            try testing.expectEqual(context.counter, 2);
            context.counter = 3;
            try next.run();
            try testing.expectEqual(context.counter, 4);
            context.counter = 5;
        }
    }.mid;

    var server = TestServer.init(allocator, .{
        .middlewares = .of(.{ mid1, mid2, mid3 }),
        .handlers = &.{.on(.ANY, "", onResponse, .{})},
    }, .{ .config = Config{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    var client = std.http.Client{ .allocator = allocator, .io = std.testing.io };
    defer client.deinit();

    {
        const uri = localUri(port, "");
        const req = try client.fetch(.{ .method = .GET, .location = .{ .uri = uri } });

        try testing.expectEqual(std.http.Status.ok, req.status);
    }
}

fn routedUsers(_: std.Io, _: *Request, response: *Response) !void {
    response.body = "list";
}

fn routedCreate(_: std.Io, _: *Request, response: *Response) !void {
    response.status = .created;
    response.body = "created";
}

fn routedUser(_: std.Io, request: *Request, response: *Response) !void {
    try response.print("user {s}", .{request.path_params.get("id").?});
}

fn routedAccepted(_: std.Io, _: *Request, response: *Response) !void {
    response.body = "queued";
}

fn routedOverride(_: std.Io, _: *Request, response: *Response) !void {
    response.status = .ok;
    response.body = "done now";
}

const routed_router: Router = .{
    .handlers = &.{
        .on(.GET, "/users", routedUsers, .{}),
        .on(.POST, "/users", routedCreate, .{}),
        .on(.GET, "/users/:id", routedUser, .{}),
    },
    .routes = &.{.{
        .path = "/jobs",
        .status = .accepted,
        .handlers = &.{ .on(.POST, "", routedAccepted, .{}), .on(.PUT, "", routedOverride, .{}) },
    }},
};

fn routedRequest(allocator: mem.Allocator, port: u16, comptime request_line: []const u8) ![]u8 {
    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, request_line ++ " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    return raw_client.receiveAll(stream, allocator);
}

test "routes are chosen by path and method" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, routed_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    {
        const received = try routedRequest(allocator, port, "GET /users");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\nlist"));
    }
    {
        const received = try routedRequest(allocator, port, "POST /users");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 201 Created\r\n"));
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\ncreated"));
    }
    {
        const received = try routedRequest(allocator, port, "GET /users/42");
        defer allocator.free(received);
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\nuser 42"));
    }
    {
        // HEAD is answered by the GET handler, without the body.
        const received = try routedRequest(allocator, port, "HEAD /users");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(mem.indexOf(u8, received, "Content-Length: 4\r\n") != null);
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\n"));
    }
    {
        const received = try routedRequest(allocator, port, "DELETE /users");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 405 Method Not Allowed\r\n"));
        try testing.expect(mem.indexOf(u8, received, "Allow: GET, HEAD, POST\r\n") != null);
    }
    {
        const received = try routedRequest(allocator, port, "GET /nope");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 404 Not Found\r\n"));
    }
    {
        const received = try routedRequest(allocator, port, "POST /jobs");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 202 Accepted\r\n"));
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\nqueued"));
    }
    {
        // The handler overrides the router's default status.
        const received = try routedRequest(allocator, port, "PUT /jobs");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\ndone now"));
    }
    {
        const received = try routedRequest(allocator, port, "DELETE /jobs");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 405 Method Not Allowed\r\n"));
    }
}

var guarded_requests = std.atomic.Value(u32).init(0);

fn countRequests(_: std.Io, _: *Request, response: *Response, next: Next) !void {
    _ = guarded_requests.fetchAdd(1, .monotonic);
    try response.addHeader("X-Seen", "1");
    try next.run();
}

fn requireUser(_: std.Io, request: *Request, _: *Response, next: Next) !void {
    if (request.getHeader("X-User") == null) return error.Unauthorized;
    try next.run();
}

const guarded_router: Router = .{
    .middlewares = .of(.{countRequests}),
    .routes = &.{.{
        .path = "/api",
        .middlewares = .of(.{requireUser}),
        .handlers = &.{.on(.GET, "/users", routedUsers, .{})},
    }},
};

fn guardedRequest(allocator: mem.Allocator, port: u16, comptime request_line: []const u8, comptime headers: []const u8) ![]u8 {
    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, request_line ++ " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 0\r\n" ++ headers ++ "\r\n");
    return raw_client.receiveAll(stream, allocator);
}

test "404 and 405 run the middlewares of the routers the path is under" {
    const allocator = testing.allocator;

    guarded_requests.store(0, .monotonic);
    var server = azig.Server(.{}).init(allocator, guarded_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "GET /nope", "", "HTTP/1.1 404 Not Found\r\n" },
        // The "/api" middleware rejects before the 404 / 405 is revealed.
        .{ "GET /api/nope", "", "HTTP/1.1 401 Unauthorized\r\n" },
        .{ "DELETE /api/users", "", "HTTP/1.1 401 Unauthorized\r\n" },
        .{ "GET /api/nope", "X-User: ana\r\n", "HTTP/1.1 404 Not Found\r\n" },
        .{ "DELETE /api/users", "X-User: ana\r\n", "HTTP/1.1 405 Method Not Allowed\r\n" },
        .{ "GET /api/users", "X-User: ana\r\n", "HTTP/1.1 200 OK\r\n" },
    };
    inline for (cases) |case| {
        const received = try guardedRequest(allocator, port, case[0], case[1]);
        defer allocator.free(received);
        testing.expect(mem.startsWith(u8, received, case[2])) catch |err| {
            std.debug.print("{s} ({s}) got:\n{s}\n", .{ case[0], case[1], received });
            return err;
        };
        try testing.expect(mem.indexOf(u8, received, "X-Seen: 1\r\n") != null);
        const has_allow = mem.indexOf(u8, received, "Allow: GET, HEAD\r\n") != null;
        try testing.expectEqual(mem.startsWith(u8, case[2], "HTTP/1.1 405"), has_allow);
    }
    try testing.expectEqual(@as(u32, cases.len), guarded_requests.load(.monotonic));
}

fn requireAna(user: azig.Header("X-User"), next: Next) !void {
    if (!mem.eql(u8, user.value, "ana")) return error.Unauthorized;
    try next.run();
}

test "404 and 405 run router middlewares that take a header" {
    const allocator = testing.allocator;
    var server = azig.Server(.{}).init(allocator, .{
        .middlewares = .of(.{requireAna}),
        .handlers = &.{.on(.GET, "/users", routedUsers, .{})},
    }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "GET /nope", "", "HTTP/1.1 400 Bad Request\r\n" },
        .{ "GET /nope", "X-User: eve\r\n", "HTTP/1.1 401 Unauthorized\r\n" },
        .{ "DELETE /users", "X-User: eve\r\n", "HTTP/1.1 401 Unauthorized\r\n" },
        .{ "GET /nope", "X-User: ana\r\n", "HTTP/1.1 404 Not Found\r\n" },
        .{ "DELETE /users", "X-User: ana\r\n", "HTTP/1.1 405 Method Not Allowed\r\n" },
    };
    inline for (cases) |case| {
        const received = try guardedRequest(allocator, running.port, case[0], case[1]);
        defer allocator.free(received);
        try testing.expectStringStartsWith(received, case[2]);
    }
}

const sv = azig_lib.sv;
const UserId = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{});
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1 }) }, .{});
const UserOut = sv.Schema(.{ .id = sv.Number(u32, .{}), .name = sv.String(.{}) }, .{});

var not_thirteen_runs = std.atomic.Value(u32).init(0);

fn injectedNotThirteen(path: azig.Path(UserId), response: *Response, next: Next) !void {
    _ = not_thirteen_runs.fetchAdd(1, .monotonic);
    if (path.id == 13) {
        response.status = .forbidden;
        return;
    }
    try next.run();
}

fn injectedRename(body: azig.Body(NewName), response: *Response, path: azig.Path(UserId)) !void {
    try response.print("{d}:{s}", .{ path.id, body.name });
}

fn injectedGetUser(path: azig.Path(UserId)) azig.Json(UserOut) {
    return .from(.{ .id = path.id, .name = "Ana" });
}

fn injectedWhoAmI(user: azig.Header("X-User"), nick: ?azig.Header("X-Nick"), arena: std.mem.Allocator, response: *Response) !void {
    response.body = if (nick) |n| try std.fmt.allocPrint(arena, "{s} ({s})", .{ user.value, n.value }) else user.value;
}

fn injectedNote(body: ?azig.Body(NewName), response: *Response) void {
    response.body = if (body) |b| b.name else "none";
}

fn injectedOffloaded(io: std.Io) ![]const u8 {
    try std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(1) }, io);
    return "offloaded";
}

const injected_router: Router = .{
    .handlers = &.{
        .on(.PUT, "/users/:id", injectedRename, .{ .middlewares = .of(.{injectedNotThirteen}) }),
        .on(.GET, "/users/:id", injectedGetUser, .{}),
        .on(.GET, "/me", injectedWhoAmI, .{}),
        .on(.POST, "/notes", injectedNote, .{}),
        .on(.GET, "/slow", injectedOffloaded, .{ .offload = true }),
    },
};

test "injected handlers get the parameters they declare, validated" {
    const allocator = testing.allocator;
    var server = azig.Server(.{}).init(allocator, injected_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "PUT /users/7 HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 14\r\n", "{\"name\":\"Ana\"}", "HTTP/1.1 200 OK\r\n" },
        .{ "PUT /users/0 HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 11\r\n", "{\"name\":\"\"}", "HTTP/1.1 400 Bad Request\r\n" },
        .{ "PUT /users/13 HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 14\r\n", "{\"name\":\"Ana\"}", "HTTP/1.1 403 Forbidden\r\n" },
        .{ "GET /users/7 HTTP/1.1\r\n", "", "HTTP/1.1 200 OK\r\n" },
        .{ "GET /me HTTP/1.1\r\nX-User: bo\r\n", "", "HTTP/1.1 200 OK\r\n" },
        .{ "GET /me HTTP/1.1\r\n", "", "HTTP/1.1 400 Bad Request\r\n" },
        .{ "GET /me HTTP/1.1\r\nX-User: bo\r\nX-Nick: b\r\n", "", "HTTP/1.1 200 OK\r\n" },
        .{ "POST /notes HTTP/1.1\r\nContent-Length: 0\r\n", "", "HTTP/1.1 200 OK\r\n" },
        .{ "POST /notes HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 13\r\n", "{\"name\":\"hi\"}", "HTTP/1.1 200 OK\r\n" },
        .{ "GET /slow HTTP/1.1\r\n", "", "HTTP/1.1 200 OK\r\n" },
    };
    const bodies = [_][]const u8{
        "\r\n\r\n7:Ana",
        // Validated together, before the route's middleware runs.
        "\r\n\r\n{\"title\":\"Bad Request\",\"status\":400,\"errors\":[{\"location\":\"path_params\",\"path\":\"id\",\"message\":\"must be at least 1\"},{\"location\":\"body\",\"path\":\"name\",\"message\":\"must be at least 1 character\"}]}",
        "\r\n\r\n",
        "\r\n\r\n{\"id\":7,\"name\":\"Ana\"}",
        "\r\n\r\nbo",
        "\r\n\r\n{\"title\":\"Bad Request\",\"status\":400,\"errors\":[{\"location\":\"headers\",\"path\":\"X-User\",\"message\":\"is required\"}]}",
        "\r\n\r\nbo (b)",
        "\r\n\r\nnone",
        "\r\n\r\nhi",
        "\r\n\r\noffloaded",
    };
    inline for (cases, bodies) |case, body| {
        const stream = try raw_client.connect(running.port);
        defer stream.close(raw_client.io);
        try raw_client.send(stream, case[0] ++ "Host: localhost\r\nConnection: close\r\n\r\n" ++ case[1]);
        const received = try raw_client.receiveAll(stream, allocator);
        defer allocator.free(received);
        testing.expect(mem.startsWith(u8, received, case[2]) and mem.endsWith(u8, received, body)) catch |err| {
            std.debug.print("{s} got:\n{s}\n", .{ case[0], received });
            return err;
        };
    }
    // Not for /users/0, rejected before it.
    try testing.expectEqual(@as(u32, 2), not_thirteen_runs.load(.monotonic));
}

const InjApp = struct { greeting: []const u8 };
const InjState = struct { user: []const u8 = "" };

fn injectedSetUser(state: *InjState, user: azig.Header("X-User"), next: Next) !void {
    state.user = user.value;
    try next.run();
}

fn injectedGreet(response: *Response, state: *InjState, app: *InjApp) !void {
    try response.print("{s}, {s}", .{ app.greeting, state.user });
}

test "handlers take injected values and the request context in any order" {
    const allocator = testing.allocator;
    var app: InjApp = .{ .greeting = "hi" };
    var server = azig.Server(.{ .Injected = struct { *InjApp }, .RequestContext = InjState }).init(allocator, .{
        .middlewares = .of(.{injectedSetUser}),
        .handlers = &.{.on(.GET, "/", injectedGreet, .{})},
    }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } }, .inject = .{&app} });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nX-User: ana\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(mem.endsWith(u8, received, "\r\n\r\nhi, ana"));
}

const CountState = struct { count: u8 = 0 };

fn countRequest(state: *CountState, response: *Response) !void {
    state.count += 1;
    try response.print("count={d}", .{state.count});
}

test "every request starts with a fresh request context" {
    const allocator = testing.allocator;
    var server = azig.Server(.{ .RequestContext = CountState }).init(allocator, .{
        .handlers = &.{.on(.GET, "/", countRequest, .{})},
    }, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();

    const stream = try raw_client.connect(running.port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\nGET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    try testing.expectEqual(@as(usize, 2), mem.count(u8, received, "\r\n\r\ncount=1"));
}

fn negotiatedDoc(_: std.Io, _: *Request, response: *Response) !void {
    response.body = if (mem.eql(u8, response.headers.get("Content-Type").?, "text/html")) "<p>doc</p>" else "{\"doc\":1}";
}

fn negotiatedOwnHeader(_: std.Io, _: *Request, response: *Response) !void {
    try response.setHeader("Content-Type", "application/json; charset=utf-8");
    response.body = "{}";
}

const negotiated_router: Router = .{
    .produces = &.{ "application/json", "text/html" },
    .handlers = &.{
        .on(.GET, "/doc", negotiatedDoc, .{}),
        .on(.GET, "/own", negotiatedOwnHeader, .{ .produces = &.{"application/json"} }),
    },
    .routes = &.{.{
        .path = "/api",
        .middlewares = .of(.{requireUser}),
        .handlers = &.{.on(.GET, "/doc", negotiatedDoc, .{})},
    }},
};

test "produces negotiates the response type from Accept" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, negotiated_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    {
        // No Accept: the first type.
        const received = try guardedRequest(allocator, port, "GET /doc", "");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(mem.indexOf(u8, received, "Content-Type: application/json\r\n") != null);
        try testing.expect(mem.indexOf(u8, received, "Vary: Accept\r\n") != null);
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\n{\"doc\":1}"));
    }
    {
        const received = try guardedRequest(allocator, port, "GET /doc", "Accept: application/json;q=0.5, text/*\r\n");
        defer allocator.free(received);
        try testing.expect(mem.indexOf(u8, received, "Content-Type: text/html\r\n") != null);
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\n<p>doc</p>"));
    }
    {
        // HEAD keeps the type, drops the body.
        const received = try guardedRequest(allocator, port, "HEAD /doc", "Accept: text/html\r\n");
        defer allocator.free(received);
        try testing.expect(mem.indexOf(u8, received, "Content-Type: text/html\r\n") != null);
        try testing.expect(mem.endsWith(u8, received, "\r\n\r\n"));
    }
    {
        const received = try guardedRequest(allocator, port, "GET /doc", "Accept: image/png\r\n");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 406 Not Acceptable\r\n"));
        try testing.expect(mem.indexOf(u8, received, "Vary: Accept\r\n") != null);
        // The negotiated type was dropped with the body; the error has its own.
        try testing.expectEqual(@as(usize, 1), mem.count(u8, received, "Content-Type:"));
        try testing.expect(mem.indexOf(u8, received, "Content-Type: application/problem+json\r\n") != null);
    }
    {
        // The handler's own Content-Type wins; a single type needs no Vary.
        const received = try guardedRequest(allocator, port, "GET /own", "Accept: application/*\r\n");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 200 OK\r\n"));
        try testing.expectEqual(@as(usize, 1), mem.count(u8, received, "Content-Type:"));
        try testing.expect(mem.indexOf(u8, received, "Content-Type: application/json; charset=utf-8\r\n") != null);
        try testing.expect(mem.indexOf(u8, received, "Vary:") == null);
    }
    {
        const received = try guardedRequest(allocator, port, "GET /own", "Accept: text/html\r\n");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 406 Not Acceptable\r\n"));
    }
    {
        // Middlewares run first: an unauthenticated client gets the 401, not the 406.
        const received = try guardedRequest(allocator, port, "GET /api/doc", "Accept: image/png\r\n");
        defer allocator.free(received);
        try testing.expect(mem.startsWith(u8, received, "HTTP/1.1 401 Unauthorized\r\n"));
    }
}

fn consumedEcho(_: std.Io, request: *Request, response: *Response) !void {
    response.body = request.content_type orelse "none";
}

const consumes_router: Router = .{
    .consumes = &.{ "application/json", "image/*" },
    .produces = &.{"text/plain"},
    .handlers = &.{
        .on(.GET, "/items", consumedEcho, .{}),
        .on(.POST, "/items", consumedEcho, .{}),
        .on(.PUT, "/items", consumedEcho, .{}),
        .on(.PATCH, "/items", consumedEcho, .{}),
    },
    .routes = &.{
        .{ .path = "/api", .middlewares = .of(.{requireUser}), .handlers = &.{.on(.POST, "/items", consumedEcho, .{})} },
        .{ .path = "/raw", .consumes = &.{}, .handlers = &.{.on(.POST, "", consumedEcho, .{})} },
    },
};

fn bodyRequest(allocator: mem.Allocator, port: u16, comptime request_line: []const u8, comptime headers: []const u8, comptime body: []const u8) ![]u8 {
    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, request_line ++ " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" ++ headers ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{body.len}) ++ body);
    return raw_client.receiveAll(stream, allocator);
}

test "consumes checks the Content-Type of request bodies" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, consumes_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const Case = struct {
        line: []const u8,
        headers: []const u8,
        body: []const u8,
        status: []const u8,
        /// Expected response body, or a header the response must contain.
        expect: []const u8 = "",
        absent: []const u8 = "",
    };
    const cases = comptime [_]Case{
        // Accepted: the handler sees the media type without parameters.
        .{ .line = "POST /items", .headers = "Content-Type: application/json; charset=utf-8\r\n", .body = "{}", .status = "200 OK", .expect = "\r\n\r\napplication/json" },
        .{ .line = "POST /items", .headers = "Content-Type: image/png\r\n", .body = "png", .status = "200 OK", .expect = "\r\n\r\nimage/png" },
        .{ .line = "GET /items", .headers = "", .body = "", .status = "200 OK", .expect = "\r\n\r\nnone" },
        .{ .line = "POST /items", .headers = "", .body = "", .status = "200 OK", .expect = "\r\n\r\nnone" },
        // Unsupported: 415, advertising what POST and PATCH accept.
        .{ .line = "POST /items", .headers = "Content-Type: text/plain\r\n", .body = "hi", .status = "415 Unsupported Media Type", .expect = "Accept-Post: application/json, image/*\r\n" },
        .{ .line = "PATCH /items", .headers = "Content-Type: text/plain\r\n", .body = "hi", .status = "415 Unsupported Media Type", .expect = "Accept-Patch: application/json, image/*\r\n" },
        .{ .line = "PUT /items", .headers = "Content-Type: text/plain\r\n", .body = "hi", .status = "415 Unsupported Media Type", .absent = "Accept-P" },
        // A body without Content-Type is application/octet-stream.
        .{ .line = "POST /items", .headers = "", .body = "hi", .status = "415 Unsupported Media Type" },
        .{ .line = "POST /items", .headers = "Content-Type: json\r\n", .body = "{}", .status = "400 Bad Request" },
        .{ .line = "POST /items", .headers = "Content-Type: application/json\r\nContent-Type: text/plain\r\n", .body = "{}", .status = "400 Bad Request" },
        // Middlewares run first, and 415 comes before 406.
        .{ .line = "POST /api/items", .headers = "Content-Type: text/plain\r\n", .body = "hi", .status = "401 Unauthorized" },
        .{ .line = "POST /items", .headers = "Content-Type: text/csv\r\nAccept: image/png\r\n", .body = "a,b", .status = "415 Unsupported Media Type" },
        // `&.{}` turns the check off.
        .{ .line = "POST /raw", .headers = "Content-Type: text/csv\r\n", .body = "a,b", .status = "200 OK", .expect = "\r\n\r\nnone" },
    };
    inline for (cases) |c| {
        const received = try bodyRequest(allocator, port, c.line, c.headers, c.body);
        defer allocator.free(received);
        testing.expect(mem.startsWith(u8, received, "HTTP/1.1 " ++ c.status ++ "\r\n")) catch |err| {
            std.debug.print("{s}: expected {s}, got:\n{s}\n", .{ c.line, c.status, received });
            return err;
        };
        if (c.expect.len > 0) try testing.expect(mem.indexOf(u8, received, c.expect) != null);
        if (c.absent.len > 0) try testing.expect(mem.indexOf(u8, received, c.absent) == null);
    }
}

fn plainError(failure: azig.Failure, request: ?*const Request, response: *Response) !void {
    try response.setHeader("Content-Type", "text/plain");
    const path = if (request) |r| r.path else "-";
    try response.print("plain {d} {s} {s}", .{ @backingInt(failure.status), path, failure.message orelse "" });
}

fn brokenError(_: azig.Failure, _: ?*const Request, response: *Response) !void {
    response.body = "half";
    return error.Broken;
}

fn conflicting(response: *Response) !void {
    return response.fail(error.Conflict, "taken");
}

fn crashing() !void {
    return error.DatabaseDown;
}

const formatted_router: Router = .{
    .on_error = plainError,
    .handlers = &.{
        .on(.GET, "/conflict", conflicting, .{}),
        .on(.GET, "/crash", crashing, .{}),
        .on(.GET, "/default", conflicting, .{ .on_error = azig.problemJson }),
    },
    .routes = &.{
        .{ .path = "/api", .on_error = azig.problemJson, .handlers = &.{.on(.GET, "/conflict", conflicting, .{})} },
        .{ .path = "/broken", .on_error = brokenError, .handlers = &.{.on(.GET, "/conflict", conflicting, .{})} },
    },
};

test "on_error formats the errors of the routes below it, misses and malformed requests included" {
    const allocator = testing.allocator;

    var server = azig.Server(.{}).init(allocator, formatted_router, .{ .config = .{ .listen = .{ .port = 0 }, .workers = .{ .processes = 0 } } });
    defer server.deinit();
    var running = try startServer(&server);
    defer running.stop();
    const port = running.port;

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "GET /conflict", "HTTP/1.1 409 Conflict\r\nContent-Type: text/plain\r\nContent-Length: 25\r\n\r\nplain 409 /conflict taken" },
        // The original error is not sent.
        .{ "GET /crash", "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nContent-Length: 17\r\n\r\nplain 500 /crash " },
        .{ "GET /nope", "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 16\r\n\r\nplain 404 /nope " },
        .{ "GET /api/conflict", "\r\n\r\n{\"title\":\"Conflict\",\"status\":409,\"detail\":\"taken\"}" },
        .{ "GET /api/nope", "\r\n\r\n{\"title\":\"Not Found\",\"status\":404}" },
        .{ "GET /default", "\r\n\r\n{\"title\":\"Conflict\",\"status\":409,\"detail\":\"taken\"}" },
        // A failing formatter leaves the bare status.
        .{ "GET /broken/conflict", "HTTP/1.1 409 Conflict\r\nContent-Length: 0\r\n\r\n" },
    };
    inline for (cases) |c| {
        const received = try guardedRequest(allocator, port, c[0], "");
        defer allocator.free(received);
        if (!mem.endsWith(u8, received, c[1])) {
            std.debug.print("{s}: got\n{s}\n", .{ c[0], received });
            return error.TestUnexpectedResult;
        }
    }

    // Found before routing: the root's formatter, without a request.
    const stream = try raw_client.connect(port);
    defer stream.close(raw_client.io);
    try raw_client.send(stream, "GET /conflict HTTP/1.1\r\n\r\n");
    const received = try raw_client.receiveAll(stream, allocator);
    defer allocator.free(received);
    try testing.expectEqualStrings("HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 12\r\n\r\nplain 400 - ", received);
}
