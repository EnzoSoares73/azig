//! User-defined jobs: functions a server runs at fixed intervals.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const Scope = @import("scheduler.zig").Scope;

/// A job of a server whose injected values are `Injected`; make one with `every`.
pub fn Job(comptime Injected: type) type {
    return struct {
        name: []const u8,
        /// The time between the starts of two runs; the first starts one interval in.
        interval: Io.Duration,
        scope: Scope,
        run: *const fn (io: Io, injected: *const Injected, arena: Allocator) anyerror!void,

        const Self = @This();

        pub const Options = struct {
            scope: Scope = .once,
        };

        /// Runs `f` every `interval`, on the event loops `opts.scope` names. `f`
        /// takes, in any order, `std.Io`, a `std.mem.Allocator` (an arena freed after each run)
        /// and injected values, and returns `void` or `!void`. A run that fails is logged; runs
        /// never overlap, and those a slow run overlaps are skipped. Canceled when the server
        /// stops.
        pub fn every(name: []const u8, interval: Io.Duration, comptime f: anytype, opts: Options) Self {
            return .{ .name = name, .interval = interval, .scope = opts.scope, .run = Thunk(f).run };
        }

        fn Thunk(comptime f: anytype) type {
            const where = "job function " ++ @typeName(@TypeOf(f));
            const info = switch (@typeInfo(@TypeOf(f))) {
                .@"fn" => |info| info,
                else => @compileError("a job runs a function, got " ++ @typeName(@TypeOf(f))),
            };
            if (info.is_generic) @compileError(where ++ " is generic");
            const R = info.return_type.?;
            const returns_ok = R == void or (@typeInfo(R) == .error_union and @typeInfo(R).error_union.payload == void);
            if (!returns_ok) @compileError(where ++ " must return void or !void, not " ++ @typeName(R));

            return struct {
                fn run(io: Io, injected: *const Injected, arena: Allocator) anyerror!void {
                    var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                    inline for (info.param_types, 0..) |maybe_t, i| {
                        const T = maybe_t orelse @compileError(where ++ ": parameter " ++ std.fmt.comptimePrint("{d}", .{i}) ++ " is anytype");
                        args[i] = if (T == Io)
                            io
                        else if (T == Allocator)
                            arena
                        else if (comptime injectedIndex(T)) |k|
                            injected[k]
                        else
                            @compileError(where ++ ": can't fill parameter " ++ std.fmt.comptimePrint("{d}", .{i}) ++ " of type " ++ @typeName(T) ++ "; jobs take std.Io, std.mem.Allocator and the server's injected values");
                    }
                    return @call(.auto, f, args);
                }
            };
        }

        fn injectedIndex(comptime T: type) ?usize {
            return std.mem.indexOfScalar(type, @typeInfo(Injected).@"struct".field_types, T);
        }
    };
}

const testing = std.testing;

const Counter = struct { runs: u32 = 0 };

fn countRun(counter: *Counter, io: Io, arena: Allocator) !void {
    _ = io;
    _ = try arena.alloc(u8, 16);
    counter.runs += 1;
}

fn failRun() error{Boom}!void {
    return error.Boom;
}

test "every fills parameters by type, in any order" {
    const J = Job(struct { *Counter });
    var counter: Counter = .{};
    const job: J = .every("count", .fromSeconds(1), countRun, .{ .scope = .per_loop });
    try testing.expectEqualStrings("count", job.name);
    try testing.expectEqual(Io.Duration.fromSeconds(1), job.interval);
    try testing.expectEqual(Scope.per_loop, job.scope);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const injected: struct { *Counter } = .{&counter};
    try job.run(testing.io, &injected, arena.allocator());
    try testing.expectEqual(@as(u32, 1), counter.runs);
}

test "jobs run once per server by default, and return their errors" {
    const J = Job(@Tuple(&.{}));
    const job: J = .every("fail", .fromMilliseconds(10), failRun, .{});
    try testing.expectEqual(Scope.once, job.scope);
    try testing.expectError(error.Boom, job.run(testing.io, &.{}, testing.allocator));
}
