const std = @import("std");
const next_mod = @import("next.zig");
const failure = @import("../http/failure.zig");
const Formatter = failure.Formatter;
const Next = next_mod.Next;
const inject = @import("inject.zig");
const util = @import("../util.zig");
const comptimeJoin = util.comptimeJoin;
const http_response = @import("../http/response.zig");
const Response = http_response.Response;
const negotiation = @import("../http/negotiation.zig");
const Field = @import("../http/fields.zig").Field;

/// Maximum number of `:param` segments a single route may capture.
pub const max_params = 8;

/// Path parameters captured by `match`. Values are slices into the matched path.
pub const Params = struct {
    fields: [max_params]Field = undefined,
    len: usize = 0,

    pub fn items(self: *const Params) []const Field {
        return self.fields[0..self.len];
    }
};

/// The route settings of a router or handler, inherited and overridden down the tree.
pub const RouteConfig = struct {
    status: ?std.http.Status = null,
    produces: ?[]const []const u8 = null,
    consumes: ?[]const []const u8 = null,
    offload: ?bool = null,
    max_payload_size: ?u64 = null,
    handler_timeout: ?std.Io.Duration = null,
    on_error: ?Formatter = null,

    fn of(comptime x: anytype) RouteConfig {
        var out: RouteConfig = .{};
        for (@typeInfo(RouteConfig).@"struct".field_names) |name| @field(out, name) = @field(x, name);
        return out;
    }

    pub fn merge(self: RouteConfig, over: RouteConfig) RouteConfig {
        var out = self;
        inline for (@typeInfo(RouteConfig).@"struct".field_names) |name| {
            if (@field(over, name)) |v| @field(out, name) = v;
        }
        return out;
    }
};

pub const ResolvedRouteConfig = struct {
    status: std.http.Status = .ok,
    /// Empty when there is nothing to negotiate.
    produces: []const []const u8 = &.{},
    /// Empty when request bodies are not checked.
    consumes: []const []const u8 = &.{},
    /// `consumes` joined with ", ", for `Accept-Post` / `Accept-Patch` on a 415.
    consumes_header: []const u8 = "",
    offload: bool = false,
    /// Null when the server's `max_payload_size` applies.
    max_payload_size: ?u64 = null,
    /// Milliseconds. Null when the server's `handler_timeout` applies.
    handler_timeout: ?u64 = null,
    on_error: Formatter = failure.problemJson,

    pub const default: ResolvedRouteConfig = .{};

    fn resolve(comptime o: RouteConfig, comptime route: []const u8) ResolvedRouteConfig {
        const status: std.http.Status = o.status orelse .ok;
        const code = @backingInt(status);
        if (code < 200 or code >= 400)
            @compileError(std.fmt.comptimePrint("route {s}: default status {d} is not a 2xx or 3xx", .{ route, code }));
        const produces = o.produces orelse &.{};
        for (produces) |media_type| {
            if (!negotiation.isConcreteMediaType(media_type))
                @compileError("route " ++ route ++ ": \"" ++ media_type ++ "\" in produces is not a type/subtype without wildcards or parameters");
        }
        checkDuplicates(produces, route, "produces");
        const consumes = o.consumes orelse &.{};
        for (consumes) |range| {
            if (!negotiation.isMediaRange(range))
                @compileError("route " ++ route ++ ": \"" ++ range ++ "\" in consumes is not a type/subtype, type/* or */* without parameters");
        }
        checkDuplicates(consumes, route, "consumes");
        if (o.handler_timeout) |timeout| {
            if (timeout.nanoseconds <= 0) @compileError("route " ++ route ++ ": handler_timeout must be positive; use .max for no limit");
        }
        return .{
            .status = status,
            .produces = produces,
            .consumes = consumes,
            .consumes_header = comptimeJoin(consumes, ", "),
            .offload = o.offload orelse false,
            .max_payload_size = o.max_payload_size,
            .handler_timeout = if (o.handler_timeout) |timeout| util.milliseconds(timeout) else null,
            .on_error = o.on_error orelse failure.problemJson,
        };
    }

    fn checkDuplicates(comptime list: []const []const u8, comptime route: []const u8, comptime field: []const u8) void {
        for (list, 0..) |item, i| {
            for (list[0..i]) |prev| {
                if (std.ascii.eqlIgnoreCase(prev, item))
                    @compileError("route " ++ route ++ ": \"" ++ item ++ "\" appears twice in " ++ field);
            }
        }
    }
};

const MiddlewareFn = Next.Fn;
const EndpointFn = Next.Fn;

/// A comptime tree of routes. Their handlers are only compiled by the server, which knows the
/// context types they take.
pub const Router = struct {
    path: []const u8 = "",
    /// Run for every route below this router, before the route's own middlewares. The parameters
    /// of each are validated just before it runs.
    middlewares: Middlewares = .{},
    routes: []const Route = &.{},
    /// Nested routers, under this one's path.
    routers: []const Router = &.{},

    /// The status a response starts with, before middlewares and the handler run. Defaults to 200.
    status: ?std.http.Status = null,
    /// Media types the handlers can send ("application/json"), most preferred first.
    produces: ?[]const []const u8 = null,
    /// Media ranges a request body may have ("application/json", "image/*", "*/*"). A body
    /// outside them, or without `Content-Type`, gets a 415; requests without a body pass.
    consumes: ?[]const []const u8 = null,
    /// Runs the handlers on the offload pool's threads instead of the event loop. Defaults to false.
    offload: ?bool = null,
    /// Largest accepted request body, in bytes, replacing `Config.limits.max_payload_size`.
    max_payload_size: ?u64 = null,
    /// How long the handler and its middlewares may run before the client gets a 408, replacing
    /// `Config.limits.handler_timeout`; `.max` for no limit.
    handler_timeout: ?std.Io.Duration = null,
    /// Turns the errors requests end with into responses: `fn (azig.Failure, ?*const azig.Request,
    /// *azig.Response) !void`. Defaults to `azig.problemJson`. The root's also answers errors found
    /// before routing, like malformed requests.
    on_error: ?Formatter = null,

    /// `.of(.{ authenticate, logRequest })`
    pub const Middlewares = struct {
        /// A tuple type: the functions live in its comptime fields.
        fns: type = @TypeOf(.{}),

        pub fn of(comptime fns: anytype) Middlewares {
            const info = @typeInfo(@TypeOf(fns));
            if (info != .@"struct" or !info.@"struct".is_tuple)
                @compileError("Middlewares.of takes a tuple of functions: .of(.{ a, b }), got " ++ @typeName(@TypeOf(fns)));
            return .{ .fns = @TypeOf(fns) };
        }

        pub fn tuple(comptime self: Middlewares) self.fns {
            return .{};
        }
    };

    /// A route's method: `std.http.Method`'s, or `ANY` for every method.
    pub const Method = blk: {
        const names = @typeInfo(std.http.Method).@"enum".field_names ++ &[_][:0]const u8{"ANY"};
        break :blk @Enum(u8, .exhaustive, names, &std.simd.iota(u8, names.len));
    };

    /// `.on(.GET, "/users/:id", getUser, .{})`, or with options: `.on(.POST, "/users", createUser, .{ .status = .created })`.
    pub const Route = struct {
        /// Relative to the router's path; "" is the router's path itself. Segments starting
        /// with ':' are params: "/users/:id".
        path: []const u8,
        /// `null` answers every method.
        method: ?std.http.Method,
        /// A tuple type holding the handler function, like `Middlewares.fns`.
        func: type,
        middlewares: Middlewares,
        config: RouteConfig,

        /// The route settings override the routers' for this route only; see `Router`.
        pub const Options = struct {
            /// Run after the routers' middlewares, before the handler's parameters are validated.
            middlewares: Middlewares = .{},
            status: ?std.http.Status = null,
            produces: ?[]const []const u8 = null,
            consumes: ?[]const []const u8 = null,
            offload: ?bool = null,
            max_payload_size: ?u64 = null,
            handler_timeout: ?std.Io.Duration = null,
            on_error: ?Formatter = null,
        };

        pub fn on(comptime method: Method, comptime path: []const u8, comptime f: anytype, comptime opts: Options) Route {
            return .{
                .path = path,
                .method = if (method == .ANY) null else @field(std.http.Method, @tagName(method)),
                .func = @TypeOf(.{f}),
                .middlewares = opts.middlewares,
                .config = .of(opts),
            };
        }

        fn function(comptime self: Route) @FieldType(self.func, "0") {
            const t: self.func = .{};
            return t[0];
        }
    };
};

/// "GET /users/:id", naming a handler in compile errors.
fn whereOf(comptime method: ?std.http.Method, comptime path: []const u8) []const u8 {
    return (if (method) |m| @tagName(m) else "ANY") ++ " " ++ path;
}

/// The middlewares of `m`, with their parameters filled; for misses, only those that don't
/// need a route.
fn compileMiddlewares(comptime Injector: type, comptime m: Router.Middlewares, comptime for_miss: bool) []const MiddlewareFn {
    comptime {
        const fns = m.tuple();
        var out: []const MiddlewareFn = &.{};
        for (0..fns.len) |i| {
            if (for_miss and inject.needsRoute(fns[i])) continue;
            out = out ++ &[_]MiddlewareFn{Injector.middleware(fns[i])};
        }
        return out;
    }
}

/// A resolved route: its handler plus every middleware from the root down to it, in order.
pub const Entry = struct {
    method: ?std.http.Method,
    /// Runs after `middlewares`: the route's own middlewares, then the handler.
    endpoint: EndpointFn,
    middlewares: []const MiddlewareFn,
    allow: []const u8,
    /// The config of every router from the root down, then the handler's, merged.
    config: ResolvedRouteConfig = .{},
};

pub const MatchError = error{
    NotFound,
    MethodNotAllowed,
};

pub const Miss = struct {
    /// Middlewares of the deepest router whose path the request is under
    middlewares: []const MiddlewareFn,
    /// The value of the `Allow` header ("GET, HEAD, POST") when the path exists, "" otherwise.
    allow: []const u8,
    /// The deepest router's, like `middlewares`.
    on_error: Formatter,
};

/// `method` is null for methods `std.http.Method` does not know; only handlers with a
/// `null` method answer those.
pub const MatchFn = *const fn (method: ?std.http.Method, path: []const u8, params: *Params) MatchError!*const Entry;

pub const RouteInfo = struct {
    /// `null` for handlers that answer every method.
    method: ?std.http.Method,
    /// Full path from the root: "/api/v1/users/:id". "*" for a root that handles every path.
    path: []const u8,
};

/// Runtime handle to a compiled router, independent of the comptime tree it came from.
pub const Table = struct {
    match: MatchFn,
    /// Called once `match` failed for `path`.
    miss: *const fn (path: []const u8) Miss,
    /// Every handler, in declaration order.
    list: []const RouteInfo,
    /// The root router's, for errors found before routing.
    on_error: Formatter = failure.problemJson,
    /// Whether some route sets `max_payload_size`; when none does, the server skips
    /// matching before it reads the body.
    has_payload_limits: bool = false,

    /// The route's `max_payload_size`, or `default`. Matches into its own params: the server calls
    /// it before the body is in, when the request may still move.
    pub fn payloadLimit(self: Table, request: *const http_request.Request, default: u64) u64 {
        if (!self.has_payload_limits) return default;
        var params: Params = .{};
        const entry = self.match(request.method, request.path, &params) catch return default;
        return entry.config.max_payload_size orelse default;
    }
};

pub fn failWith(err: MatchError) EndpointFn {
    return switch (err) {
        error.NotFound => failEndpoint(error.NotFound),
        error.MethodNotAllowed => failEndpoint(error.MethodNotAllowed),
    };
}

fn failEndpoint(comptime err: MatchError) EndpointFn {
    return struct {
        fn f(_: Next) anyerror!void {
            return err;
        }
    }.f;
}

/// Compiles the router tree into a segment radix tree at comptime.
///
/// Matching never backtracks: at each segment a static child wins over a `:param` child.
/// So that this never causes a false 404, any static segment that sits beside a `:param`
/// must provide every route the param branch provides below it; otherwise compilation fails.
///
/// A root router without `routers` whose routes all have an empty path handles every path.
pub fn Compiled(comptime Injected: type, comptime RequestContext: type, comptime root: Router) type {
    return struct {
        const nodes: []const CNode = build(inject.Injector(Injected, RequestContext), root);
        const catch_all = isCatchAll(root);

        pub const list: []const RouteInfo = listRoutes(root);

        pub const table: Table = .{ .match = match, .miss = miss, .list = list, .has_payload_limits = has_payload_limits, .on_error = root.on_error orelse failure.problemJson };

        const has_payload_limits = blk: {
            for (nodes) |n| {
                for (n.entries) |e| {
                    if (e.config.max_payload_size != null) break :blk true;
                }
            }
            break :blk false;
        };

        pub fn match(method: ?std.http.Method, path: []const u8, params: *Params) MatchError!*const Entry {
            const n, _ = walk(path, params);
            return pick(n orelse {
                params.len = 0;
                return error.NotFound;
            }, method);
        }

        pub fn miss(path: []const u8) Miss {
            var params: Params = .{};
            const n, const mount_at = walk(path, &params);
            return .{ .middlewares = mount_at.mount.?, .allow = if (n) |found| found.allow else "", .on_error = mount_at.on_error.? };
        }

        /// The node `path` leads to, if it has handlers, and the deepest node routers are mounted on.
        fn walk(path: []const u8, params: *Params) struct { ?*const CNode, *const CNode } {
            params.len = 0;
            var mount_at = &nodes[0];
            if (comptime catch_all) return .{ &nodes[0], mount_at };
            var cur: u16 = 0;
            var it = std.mem.tokenizeScalar(u8, path, '/');
            while (it.next()) |seg| {
                const n = &nodes[cur];
                if (n.static.get(seg)) |next| {
                    cur = next;
                } else if (n.param) |p| {
                    // Cannot overflow: param depth is checked against max_params at comptime.
                    params.fields[params.len] = .{ .name = p.name, .value = seg };
                    params.len += 1;
                    cur = p.child;
                } else return .{ null, mount_at };
                if (nodes[cur].mount != null) mount_at = &nodes[cur];
            }
            const n = &nodes[cur];
            return .{ if (n.entries.len == 0) null else n, mount_at };
        }
    };
}

fn listRoutes(comptime root: Router) []const RouteInfo {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out = collectRoutes(root, "");
        if (isCatchAll(root)) {
            var all: [out.len]RouteInfo = undefined;
            for (out, 0..) |r, i| all[i] = .{ .method = r.method, .path = "*" };
            out = &all;
        }
        const final = out[0..out.len].*;
        return &final;
    }
}

fn collectRoutes(comptime router: Router, comptime prefix: []const u8) []const RouteInfo {
    const base = normalize(prefix ++ "/" ++ router.path);
    var out: []const RouteInfo = &.{};
    for (router.routes) |h| {
        out = out ++ &[_]RouteInfo{.{ .method = h.method, .path = normalize(base ++ "/" ++ h.path) }};
    }
    for (router.routers) |r| out = out ++ collectRoutes(r, base);
    return out;
}

fn isCatchAll(comptime root: Router) bool {
    if (root.routers.len != 0 or root.routes.len == 0 or root.path.len != 0) return false;
    for (root.routes) |h| {
        if (h.path.len != 0) return false;
    }
    return true;
}

fn pick(n: *const CNode, method: ?std.http.Method) MatchError!*const Entry {
    for (n.entries) |*e| {
        const m = e.method orelse return e;
        if (method == m) return e;
    }
    // HEAD is answered by the GET handler; the server drops the body.
    if (method == .HEAD) for (n.entries) |*e| {
        if (e.method == .GET) return e;
    };
    return error.MethodNotAllowed;
}

/// "GET, HEAD, POST": the methods of `entries`, plus HEAD when GET answers it. Every
/// method when one handler answers them all.
fn allowHeader(comptime entries: []const Entry) []const u8 {
    var has_get = false;
    var has_head = false;
    for (entries) |e| {
        const m = e.method orelse return comptimeJoin(@typeInfo(std.http.Method).@"enum".field_names, ", ");
        if (m == .GET) has_get = true;
        if (m == .HEAD) has_head = true;
    }
    var methods: []const []const u8 = &.{};
    for (std.meta.tags(std.http.Method)) |m| {
        var listed = m == .HEAD and has_get and !has_head;
        for (entries) |e| {
            if (e.method.? == m) listed = true;
        }
        if (listed) methods = methods ++ &[_][]const u8{@tagName(m)};
    }
    return comptimeJoin(methods, ", ");
}

const CNode = struct {
    static: std.StaticStringMap(u16),
    param: ?struct { name: []const u8, child: u16 },
    /// One per method, or a single one with a `null` method.
    entries: []const Entry,
    allow: []const u8,
    /// Middlewares (from the root down) that every router mounted on this node shares, if any.
    mount: ?[]const MiddlewareFn,
    /// Set with `mount`: the formatter of the routers mounted here.
    on_error: ?Formatter,
};

const max_nodes = 512;
const max_children = 32;
const max_methods = @typeInfo(std.http.Method).@"enum".field_names.len;

const BuildNode = struct {
    keys: [max_children][]const u8 = undefined,
    vals: [max_children]u16 = undefined,
    len: usize = 0,
    param_name: ?[]const u8 = null,
    param_child: u16 = 0,
    entries: [max_methods]Entry = undefined,
    entries_len: usize = 0,
    mount: ?[]const MiddlewareFn = null,
    on_error: ?Formatter = null,
    /// Route that created this node, for error messages.
    path: []const u8 = "/",
    /// Number of params captured on the way to this node.
    depth: usize = 0,

    fn handlers(self: *const BuildNode) []const Entry {
        return self.entries[0..self.entries_len];
    }

    /// Whether a request with `method` reaches a handler here (not a 405).
    fn answers(self: *const BuildNode, method: ?std.http.Method) bool {
        for (self.handlers()) |e| {
            const m = e.method orelse return true;
            if (method == m) return true;
        }
        return false;
    }

    fn find(self: *const BuildNode, seg: []const u8) ?u16 {
        for (self.keys[0..self.len], self.vals[0..self.len]) |k, v| {
            if (std.mem.eql(u8, k, seg)) return v;
        }
        return null;
    }
};

fn build(comptime Injector: type, comptime root: Router) []const CNode {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var builder: Builder = .{ .Injector = Injector };
        // The root's middlewares cover every path, even outside a root `path`.
        builder.nodes[0] = .{ .mount = compileMiddlewares(Injector, root.middlewares, true), .on_error = root.on_error orelse failure.problemJson };
        builder.addRouter(0, root, .{});
        const nodes = builder.nodes[0..builder.count];
        checkShadowing(nodes, 0);

        var out: [nodes.len]CNode = undefined;
        for (nodes, 0..) |*b, i| {
            var kvs: [b.len]struct { []const u8, u16 } = undefined;
            for (0..b.len) |j| kvs[j] = .{ b.keys[j], b.vals[j] };
            var entries = b.entries[0..b.entries_len].*;
            const allow = allowHeader(&entries);
            for (&entries) |*e| e.allow = allow;
            const final_entries = entries; // const copy, so the pointer may escape to runtime
            out[i] = .{
                .static = .initComptime(kvs),
                .param = if (b.param_name) |name| .{ .name = name, .child = b.param_child } else null,
                .entries = &final_entries,
                .allow = allow,
                .mount = b.mount,
                .on_error = b.on_error,
            };
        }
        const final = out; // const copy, so the pointer may escape to runtime
        return &final;
    }
}

/// What a router passes down to its routes and nested routers.
const Scope = struct {
    middlewares: []const MiddlewareFn = &.{},
    /// Those of `middlewares` that also run when no route matches.
    miss_middlewares: []const MiddlewareFn = &.{},
    /// Where `middlewares` come from, to check their params.
    sources: []const Router.Middlewares = &.{},
    config: RouteConfig = .{},

    fn enter(comptime outer: Scope, comptime Injector: type, comptime router: Router) Scope {
        return .{
            .middlewares = outer.middlewares ++ compileMiddlewares(Injector, router.middlewares, false),
            .miss_middlewares = outer.miss_middlewares ++ compileMiddlewares(Injector, router.middlewares, true),
            .sources = outer.sources ++ &[_]Router.Middlewares{router.middlewares},
            .config = outer.config.merge(.of(router)),
        };
    }

    fn onError(comptime scope: Scope) Formatter {
        return scope.config.on_error orelse failure.problemJson;
    }
};

/// The tree being built. Nodes refer to each other by index.
const Builder = struct {
    Injector: type,
    nodes: [max_nodes]BuildNode = undefined,
    /// Starts with the root.
    count: u16 = 1,

    /// Adds `router` and everything below it under the node `parent`.
    fn addRouter(comptime b: *Builder, comptime parent: u16, comptime router: Router, comptime outer: Scope) void {
        const at = b.descend(parent, router.path);
        const scope = outer.enter(b.Injector, router);
        mount(&b.nodes[at], scope.miss_middlewares, scope.onError(), outer.onError());

        for (router.routes) |route| b.addRoute(at, route, scope);

        for (router.routers, 0..) |r, i| {
            // Routers without a path only group routes; any number of them may sit side by side.
            for (router.routers[0..i]) |prev| {
                if (r.path.len != 0 and prev.path.len != 0 and std.mem.eql(u8, normalize(prev.path), normalize(r.path)))
                    @compileError("routers with the same path under " ++ b.nodes[at].path ++ ": \"" ++
                        prev.path ++ "\" and \"" ++ r.path ++ "\"; merge them into one");
            }
            b.addRouter(at, r, scope);
        }
    }

    fn addRoute(comptime b: *Builder, comptime parent: u16, comptime route: Router.Route, comptime scope: Scope) void {
        const n = &b.nodes[b.descend(parent, route.path)];
        for (n.handlers()) |e| {
            if (e.method == null or route.method == null)
                @compileError("route " ++ n.path ++ " has a handler for any method and another one; keep only one");
            if (e.method == route.method)
                @compileError("duplicate route: " ++ @tagName(route.method.?) ++ " " ++ n.path);
        }
        checkPathParams(route, scope.sources, n.path);
        const where = whereOf(route.method, n.path);
        const own = inject.configFor(route.function(), route.middlewares.tuple(), route.config, where);
        n.entries[n.entries_len] = .{
            .method = route.method,
            .endpoint = b.Injector.endpoint(route.function(), route.middlewares.tuple(), where),
            .middlewares = scope.middlewares,
            .allow = &.{},
            .config = .resolve(scope.config.merge(own), n.path),
        };
        n.entries_len += 1;
    }

    /// The node `path` leads to from `at`, created as needed.
    fn descend(comptime b: *Builder, comptime at: u16, comptime path: []const u8) u16 {
        var cur = at;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |seg| cur = b.childOf(cur, seg);
        return cur;
    }

    fn childOf(comptime b: *Builder, comptime at: u16, comptime seg: []const u8) u16 {
        const n = &b.nodes[at];
        const sep = if (std.mem.eql(u8, n.path, "/")) "" else "/";
        if (seg[0] == ':') {
            const name = seg[1..];
            if (name.len == 0) @compileError("empty param name under " ++ n.path);
            var ancestors = std.mem.tokenizeScalar(u8, n.path, '/');
            while (ancestors.next()) |prev| {
                if (prev[0] == ':' and std.mem.eql(u8, prev[1..], name))
                    @compileError("param :" ++ name ++ " appears twice in route " ++ n.path ++ sep ++ seg);
            }
            if (n.param_name) |existing| {
                if (!std.mem.eql(u8, existing, name))
                    @compileError("conflicting params under " ++ n.path ++ ": :" ++ existing ++ " vs :" ++ name);
                return n.param_child;
            }
            if (n.depth + 1 > max_params) @compileError("too many params in route " ++ n.path ++ sep ++ seg);
            const id = b.newNode(n.path ++ sep ++ seg, n.depth + 1);
            n.param_name = name;
            n.param_child = id;
            return id;
        }
        if (n.find(seg)) |v| return v;
        if (n.len == max_children) @compileError("too many static children under " ++ n.path);
        const id = b.newNode(n.path ++ sep ++ seg, n.depth);
        n.keys[n.len] = seg;
        n.vals[n.len] = id;
        n.len += 1;
        return id;
    }

    fn newNode(comptime b: *Builder, comptime path: []const u8, comptime depth: usize) u16 {
        if (b.count == max_nodes) @compileError("too many route nodes; raise max_nodes in router.zig");
        b.nodes[b.count] = .{ .path = path, .depth = depth };
        b.count += 1;
        return b.count - 1;
    }
};

/// Every `Path` of a route must find its params in the route's path, or each request would fail.
fn checkPathParams(comptime h: Router.Route, comptime sources: []const Router.Middlewares, comptime path: []const u8) void {
    const where = whereOf(h.method, path);
    if (inject.missingPathParam(h.function(), path)) |name|
        @compileError(where ++ ": the handler's Path needs a param :" ++ name ++ ", which the route does not have");
    for (sources ++ &[_]Router.Middlewares{h.middlewares}) |m| {
        const fns = m.tuple();
        for (0..fns.len) |i| {
            if (inject.missingPathParam(fns[i], path)) |name|
                @compileError(where ++ ": a middleware's Path needs a param :" ++ name ++ ", which the route does not have");
        }
    }
}

/// When several routers cover the same node, misses there run only the middlewares
/// they all share, and use their formatter only when they agree on it.
fn mount(comptime n: *BuildNode, comptime mws: []const MiddlewareFn, comptime on_error: Formatter, comptime inherited_on_error: Formatter) void {
    const existing = n.mount orelse {
        n.mount = mws;
        n.on_error = on_error;
        return;
    };
    if (n.on_error.? != on_error) n.on_error = inherited_on_error;
    var shared: usize = 0;
    while (shared < existing.len and shared < mws.len and existing[shared] == mws[shared]) shared += 1;
    n.mount = existing[0..shared];
}

/// "/a//b/" -> "/a/b", "" -> "/".
fn normalize(comptime path: []const u8) []const u8 {
    var out: []const u8 = "";
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| out = out ++ "/" ++ seg;
    return if (out.len == 0) "/" else out;
}

/// Rejects trees where "static beats param" would make a param route unreachable.
fn checkShadowing(comptime nodes: []const BuildNode, comptime at: u16) void {
    const n = &nodes[at];
    for (n.vals[0..n.len]) |v| checkShadowing(nodes, v);
    if (n.param_name != null) {
        for (n.vals[0..n.len]) |v| covers(nodes, v, n.param_child);
        checkShadowing(nodes, n.param_child);
    }
}

/// Every path that reaches an entry through `p` must also reach one through `s`.
fn covers(comptime nodes: []const BuildNode, comptime s: u16, comptime p: u16) void {
    const sn = &nodes[s];
    const pn = &nodes[p];
    const msg = "route " ++ sn.path ++ " shadows " ++ pn.path ++ " (no backtracking): ";
    for (pn.handlers()) |e| {
        if (!sn.answers(e.method))
            @compileError(msg ++ "add a " ++ (if (e.method) |m| @tagName(m) else "any-method") ++
                " handler at " ++ sn.path);
    }
    for (pn.keys[0..pn.len], pn.vals[0..pn.len]) |k, v| {
        const sv = sn.find(k) orelse @compileError(msg ++ "add " ++ sn.path ++ "/" ++ k);
        covers(nodes, sv, v);
    }
    if (pn.param_name) |name| {
        if (sn.param_name == null) @compileError(msg ++ "add " ++ sn.path ++ "/:" ++ name);
        covers(nodes, sn.param_child, pn.param_child);
    }
}

const testing = std.testing;
const TestRouter = Router;
const http_request = @import("../http/request.zig");
const TestRequest = http_request.Request;
const TestAction = Next;

var last_tag: ?u8 = null;

fn cb(comptime tag: u8) fn () void {
    return struct {
        fn f() void {
            last_tag = tag;
        }
    }.f;
}

fn tagOf(entry: *const Entry) !u8 {
    var request = http_request.init(testing.allocator);
    defer http_request.deinit(&request);
    var response = http_response.init(testing.allocator);
    defer http_response.deinit(&response);
    last_tag = null;
    const state: next_mod.State = .{ .io = testing.io, .request = &request.request, .response = &response.response, .chain = .{ .middleware_list = &.{}, .endpoint = entry.endpoint, .config = &entry.config } };
    try next_mod.of(&state).run();
    return last_tag.?;
}

fn testMiddleware(action: TestAction) anyerror!void {
    try action.run();
}

fn testMiddleware2(action: TestAction) anyerror!void {
    try action.run();
}

const test_root: TestRouter = .{
    .middlewares = .of(.{testMiddleware}),
    .routes = &.{ .on(.GET, "/", cb(0), .{}), .on(.GET, "/health", cb(1), .{}) },
    .routers = &.{.{
        .path = "/api/v1",
        .middlewares = .of(.{testMiddleware2}),
        .routes = &.{
            .on(.GET, "/users", cb(2), .{}),
            .on(.GET, "/users/me", cb(3), .{}),
            .on(.GET, "/users/:id", cb(4), .{}),
            .on(.GET, "/users/:id/posts/:post", cb(5), .{}),
            .on(.GET, "/users/me/posts/:post", cb(6), .{}),
        },
    }},
};

const TestCompiled = Compiled(@Tuple(&.{}), void, test_root);

fn expectHandler(path: []const u8, comptime tag: u8) !*const Entry {
    var params: Params = .{};
    const entry = try TestCompiled.match(.GET, path, &params);
    try testing.expectEqual(@as(u8, tag), try tagOf(entry));
    return entry;
}

test "router: static routes and root" {
    _ = try expectHandler("/", 0);
    _ = try expectHandler("", 0);
    _ = try expectHandler("/health", 1);
    _ = try expectHandler("/health/", 1);
    _ = try expectHandler("/api/v1/users", 2);
}

test "router: static beats param" {
    _ = try expectHandler("/api/v1/users/me", 3);
    _ = try expectHandler("/api/v1/users/me/posts/9", 6);
    _ = try expectHandler("/api/v1/users/2/posts/9", 5);
}

test "router: params are captured" {
    var params: Params = .{};
    const entry = try TestCompiled.match(.GET, "/api/v1/users/42/posts/7", &params);
    try testing.expectEqual(@as(u8, 5), try tagOf(entry));
    try testing.expectEqual(@as(usize, 2), params.items().len);
    try testing.expectEqualStrings("id", params.items()[0].name);
    try testing.expectEqualStrings("42", params.items()[0].value);
    try testing.expectEqualStrings("post", params.items()[1].name);
    try testing.expectEqualStrings("7", params.items()[1].value);

    _ = try expectHandler("/api/v1/users/42", 4);
}

test "router: middlewares are joined root to leaf" {
    const top = try expectHandler("/health", 1);
    try testing.expectEqual(@as(usize, 1), top.middlewares.len);

    const nested = try expectHandler("/api/v1/users/42", 4);
    try testing.expectEqual(@as(usize, 2), nested.middlewares.len);
    try testing.expectEqual(nested.middlewares[0], &testMiddleware);
    try testing.expectEqual(nested.middlewares[1], &testMiddleware2);
}

test "router: unknown paths are not found" {
    var params: Params = .{};
    try testing.expectError(error.NotFound, TestCompiled.match(.GET, "/nope", &params));
    try testing.expectError(error.NotFound, TestCompiled.match(.GET, "/api", &params));
    try testing.expectError(error.NotFound, TestCompiled.match(.GET, "/api/v1/users/1/posts", &params));
    try testing.expectEqualStrings("", TestCompiled.miss("/nope").allow);
}

test "router: a miss runs the middlewares of the deepest router the path is under" {
    try testing.expectEqual(@as(usize, 1), TestCompiled.miss("/nope").middlewares.len);
    // "/api" is only a step of the "/api/v1" router: no router is mounted there.
    try testing.expectEqual(@as(usize, 1), TestCompiled.miss("/api").middlewares.len);
    const nested = TestCompiled.miss("/api/v1/nope");
    try testing.expectEqual(@as(usize, 2), nested.middlewares.len);
    try testing.expectEqual(nested.middlewares[1], &testMiddleware2);
    try testing.expectEqual(@as(usize, 2), TestCompiled.miss("/api/v1/users/1/posts").middlewares.len);

    var params: Params = .{};
    try testing.expectError(error.MethodNotAllowed, TestCompiled.match(.PUT, "/api/v1/users", &params));
    const not_allowed = TestCompiled.miss("/api/v1/users");
    try testing.expectEqual(@as(usize, 2), not_allowed.middlewares.len);
    try testing.expectEqualStrings("GET, HEAD", not_allowed.allow);
}

test "router: params are cleared when nothing is found" {
    var params: Params = .{};
    try testing.expectError(error.NotFound, TestCompiled.match(.GET, "/api/v1/users/42/nope", &params));
    try testing.expectEqual(@as(usize, 0), params.items().len);
    try testing.expectError(error.MethodNotAllowed, TestCompiled.match(.POST, "/api/v1/users/42", &params));
    try testing.expectEqualStrings("42", params.items()[0].value);
}

test "router: failWith ends the chain with the lookup error" {
    var request: TestRequest = undefined;
    var response: Response = undefined;
    const state: next_mod.State = .{ .io = testing.io, .request = &request, .response = &response, .chain = .{ .middleware_list = &.{}, .endpoint = undefined } };
    const action = next_mod.of(&state);
    try testing.expectError(error.NotFound, failWith(error.NotFound)(action));
    try testing.expectError(error.MethodNotAllowed, failWith(error.MethodNotAllowed)(action));
}

test "router: a root with only path-less handlers handles every path" {
    const Catch = Compiled(@Tuple(&.{}), void, .{ .routes = &.{.on(.GET, "", cb(7), .{})} });
    var params: Params = .{};
    try testing.expectEqual(@as(u8, 7), try tagOf((try Catch.match(.GET, "/", &params))));
    try testing.expectEqual(@as(u8, 7), try tagOf((try Catch.match(.GET, "/any/thing", &params))));

    // "/" is an ordinary path.
    const Root = Compiled(@Tuple(&.{}), void, .{ .routes = &.{.on(.GET, "/", cb(7), .{})} });
    try testing.expectEqual(@as(u8, 7), try tagOf((try Root.match(.GET, "/", &params))));
    try testing.expectError(error.NotFound, Root.match(.GET, "/any/thing", &params));
}

test "router: handler paths are relative to their router" {
    const Nested = Compiled(@Tuple(&.{}), void, .{
        .path = "/api",
        .routers = &.{.{
            .path = "/users",
            .routes = &.{ .on(.GET, "", cb(1), .{}), .on(.GET, "/:id", cb(2), .{}), .on(.POST, "/", cb(3), .{}) },
        }},
    });
    var params: Params = .{};
    try testing.expectEqual(@as(u8, 1), try tagOf((try Nested.match(.GET, "/api/users", &params))));
    try testing.expectEqual(@as(u8, 2), try tagOf((try Nested.match(.GET, "/api/users/5", &params))));
    try testing.expectEqual(@as(u8, 3), try tagOf((try Nested.match(.POST, "/api/users", &params))));
    try testing.expectError(error.NotFound, Nested.match(.GET, "/users", &params));
}

var route_middleware_runs: u32 = 0;

fn countingMiddleware(action: TestAction) !void {
    route_middleware_runs += 1;
    try action.run();
}

test "router: a handler's own middlewares run in its endpoint, and only for that handler" {
    const Admin = Compiled(@Tuple(&.{}), void, .{
        .middlewares = .of(.{testMiddleware}),
        .routes = &.{
            .on(.GET, "/admin", cb(1), .{}),
            .on(.DELETE, "/admin", cb(2), .{ .middlewares = .of(.{countingMiddleware}) }),
        },
    });
    var params: Params = .{};
    route_middleware_runs = 0;
    const get = try Admin.match(.GET, "/admin", &params);
    try testing.expectEqual(@as(usize, 1), get.middlewares.len);
    try testing.expectEqual(@as(u8, 1), try tagOf(get));
    try testing.expectEqual(@as(u32, 0), route_middleware_runs);
    const delete = try Admin.match(.DELETE, "/admin", &params);
    try testing.expectEqual(@as(usize, 1), delete.middlewares.len);
    try testing.expectEqual(@as(u8, 2), try tagOf(delete));
    try testing.expectEqual(@as(u32, 1), route_middleware_runs);
    try testing.expectError(error.MethodNotAllowed, Admin.match(.PUT, "/admin", &params));
    try testing.expectEqual(@as(usize, 1), Admin.miss("/admin").middlewares.len);
}

test "router: a router without a path groups handlers under extra middlewares" {
    const Grouped = Compiled(@Tuple(&.{}), void, .{
        .middlewares = .of(.{testMiddleware}),
        .routes = &.{.on(.GET, "/public", cb(1), .{})},
        .routers = &.{.{ .middlewares = .of(.{testMiddleware2}), .routes = &.{.on(.GET, "/secret", cb(2), .{})} }},
    });
    var params: Params = .{};
    try testing.expectEqual(@as(usize, 1), (try Grouped.match(.GET, "/public", &params)).middlewares.len);
    try testing.expectEqual(@as(usize, 2), (try Grouped.match(.GET, "/secret", &params)).middlewares.len);
    // Both routers cover the root: misses run only the middlewares they share.
    try testing.expectEqual(@as(usize, 1), Grouped.miss("/nope").middlewares.len);
}

const method_root: TestRouter = .{ .middlewares = .of(.{testMiddleware}), .routes = &.{
    .on(.GET, "/users", cb(1), .{}),
    .on(.POST, "/users", cb(2), .{}),
    .on(.DELETE, "/users/:id", cb(3), .{}),
    .on(.ANY, "/any", cb(4), .{}),
    .on(.HEAD, "/head", cb(5), .{}),
    .on(.GET, "/head", cb(6), .{}),
} };

const MethodCompiled = Compiled(@Tuple(&.{}), void, method_root);

fn expectMethodHandler(method: ?std.http.Method, path: []const u8, comptime tag: u8) !void {
    var params: Params = .{};
    const entry = try MethodCompiled.match(method, path, &params);
    try testing.expectEqual(@as(u8, tag), try tagOf(entry));
}

fn expectNotAllowed(method: ?std.http.Method, path: []const u8, allow: []const u8) !void {
    var params: Params = .{};
    try testing.expectError(error.MethodNotAllowed, MethodCompiled.match(method, path, &params));
    try testing.expectEqualStrings(allow, MethodCompiled.miss(path).allow);
    try testing.expectEqualStrings(allow, MethodCompiled.table.miss(path).allow);
}

test "router: the constructors set the method" {
    const constructors = comptime [_]struct { TestRouter.Route, ?std.http.Method }{
        .{ .on(.GET, "/x", cb(0), .{}), .GET },         .{ .on(.POST, "/x", cb(0), .{}), .POST },
        .{ .on(.PUT, "/x", cb(0), .{}), .PUT },         .{ .on(.PATCH, "/x", cb(0), .{}), .PATCH },
        .{ .on(.DELETE, "/x", cb(0), .{}), .DELETE },   .{ .on(.HEAD, "/x", cb(0), .{}), .HEAD },
        .{ .on(.OPTIONS, "/x", cb(0), .{}), .OPTIONS }, .{ .on(.ANY, "/x", cb(0), .{}), null },
    };
    inline for (constructors) |c| {
        try testing.expectEqual(c[1], c[0].method);
        try testing.expectEqualStrings("/x", c[0].path);
    }
}

test "router: the same path routes by method" {
    try expectMethodHandler(.GET, "/users", 1);
    try expectMethodHandler(.POST, "/users", 2);
    try expectMethodHandler(.DELETE, "/users/7", 3);
}

test "router: HEAD falls back to GET unless it has its own handler" {
    try expectMethodHandler(.HEAD, "/users", 1);
    try expectMethodHandler(.HEAD, "/head", 5);
    try expectMethodHandler(.GET, "/head", 6);
}

test "router: a null method answers every method" {
    for (std.meta.tags(std.http.Method)) |m| try expectMethodHandler(m, "/any", 4);
    try expectMethodHandler(null, "/any", 4);
}

test "router: a known path with another method is not allowed" {
    try expectNotAllowed(.PUT, "/users", "GET, HEAD, POST");
    try expectNotAllowed(null, "/users", "GET, HEAD, POST");
    try expectNotAllowed(.GET, "/users/7", "DELETE");
    try expectNotAllowed(.POST, "/head", "GET, HEAD");
    try testing.expectEqualStrings("GET, HEAD, POST, PUT, DELETE, CONNECT, OPTIONS, TRACE, PATCH, QUERY", MethodCompiled.miss("/any").allow);
}

test "router: unknown paths are not found whatever the method" {
    var params: Params = .{};
    try testing.expectError(error.NotFound, MethodCompiled.match(.POST, "/nope", &params));
    try testing.expectError(error.NotFound, MethodCompiled.match(.GET, "/users/7/extra", &params));
}

test "router: a catch-all root answers only its methods" {
    const PostOnly = Compiled(@Tuple(&.{}), void, .{ .routes = &.{.on(.POST, "", cb(8), .{})} });
    var params: Params = .{};
    try testing.expectEqual(@as(u8, 8), try tagOf((try PostOnly.match(.POST, "/some/path", &params))));
    try testing.expectError(error.MethodNotAllowed, PostOnly.match(.GET, "/some/path", &params));
    try testing.expectEqualStrings("POST", PostOnly.miss("/some/path").allow);

    const Guarded = Compiled(@Tuple(&.{}), void, .{ .middlewares = .of(.{testMiddleware}), .routes = &.{.on(.POST, "", cb(9), .{})} });
    try testing.expectEqual(@as(usize, 1), Guarded.miss("/some/path").middlewares.len);
}

test "router: lists every route in declaration order" {
    const expected = [_]RouteInfo{
        .{ .method = .GET, .path = "/" },
        .{ .method = .GET, .path = "/health" },
        .{ .method = .GET, .path = "/api/v1/users" },
        .{ .method = .GET, .path = "/api/v1/users/me" },
        .{ .method = .GET, .path = "/api/v1/users/:id" },
        .{ .method = .GET, .path = "/api/v1/users/:id/posts/:post" },
        .{ .method = .GET, .path = "/api/v1/users/me/posts/:post" },
    };
    try testing.expectEqual(expected.len, TestCompiled.table.list.len);
    for (expected, TestCompiled.table.list) |e, r| {
        try testing.expectEqual(e.method, r.method);
        try testing.expectEqualStrings(e.path, r.path);
    }

    const Nested = Compiled(@Tuple(&.{}), void, .{
        .path = "api",
        .routers = &.{.{ .path = "/users/", .routes = &.{ .on(.GET, "", cb(1), .{}), .on(.ANY, "/:id", cb(2), .{}) } }},
    });
    try testing.expectEqualStrings("/api/users", Nested.list[0].path);
    try testing.expectEqualStrings("/api/users/:id", Nested.list[1].path);
    try testing.expectEqual(@as(?std.http.Method, null), Nested.list[1].method);

    const Catch = Compiled(@Tuple(&.{}), void, .{ .routes = &.{ .on(.GET, "", cb(1), .{}), .on(.POST, "", cb(2), .{}) } });
    try testing.expectEqual(@as(usize, 2), Catch.list.len);
    try testing.expectEqualStrings("*", Catch.list[1].path);
    try testing.expectEqual(@as(?std.http.Method, .POST), Catch.list[1].method);
}

test "router: config is inherited and the closest one wins" {
    const Cfg = Compiled(@Tuple(&.{}), void, .{
        .routes = &.{.on(.GET, "/plain", cb(1), .{})},
        .routers = &.{.{
            .path = "/api",
            .status = .accepted,
            .routes = &.{
                .on(.GET, "/inherit", cb(2), .{}),
                .on(.POST, "/own", cb(3), .{ .status = .created }),
            },
            .routers = &.{
                .{ .path = "/deeper", .routes = &.{.on(.GET, "", cb(4), .{})} },
                .{ .path = "/reset", .status = .ok, .routes = &.{.on(.GET, "", cb(5), .{})} },
            },
        }},
    });
    var params: Params = .{};
    const cases = [_]struct { std.http.Method, []const u8, std.http.Status }{
        .{ .GET, "/plain", .ok },
        .{ .GET, "/api/inherit", .accepted },
        .{ .POST, "/api/own", .created },
        .{ .GET, "/api/deeper", .accepted },
        .{ .GET, "/api/reset", .ok },
    };
    for (cases) |c| try testing.expectEqual(c[2], (try Cfg.match(c[0], c[1], &params)).config.status);
}

test "router: RouteConfig.merge replaces only the fields that are set" {
    const base: RouteConfig = .{ .status = .created };
    try testing.expectEqual(@as(?std.http.Status, .created), base.merge(.{}).status);
    try testing.expectEqual(@as(?std.http.Status, .no_content), base.merge(.{ .status = .no_content }).status);
}

test "router: produces is inherited, and an empty list turns it off" {
    const Cfg = Compiled(@Tuple(&.{}), void, .{
        .produces = &.{ "application/json", "text/html" },
        .routes = &.{
            .on(.GET, "/a", cb(1), .{}),
            .on(.GET, "/b", cb(2), .{ .produces = &.{} }),
            .on(.GET, "/c", cb(3), .{ .status = .created }),
        },
    });
    var params: Params = .{};
    try testing.expectEqual(@as(usize, 2), (try Cfg.match(.GET, "/a", &params)).config.produces.len);
    try testing.expectEqual(@as(usize, 0), (try Cfg.match(.GET, "/b", &params)).config.produces.len);
    const c = try Cfg.match(.GET, "/c", &params);
    try testing.expectEqualStrings("text/html", c.config.produces[1]);
    try testing.expectEqual(std.http.Status.created, c.config.status);
}

test "router: consumes is inherited, allows wildcards, and an empty list turns it off" {
    const Cfg = Compiled(@Tuple(&.{}), void, .{
        .consumes = &.{ "application/json", "image/*" },
        .routes = &.{
            .on(.POST, "/a", cb(1), .{}),
            .on(.POST, "/b", cb(2), .{ .consumes = &.{} }),
            .on(.POST, "/c", cb(3), .{ .consumes = &.{"*/*"} }),
        },
    });
    var params: Params = .{};
    const a = try Cfg.match(.POST, "/a", &params);
    try testing.expectEqual(@as(usize, 2), a.config.consumes.len);
    try testing.expectEqualStrings("application/json, image/*", a.config.consumes_header);
    try testing.expectEqual(@as(usize, 0), (try Cfg.match(.POST, "/b", &params)).config.consumes.len);
    try testing.expectEqualStrings("*/*", (try Cfg.match(.POST, "/c", &params)).config.consumes_header);
}

test "router: max_payload_size is inherited, and the table knows whether any route sets it" {
    const Cfg = Compiled(@Tuple(&.{}), void, .{
        .routes = &.{.on(.POST, "/plain", cb(1), .{})},
        .routers = &.{.{
            .path = "/uploads",
            .max_payload_size = 1 << 20,
            .routes = &.{
                .on(.POST, "/big", cb(2), .{}),
                .on(.POST, "/small", cb(3), .{ .max_payload_size = 10 }),
            },
        }},
    });
    var params: Params = .{};
    try testing.expectEqual(@as(?u64, null), (try Cfg.match(.POST, "/plain", &params)).config.max_payload_size);
    try testing.expectEqual(@as(?u64, 1 << 20), (try Cfg.match(.POST, "/uploads/big", &params)).config.max_payload_size);
    try testing.expectEqual(@as(?u64, 10), (try Cfg.match(.POST, "/uploads/small", &params)).config.max_payload_size);
    try testing.expect(Cfg.table.has_payload_limits);
    try testing.expect(!Compiled(@Tuple(&.{}), void, .{ .routes = &.{.on(.POST, "/plain", cb(1), .{})} }).table.has_payload_limits);
}

test "router: handler_timeout is inherited, in milliseconds" {
    const Cfg = Compiled(@Tuple(&.{}), void, .{
        .routes = &.{.on(.GET, "/plain", cb(1), .{})},
        .routers = &.{.{
            .path = "/reports",
            .handler_timeout = .fromSeconds(60),
            .routes = &.{
                .on(.GET, "/big", cb(2), .{}),
                .on(.GET, "/small", cb(3), .{ .handler_timeout = .fromMilliseconds(500) }),
            },
        }},
    });
    var params: Params = .{};
    try testing.expectEqual(@as(?u64, null), (try Cfg.match(.GET, "/plain", &params)).config.handler_timeout);
    try testing.expectEqual(@as(?u64, 60_000), (try Cfg.match(.GET, "/reports/big", &params)).config.handler_timeout);
    try testing.expectEqual(@as(?u64, 500), (try Cfg.match(.GET, "/reports/small", &params)).config.handler_timeout);
}

fn pathMiddleware(_: inject.Path(@import("schema_validator").Schema(.{ .id = @import("schema_validator").Number(u32, .{}) }, .{})), action: TestAction) anyerror!void {
    try action.run();
}

fn headerMiddleware(_: inject.Header("X-User"), action: TestAction) anyerror!void {
    try action.run();
}

test "router: on 404 and 405, only middlewares that take the path params or the body do not run" {
    const sv = @import("schema_validator");
    const S = struct {
        fn body(_: ?inject.Body(sv.Schema(.{ .name = sv.String(.{}) }, .{})), action: TestAction) anyerror!void {
            try action.run();
        }
    };
    const Routes = Compiled(@Tuple(&.{}), void, .{
        .middlewares = .of(.{ headerMiddleware, pathMiddleware, S.body }),
        .routes = &.{.on(.GET, "/u/:id", cb(1), .{})},
    });
    var params: Params = .{};
    try testing.expectEqual(@as(usize, 3), (try Routes.match(.GET, "/u/1", &params)).middlewares.len);
    try testing.expectEqual(@as(usize, 1), Routes.miss("/nope").middlewares.len);
    try testing.expectEqual(@as(usize, 1), Routes.miss("/u/1").middlewares.len);
}

test "router: the params a Path requires are looked up in the route's path" {
    const sv = @import("schema_validator");
    const Ids = sv.Schema(.{
        .id = sv.Number(u32, .{}),
        .post = sv.Number(u32, .{ .required = false }),
    }, .{});
    const S = struct {
        fn required(_: inject.Path(Ids)) void {}
        fn optional(_: ?inject.Path(Ids)) void {}
        fn none(_: inject.Query(Ids)) void {}
        fn plain(_: inject.Path(struct { id: u32, post: ?u32, page: u32 = 1 })) void {}
    };
    inline for (.{ S.required, S.optional, S.plain }) |f| {
        try testing.expectEqual(null, comptime inject.missingPathParam(f, "/users/:id"));
        try testing.expectEqualStrings("id", comptime inject.missingPathParam(f, "/users/:user_id/id").?);
    }
    try testing.expectEqual(null, comptime inject.missingPathParam(S.none, "/users"));
}

test "router: consumes and produces are checked before the parameters" {
    const sv = @import("schema_validator");
    const Name = sv.Schema(.{ .name = sv.String(.{ .min = 1 }) }, .{});
    const S = struct {
        fn handler(_: inject.Body(Name)) void {}
    };
    const Routes = Compiled(@Tuple(&.{}), void, .{ .routes = &.{
        .on(.PUT, "/x", S.handler, .{ .produces = &.{"application/json"} }),
    } });
    var params: Params = .{};
    const entry = try Routes.match(.PUT, "/x", &params);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const raw = "PUT /x HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\nContent-Type: application/json\r\n\r\n";
    var request = http_request.init(arena.allocator());
    try http_request.parseRequest(&request.request, try arena.allocator().dupe(u8, raw));
    request.request.body = "{\"name\": \"\"}";
    var response = http_response.init(arena.allocator());
    const state: next_mod.State = .{ .io = testing.io, .request = &request.request, .response = &response.response, .chain = .{ .middleware_list = &.{}, .endpoint = entry.endpoint, .config = &entry.config } };
    try testing.expectError(error.NotAcceptable, next_mod.of(&state).run());
}
