//! Headless driver for exercising the editor before the desktop view exists.
const std = @import("std");
const Io = std.Io;
const Session = @import("Session.zig");

const usage =
    \\Paperi — a single-file text editor (headless prototype)
    \\Usage: paperi [--] FILE | --help | --version
    \\Open one existing UTF-8 file. Read commands from stdin, one per line.
    \\
    \\  print         Show the current text
    \\  find TEXT     Select the next literal match, wrapping once
    \\  insert TEXT   Insert text at the caret or replace the selection
    \\  newline       Insert a matching line break (LF by default)
    \\  left, right   Move by one grapheme
    \\  backspace     Delete the selection or preceding grapheme
    \\  delete        Delete the selection or following grapheme
    \\  undo, redo    Restore the previous or next edit and selection
    \\  save          Write changes to the original file
    \\  quit          Close if there are no unsaved changes
    \\  discard       Close without saving pending changes
    \\  help          Show this help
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
            const stdin = Io.File.stdin();
            var in_buf: [4096]u8 = undefined;
            var out_buf: [4096]u8 = undefined;
            var input = stdin.readerStreaming(init.io, &in_buf);
            var output = stdout.writerStreaming(init.io, &out_buf);
            const interactive = try stdin.isTty(init.io);
            run(&session, &input.interface, &output.interface, interactive) catch |err| {
                std.debug.print("paperi: {s}\n", .{message(err)});
                return 1;
            };
        },
    }
    return 0;
}

fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsavedChanges => "unsaved changes (use save or discard before quitting)",
        error.FileChanged => "file changed on disk; refusing to overwrite it",
        error.NotFound => "text not found",
        error.InvalidCommand => "invalid command (type help for commands)",
        else => @errorName(err),
    };
}

fn run(session: *Session, input: *Io.Reader, output: *Io.Writer, interactive: bool) !void {
    const editor = &session.editor;
    var line = Io.Writer.Allocating.init(editor.allocator);
    defer line.deinit();
    if (interactive) std.debug.print("Paperi: type help for commands. Offsets are UTF-8 bytes.\n", .{});
    while (true) {
        if (interactive) {
            const s = editor.selection;
            std.debug.print("{s}[{d}:{d}]> ", .{ if (editor.isDirty()) "*" else "", s.start(), s.end() });
        }
        line.clearRetainingCapacity();
        const n = try input.streamDelimiterEnding(&line.writer, '\n');
        if (input.bufferedLen() != 0) {
            input.toss(1);
        } else if (n == 0) {
            if (editor.isDirty()) return error.UnsavedChanges;
            return;
        }
        const cmd = std.mem.cutSuffix(u8, line.written(), "\r") orelse line.written();
        if (cmd.len == 0) continue;
        const done = execute(session, cmd, output) catch |err| {
            // A failed find in a script must not let a subsequent edit hit the wrong text.
            if (!interactive) return err;
            std.debug.print("paperi: {s}\n", .{message(err)});
            continue;
        };
        try output.flush();
        if (done) return;
    }
}

const Command = enum { help, print, find, insert, newline, left, right, backspace, delete, undo, redo, save, quit, discard };

fn execute(session: *Session, line: []const u8, out: *Io.Writer) !bool {
    const editor = &session.editor;
    const name, const text = std.mem.cutScalar(u8, line, ' ') orelse .{ line, "" };
    const cmd = std.meta.stringToEnum(Command, name) orelse return error.InvalidCommand;
    const takes_text = cmd == .find or cmd == .insert;
    if (takes_text != (text.len != 0)) return error.InvalidCommand;
    switch (cmd) {
        .help => try out.writeAll(usage),
        .print => try out.writeAll(editor.bytes()),
        .find => if (!editor.findNext(text)) return error.NotFound,
        .insert => try editor.replaceSelection(text),
        .newline => try editor.newline(),
        .left => editor.move(.left, false),
        .right => editor.move(.right, false),
        .backspace => try editor.backspace(),
        .delete => try editor.deleteForward(),
        .undo => if (!try editor.undo()) return error.NothingToUndo,
        .redo => if (!try editor.redo()) return error.NothingToRedo,
        .save => try session.save(),
        .quit => {
            if (editor.isDirty()) return error.UnsavedChanges;
            return true;
        },
        .discard => return true,
    }
    return false;
}

const testing = std.testing;

test {
    _ = @import("Viewport.zig");
    _ = @import("keys.zig");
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

test "scripts fail closed and save only when asked" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc", .data = "olá\r\n" });
    var session = try Session.open(testing.allocator, io, tmp.dir, "doc");
    defer session.deinit();
    var writer = Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    var input = Io.Reader.fixed("find olá\ninsert hello\nquit\n");
    try testing.expectError(error.UnsavedChanges, run(&session, &input, &writer.writer, false));
    input = .fixed("find missing\ninsert wrong\nsave\n");
    try testing.expectError(error.NotFound, run(&session, &input, &writer.writer, false));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("olá\r\n", try tmp.dir.readFile(io, "doc", &buf));
    input = .fixed("undo\nredo\nprint\nsave\nquit");
    try run(&session, &input, &writer.writer, false);
    try testing.expectEqualStrings("hello\r\n", writer.written());
    try testing.expectEqualStrings("hello\r\n", try tmp.dir.readFile(io, "doc", &buf));
}
