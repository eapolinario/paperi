//! A session owns one existing file. A save never takes a destination path.
const std = @import("std");
const Editor = @import("Editor.zig");
const DocumentFile = @import("DocumentFile.zig");
const Session = @This();

file: DocumentFile,
editor: Editor,

pub fn open(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Session {
    var file = try DocumentFile.open(allocator, io, dir, path);
    errdefer file.deinit();
    const original = try file.read();
    defer allocator.free(original);
    return .{ .file = file, .editor = try .init(allocator, original) };
}

pub fn deinit(self: *Session) void {
    self.editor.deinit();
    self.file.deinit();
}

pub fn save(self: *Session) !void {
    if (!self.editor.isDirty()) return;
    try self.file.save(self.editor.bytes());
    self.editor.markSaved();
}

const testing = std.testing;

test "open, change emphasis, save, undo, save and reopen with exact line endings" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = [_][]const u8{ "LICENSE", "carta.md" };
    for (paths) |path| {
        inline for (.{ "\n", "\r\n" }) |eol| {
            inline for (.{ "", eol }) |last| {
                const head = "# Carta de Diogo da Costa, 1645" ++ eol ++ eol;
                const tail = " — minha cartinha" ++ eol ++ eol ++ "## Transcrição" ++ last;
                const original = head ++ "*xe paperi*" ++ tail;
                try tmp.dir.writeFile(io, .{ .sub_path = path, .data = original });
                const before = try tmp.dir.statFile(io, path, .{});
                var session = try open(testing.allocator, io, tmp.dir, path);
                defer session.deinit();
                try session.save();
                try testing.expectEqual(before.inode, (try tmp.dir.statFile(io, path, .{})).inode);
                try testing.expect(session.editor.findNext("*xe paperi*"));
                try session.editor.replaceSelection("**xe paperi**");
                try session.save();
                try testing.expect(!session.editor.isDirty());
                var storage: [256]u8 = undefined;
                try testing.expectEqualStrings(head ++ "**xe paperi**" ++ tail, try tmp.dir.readFile(io, path, &storage));
                try testing.expect(try session.editor.undo());
                try testing.expect(session.editor.isDirty());
                try session.save();
                var reopened = try open(testing.allocator, io, tmp.dir, path);
                defer reopened.deinit();
                try testing.expectEqualStrings(original, reopened.editor.bytes());
            }
        }
    }
}

test "a failed save keeps both versions and the unsaved indicator" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note", .data = "base" });
    var session = try open(testing.allocator, io, tmp.dir, "note");
    defer session.deinit();
    try session.editor.replaceSelection("local ");
    try tmp.dir.writeFile(io, .{ .sub_path = "note", .data = "external" });
    try testing.expectError(error.FileChanged, session.save());
    try testing.expect(session.editor.isDirty());
    try testing.expectEqualStrings("local base", session.editor.bytes());
    var storage: [32]u8 = undefined;
    try testing.expectEqualStrings("external", try tmp.dir.readFile(io, "note", &storage));
}

test "reject invalid UTF-8 without rewriting it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "\xff" });
    try testing.expectError(error.InvalidUtf8, open(testing.allocator, testing.io, tmp.dir, "data"));
    var storage: [8]u8 = undefined;
    try testing.expectEqualStrings("\xff", try tmp.dir.readFile(testing.io, "data", &storage));
}
