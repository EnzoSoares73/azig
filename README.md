# A fast, asynchronous HTTP server in Zig, using the new std.Io interface

This is an implementation of an HTTP/1.1 server in Zig built upon the amazing [libuv](https://github.com/libuv/libuv).

It requires Zig 0.17.1

## Table of Contents

* [Installation](#installation)
* [Examples](#examples)
* [Basic use](#basic-use)
* [Handlers and std.Io](#handlers-and-stdio)
* [Routing](#routing)
* [Configuration](#configuration)
* [Responses and errors](#responses-and-errors)
* [Stopping the server](#stopping-the-server)
* [Global Context](#global-context)
* [Request Context](#request-context)
* [Middlewares](#middlewares)
* [Validation](#validation)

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

## Examples

[`examples/`](examples) holds complete programs for the topics below, built by `zig build` (so
they always compile against the current API). Run one with `zig build run-<name>`:

| Example                                      | Shows                                                      |
|----------------------------------------------|------------------------------------------------------------|
| [`hello`](examples/hello.zig)                | The smallest server                                        |
| [`routing`](examples/routing.zig)            | Router trees, middlewares, path params, route config, content negotiation |
| [`contexts`](examples/contexts.zig)          | Global and request contexts                                |
| [`validation`](examples/validation.zig)      | Typed routes validated with schemas                        |
| [`forms`](examples/forms.zig)                | Typed form uploads and `request.parseForm`                 |
| [`offload`](examples/offload.zig)            | `yield`, `offload` and offloaded handlers                  |

## Basic use

```zig
const std = @import("std");
const azig = @import("azig").Azig(void, void);

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, .{ .handlers = &.{.get("/", onResponse)} }, {});
    defer server.deinit();
    try server.start();
}

fn onResponse(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    try response.addHeader("Content-Type", "text/plain");
    response.body = "Hello, World!";
}
```

`start()` blocks until the server is stopped. The allocator passed to `init` must be thread-safe:

## Handlers and std.Io

Every handler (and middleware) receives a `std.Io`. Use it as you would any other `Io`, for
I/O, sleeping, synchronization and concurrency, with the usual `io.async` / `await`:

```zig
fn getUser(io: std.Io, request: *azig.Request, response: *azig.Response) !void {
    const id = request.query_params.get("id") orelse return error.BadRequest;

    var user = io.async(db.fetchUser, .{ io, id });
    defer _ = user.cancel(io) catch {};
    var orders = io.async(db.fetchOrders, .{ io, id });
    defer _ = orders.cancel(io) catch {};

    response.body = try render(response.arena.allocator(), try user.await(io), try orders.await(io));
}
```

You must:

* **Do all waiting through `io`.** Handlers run on the event loop's thread: code that blocks the
  thread without going through `io` (like a DB call) holds up every request until it returns. This
  includes libraries that keep their own `Io` (for example, one created in `main`): pass them
  the `io` the handler received.
* **Use `io` only inside handlers**, not from other threads.

A handler that runs longer than `stall_threshold` (100 ms by default) without waiting through
`io` is logged as a warning naming its route, for example
`GET /report blocked the event loop for 230ms without waiting through its Io (...)`; see [Offloading](#offloading-blocking-and-cpu-heavy-work) for the fix. The time
counted is one uninterrupted run: a handler that waits on `io` between chunks of work is fine.

### Yielding in long computations

A computation that stays on the loop can let it breathe: `azig.yield(io)` lets the loop handle
pending I/O and the other requests before going on, and returns `error.Canceled` once the
handler has been canceled (for example when its `timeout` expires), which a plain loop never
notices. Calling it every few milliseconds of work is enough:

```zig
fn checksum(io: std.Io, request: *azig.Request, response: *azig.Response) !void {
    var sum: u64 = 0;
    for (request.body.?, 0..) |byte, i| {
        sum +%= byte;
        if (i % 65536 == 0) try azig.yield(io);
    }
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "{d}", .{sum});
}
```

The computation still takes the loop's time, just in turns. For work that should not, see below.

### Offloading blocking and CPU-heavy work

Code that cannot wait through `io` (heavy computation, a C library, a blocking database driver)
can be moved off the event loop to a pool of threads (`offload_threads` per process, the number
of CPU cores by default, started as work arrives). The loop keeps serving other requests
meanwhile. There are two ways to use it.

**A part of a handler:** `azig.offload(io, func, args)` runs `func(args)` on the pool and
returns its result once it is done:

```zig
fn report(io: std.Io, request: *azig.Request, response: *azig.Response) !void {
    const rows = try db.fetchRows(io, request.query_params.get("month")); // waits through io
    const summary = try azig.offload(io, summarize, .{ response.arena.allocator(), rows }); // CPU-heavy
    response.body = summary;
}
```

**A whole handler:** with `.offload = true` in its [route config](#route-config), the handler
runs on the pool. It receives a `std.Io.Threaded` instead of the loop's `io`, so blocking calls
are fine there. Middlewares still run on the loop first.

```zig
.{ .path = "/legacy", .method = .GET, .callback = callsBlockingDriver, .config = .{ .offload = true } },
```

Offloaded code runs in parallel with the loop and with other offloaded code:

* **Anything it shares must be thread-safe**, like the `AppContext` (as with `threads > 1`).
  The request and response are its own until it returns.

## Routing

Routes are declared as a tree of `azig.Router` values. A router has a `path`, `middlewares`, its
`handlers` and nested routers in `routes`; every field is optional. A handler is a `path`
(relative to its router), the `method` it answers and a `callback`. `.get(path, callback)`.

```zig
const std = @import("std");
const azig = @import("azig").Azig(void, void);

const router: azig.Router = .{
    .middlewares = &.{logRequest},
    .handlers = &.{.get("/", home)},
    .routes = &.{.{
        .path = "/api/v1",
        .middlewares = &.{authenticate},
        .handlers = &.{
            .get("/users", listUsers),
            .{ .path = "/users", .method = .POST, .callback = createUser, .middlewares = &.{requireAdmin} },
            .get("/users/me", getMe),
            .get("/users/:id", getUser),
            .get("/users/:id/posts/:post", getPost),
            .get("/users/me/posts/:post", getPost),
        },
    }},
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, router, {});
    defer server.deinit();
    try server.start();
}

fn getPost(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    const user_id = request.path_params.get("id").?;
    const post_id = request.path_params.get("post").?;
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "post {s} of user {s}", .{ post_id, user_id });
}
```

* A router's middlewares run for every route below it, from the root down: in the example,
  `GET /api/v1/users/42` runs `logRequest`, then `authenticate`, then `getUser`, while `GET /`
  only runs `logRequest`, then `home`. A handler's own `middlewares` run last, for that handler
  only: `POST /api/v1/users` also runs `requireAdmin`.
* This includes paths that match no route: their `404` (or `405`) comes after the middlewares of
  the deepest router the path is under. `GET /api/v1/nope` runs `logRequest` and `authenticate`, so
  an unauthenticated client gets the `401` from `authenticate` rather than learning which routes
  exist, while `GET /nope` only runs `logRequest`. A middleware that doesn't call `action.next()`
  stops the chain before the `404`, as usual.
* A root router without `routes`, whose handlers have no path (`.any("", onRequest)`), handles every path.
* The router must be known at compile time.

### Route config

Routers and handlers take an optional `config` (`azig.RouteConfig`). A router's config covers every
route below it; for each field, the value set closest to the handler wins:

```zig
const router: azig.Router = .{ .routes = &.{.{
    .path = "/jobs",
    .config = .{ .status = .accepted },
    .handlers = &.{
        .post("", enqueueJob), // 202
        .{ .path = "/:id", .method = .PUT, .callback = replaceJob, .config = .{ .status = .ok } }, // 200
    },
}} };
```

| Field      | Default | Description                                                                                                             |
|------------|---------|-------------------------------------------------------------------------------------------------------------------------|
| `status`   | `200`   | Status the response starts with, before middlewares and the handler run; they may still change it. Must be 2xx or 3xx. |
| `produces` | none    | Media types the route can send, most preferred first. See [Content negotiation](#content-negotiation).                  |
| `consumes` | none    | Media ranges a request body may have. See [Content negotiation](#content-negotiation).                                  |
| `offload`  | `false` | Runs the handler on the offload pool instead of the event loop. See [Offloading](#offloading-blocking-and-cpu-heavy-work). |
| `max_payload_size` | server's | Largest accepted request body, in bytes, replacing the server's `max_payload_size` (larger or smaller). See [Body size](#body-size). |

### Content negotiation

Content negotiation is how a client and a route agree on the format of what they exchange. The
client says what it sends in `Content-Type` and what it wants back in `Accept`. The route declares
what it handles in its config:

| Config     | Checks the request's | Fails with | The handler finds the result in |
|------------|----------------------|------------|---------------------------------|
| `consumes` | `Content-Type`       | `415`      | `request.content_type`          |
| `produces` | `Accept`             | `406`      | `response.content_type`         |

Both run after the middlewares and right before the handler, `consumes` first. A failed check stops
the request there, so the handler only runs when both sides agree. Like every config field, both
are inherited by the routes below a router, and `&.{}` turns them off for a subtree.

```zig
const router: azig.Router = .{ .routes = &.{.{
    .path = "/api",
    .config = .{ .consumes = &.{"application/json"}, .produces = &.{ "application/json", "text/csv" } },
    .handlers = &.{ .get("/orders", listOrders), .post("/orders", createOrder) },
}} };
```

#### Response types (`produces`)

With `produces`, the request's `Accept` header picks one of the types after the middlewares run
and before the handler does. The handler finds it in `response.content_type`:

```zig
const router: azig.Router = .{
    .config = .{ .produces = &.{ "application/json", "text/html" } },
    .handlers = &.{.get("/report", report)},
};

fn report(_: std.Io, _: *azig.Request, response: *azig.Response) !void {
    response.body = if (std.mem.eql(u8, response.content_type.?, "text/html")) "<h1>Report</h1>" else "{\"report\":1}";
}
```

* Without `Accept`, the first type is chosen. Otherwise each type gets the q-value of the most
  specific range that matches it (`text/html` > `text/*` > `*/*`), and the highest wins; ties
  go to the order in `produces`. Parameters other than `q` are ignored.
* If `Accept` allows none of the types, the response is a `406`. Middlewares run first, so for
  example an unauthenticated client still gets `authenticate`'s `401`.
* `response.content_type` is sent as `Content-Type` when the response has a body, unless the
  handler sets a `Content-Type` header itself. Error responses have no body, so they never claim it.
* With more than one type, `Vary: Accept` is added so caches keep the variants apart.
* Entries must be concrete `type/subtype` values, without wildcards or parameters; this is checked at compile time.

#### Request body types (`consumes`)

With `consumes`, a request body's `Content-Type` must match one of the listed ranges before the
handler runs. The handler finds the body's media type, without parameters, in `request.content_type`:

```zig
const router: azig.Router = .{
    .config = .{ .consumes = &.{ "application/json", "image/*" } },
    .handlers = &.{ .get("/files", listFiles), .post("/files", upload) },
};

fn upload(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    // "application/json" for `Content-Type: application/json; charset=utf-8`, "image/png", ...
    const kind = request.content_type.?;
    ...
}
```

* Ranges can be `type/subtype`, `type/*` or `*/*`, without parameters; this is checked at compile time.
* Requests without a body (or with an empty one) are not checked, so `GET /files` passes.
* A body whose type matches no range gets a `415`. A body without `Content-Type` counts as
  `application/octet-stream`, so it gets a `415` too unless that type is accepted.
* On a `415`, `POST` responses list the accepted ranges in `Accept-Post`, and `PATCH` responses in `Accept-Patch`.
* A malformed `Content-Type`, or several different ones, gets a `400`.
* Like `produces`, the check runs after the middlewares; when both fail, the `415` wins over the `406`.

### Body size

The server's `max_payload_size` (1 MiB by default) applies to every request, unless the route
it matches sets its own in its config. Like every config field, a router's value covers the routes
below it:

```zig
const router: azig.Router = .{
    .handlers = &.{.post("/comments", addComment)}, // 1 MiB
    .routes = &.{.{
        .path = "/uploads",
        .config = .{ .max_payload_size = 100 << 20 }, // 100 MiB
        .handlers = &.{ .post("/videos", addVideo), .post("/avatars", setAvatar) },
    }},
};
```

* A body over the limit gets a `413`. When `Content-Length` declares it, the `413` is sent before
  the body is read.
* Paths that match no route keep the server's limit.
* A request with `Expect: 100-continue` gets a `100 Continue` once its head passes this check,
  so clients such as curl send the body right away, or a `413` without sending it. Any other
  `Expect` value gets a `417`.

## Configuration

`Server.init` takes a `Config` (known at compile time); call `deinit` on the server once `start()` has returned. Every field has a default:

| Field              | Default                                          | Description                                                                                             |
|--------------------|--------------------------------------------------|---------------------------------------------------------------------------------------------------------|
| `port`             | `2500`                                           | Port to listen on.                                                                                      |
| `listen_address`   | `"0.0.0.0"`                                      | IPv4 address to listen on.                                                                              |
| `backlog_size`     | `128`                                            | Maximum number of pending connections.                                                                  |
| `pool_size`        | `1024`                                           | Number of objects (buffers, requests, responses, ...) preallocated per pool. The pools grow as needed.   |
| `timeout`          | `15000`                                          | Milliseconds a connection may stay idle, or a handler may run, before the client gets a `408` (and the handler is canceled). |
| `max_payload_size` | `1048576`                                        | Largest accepted request body, in bytes. Larger bodies get a `413`. Routes can override it.                                     |
| `allowed_methods`  | `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `HEAD`  | Requests with any other method get a `405`.                                                             |
| `task_stack_size`  | `4194304`                                        | Stack size of each handler task, in bytes. On Linux and macOS it is only committed as it is used.       |
| `stall_threshold`  | `100`                                            | Milliseconds a handler may run without waiting through its `io` before a warning names its route (see [Handlers and std.Io](#handlers-and-stdio)). `null` turns it off. |
| `offload_threads`  | CPU cores                                        | Threads per process that run [offloaded](#offloading-blocking-and-cpu-heavy-work) work. They start as work arrives. |

```zig
var server = try azig.Server.init(allocator, .{
    .port = 8080,
    .listen_address = "127.0.0.1",
    .timeout = 5_000,
}, router, {});
```

`start()` returns an error (for example `error.BindFailed` or `error.ListenFailed` when the port is
already in use) if the server cannot be set up.

## Responses and errors

Memory the response needs to outlive the handler, such as a formatted body, can be allocated
from `response.arena`, which is freed once the response has been sent:

```zig
fn onResponse(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    response.body = try std.fmt.allocPrint(response.arena.allocator(), "You asked for {s}", .{request.path});
}
```

Returning an error from a handler or middleware sends an error response. Errors from
`azig.HttpError` map to their status code (`error.NotFound` becomes a `404`, and so on); any
other error becomes a `500`. The body is dropped, but the headers set so far are kept, so headers
a middleware adds before calling `action.next()` (CORS, request IDs, ...) are sent with error
responses too.

```zig
fn onResponse(_: std.Io, request: *azig.Request, _: *azig.Response) !void {
    if (!std.mem.eql(u8, request.path, "/")) return error.NotFound;
}
```

`response.addHeader(name, value)` appends a header, so a name can be sent several times (e.g.
`Set-Cookie`); `response.setHeader(name, value)` replaces every previous value.

On the request side, `request.method`, `request.path`, `request.body`, `request.getHeader(name)`,
`request.getHeaders(name)` (every value of a repeated header) and the query parameters in
`request.query_params` are available. Header names are normalized (`content-type` becomes
`Content-Type`), and lookups only match that canonical form: `getHeader("Content-Type")`.
Form bodies can be read with `request.parseForm` (see [Forms](#forms)).

## Stopping the server

`stop()` can be called from any thread. It returns immediately; `start()` returns once open
connections have been closed

```zig
const std = @import("std");
const azig = @import("azig").Azig(void, void);

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, .{ .handlers = &.{.get("/", onResponse)} }, {});
    defer server.deinit();
    const thread = try std.Thread.spawn(.{}, azig.Server.start, .{&server});

    // ...later
    server.stop();
    thread.join();
}

fn onResponse(_: std.Io, _: *azig.Request, _: *azig.Response) !void {}
```

## Global Context

In case you want to pass data to all the requests, you can use the global AppContext.
Handlers then receive it as their first argument.

```zig
const std = @import("std");
const azig = @import("azig").Azig(AppContext, void);

const AppContext = struct {
    db_connection: u16,
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app_context = AppContext{ .db_connection = 123 };

    var server = try azig.Server.init(allocator, .{}, .{ .handlers = &.{.get("/", onResponse)} }, &app_context);
    defer server.deinit();
    try server.start();
}

fn onResponse(_: *AppContext, _: std.Io, _: *azig.Request, _: *azig.Response) !void {}
```

## Request Context

For data that is only meant to be accessed by a single request, use the RequestContext. The data
here will be set by middleware.

```zig
const std = @import("std");
const azig = @import("azig").Azig(AppContext, RequestContext);

const AppContext = struct {
    db_connection: u16,
};

const RequestContext = struct {
    user: []const u8,
};

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app_context = AppContext{ .db_connection = 123 };

    var server = try azig.Server.init(allocator, .{}, .{
        .middlewares = &.{authenticate},
        .handlers = &.{.get("/", onResponse)},
    }, &app_context);
    defer server.deinit();
    try server.start();
}

fn authenticate(_: *AppContext, _: std.Io, request: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    request.context = .{ .user = request.getHeader("X-User") orelse return error.Unauthorized };
    try action.next();
}

fn onResponse(_: *AppContext, _: std.Io, request: *azig.Request, response: *azig.Response) !void {
    response.body = request.context.user;
}
```

## Middlewares

Middlewares are set on a [`Router`](#routing), and apply to every route below it:

```zig
const std = @import("std");
const azig = @import("azig").Azig(void, void);

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{ .thread_safe = true }).init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var server = try azig.Server.init(allocator, .{}, .{
        .middlewares = &.{ middleware1, middleware2 },
        .handlers = &.{.get("/", onResponse)},
    }, {});
    defer server.deinit();
    try server.start();
}

fn onResponse(_: std.Io, request: *azig.Request, _: *azig.Response) !void {
    request.printSelf();
}

fn middleware1(_: std.Io, _: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    std.debug.print("Mid 1 start\n", .{});
    try action.next();
    std.debug.print("Mid 1 end\n", .{});
}

fn middleware2(_: std.Io, _: *azig.Request, _: *azig.Response, action: azig.Action) !void {
    std.debug.print("Mid 2 start\n", .{});
    try action.next();
    std.debug.print("Mid 2 end\n", .{});
}
```

The `action.next()` call runs the next middleware, or the route's handler when there are none
left. Middlewares of nested routers come after their parents' ones. A middleware that doesn't call it stops the chain, and the response it set
is sent as is.

## Validation

A typed route checks its path params, query params and JSON body against
[schema-validator](https://github.com/EnzoSoares73/schema-validator) schemas, and hands its
middlewares and handler a request whose `path_params`, `query_params` and `body` have the
schemas' types. azig re-exports the library, so there is nothing else to install:

```zig
const std = @import("std");
const azig = @import("azig").Azig(void, void);
const sv = @import("azig").schema_validator;

const Rename = azig.Route(.{
    .path_params = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{}),
    .query_params = sv.Schema(.{ .notify = sv.Boolean(.{ .required = false }) }, .{}),
    .body = sv.Schema(.{ .name = sv.String(.{ .min = 1, .max = 50 }) }, .{}),
});

const router: azig.Router = .{
    .middlewares = &.{authenticate},
    .handlers = &.{
        Rename.handler(.{
            .path = "/users/:id",
            .method = .PUT,
            .callback = renameUser,
            .middlewares = &.{ownAccountOnly},
        }),
        // Or, without middlewares or config: Rename.put("/users/:id", renameUser)
    },
};

fn ownAccountOnly(_: std.Io, request: *Rename.Request, _: *Rename.Response, action: Rename.Action) !void {
    if (request.path_params.id != currentUser(request)) return error.Forbidden;
    try action.next();
}

fn renameUser(_: std.Io, request: *Rename.Request, response: *Rename.Response) !void {
    const id: u32 = request.path_params.id;
    const notify: ?bool = request.query_params.notify;
    const name: []const u8 = request.body.name;
    ...
}
```

* Parts without a schema keep their raw types: `query_params` is then a `*const Fields` and
  `path_params` a `*const Params` (both with `get`), `body` a `?[]const u8`.
* `request.context` points to the context the router middlewares see. `headers`, `getHeader`,
  `getHeaders`, `method`, `path` and `version` work as on `azig.Request`.
* Values the schemas do not declare, such as extra query params, are not reachable: a part
  with a schema is only ever its validated value.
* The input is validated after the routers' middlewares and before the route's own. When it is
  invalid, none of them run and the response is a `400` (`422` when the body is not JSON) listing
  every issue:

  ```json
  {"errors":[{"location":"path_params","path":"id","message":"must be at least 1"}]}
  ```

### Typed responses

A typed route's middlewares and handler always take a `*Route.Response`. Without a `response`
schema it is `azig.Response`; with one, its `body` has the schema's type and is sent as JSON:

```zig
const GetUser = azig.Route(.{
    .path_params = sv.Schema(.{ .id = sv.Number(u32, .{ .min = 1 }) }, .{}),
    .response = sv.Schema(.{
        .id = sv.Number(u32, .{}),
        .name = sv.String(.{}),
        .nickname = sv.String(.{ .required = false }),
    }, .{}),
});

fn getUser(_: std.Io, request: *GetUser.Request, response: *GetUser.Response) !void {
    response.body = .{ .id = request.path_params.id, .name = "Ana" };
}
```

* `body` is the only body the route can send. `status_code`, `addHeader`, `setHeader`, `headers`
  and `arena` work as on `azig.Response`.
* The body is sent once the route's middlewares and handler return, so a middleware that ends the
  chain can set it too. Returning an error sends the error response instead, without a body.
* A body the schema requires but that is never set is a `500`, and a warning is logged. When the
  schema is not `required`, or is `nullable`, leaving it `null` sends no body (e.g. with a `204`).
* The route's `produces` defaults to `application/json`, so a request whose `Accept` rules
  JSON out gets a `406`. Setting `produces` to anything other than JSON does not compile; an
  empty list turns negotiation off.
* Fields that are `null` are sent as `null`.
* Debug builds also check the body against the schema's constraints (`min`, `max`, `regex`, ...).
  A body that breaks them is a `500`, and each issue is logged. Other builds only rely on its type.

See [schema-validator](https://github.com/EnzoSoares73/schema-validator) for every validator and
its options.

### Forms

A typed route's `body` can be an `azig.Form` instead of a JSON schema. Text fields use
schema-validator validators, and files use `azig.FormFile` (one file) or `azig.FormFiles` (several):

```zig
const AddPhoto = azig.Route(.{
    .body = azig.Form(.{
        .title = sv.String(.{ .min = 1, .max = 100 }),
        .tags = sv.Array(sv.String(.{}), .{ .required = false }),
        .photo = azig.FormFile(.{ .max_size = 5 << 20, .types = &.{ "image/png", "image/jpeg" } }),
        .extras = azig.FormFiles(.{ .required = false, .max_count = 5 }),
    }, .{}),
});

fn addPhoto(_: std.Io, request: *AddPhoto.Request, response: *AddPhoto.Response) !void {
    const title: []const u8 = request.body.title;
    const photo: azig.File = request.body.photo; // .filename, .content_type, .data
    for (request.body.extras orelse &.{}) |file| { ... }
}
```

* The body can be `multipart/form-data`, or `application/x-www-form-urlencoded` when the form has no
  files. The route's `consumes` defaults to those types; setting it to anything else does not compile.
* A repeated name is a list of values, as in query params: use `sv.Array` for text fields and
  `FormFiles` for files. Parts the form does not declare are ignored.
* `FormFile` and `FormFiles` take `required`, `max_size` (bytes per file) and `types` (media ranges such
  as `image/*`); `FormFiles` also takes `max_count`. The form itself takes `required`, `max_parts`
  (128) and `max_part_header_size` (8 KiB).
* An invalid form is a `400` listing every issue, as for JSON. A text field sent as a file is
  `must not be a file`, and the reverse is `must be a file`. A body that is not valid multipart or
  urlencoded is a `422`, and a form beyond `max_parts` or `max_part_header_size` is a `413`.
* A file input left empty (an empty `filename` and no data, as browsers send it) counts as no file.
* `filename` and `content_type` come from the client: `types` checks the declared type, not the
  data, and `filename` must never be used as a path as is.
* Values point into the request body, so they are valid until the response is sent.
* The whole body is read before validation, so an upload route usually needs a larger
  [`max_payload_size`](#body-size) than the server's.

Plain handlers can read a form with `request.parseForm`:

```zig
fn search(_: std.Io, request: *azig.Request, response: *azig.Response) !void {
    const form = try request.parseForm(response.arena.allocator(), .{});
    const q = form.fields.get("q") orelse return error.BadRequest;
    const attachment: ?azig.File = form.file("attachment");
    ...
}
```

It returns an `azig.FormData`, with the text fields in `fields` (like `query_params`) and the files
in `file(name)`, `files(name)` and `file_list`. It fails with `415` when the body is not a form,
`400` when it is malformed and `413` beyond its limits (`azig.FormOptions`). Without a body, the
form is empty.
