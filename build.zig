const std = @import("std");

const examples = [_][]const u8{ "hello", "routing", "contexts", "validation", "forms", "offload", "cookies", "jobs" };

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const libuv_dep = b.dependency("libuv", .{
        .target = target,
        .optimize = optimize,
    });
    const libuv = libuv_dep.artifact("uv");

    const uv_translate = b.addTranslateC(.{
        .root_source_file = libuv.getEmittedIncludeTree().path(b, "uv.h"),
        .target = target,
        .optimize = optimize,
    });
    uv_translate.addIncludePath(libuv.getEmittedIncludeTree());
    const uv_module = uv_translate.createModule();

    const schema_validator = b.dependency("schema_validator", .{ .target = target, .optimize = optimize }).module("schema_validator");
    const internal_imports: []const std.Build.Module.Import = &.{
        .{ .name = "uv", .module = uv_module },
        .{ .name = "schema_validator", .module = schema_validator },
    };

    // The library, as dependents import it.
    const azig_module = b.addModule("azig", .{
        .root_source_file = b.path("src/azig.zig"),
        .target = target,
        .optimize = optimize,
        .imports = internal_imports,
    });
    azig_module.linkLibrary(libuv);

    // Examples: `zig build` (or `zig build examples`) builds them all, `zig build run-<name>` runs one.
    const examples_step = b.step("examples", "Build the examples");
    for (examples) |name| {
        const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "azig", .module = azig_module }},
        }) });
        const install = b.addInstallArtifact(exe, .{});
        examples_step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);

        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        run.addPassthruArgs();
        b.step(b.fmt("run-{s}", .{name}), b.fmt("Run examples/{s}.zig", .{name})).dependOn(&run.step);
    }

    // `Config` is comptime, so the bench server's layout comes from build options.
    const bench_options = b.addOptions();
    bench_options.addOption(bool, "reuse_port", b.option(bool, "bench-reuse-port", "Bench server: reuse_port (default true)") orelse true);
    bench_options.addOption(?u16, "num_workers", b.option(u16, "bench-workers", "Bench server: num_workers (default: CPU cores)"));
    bench_options.addOption(?u16, "threads", b.option(u16, "bench-threads", "Bench server: threads per worker (default 1)") orelse 1);
    const bench_exe = b.addExecutable(.{ .name = "azig-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "azig", .module = azig_module },
            .{ .name = "bench_options", .module = bench_options.createModule() },
        },
    }) });
    b.step("bench", "Build the benchmark server (see bench/wrk.sh)").dependOn(&b.addInstallArtifact(bench_exe, .{}).step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = internal_imports,
        }),
    });
    unit_tests.root_module.linkLibrary(libuv);
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // Process-isolation tests spawn this app as their worker processes.
    const isolation_app = b.addExecutable(.{ .name = "process_isolation_app", .root_module = b.createModule(.{
        .root_source_file = b.path("test/process_isolation_app.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "azig", .module = azig_module }, .{ .name = "uv", .module = uv_module } },
    }) });
    const isolation_options = b.addOptions();
    isolation_options.addOptionPath("app_path", isolation_app.getEmittedBin());
    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/integration.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "azig", .module = azig_module },
                .{ .name = "uv", .module = uv_module },
                .{ .name = "options", .module = isolation_options.createModule() },
            },
        }),
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);

    b.step("test-unit", "Run unit tests").dependOn(&run_unit_tests.step);
    b.step("test-integration", "Run end-to-end tests").dependOn(&run_integration_tests.step);
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_integration_tests.step);
}
