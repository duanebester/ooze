const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const oozed = b.addExecutable(.{
        .name = "oozed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/oozed.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(oozed);

    const gooey = b.dependency("gooey", .{
        .target = target,
        .optimize = optimize,
        .@"linux-backend" = .fbdev,
    });
    const shell = b.addExecutable(.{
        .name = "ooze-shell",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shell.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    shell.root_module.addImport("gooey", gooey.module("gooey"));
    shell.root_module.addImport("gooey-components", gooey.module("gooey-components"));
    shell.root_module.addImport("gooey-openui", gooey.module("gooey-openui"));
    b.installArtifact(shell);

    add_test_step(b, oozed.root_module);
}

/// oozed uses Linux system calls, so its tests run only on Linux. build.sh runs them.
fn add_test_step(b: *std.Build, oozed: *std.Build.Module) void {
    const step = b.step("test", "Run the unit tests and style checks (Linux only)");
    const visible_command = b.createModule(.{
        .root_source_file = b.path("src/visible_command.zig"),
        .target = b.graph.host,
    });
    for ([_]*std.Build.Module{ oozed, visible_command }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    const tidy = b.addExecutable(.{
        .name = "tidy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tidy.zig"),
            .target = b.graph.host,
        }),
    });
    const run_tidy = b.addRunArtifact(tidy);
    run_tidy.setCwd(b.path("."));
    run_tidy.has_side_effects = true;
    step.dependOn(&run_tidy.step);
    const formatting = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("tidy.zig"), b.path("src") },
        .check = true,
    });
    step.dependOn(&formatting.step);
}
