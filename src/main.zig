const std = @import("std");
const Io = std.Io;
const Session = @import("Session.zig");
const Desktop = @import("Desktop.zig");

const usage =
    \\Paperi — a single-file Markdown reader and editor
    \\Usage: paperi [--] FILE | --help | --version
    \\Open one existing UTF-8 file in View.
    \\Ctrl+E switches between View and Edit. Ctrl+S saves. Ctrl+W closes.
    \\
;

const Action = union(enum) { help, version, open: []const u8 };

fn arguments(args: []const [:0]const u8) !Action {
    if (args.len == 0) return .help;
    if (args.len == 2 and std.mem.eql(u8, args[0], "--")) return .{ .open = args[1] };
    if (args.len != 1) return error.ExpectedOneFile;
    if (std.mem.eql(u8, args[0], "--help")) return .help;
    if (std.mem.eql(u8, args[0], "--version")) return .version;
    if (std.mem.startsWith(u8, args[0], "-")) return error.UnknownOption;
    return .{ .open = args[0] };
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const action = arguments(args[1..]) catch |err| {
        std.debug.print("paperi: {s}\n{s}", .{ @errorName(err), usage });
        return 2;
    };
    const stdout = Io.File.stdout();
    switch (action) {
        .help => try stdout.writeStreamingAll(init.io, usage),
        .version => try stdout.writeStreamingAll(init.io, "paperi 0.1.0-dev\n"),
        .open => |path| {
            var session = Session.open(init.gpa, init.io, .cwd(), path) catch |err| {
                std.debug.print("paperi: cannot open {s}: {s}\n", .{ path, @errorName(err) });
                return 1;
            };
            defer session.deinit();
            Desktop.run(&session) catch |err| {
                const message = if (err == error.NoDisplay) "cannot open a graphical display" else @errorName(err);
                std.debug.print("paperi: {s}\n", .{message});
                return 1;
            };
        },
    }
    return 0;
}

const testing = std.testing;

test {
    _ = @import("Controller.zig");
    _ = @import("Reader.zig");
    _ = @import("Source.zig");
    _ = @import("Viewport.zig");
    _ = @import("keys.zig");
    _ = Session;
}

test "one file per session; -- disambiguates a filename" {
    try testing.expectError(error.ExpectedOneFile, arguments(&.{ "a", "b" }));
    try testing.expectError(error.UnknownOption, arguments(&.{"--other"}));
    try testing.expectEqualStrings("--help", (try arguments(&.{ "--", "--help" })).open);
    try testing.expectEqualStrings("LICENSE", (try arguments(&.{"LICENSE"})).open);
}

test "escaped filenames are opaque and never consume extra arguments" {
    try @import("properties.zig").check(128, pathCase);
}

fn pathCase(random: std.Random) !void {
    var name: [32:0]u8 = undefined;
    for (&name) |*byte| byte.* = random.intRangeAtMost(u8, 1, 255);
    if (random.boolean()) name[0] = '-';
    try testing.expectEqualStrings(&name, (try arguments(&.{ "--", &name })).open);
    try testing.expectError(error.ExpectedOneFile, arguments(&.{ "--", &name, "extra" }));
}
