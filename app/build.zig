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
}
