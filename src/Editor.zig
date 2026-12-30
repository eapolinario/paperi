//! One in-memory document. Only the shell knows its path or writes it to disk.
const std = @import("std");
const Buffer = @import("Buffer.zig");
const grapheme = @import("grapheme.zig");
const Editor = @This();
const Allocator = std.mem.Allocator;

pub const Selection = struct {
    anchor: usize,
    cursor: usize,

    pub fn caret(offset: usize) Selection {
        return .{ .anchor = offset, .cursor = offset };
    }

    pub fn start(self: Selection) usize {
        return @min(self.anchor, self.cursor);
    }

    pub fn end(self: Selection) usize {
        return @max(self.anchor, self.cursor);
    }
};

const Change = struct {
    at: usize,
    removed: []u8,
    inserted: []u8,
    before: Selection,
    after: Selection,

    fn deinit(self: Change, allocator: Allocator) void {
        allocator.free(self.removed);
        allocator.free(self.inserted);
    }
};

allocator: Allocator,
buffer: Buffer,
selection: Selection = .caret(0),
history: std.ArrayList(Change) = .empty,
// [0, applied) is the undo stack. The rest can be redone.
applied: usize = 0,
saved: ?usize = 0,
// Unlike history position, this advances even when undoing an edit.
revision: u64 = 0,

pub fn init(allocator: Allocator, initial: []const u8) !Editor {
    return .{ .allocator = allocator, .buffer = try .init(allocator, initial) };
}

pub fn deinit(self: *Editor) void {
    for (self.history.items) |change| change.deinit(self.allocator);
    self.history.deinit(self.allocator);
    self.buffer.deinit();
}

pub fn bytes(self: *const Editor) []const u8 {
    return self.buffer.bytes();
}

pub fn isDirty(self: *const Editor) bool {
    return self.saved != self.applied;
}

/// Only call after the current text has been successfully written.
pub fn markSaved(self: *Editor) void {
    self.saved = self.applied;
}

pub fn select(self: *Editor, anchor: usize, cursor: usize) !void {
    const text = self.bytes();
    if (anchor > text.len or cursor > text.len) return error.InvalidRange;
    if (!grapheme.isBoundary(text, anchor) or !grapheme.isBoundary(text, cursor))
        return error.InvalidBoundary;
    self.selection = .{ .anchor = anchor, .cursor = cursor };
}

pub fn selectedText(self: *const Editor) []const u8 {
    return self.bytes()[self.selection.start()..self.selection.end()];
}

pub fn move(self: *Editor, direction: enum { left, right }, extend: bool) void {
    const s = self.selection;
    const collapse = !extend and s.anchor != s.cursor;
    const offset = switch (direction) {
        .left => if (collapse) s.start() else grapheme.previous(self.bytes(), s.cursor),
        .right => if (collapse) s.end() else grapheme.next(self.bytes(), s.cursor),
    };
    self.selection = .{ .anchor = if (extend) s.anchor else offset, .cursor = offset };
}

/// Literal, case-sensitive search, wrapping once. Never select part of a grapheme.
pub fn findNext(self: *Editor, needle: []const u8) bool {
    if (needle.len == 0) return false;
    const text = self.bytes();
    const from = self.selection.end();
    for ([_]usize{ from, 0 }, 0..) |first, pass| {
        var pos = first;
        while (std.mem.findPos(u8, text, pos, needle)) |at| {
            if (pass == 1 and at >= from) break;
            const end = at + needle.len;
            if (grapheme.isBoundary(text, at) and grapheme.isBoundary(text, end)) {
                self.selection = .{ .anchor = at, .cursor = end };
                return true;
            }
            pos = at + 1;
        }
    }
    return false;
}

pub fn replaceSelection(self: *Editor, inserted: []const u8) !void {
    try self.edit(self.selection.start(), self.selection.end(), inserted);
}

/// Use the current line's terminator, or the previous one on the last line.
pub fn newline(self: *Editor) !void {
    const line = self.buffer.lineAt(self.selection.start()).?;
    const end = self.buffer.lineStart(line + 1) orelse self.buffer.lineStart(line).?;
    const prefix = self.bytes()[0..end];
    const eol: []const u8 = if (std.mem.endsWith(u8, prefix, "\r\n"))
        "\r\n"
    else if (std.mem.endsWith(u8, prefix, "\r"))
        "\r"
    else
        "\n";
    try self.replaceSelection(eol);
}

pub fn backspace(self: *Editor) !void {
    const s = self.selection;
    if (s.anchor != s.cursor) return self.replaceSelection("");
    try self.edit(grapheme.previous(self.bytes(), s.cursor), s.cursor, "");
}

pub fn deleteForward(self: *Editor) !void {
    const s = self.selection;
    if (s.anchor != s.cursor) return self.replaceSelection("");
    try self.edit(s.cursor, grapheme.next(self.bytes(), s.cursor), "");
}

fn edit(self: *Editor, start: usize, end: usize, inserted: []const u8) !void {
    const old = self.bytes()[start..end];
    if (std.mem.eql(u8, old, inserted)) {
        self.selection = .caret(end);
        return;
    }

    // Allocate before mutating. A failed edit must leave the redo branch intact.
    try self.history.ensureTotalCapacity(self.allocator, self.applied + 1);
    const removed = try self.allocator.dupe(u8, old);
    errdefer self.allocator.free(removed);
    const added = try self.allocator.dupe(u8, inserted);
    errdefer self.allocator.free(added);
    try self.buffer.replace(start, end, added);

    // The edit may join adjacent code points into a single cluster (including CRLF).
    const at = start + added.len;
    const cursor = if (grapheme.isBoundary(self.bytes(), at)) at else grapheme.next(self.bytes(), at);
    const after: Selection = .caret(cursor);
    for (self.history.items[self.applied..]) |item| item.deinit(self.allocator);
    self.history.shrinkRetainingCapacity(self.applied);
    if (self.saved) |saved| {
        if (saved > self.applied) self.saved = null;
    }
    self.history.appendAssumeCapacity(.{
        .at = start,
        .removed = removed,
        .inserted = added,
        .before = self.selection,
        .after = after,
    });
    self.selection = after;
    self.applied += 1;
    self.revision += 1;
}

pub fn undo(self: *Editor) !bool {
    if (self.applied == 0) return false;
    const change = self.history.items[self.applied - 1];
    try self.buffer.replace(change.at, change.at + change.inserted.len, change.removed);
    self.selection = change.before;
    self.applied -= 1;
    self.revision += 1;
    return true;
}

pub fn redo(self: *Editor) !bool {
    if (self.applied == self.history.items.len) return false;
    const change = self.history.items[self.applied];
    try self.buffer.replace(change.at, change.at + change.removed.len, change.inserted);
    self.selection = change.after;
    self.applied += 1;
    self.revision += 1;
    return true;
}

const testing = std.testing;

test "replace, undo and redo preserve bytes and selection direction" {
    const note = "# Carta\r\n\r\n*xe paperi* — minha cartinha\r\n\r\n## Transcrição";
    var editor = try Editor.init(testing.allocator, note);
    defer editor.deinit();
    try testing.expect(editor.findNext("*xe paperi*"));
    try editor.select(editor.selection.end(), editor.selection.start());
    const before = editor.selection;
    try editor.replaceSelection("**xe paperi**");
    const after = editor.selection;
    try testing.expectEqualStrings("# Carta\r\n\r\n**xe paperi** — minha cartinha\r\n\r\n## Transcrição", editor.bytes());
    try testing.expect(editor.isDirty());
    try testing.expect(try editor.undo());
    try testing.expectEqualStrings(note, editor.bytes());
    try testing.expectEqual(before, editor.selection);
    try testing.expect(!editor.isDirty());
    try testing.expect(try editor.redo());
    try testing.expectEqual(after, editor.selection);
    try testing.expect(editor.isDirty());
    try testing.expectEqual(3, editor.revision);
}

test "a new branch at the same depth is not the saved state" {
    var editor = try Editor.init(testing.allocator, "");
    defer editor.deinit();
    try editor.backspace();
    try editor.deleteForward();
    try testing.expect(!try editor.undo());
    try editor.replaceSelection("A");
    editor.markSaved();
    try editor.replaceSelection("B");
    try testing.expect(try editor.undo());
    try testing.expect(!editor.isDirty());
    try testing.expect(try editor.undo());
    try testing.expect(editor.isDirty());
    try editor.replaceSelection("C");
    try testing.expect(editor.isDirty());
    try testing.expect(!try editor.redo());
}

test "caret, selection and search respect graphemes and CRLF" {
    var editor = try Editor.init(testing.allocator, "a\u{303}\r\n👩🏽‍💻 ação");
    defer editor.deinit();
    try testing.expectError(error.InvalidBoundary, editor.select(0, 1));
    try testing.expectError(error.InvalidBoundary, editor.select(0, 4));
    try testing.expectError(error.InvalidRange, editor.select(50, 50));
    editor.move(.right, true);
    try testing.expectEqualStrings("a\u{303}", editor.selectedText());
    editor.move(.right, false);
    try editor.deleteForward();
    try testing.expectEqualStrings("a\u{303}👩🏽‍💻 ação", editor.bytes());
    editor.move(.right, false);
    try editor.backspace();
    try testing.expectEqualStrings("a\u{303} ação", editor.bytes());
    try testing.expect(!editor.findNext("\u{303}"));
    try testing.expect(editor.findNext("ação"));
    try testing.expect(editor.findNext("a\u{303}"));
    try testing.expectEqual(0, editor.selection.anchor);
}

test "joining a cluster never leaves a caret inside it, even after redo" {
    var editor = try Editor.init(testing.allocator, "\rX\n");
    defer editor.deinit();
    try editor.select(1, 2);
    try editor.backspace();
    try testing.expectEqualStrings("\r\n", editor.bytes());
    try testing.expectEqual(2, editor.selection.cursor);
    try testing.expect(try editor.undo());
    try testing.expectEqualStrings("X", editor.selectedText());
    try testing.expect(try editor.redo());
    try testing.expectEqual(2, editor.selection.cursor);
}

test "newline uses the local line ending and does not normalize other lines" {
    var editor = try Editor.init(testing.allocator, "a\nb\r\nc");
    defer editor.deinit();
    try editor.select(2, 2);
    try editor.newline();
    try testing.expectEqualStrings("a\n\r\nb\r\nc", editor.bytes());
    const end = editor.bytes().len;
    try editor.select(end, end);
    try editor.newline();
    try testing.expectEqualStrings("a\n\r\nb\r\nc\r\n", editor.bytes());
}

fn checkHistory(allocator: Allocator) !void {
    var editor = try Editor.init(allocator, "original");
    defer editor.deinit();
    try editor.select(8, 0);
    try editor.replaceSelection("first");
    try testing.expect(try editor.undo());
    const rows: [256][6]u8 = @splat("paste\n".*);
    editor.replaceSelection(std.mem.asBytes(&rows)) catch |err| {
        try testing.expectEqualStrings("original", editor.bytes());
        try testing.expectEqualStrings("original", editor.selectedText());
        try testing.expect(!editor.isDirty());
        try testing.expect(try editor.redo());
        try testing.expectEqualStrings("first", editor.bytes());
        return err;
    };
    try testing.expect(!try editor.redo());
    try testing.expect(try editor.undo());
    try testing.expectEqualStrings("original", editor.bytes());
}

test "history owns replaced text and a failed edit preserves redo" {
    try testing.checkAllAllocationFailures(testing.allocator, checkHistory, .{});
}
