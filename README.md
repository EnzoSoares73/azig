# A fast, asynchronous HTTP server and API framework written in Zig, using the new std.Io interface

This is an implementation of an HTTP/1.1 server in Zig built upon the amazing [libuv](https://github.com/libuv/libuv).

It requires Zig 0.17.1

## Table of Contents

* [Installation](#installation)
* [Basic use](#basic-use)
* [Handlers](#handlers)
* [Injected values and the request context](#injected-values-and-the-request-context)
* [Responses and errors](#responses-and-errors)
* [Routing](#routing)
* [Middlewares](#middlewares)
* [Validation](#validation)
* [Handlers and std.Io](#handlers-and-stdio)
* [WebSockets](#websockets)
* [Jobs](#jobs)
* [Configuration](#configuration)
* [Stopping the server](#stopping-the-server)
* [Testing](#testing)
* [Examples](#examples)

## Installation

Run

```
zig fetch --save git+https://github.com/EnzoSoares73/azig.git
```

and add the following to your `build.zig`:

```zig
const azig = b.dependency("azig", .{
    .target = target,
    .optimize = optimize,
}).module("azig");
exe.root_module.addImport("azig", azig);
```

## Basic use

```zig
const std = @import("std");
const azig = @import("azig");

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, .{ .routes = &.{.on(.GET, "/", hello, .{})} }, .{});
}

fn hello() []const u8 {
    return "Hello, World!";
}
```

`azig.Server(.{})` is the server type, and `run` serves the routes until the server is stopped (see
[Stopping the server](#stopping-the-server)). Its allocator must be thread-safe, as `init.gpa` is.

## Handlers

A handler declares the parameters it needs, in any order, and gets them filled for each request:

| Parameter                                  | What it gets                                                                  |
|--------------------------------------------|-------------------------------------------------------------------------------|
| `*azig.Response`                           | The response to fill in.                                                      |
| `*azig.Request` or `*const azig.Request`   | The raw request: method, path, headers, query and path params, body.          |
| `std.Io`                                   | The `Io` to wait through (see [Handlers and std.Io](#handlers-and-stdio)).   |
| `std.mem.Allocator`                        | The request's arena, freed once the response has been sent.                   |
| `azig.Topic(...)`                          | Publishes to WebSockets. See [Topics](#topics).                                     |
| Injected types, `*RequestContext`          | [Injected values and the request context](#injected-values-and-the-request-context). |
| `azig.Path(S)`, `azig.Query(S)`, `azig.Body(S)`, `azig.Header(name)` | Parts of the request, [validated](#validation).     |
| `azig.Next`                              | Only in [middlewares](#middlewares): what continues the request.              |

```zig
fn getUser(path: azig.Path(UserId), response: *azig.Response) !void {
    try response.print("user {d}", .{path.id});
}
```

A parameter the server cannot fill fails the build, naming the route: `GET /users/:id: can't fill parameter 0 of type u32`.

## Injected values and the request context

Both are declared in the server's type, `azig.Server(.{ .Injected = ..., .RequestContext = ... })`;
leave out the ones you don't need.

**Injected values** are shared by every request, for database pools, configuration or other shared
resources. Their types are listed in `.Injected`, a tuple type like `struct { *Db, Config }`, and
their values passed to `run` or `init` in the `.inject` option. Handlers, middlewares and
[custom extractors](#custom-extractors) take any of them by its exact type: inject `&db` and take
`*Db`, inject a `Config` and take a `Config` (a copy). Each type may appear once; to inject two
values of the same type, wrap one in its own struct. Anything a handler changes must be thread-safe,
as requests are served by [several threads](#threads-and-processes).

The **request context** belongs to one request, and its type is `.RequestContext`. Middlewares usually fill it in (the current user, a request ID, ...), and handlers take it
as `*RequestContext`. It must be a struct whose fields all
have default values: each request starts with `RequestContext{}`.

```zig
const std = @import("std");
const azig = @import("azig");

const Greeting = struct { text: []const u8 };
const Visits = struct { count: std.atomic.Value(u32) = .init(0) };
const RequestContext = struct { user: []const u8 = "" };

pub fn main(init: std.process.Init) !void {
    var visits: Visits = .{};

    try Server.run(init.gpa, .{
        .middlewares = .of(.{authenticate}),
        .routes = &.{.on(.GET, "/", greet, .{})},
    }, .{ .inject = .{ &visits, Greeting{ .text = "Hello" } } });
}

const Server = azig.Server(.{ .Injected = struct { *Visits, Greeting }, .RequestContext = RequestContext });

fn authenticate(user: azig.Header("X-User"), context: *RequestContext, next: azig.Next) !void {
    context.* = .{ .user = user.value };
    try next.run();
}

fn greet(greeting: Greeting, visits: *Visits, context: *RequestContext, response: *azig.Response) !void {
    const count = visits.count.fetchAdd(1, .monotonic) + 1;
    try response.print("{s}, {s}! Visit {d}.", .{ greeting.text, context.user, count });
}
```

## Responses and errors

Set `response.body`, `response.status` (a `std.http.Status`) and headers with
`response.addHeader(name, value)` (repeated names are all sent) or `response.setHeader(name, value)`
(replaces them). `response.print(format, args)` sets a formatted body. A body is sent as
`text/plain` unless you set a `Content-Type`. Other memory the response needs to outlive the handler can be allocated from
the request's arena: take a `std.mem.Allocator` parameter. It is freed once the response has been
sent, so nothing allocated from it needs freeing:

```zig
fn echoPath(arena: std.mem.Allocator, request: *azig.Request, response: *azig.Response) !void {
    response.body = try std.ascii.allocUpperString(arena, request.path);
}
```

The body must stay valid and unchanged until it has been sent, which may be after other requests
have run: large bodies are not copied. The request, its arena and constants qualify. Copy a body
that comes from memory other requests may change or free, like a cache, into the arena
(`arena.dupe(u8, cached)`).

A handler can also return its body: a `[]const u8` is sent as is, and an `azig.Json(S)` as
[typed JSON](#typed-responses). Either can be optional; `null` sends no body.
Middlewares return `void`.

Returning an error from a handler or middleware sends an error response. Errors from
`azig.HttpError` map to their status code (`error.NotFound` becomes a `404`, and so on); any
other error becomes a `500`. Errors go back up through the middlewares, which can catch them
(`next.run() catch |err| ...`) to log them or undo work.

```zig
fn onlyRoot(request: *azig.Request) !void {
    if (!std.mem.eql(u8, request.path, "/")) return error.NotFound;
}
```

To give the error a message, return `response.fail(err, format, args)`:

```zig
fn search(query: azig.Query(Search), response: *azig.Response) !void {
    if (query.q.len < 3) return response.fail(error.BadRequest, "q needs at least {d} characters", .{3});
    ...
}
```

### Error responses

Every error a request ends with, a 404 or a failed [validation](#validation) included, is
answered the same way: by default with an `application/problem+json` body (RFC 9457), holding the
message as `detail` and validation issues as `errors`:

```json
{"title":"Bad Request","status":400,"detail":"q needs at least 3 characters"}
```

The response's body and its `Content-Type` are replaced, but the other headers set so far are
kept, so headers a middleware adds before calling `next.run()` (CORS, request IDs, ...) are sent
with error responses too.

To answer differently, set a router's `on_error` to a function taking an `azig.Failure` (`status`,
`message`, `issues`, and `err`, the error itself, for logging: it is never sent), the request and
the response. It covers the routes below the router, like any [route setting](#route-settings),
and paths under it that match no route. The root's also answers errors found before a route is
looked for (a malformed request, a body too large, a timeout, ...); the request is `null` then:

```zig
const router: azig.Router = .{
    .on_error = htmlError,
    .routers = &.{.{ .path = "/api", .on_error = azig.problemJson, .routes = &.{...} }},
    .routes = &.{...},
};

fn htmlError(failure: azig.Failure, _: ?*const azig.Request, response: *azig.Response) !void {
    if (failure.status == .internal_server_error) std.log.err("{t}", .{failure.err});
    try response.setHeader("Content-Type", "text/html");
    try response.print("<h1>{d} {s}</h1>", .{ @backingInt(failure.status), failure.status.phrase() orelse "" });
}
```

If `on_error` itself fails, the response is the bare status, without a body.

On the request side, `request.method` (a `std.http.Method`), `request.path`, `request.body` and the
read-only lists `request.headers`, `request.query_params` and `request.path_params` are available.
Each list has `get(name)`, `getAll(name)` (every value of a repeated name), `count()` and `items()`.
Header names are case-insensitive: `request.headers.get("content-type")` finds `Content-Type`. For
validated access, use [extractors](#validation) instead.

### Cookies

`response.setCookie(name, value, options)` adds a `Set-Cookie` header, and
`response.clearCookie(name, options)` expires a cookie. Pass it the `path` and `domain` the cookie
was set with. `azig.CookieOptions` holds the attributes:

| Option        | Default | Sent as                                                  |
|---------------|---------|----------------------------------------------------------|
| `path`        | `"/"`   | `Path`                                                   |
| `domain`      | none    | `Domain`                                                 |
| `max_age`     | none    | `Max-Age`, a `std.Io.Duration`; without it, a session cookie |
| `http_only`   | `false` | `HttpOnly`                                               |
| `secure`      | `false` | `Secure`                                                 |
| `same_site`   | `.lax`  | `SameSite` (`.strict`, `.lax` or `.none`)                |
| `partitioned` | `false` | `Partitioned`                                            |

A cookie the browser would drop returns `error.InvalidCookie` instead: a name that isn't a token,
a value with bytes RFC 6265 doesn't allow, `SameSite=None` or `Partitioned` without `secure`, or a
`__Secure-` or `__Host-` name without the attributes the prefix needs. A name and value longer
than 4096 bytes returns `error.CookieTooLarge`.

`response.setSignedCookie(io, signer, name, value, options)` signs the cookie with HMAC-SHA256, so
the client can't change it. Signing doesn't encrypt anything: the client can still read the value.
The value can hold any bytes. The signature covers the cookie's name and, when `max_age` is set,
its expiry. Inject the `azig.CookieSigner`, built from a key of at least 32 bytes:

```zig
const Server = azig.Server(.{ .Injected = struct { azig.CookieSigner } });

fn login(io: std.Io, signer: azig.CookieSigner, response: *azig.Response) !void {
    try response.setSignedCookie(io, signer, "session", "user:42", .{ .http_only = true, .max_age = .fromSeconds(3600) });
}
```

On the request side, `request.getCookie(name)` gives a cookie's first value and
`request.getCookies(name)` every value. Browsers send one per path and domain the cookie was set
for. Cookie names are case-sensitive. `request.getSignedCookie(io, signer, name)` gives the
decoded value of the first one that verifies and hasn't expired, or `null`.

The `azig.Cookie(name)` and `azig.SignedCookie(name)` [extractors](#validation) do the same.
`SignedCookie` takes the injected `CookieSigner`. A forged or expired signed cookie counts as
missing, so `?azig.SignedCookie(name)` is `null` and a required one is a `400`. For a session,
take it as an optional and return `error.Unauthorized` yourself:

```zig
fn me(session: ?azig.SignedCookie("session"), response: *azig.Response) !void {
    const user = session orelse return error.Unauthorized;
    try response.print("hello, {s}", .{user.value});
}
```

## Routing

Routes are declared as a tree of comptime `azig.Router` values. A router has a `path`,
`middlewares`, its `routes` and nested routers in `routers`. Routes are built with
`.on(method, path, handler, options)`: the method is one of `std.http.Method`'s (`.GET`, `.POST`,
...) or `.ANY` for every method, the path is relative to its router, and the options hold the
route's own `middlewares` and [route settings](#route-settings), `.{}` for none:

```zig
const std = @import("std");
const azig = @import("azig");

const router: azig.Router = .{
    .middlewares = .of(.{logRequest}),
    .routes = &.{.on(.GET, "/", home, .{})},
    .routers = &.{.{
        .path = "/api/v1",
        .middlewares = .of(.{authenticate}),
        .routes = &.{
            .on(.GET, "/users", listUsers, .{}),
            .on(.POST, "/users", createUser, .{ .middlewares = .of(.{requireAdmin}), .status = .created }),
            .on(.GET, "/users/me", getMe, .{}),
            .on(.GET, "/users/:id", getUser, .{}),
            .on(.GET, "/users/:id/posts/:post", getPost, .{}),
            .on(.GET, "/users/me/posts/:post", getPost, .{}),
        },
    }},
};

pub fn main(init: std.process.Init) !void {
    try azig.Server(.{}).run(init.gpa, router, .{});
}
```

* Segments starting with `:` are path params, read with [`azig.Path`](#validation) or `request.path_params.get(name)`.
* A static segment wins over a param one: `/users/me` above never reaches `/users/:id`.
* A root router without `routers`, whose routes have no path (`.on(.ANY, "", onRequest, .{})`), handles every path.
* The router must be known at compile time.

### Route settings

Routers, and routes through `on`, take these optional fields. A router's value covers every
route below it; for each field, the value set closest to the route wins:

```zig
const router: azig.Router = .{ .routers = &.{.{
    .path = "/jobs",
    .status = .accepted,
    .routes = &.{
        .on(.POST, "", enqueueJob, .{}), // 202
        .on(.PUT, "/:id", replaceJob, .{ .status = .ok }), // 200
    },
}} };
```

| Field              | Default  | Description                                                                                                             |
|--------------------|----------|-------------------------------------------------------------------------------------------------------------------------|
| `status`           | `200`    | Status the response starts with, before middlewares and the handler run; they may still change it. Must be 2xx or 3xx. |
| `produces`         | none     | Media types the route can send, most preferred first. See [Content negotiation](#content-negotiation).                  |
| `consumes`         | none     | Media ranges a request body may have. See [Content negotiation](#content-negotiation).                                  |
| `offload`          | `false`  | Runs the handler on the offload pool instead of the event loop. See [Offloading](#offloading-blocking-and-cpu-heavy-work). |
| `max_payload_size` | server's | Largest accepted request body, in bytes, replacing the server's `limits.max_payload_size` (larger or smaller). See [Body size](#body-size). |
| `handler_timeout`  | server's | How long the handler and its middlewares may run, replacing the server's `limits.handler_timeout`. `.max` for no limit. |
| `on_error`         | `azig.problemJson` | Turns the errors requests end with into responses. See [Error responses](#error-responses). |
| `websocket`        | see there | Allowed origins and timeouts of WebSocket routes. See [WebSockets](#websockets). |

### Content negotiation

Content negotiation is how a client and a route agree on the format of what they exchange. The
client says what it sends in `Content-Type` and what it wants back in `Accept`. The route declares
what it handles in its [settings](#route-settings):

| Config     | Checks the request's | Fails with | The handler finds the result in |
|------------|----------------------|------------|---------------------------------|
| `consumes` | `Content-Type`       | `415`      | `request.content_type`          |
| `produces` | `Accept`             | `406`      | the response's `Content-Type`   |

Both run once the router's middlewares have, before the route's own middlewares and its handler,
`consumes` first. A failed check stops the request there, so the handler only runs when both
sides agree. Like every route setting, both are inherited by the
routes below a router, and `&.{}` turns them off for a subtree.

```zig
const router: azig.Router = .{
    .produces = &.{ "application/json", "text/html" },
    .routes = &.{.on(.GET, "/report", report, .{})},
};

fn report(response: *azig.Response) void {
    response.body = if (std.mem.eql(u8, response.headers.get("Content-Type").?, "text/html")) "<h1>Report</h1>" else "{\"report\":1}";
}
```

With `consumes`, a request body's `Content-Type` must match one of the listed ranges
(`"application/json"`, `"image/*"`, `"*/*"`); requests without a body pass. The handler finds the
body's media type, without parameters, in `request.content_type`.

### Body size

The server's `limits.max_payload_size` (1 MiB by default) applies to every request, unless the route
it matches sets its own. Like every route setting, a router's value covers the routes
below it:

```zig
const router: azig.Router = .{
    .routes = &.{.on(.POST, "/comments", addComment, .{})}, // 1 MiB
    .routers = &.{.{
        .path = "/uploads",
        .max_payload_size = 100 << 20, // 100 MiB
        .routes = &.{ .on(.POST, "/videos", addVideo, .{}), .on(.POST, "/avatars", setAvatar, .{}) },
    }},
};
```

## Middlewares

A middleware is a function that takes, besides any [handler parameter](#handlers), an
`azig.Next`. `next.run()` runs the rest of the request: the next middleware, or the handler
when there are none left. A middleware that does not call it ends the request there.

```zig
fn logRequest(request: *azig.Request, response: *azig.Response, next: azig.Next) !void {
    try next.run();
    std.log.info("{t} {s}: {d}", .{ request.method, request.path, @backingInt(response.status) });
}
```

Middlewares are listed with `.of(.{ ... })`, on a router or in a handler's `on` options:

* **A router's middlewares** run for every route below it, and for paths that match no route (`404`, `405`) too, except those that take
  `azig.Path` or `azig.Body`, as there is no route to say what they hold. The same goes for
  [custom extractors](#custom-extractors) whose `location` is `"path_params"` or `"body"`.
  Middlewares of nested routers come after their parents' ones.
* **A handler's own middlewares** run after the routers' ones, for that route only. Extractors they
  share with each other or with the handler are only parsed once.

The parameters of each middleware are [validated](#validation) just before it runs, and the
handler's once every middleware has called `next.run()`. A middleware that checks permissions
therefore answers before the rest of the request is validated.

```zig
const router: azig.Router = .{
    .middlewares = .of(.{ logRequest, authenticate }),
    .routes = &.{
        .on(.PUT, "/users/:id", renameUser, .{ .middlewares = .of(.{ownAccountOnly}) }),
    },
};

fn ownAccountOnly(path: azig.Path(UserId), context: *RequestContext, next: azig.Next) !void {
    if (path.id != context.user_id) return error.Forbidden;
    try next.run();
}
```

### CORS

`azig.cors(options)` is a middleware answering preflight requests and adding the CORS headers.
Register it first on the root router:

```zig
const router: azig.Router = .{
    .middlewares = .of(.{azig.cors(.{ .origins = &.{"https://app.example.com"}, .credentials = true })}),
    .routes = &.{...},
};
```

| Option           | Default | Description                                                     |
|------------------|---------|-----------------------------------------------------------------|
| `origins`        | `"*"`   | Allowed origins.                                                |
| `credentials`    | `false` | Sends `Access-Control-Allow-Credentials`. Needs listed origins. |
| `allow_headers`  | echoed  | Request headers a preflight allows; by default, the ones asked. |
| `expose_headers` | none    | Response headers the browser may read.                          |
| `max_age`        | none    | How long a preflight may be cached, a `std.Io.Duration`.        |

## Validation

Extractors take a part of the request, check it and hand it to the handler typed. What to expect is
described by a plain struct, or by a
[schema-validator](https://github.com/EnzoSoares73/schema-validator) schema to add constraints like
`min` or `pattern`. azig re-exports the library as `azig.sv`, so there is nothing else to install:

| Extractor           | Reads                  | Fields                                         |
|---------------------|------------------------|------------------------------------------------|
| `azig.Path(S)`      | Path params            | The struct's or schema's: `path.id`            |
| `azig.Query(S)`     | Query params           | The struct's or schema's: `query.page`         |
| `azig.Body(S)`      | A JSON or form body    | The struct's or schema's: `body.name` (`.value` for a list, like `azig.Body([]const u32)`) |
| `azig.Header(name)` | A header, in any case  | `.value`                                       |
| `azig.Cookie(name)` | A cookie               | `.value`                                       |
| `azig.SignedCookie(name)` | A [signed cookie](#cookies) that verifies | `.value`                 |

```zig
const std = @import("std");
const azig = @import("azig");
const sv = azig.sv;

const UserId = struct { id: u32 };
const Notify = struct { notify: bool = false };
const NewName = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 50 }) }, .{});

const router: azig.Router = .{ .routes = &.{.on(.PUT, "/users/:id", renameUser, .{})} };

fn renameUser(path: azig.Path(UserId), query: azig.Query(Notify), body: azig.Body(NewName), response: *azig.Response) !void {
    try response.print("user {d} is now {s} (notify: {})", .{ path.id, body.name, query.notify });
}
```

In a plain struct:

* Fields can be numbers, `bool`, `[]const u8`, enums (read from their tag names), `[]const` slices of
  those, and optionals. Bodies can also nest structs.
* A missing field gets its default value. Without one it is an error, except for an optional field,
  which is `null`.

An extractor has the fields of its struct but is a type of its own. `azig.unwrap` gives the struct
itself, to pass on or store:

```zig
const NewUser = struct { name: []const u8, role: enum { admin, member } = .member };

fn createUser(body: azig.Body(NewUser), db: *Db) !void {
    try db.insert(azig.unwrap(body)); // takes a NewUser
}
```

The extractors of a handler, or of a middleware, are all checked just before it runs. When any
fails, it doesn't run, and the request fails with a `400` listing every issue they found (see
[Error responses](#error-responses)):

```json
{"title":"Bad Request","status":400,"errors":[{"location":"path_params","path":"id","message":"must be a number"},{"location":"body","path":"name","message":"must be at least 1 character"}]}
```

* Every field an `azig.Path` requires must be a param of the route, or the build fails. This
  includes the routes below a router whose middlewares take it.
* A body that is not valid JSON is a `422`, and one with another `Content-Type` a `415`: a JSON
  `Body` sets the route's `consumes` to `application/json`.
* A required part that is missing (no body, no header) is reported as `"is required"`. Take the
  extractor as an optional to allow it: `?azig.Body(S)` and `?azig.Header(name)` are `null` then.
* [Middlewares](#middlewares) run before the handler's parameters are validated. Issues in what a
  middleware takes are answered on their own, without the handler's.
* Name a struct used by both a handler and its middlewares: two `struct { id: u32 }` written in place
  are different types, so each is parsed on its own, and a route takes only one type of `Body`.

See [schema-validator](https://github.com/EnzoSoares73/schema-validator) for every validator and its options.

### Custom extractors

Any type with an `extract` function can be a parameter. `extract` gets an `azig.ExtractContext`
(`request`, `arena`, `io`), an `*azig.Issues`, then any [injected values](#injected-values-and-the-request-context)
it declares, and returns an `azig.Extraction(T)`: `.{ .ok = value }`, `.missing` (a `400` with
"is required", or `null` for an optional parameter), or `.invalid` after adding its issues:

```zig
const CurrentUser = struct {
    pub const location = "headers";
    pub const path = "Authorization";

    id: u32,

    pub fn extract(ctx: azig.ExtractContext, issues: *azig.Issues, sessions: *Sessions) !azig.Extraction(CurrentUser) {
        const token = ctx.request.headers.get("Authorization") orelse return .missing;
        const id = sessions.lookup(token) orelse {
            try issues.add("is not a valid token");
            return .invalid;
        };
        return .{ .ok = .{ .id = id } };
    }
};

fn getMe(user: CurrentUser, response: *azig.Response) !void { ... }
```

`location` and `path` name the part in its issues: `issues.add(message)` reports at `path`, and
`issues.addAt(path, message)` at another one, like a field of the part.

### Typed responses

A handler that returns an `azig.Json(S)` has the value sent as JSON. `S` is a plain struct, a slice
like `[]const User`, or a schema. Build it with `.from`, from a literal or a value of that type;
status and headers are still set on the response:

```zig
const User = struct { id: u32, name: []const u8, nickname: ?[]const u8 = null };

fn getUser(path: azig.Path(UserId)) azig.Json(User) {
    return .from(.{ .id = path.id, .name = "Ana" });
}

fn createUser(body: azig.Body(NewUser), response: *azig.Response) !azig.Json(User) {
    const user: User = try db.insert(azig.unwrap(body));
    response.status = .created;
    return .from(user);
}
```

* Lists and strings in the value must outlive the handler, as it is written once the handler has
  returned. Allocate them from the request's arena, not in local variables:

  ```zig
  fn listUsers(arena: std.mem.Allocator, db: *Db) !azig.Json([]const User) {
      return .from(try db.allUsers(arena));
  }
  ```
* Return `?azig.Json(S)` to be able to send no body: `null` leaves it empty (e.g. with a `204`).
* The route's `produces` defaults to `application/json`.
* With a schema, debug builds also check the body against its constraints (`min`, `max`, `pattern`, ...).

### Forms

`azig.Body` also takes an `azig.Form`, made from a plain struct. Files are `azig.File` (one file) or
`[]const azig.File` (several) fields, and defaults and optionals work as in any
[plain struct](#validation):

```zig
const Photo = struct {
    title: []const u8,
    tags: []const []const u8 = &.{},
    photo: azig.File, // .filename, .content_type, .data
    extras: []const azig.File = &.{},
};

fn addPhoto(form: azig.Body(azig.Form(Photo, .{})), response: *azig.Response) !void {
    for (form.extras) |file| { ... }
}
```

To add constraints, describe the fields instead: text fields with schema-validator validators, and
files with `azig.FormFile` or `azig.FormFiles`:

```zig
const Photo = azig.Form(.{
    .title = sv.String(.{ .min = 1, .max = 100 }),
    .tags = sv.Array(sv.String(.{}), .{ .required = false }),
    .photo = azig.FormFile(.{ .max_size = 5 << 20, .types = &.{ "image/png", "image/jpeg" } }),
    .extras = azig.FormFiles(.{ .required = false, .max_count = 5 }),
}, .{});

fn addPhoto(form: azig.Body(Photo), response: *azig.Response) !void {
    const photo: azig.File = form.photo; // .filename, .content_type, .data
    for (form.extras orelse &.{}) |file| { ... }
}
```

The body can be `multipart/form-data`, or `application/x-www-form-urlencoded` when the form has no
files. The route's `consumes` defaults to those types. The whole body is read before validation,
so an upload route usually needs a larger [`max_payload_size`](#body-size) than the server's.

Without a schema, read a form with `request.parseForm`:

```zig
fn search(request: *azig.Request, response: *azig.Response) !void {
    const form = try request.parseForm(.{});
    const q = form.fields.get("q") orelse return error.BadRequest;
    const attachment: ?azig.File = form.file("attachment");
    ...
}
```

It returns an `azig.FormData`, with the text fields in `fields` (like `query_params`) and the files
in `file(name)`, `files(name)` and `file_list`.

## Handlers and std.Io

Handlers and middlewares that take a `std.Io` use it as they would any other `Io`, for I/O,
sleeping, synchronization and concurrency, with the usual `io.async` / `await`:

```zig
fn getUser(io: std.Io, arena: std.mem.Allocator, path: azig.Path(UserId), response: *azig.Response) !void {
    var user = io.async(db.fetchUser, .{ io, path.id });
    defer _ = user.cancel(io) catch {};
    var orders = io.async(db.fetchOrders, .{ io, path.id });
    defer _ = orders.cancel(io) catch {};

    response.body = try render(arena, try user.await(io), try orders.await(io));
}
```

You must:

* **Do all waiting through `io`.** Handlers run on the event loop's thread: code that blocks the
  thread without going through `io` (like a DB call) holds up every request until it returns. This
  includes libraries that keep their own `Io` (for example, one created in `main`): pass them
  the `io` the handler received.
* **Use `io` only inside handlers**, not from other threads.

### Yielding in long computations

A computation that stays on the loop can let it breathe: `azig.yield(io)` lets the loop handle
pending I/O and the other requests before going on, and returns `error.Canceled` once the
handler has been canceled (for example when its `handler_timeout` expires), which a plain loop never
notices. Calling it every few milliseconds of work is enough:

```zig
fn checksum(io: std.Io, request: *azig.Request, response: *azig.Response) !void {
    var sum: u64 = 0;
    for (request.body orelse "", 0..) |byte, i| {
        sum +%= byte;
        if (i % 65536 == 0) try azig.yield(io);
    }
    try response.print("{d}", .{sum});
}
```

The computation still takes the loop's time, just in turns. For work that should not, see below.

### Offloading blocking and CPU-heavy work

Code that cannot wait through `io` (heavy computation, a C library, a blocking database driver)
can be moved off the event loop to a pool of threads (`workers.offload_threads` per process, the number
of CPU cores by default, started as work arrives). The loop keeps serving other requests
meanwhile. There are two ways to use it.

**A part of a handler:** `azig.offload(io, func, args)` runs `func(args)` on the pool and
returns its result once it is done:

```zig
fn report(io: std.Io, arena: std.mem.Allocator, query: azig.Query(Month), response: *azig.Response) !void {
    const rows = try db.fetchRows(io, query.month); // waits through io
    response.body = try azig.offload(io, summarize, .{ arena, rows }); // CPU-heavy
}
```

**A whole handler:** with `.offload = true` in its [route settings](#route-settings), the handler
runs on the pool. Its `std.Io` parameter gets a `std.Io.Threaded` instead of the loop's `io`, so
blocking calls are fine there. Validation and middlewares still run on the loop first.

```zig
.on(.GET, "/legacy", callsBlockingDriver, .{ .offload = true }),
```

Offloaded code runs in parallel with the loop and with other offloaded code:

* **Anything it shares must be thread-safe**, like injected values.
  The request, response and arena are its own until it returns.

## WebSockets

A `GET` route becomes a WebSocket when its handler takes a `*azig.WebSocket(...)`. The handler runs
once per connection, for as long as it is open, and takes any other [handler parameter](#handlers)
except `*azig.Response` and `azig.Body`:

```zig
const ChatSocket = azig.WebSocket(.{
    .Receive = sv.Schema(.{ .text = sv.String(.{ .min = 1, .max = 500 }) }, .{}),
    .Send = struct { room: []const u8, text: []const u8 },
});

const router: azig.Router = .{ .routes = &.{.on(.GET, "/rooms/:room", chat, .{})} };

fn chat(path: azig.Path(Room), ws: *ChatSocket) !void {
    while (try ws.receive()) |message| {
        try ws.send(.{ .room = path.room, .text = message.text });
    }
}
```

| Setting            | Default | Description                                                                              |
|--------------------|---------|------------------------------------------------------------------------------------------|
| `Receive`          | none    | A plain struct or a schema-validator validator, read from JSON. Without it, `receive` gives a union of `.text` and `.binary`; `message.bytes()` reads either. |
| `Send`             | none    | A plain struct or a schema-validator validator, sent as JSON. Without it, use `ws.send(.{ .text = data })` or `ws.send(.{ .binary = data })`. |
| `protocols`        | none    | Subprotocols, most preferred first. `ws.protocol` is the one agreed on, if any.          |
| `max_message_size` | 1 MiB   | In bytes. A larger message closes the connection with `1009`.                            |

* **`ws.receive()`** waits for the next message, which is valid until the next call. It returns `null`
  once the connection is closed, and `error.ConnectionClosed` if it was lost.
* **A message that does not match `Receive`** returns `error.InvalidMessage`. With a plain `try`, that
  closes the connection with `1008`. To go on, catch it; `ws.issues()` says what was wrong.
* **`ws.send(...)`** queues a message, and waits while the client is slow to read.
* **`ws.close(code, reason)`** closes the connection. So does returning from the handler (`1000`), or
  failing (`1011`, with the error logged).
* **Use `ws` only inside the handler**, not from offloaded code.
* **Don't allocate from the request's arena for each message**: it is only freed once the handler returns.

For several kinds of message, use a `sv.Union`, whose `tag` is the JSON key that names the kind:

```zig
const ChatSocket = azig.WebSocket(.{
    .Receive = sv.Union(.{
        .say = sv.Schema(.{ .text = sv.String(.{ .min = 1, .max = 500 }) }, .{}),
        .typing = sv.Schema(.{}, .{}),
    }, .{ .tag = "type" }),
    .Send = sv.Union(.{
        .said = sv.Derive(struct { text: []const u8 }, .{}),
        .typing = sv.Schema(.{}, .{}),
    }, .{ .tag = "type" }),
});

fn chat(ws: *ChatSocket) !void {
    while (try ws.receive()) |message| switch (message) {
        .say => |say| try ws.send(.{ .said = .{ .text = say.text } }), // {"type":"said","text":"hi"}
        .typing => try ws.send(.{ .typing = .{} }),
    };
}
```

Middlewares run before the connection is upgraded, so they can still refuse it with an error response,
and `next.run()` returns once it is closed. A request that is not a WebSocket handshake gets a `426`.

`handler_timeout` does not limit an open connection. Once the client is gone, it is how long the handler
may go on, to clean up, before it is canceled. Each connection counts toward `limits.max_connections`.

Routers and routes set the rest in the `websocket` [route setting](#route-settings):

```zig
const router: azig.Router = .{
    .websocket = .{ .origins = &.{"https://app.example.com"} },
    .routes = &.{...},
};
```

| Field           | Default     | Description                                                                       |
|-----------------|-------------|-----------------------------------------------------------------------------------|
| `origins`       | same origin | Origins that may connect; others get a `403`. `"*"` allows all. Requests without an `Origin`, which don't come from browsers, always pass. |
| `ping_interval` | 30 s        | How often silent clients are pinged. One that doesn't answer before the next ping is disconnected. |
| `send_timeout`  | 15 s        | How long a client may go without reading what it is sent.                         |
| `max_backlog`   | 1 MiB       | How far behind on [published messages](#topics) a client may be before it is disconnected, in bytes. |

Browsers let any site open a WebSocket to yours, with the user's cookies, and [CORS](#cors) does not
apply. That is what `origins` is for. Behind a proxy that changes the `Host` header, list your origins.

### Topics

A topic sends messages to many sockets at once. Sockets join one by name with `subscribe`:

```zig
fn chat(path: azig.Path(Room), ws: *ChatSocket) !void {
    const room = try ws.subscribe(path.room);
    while (try ws.receive()) |message| {
        try room.publish(.{ .room = path.room, .text = message.text });
    }
}
```

`room.publish` sends to every subscriber, this socket included, and `room.publishToOthers` to all but
this one. The socket leaves when its handler returns, or earlier with `room.leave()`.

Elsewhere, take an `azig.Topic` of the socket's type. Handlers, middlewares and [jobs](#jobs) can:

```zig
fn announce(path: azig.Path(Room), body: azig.Body(Announcement), topic: azig.Topic(ChatSocket)) !void {
    try topic.publish(path.room, .{ .room = path.room, .text = body.text });
}
```

Both take what the socket's `send` takes. Each type of socket has its own topics, so the same name in
two of them doesn't clash. Sockets of the same type, like every `azig.WebSocket(.{})`, share theirs.

* **`publish` doesn't wait** for the messages to be sent. Nothing is kept for later: only sockets
  subscribed at that moment get them.
* **A topic's messages arrive in the same order** at every subscriber. One sent with `ws.send` may
  arrive before those published just earlier.
* **Slow clients don't hold others back.** One that falls `max_backlog` behind is disconnected, with
  `1013`.
* **Topics stay within a process.** With [worker processes](#threads-and-processes), or several
  servers, pass messages between them with something like Redis.

## Jobs

Jobs are functions the server runs at fixed intervals, passed in the `.jobs` option of `run` or
`init`. `.every(name, interval, f, .{})` runs `f` every `interval` (a `std.Io.Duration`), the first
time one interval after the server starts:

```zig
const Server = azig.Server(.{ .Injected = struct { *Db } });

try Server.run(init.gpa, router, .{
    .inject = .{&db},
    .jobs = &.{
        .every("purge sessions", .fromSeconds(5 * 60), purgeSessions, .{}),
        .every("refresh cache", .fromSeconds(60), refreshCache, .{ .scope = .per_process }),
    },
});

fn purgeSessions(io: std.Io, arena: std.mem.Allocator, db: *Db) !void {
    // ...
}
```

A job function takes, in any order, `std.Io`, a `std.mem.Allocator` (an arena freed after each
run), [`azig.Topic`s](#topics) and [injected values](#injected-values-and-the-request-context), and returns `void` or `!void`.
It runs on an event loop like a handler, so the same [rules](#handlers-and-stdio) apply: wait through
its `io`, and `yield` or `offload` long computations.

**`.scope`** says which event loops run it:

| Scope                  | Runs on                                    | For                                                         |
|------------------------|--------------------------------------------|-------------------------------------------------------------|
| `.once` (the default)  | One event loop of the whole server         | Work to do once: cleanups, reports, emails                  |
| `.per_process`         | The first event loop of each process       | State a process's threads share, like a cache in its memory |
| `.per_loop`            | Every event loop                           | State of each event loop                                    |

`.once` means once per server, not per deployment: several servers, on one machine or many, each run
it. Use a lock (in your database, for instance) when that matters. With
[worker processes](#threads-and-processes), the job keeps running when the one that runs it crashes:
the replacement process takes it over.

* **Runs of a job never overlap.** A run still going when its next one is due delays it, and the
  runs it overlapped are skipped with a warning.
* **A failed run is logged**, and the job keeps its schedule.
* **Stopping the server cancels running jobs**, like handlers: their `io` returns `error.Canceled`.
* **An interval that is not positive** keeps the server from starting (`error.InvalidJobInterval`).

The jobs list, like the rest of the options, must outlive the server.

## Configuration

The `.config` option of `Server.run` and `Server.init` takes a `Config`. Every field has a default,
and durations are `std.Io.Duration`s:

```zig
try azig.Server(.{}).run(init.gpa, router, .{ .config = .{
    .listen = .{ .address = "127.0.0.1", .port = 8080 },
    .limits = .{ .handler_timeout = .fromSeconds(5) },
} });
```

**`listen`**: where the server accepts connections.

| Field        | Default     | Description                                                                     |
|--------------|-------------|---------------------------------------------------------------------------------|
| `address`    | `"0.0.0.0"` | IPv4 address to listen on.                                                      |
| `port`       | `2500`      | Port to listen on.                                                              |
| `backlog`    | `256`       | Maximum number of pending connections.                                          |
| `reuse_port` | `true`      | Linux only: each event loop gets its own listener on the port (`SO_REUSEPORT`). |

**`workers`**: the threads and processes that serve requests. See [Threads and processes](#threads-and-processes).

| Field             | Default   | Description                                                                                                           |
|-------------------|-----------|-----------------------------------------------------------------------------------------------------------------------|
| `processes`       | `0`       | Worker processes, restarted when they crash. `0` serves from the process that called `run`; `null` is the number of CPU cores. |
| `threads`         | CPU cores | Event loops (threads) per process. By default, the CPU cores divided among the processes.                             |
| `offload_threads` | CPU cores | Threads per process that run [offloaded](#offloading-blocking-and-cpu-heavy-work) work. They start as work arrives.   |
| `pool_size`       | `256`     | Objects (buffers, requests, responses, ...) preallocated per pool of each event loop. The pools grow as needed and shrink back to this size once idle. So do the handlers' stacks, which are not preallocated. |

**`limits`**: what a client may do.

| Field              | Default                                                    | Description                                                                                                                  |
|--------------------|------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------|
| `idle_timeout`     | 15 s                                                       | How long a connection may go without sending anything, between requests or during one, before it gets a `408` and is closed.  |
| `handler_timeout`  | 15 s                                                       | How long a handler and its middlewares may run before the client gets a `408` and the handler is canceled. `.max` for no limit. Routes can override it. |
| `max_connections`  | `1024`                                                     | Open connections per event loop.                                                                                             |
| `max_payload_size` | `1048576`                                                  | Largest accepted request body, in bytes. Larger bodies get a `413`. Routes can override it.                                  |

**`handlers`**: how handlers run.

| Field             | Default  | Description                                                                                                                                                       |
|-------------------|----------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `stack_size`      | `262144` | Stack size of each handler task, in bytes. On Linux and macOS it is only committed as it is used.                                                                 |
| `stall_threshold` | 100 ms   | How long a handler may run without waiting through its `io` before a warning names its route (see [Handlers and std.Io](#handlers-and-stdio)). `null` turns it off. |

### Threads and processes

By default, one process serves every request, with one event loop (a thread) per CPU core. Injected
values are shared by all of them, so anything handlers change must be thread-safe. A crash, like a
panic in a handler, stops the whole server.

Set `workers.processes` to isolate crashes: the process that calls `run` then only supervises that
many worker processes, and replaces those that die. In exchange:

* **Each worker process runs your program again, from `main`.** What `main` does before `run` happens
  once in the supervisor and once in every worker, and again in each replacement. Run things like
  database migrations elsewhere.
* **Processes share no memory.** Each has its own copy of the injected values, so counters, caches
  and sessions kept in them differ from one process to another. Keep shared state outside the
  server, in a database for instance.

```zig
.config = .{ .workers = .{ .processes = 4 } }, // the CPU cores are divided among the four
```

## Stopping the server

`Ctrl+C` and, except on Windows, `SIGTERM` stop the server. `Server.run` is `init`, `start` and
`deinit`; call them yourself to be able to stop the server.
`init` takes the same options as `run`. `stop()` can be called from any thread. It returns
immediately; `start()` returns once open connections have been closed.

`server.listeningPort()`, also callable from any thread, returns the port once the server is ready to
accept connections, and `null` until then. With `.listen = .{ .port = 0 }` the system picks a free
port, and this tells you which.

```zig
const std = @import("std");
const azig = @import("azig");

pub fn main(init: std.process.Init) !void {
    const Server = azig.Server(.{});
    var server = Server.init(init.gpa, .{ .routes = &.{.on(.GET, "/", hello, .{})} }, .{});
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, Server.start, .{&server});

    // ...later
    server.stop();
    thread.join();
}

fn hello(response: *azig.Response) void {
    response.body = "Hello";
}
```

## Testing

`azig.testing.Client` sends requests to a router without starting a server or opening a socket.
Routing, middlewares, validation and error responses all work as they do in the server:

```zig
test "users are created" {
    var db: Db = .{};
    var client: azig.testing.Client(.{ .Injected = struct { *Db } }) =
        .init(std.testing.allocator, router, .{ .inject = .{&db} });
    defer client.deinit();

    const created = try client.requestJson(.POST, "/users", NewUser{ .name = "Ana" }, .{});
    try std.testing.expectEqual(.created, created.status);
    try std.testing.expectEqualStrings("Ana", (try created.json(User)).name);

    const missing = try client.request(.GET, "/users/99", .{
        .headers = &.{.{ .name = "Accept", .value = "application/json" }},
    });
    try std.testing.expectEqual(.not_found, missing.status);
}
```

* `Client` takes the same contexts as `azig.Server`. Keep them in a constant to share them:
  `const contexts: azig.Contexts = .{ ... };`.
* A response has `status`, `headers`, `body` and `json(T)`, and stays valid until
  `client.deinit()`. When a request failed, `err` is the error behind it, which tells you what
  caused a 500.
* `request` takes a `.body` for anything other than JSON. Set its `Content-Type` in `.headers`.
* `client.websocket("/rooms/1", .{})` opens a [WebSocket](#websockets), with `send`, `sendJson`, `receive`,
  `receiveJson` and `close`, which returns the handler's error. If the handshake was refused,
  `response.status` is not `.switching_protocols`. The handler runs in another thread: before publishing
  to a [topic](#topics), wait for a message it sends after subscribing.
* Handlers run on `std.testing.io`, one request at a time. Timeouts and jobs don't run, and of the
  config only `limits.max_payload_size` has an effect.

Build requests and responses this way rather than as an `azig.Request{}` or `azig.Response{}`: most
of their methods only work on ones azig has made.

## Examples

[`examples/`](examples) holds complete programs for the topics below. Run one with `zig build run-<name>`:

| Example                                      | Shows                                                      |
|----------------------------------------------|------------------------------------------------------------|
| [`hello`](examples/hello.zig)                | The smallest server                                        |
| [`routing`](examples/routing.zig)            | Router trees, middlewares, path params, route config, content negotiation |
| [`contexts`](examples/contexts.zig)          | Injected values and the request context                    |
| [`validation`](examples/validation.zig)      | Extractors, route middlewares and a typed response         |
| [`forms`](examples/forms.zig)                | Form uploads with `Body(Form)`, and `request.parseForm`    |
| [`offload`](examples/offload.zig)            | `yield`, `offload` and offloaded handlers                  |
| [`cookies`](examples/cookies.zig)            | Setting, reading, signing and clearing cookies             |
| [`jobs`](examples/jobs.zig)                  | Jobs with `.once` and `.per_process` scopes                |
| [`websocket`](examples/websocket.zig)        | Typed and raw WebSocket messages, and a push-only socket   |
| [`rooms`](examples/rooms.zig)                | Chat rooms with topics, and publishing from an HTTP handler |
