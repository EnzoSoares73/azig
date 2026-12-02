const std = @import("std");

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

    const exe = b.addExecutable(.{ .name = "azig", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "uv", .module = uv_module }, .{ .name = "schema_validator", .module = schema_validator } },
    }) });
    exe.root_module.linkLibrary(libuv);

    const azig_module = b.addModule("azig", .{
        .root_source_file = b.path("src/azig.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "uv", .module = uv_module }, .{ .name = "schema_validator", .module = schema_validator } },
    });
    azig_module.linkLibrary(libuv);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "uv", .module = uv_module }, .{ .name = "schema_validator", .module = schema_validator } },
        }),
    });
    unit_tests.root_module.linkLibrary(libuv);

    const run_unit_tests = b.addRunArtifact(unit_tests);

    // End-to-end tests of worker processes: they run a small server built on the side.
    const isolation_app = b.addExecutable(.{ .name = "process_isolation_app", .root_module = b.createModule(.{
        .root_source_file = b.path("test/process_isolation_app.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "azig", .module = azig_module }, .{ .name = "uv", .module = uv_module } },
    }) });
    const isolation_options = b.addOptions();
    isolation_options.addOptionPath("app_path", isolation_app.getEmittedBin());
    const isolation_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/process_isolation.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "uv", .module = uv_module }, .{ .name = "options", .module = isolation_options.createModule() } },
        }),
    });
    isolation_tests.root_module.linkLibrary(libuv);
    const run_isolation_tests = b.addRunArtifact(isolation_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_isolation_tests.step);
}
