const std = @import("std");
const testing = std.testing;
const Controller = @import("Controller.zig");
const Editor = @import("Editor.zig");
const Event = Controller.Event;
const grapheme = @import("grapheme.zig");

const MemorySession = struct {
    editor: Editor,
    disk: []const u8,
    version: usize = 0,
    loaded: usize = 0,
    saves: usize = 0,
    fail_next_write: bool = false,

    fn init(arena: std.mem.Allocator, initial: []const u8) !MemorySession {
        return .{ .editor = try .init(arena, initial), .disk = initial };
    }

    fn replaceFile(self: *MemorySession, bytes: []const u8) void {
        self.disk = bytes;
        self.version += 1;
    }

    pub fn save(self: *MemorySession) !void {
        self.saves += 1;
        if (!self.editor.isDirty()) return;
        if (self.loaded != self.version) return error.FileChanged;
        if (self.fail_next_write) {
            self.fail_next_write = false;
            return error.NoSpaceLeft;
        }
        self.replaceFile(try self.editor.allocator.dupe(u8, self.editor.bytes()));
        self.loaded = self.version;
        self.editor.markSaved();
    }
};

test "a late empty paste in View cannot delete a selection from Edit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var session = try MemorySession.init(arena.allocator(), "a\u{303}\r\n");
    var controller: Controller = .{};
    const selection: Editor.Selection = .{ .anchor = 3, .cursor = 0 };
    _ = try controller.dispatch(&session, .toggle);
    _ = try controller.dispatch(&session, .{ .select = selection });
    _ = try controller.dispatch(&session, .toggle);
    _ = try controller.dispatch(&session, .{ .insert = "" });
    try testing.expectEqualStrings("a\u{303}\r\n", session.editor.bytes());
    try testing.expectEqual(selection, session.editor.selection);
    try testing.expect(!session.editor.isDirty());
}

test "edit, View, external change and failed save on close allow cancellation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var session = try MemorySession.init(arena.allocator(), "base\r\n");
    var controller: Controller = .{};
    try testing.expectEqual(.stay, try controller.dispatch(&session, .toggle));
    try testing.expectEqual(.stay, try controller.dispatch(&session, .{ .insert = "local " }));
    try testing.expectEqual(.stay, try controller.dispatch(&session, .toggle));
    session.replaceFile("external\n");
    try testing.expectEqual(.confirm, try controller.dispatch(&session, .close));
    try testing.expectError(error.FileChanged, controller.dispatch(&session, .save_and_close));
    try testing.expectEqual(.stay, try controller.dispatch(&session, .cancel));
    try testing.expectEqual(.stay, try controller.dispatch(&session, .discard));
    try testing.expectEqual(.view, controller.mode);
    try testing.expect(session.editor.isDirty());
    try testing.expectEqualStrings("local base\r\n", session.editor.bytes());
    try testing.expectEqualStrings("external\n", session.disk);
}

test "save on close only closes after a successful retry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var session = try MemorySession.init(arena.allocator(), "");
    var controller: Controller = .{};
    _ = try controller.dispatch(&session, .toggle);
    _ = try controller.dispatch(&session, .{ .insert = "olá\n" });
    try testing.expectEqual(.confirm, try controller.dispatch(&session, .close));
    session.fail_next_write = true;
    try testing.expectError(error.NoSpaceLeft, controller.dispatch(&session, .save_and_close));
    try testing.expect(session.editor.isDirty());
    try testing.expectEqualStrings("", session.disk);
    try testing.expectEqual(.close, try controller.dispatch(&session, .save_and_close));
    try testing.expect(!session.editor.isDirty());
    try testing.expectEqualStrings("olá\n", session.disk);
}

const max_steps = 96;
const Step = union(enum) { input: Event, external: []const u8, fail_next_write };

fn endpoint(random: std.Random, text: []const u8) usize {
    const offset = random.intRangeAtMost(usize, 0, text.len);
    return if (grapheme.isBoundary(text, offset)) offset else grapheme.next(text, offset);
}

fn generate(random: std.Random, text: []const u8, confirming: bool) Step {
    switch (random.uintLessThan(u8, 48)) {
        0 => return .{ .external = "external\r\n界" },
        1, 2 => return .fail_next_write,
        else => {},
    }
    if (confirming) {
        const answers = [_]Event{ .cancel, .cancel, .discard, .save_and_close, .save_and_close };
        return .{ .input = answers[random.uintLessThan(usize, answers.len)] };
    }
    const parts = [_][]const u8{ "", "a", "界", "e\u{301}", "\u{301}", "👩🏽‍💻", "🇫🇮", "\r", "\n", "\r\n", "a\rb\nc\r\n" };
    return .{ .input = switch (random.uintLessThan(u8, 28)) {
        0...3 => .toggle,
        4...9 => .{ .insert = parts[random.uintLessThan(usize, parts.len)] },
        10...12 => .{ .select = .{ .anchor = endpoint(random, text), .cursor = endpoint(random, text) } },
        13, 14 => .{ .left = random.boolean() },
        15, 16 => .{ .right = random.boolean() },
        17 => .newline,
        18 => .backspace,
        19 => .delete,
        20, 21 => .undo,
        22, 23 => .redo,
        24...26 => .save,
        else => .close,
    } };
}

// Unlike Editor's reversible byte ranges, the model keeps immutable documents.
// A step ID identifies an edit even after branching at the same undo depth.
const Snapshot = struct {
    text: []const u8,
    selection: Editor.Selection = .caret(0),
    id: usize = 0,

    fn ending(self: Snapshot) []const u8 {
        var eol: []const u8 = "\n";
        for (self.text, 0..) |byte, i| {
            if (byte != '\r' and byte != '\n') continue;
            eol = self.text[grapheme.previous(self.text, i + 1)..grapheme.next(self.text, i)];
            if (i >= self.selection.start()) break;
        }
        return eol;
    }

    fn edit(self: Snapshot, arena: std.mem.Allocator, event: Event, id: usize) !Snapshot {
        var start = self.selection.start();
        var end = self.selection.end();
        if (start == end) {
            if (event == .backspace) start = grapheme.previous(self.text, start);
            if (event == .delete) end = grapheme.next(self.text, end);
        }
        const inserted = switch (event) {
            .insert => |text| text,
            .newline => self.ending(),
            .backspace, .delete => "",
            else => unreachable,
        };
        const text = try std.mem.concat(arena, u8, &.{ self.text[0..start], inserted, self.text[end..] });
        const at = start + inserted.len;
        return .{
            .text = text,
            .selection = .caret(if (at == 0) 0 else grapheme.next(text, at - 1)),
            .id = if (std.mem.eql(u8, self.text, text)) self.id else id,
        };
    }
};

const Model = struct {
    current: Snapshot,
    history: [max_steps]struct { before: Snapshot, after: Snapshot } = undefined,
    position: usize = 0,
    length: usize = 0,
    editing: bool = false,
    saved_id: usize = 0,
    disk: []const u8,
    saves: usize = 0,
    writes: usize = 0,
    external_changes: usize = 0,
    fail_next_write: bool = false,

    fn dirty(self: *const Model) bool {
        return self.current.id != self.saved_id;
    }

    fn input(self: *Model, arena: std.mem.Allocator, event: Event, id: usize) !Controller.Result {
        switch (event) {
            .toggle => self.editing = !self.editing,
            .select => |s| self.current.selection = s,
            .left, .right => |extend| {
                const s = self.current.selection;
                const cursor = if (!extend and s.anchor != s.cursor)
                    (if (event == .left) s.start() else s.end())
                else if (event == .left)
                    grapheme.previous(self.current.text, s.cursor)
                else
                    grapheme.next(self.current.text, s.cursor);
                self.current.selection = .{ .anchor = if (extend) s.anchor else cursor, .cursor = cursor };
            },
            .insert, .newline, .backspace, .delete => if (self.editing) {
                const next = try self.current.edit(arena, event, id);
                if (next.id != self.current.id) {
                    self.history[self.position] = .{ .before = self.current, .after = next };
                    self.position += 1;
                    self.length = self.position;
                }
                self.current = next;
            },
            .undo => if (self.editing and self.position > 0) {
                self.position -= 1;
                self.current = self.history[self.position].before;
            },
            .redo => if (self.editing and self.position < self.length) {
                self.current = self.history[self.position].after;
                self.position += 1;
            },
            .close => return if (self.dirty()) .confirm else .close,
            .cancel => {},
            .discard => return .close,
            .save, .save_and_close => {
                self.saves += 1;
                if (self.dirty()) {
                    if (self.external_changes > 0) return error.FileChanged;
                    if (self.fail_next_write) {
                        self.fail_next_write = false;
                        return error.NoSpaceLeft;
                    }
                    self.disk = self.current.text;
                    self.saved_id = self.current.id;
                    self.writes += 1;
                }
                if (event == .save_and_close) return .close;
            },
        }
        return .stay;
    }

    fn check(self: *const Model, controller: Controller, session: *const MemorySession) !void {
        const editor = &session.editor;
        try testing.expectEqual(self.editing, controller.mode == .edit);
        try testing.expectEqualStrings(self.current.text, editor.bytes());
        try testing.expectEqual(self.current.selection, editor.selection);
        try testing.expect(grapheme.isBoundary(editor.bytes(), editor.selection.anchor));
        try testing.expect(grapheme.isBoundary(editor.bytes(), editor.selection.cursor));
        try testing.expectEqual(self.dirty(), editor.isDirty());
        try testing.expectEqual(self.saves, session.saves);
        try testing.expectEqual(self.writes, session.loaded);
        try testing.expectEqual(self.writes + self.external_changes, session.version);
        try testing.expectEqualStrings(self.disk, session.disk);
    }
};

test "generated desktop traces preserve source, selection, history and saved versions" {
    try @import("properties.zig").check(128, simulate);
}

fn simulate(random: std.Random) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const initial = "a\u{303}\r\n👩🏽‍💻\n界\rfim";
    var session = try MemorySession.init(arena.allocator(), initial);
    var controller: Controller = .{};
    var model: Model = .{ .current = .{ .text = initial }, .disk = initial };
    var result: Controller.Result = .stay;
    var trace: [max_steps]Step = undefined;
    for (&trace, 1..) |*step, i| {
        step.* = generate(random, model.current.text, result == .confirm);
        errdefer {
            std.debug.print("Controller failure at step {d}:\n", .{i});
            for (trace[0..i], 1..) |action, n| std.debug.print("{d}: {any}\n", .{ n, action });
        }
        switch (step.*) {
            .fail_next_write => {
                session.fail_next_write = true;
                model.fail_next_write = true;
            },
            .external => |bytes| {
                session.replaceFile(bytes);
                model.disk = bytes;
                model.external_changes += 1;
            },
            .input => |event| {
                const actual = controller.dispatch(&session, event);
                if (model.input(arena.allocator(), event, i)) |expected| {
                    try testing.expectEqual(expected, try actual);
                    result = expected;
                } else |err| switch (err) {
                    error.FileChanged, error.NoSpaceLeft => try testing.expectError(err, actual),
                    else => return err,
                }
            },
        }
        try model.check(controller, &session);
        if (result == .close) break;
    }
}
