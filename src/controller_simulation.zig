const std = @import("std");
const testing = std.testing;
const Controller = @import("Controller.zig");
const Editor = @import("Editor.zig");
const Event = Controller.Event;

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
