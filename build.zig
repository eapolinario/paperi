const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 17)
        @compileError("Paperi requires Zig 0.17.x");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const native = b.addTranslateC(.{
        .root_source_file = b.path("src/native.h"),
        .target = target,
        .optimize = optimize,
    });
    // GTK's transitive pkg-config flags can include CPU options unknown to Zig.
    for ([_][]const u8{ "gtk4", "pangocairo", "libcmark-gfm" }) |lib|
        native.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    app.addImport("native", native.createModule());
    app.linkSystemLibrary("libutf8proc", .{ .use_pkg_config = .force });

    const exe = b.addExecutable(.{ .name = "paperi", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Paperi").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = app });
    const run_tests = b.addRunArtifact(tests);
    // Zig's run cache omits --seed; generated cases must run even on a cache hit.
    run_tests.has_side_effects = true;
    b.step("test", "Test the editor without a display").dependOn(&run_tests.step);
}
