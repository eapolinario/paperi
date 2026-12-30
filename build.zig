const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 17)
        @compileError("Paperi requires Zig 0.17.x");
}

pub fn build(b: *std.Build) void {
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    });
    app.linkSystemLibrary("libutf8proc", .{ .use_pkg_config = .force });

    const exe = b.addExecutable(.{ .name = "paperi", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Paperi").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = app });
    b.step("test", "Test the editor without a display").dependOn(&b.addRunArtifact(tests).step);
}
