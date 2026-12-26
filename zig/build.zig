const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig reads C headers through a build step that translates them into a
    // Zig module; the libraries to link are attached to that module.
    const x11 = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "X11", "Xrender", "Xrandr", "Xft" }) |lib|
        x11.linkSystemLibrary(lib, .{});

    const exe = b.addExecutable(.{
        .name = "same-app-switcher",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "c", .module = x11.createModule() }},
        }),
    });
    b.installArtifact(exe);
}
