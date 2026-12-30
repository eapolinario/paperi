//! Desktop decisions shared by the window and the headless simulation.
const Editor = @import("Editor.zig");
const Controller = @This();

pub const Mode = enum { view, edit };
pub const Result = enum { stay, confirm, close };
pub const Event = union(enum) {
    toggle,
    insert: []const u8,
    select: Editor.Selection,
    newline,
    backspace,
    delete,
    left: bool,
    right: bool,
    undo,
    redo,
    save,
    close,
    cancel,
    discard,
    save_and_close,
};

mode: Mode = .view,
confirming: bool = false,

/// The caller owns the session and may destroy it only on `.close`.
pub fn dispatch(self: *Controller, session: anytype, event: Event) !Result {
    const editor = &session.editor;
    const editing = self.mode == .edit;
    var result: Result = .stay;
    switch (event) {
        .toggle => self.mode = if (editing) .view else .edit,
        .select => |s| try editor.select(s.anchor, s.cursor),
        .left => |extend| editor.move(.left, extend),
        .right => |extend| editor.move(.right, extend),
        .insert => |text| if (editing) try editor.replaceSelection(text),
        .newline => if (editing) try editor.newline(),
        .backspace => if (editing) try editor.backspace(),
        .delete => if (editing) try editor.deleteForward(),
        .undo => if (editing) {
            _ = try editor.undo();
        },
        .redo => if (editing) {
            _ = try editor.redo();
        },
        .save => try session.save(),
        .close => result = if (editor.isDirty()) .confirm else .close,
        .cancel => {},
        .discard, .save_and_close => if (self.confirming) {
            if (event == .save_and_close) try session.save();
            result = .close;
        },
    }
    // Ignore stale answers after cancel or further input. A failed save can be retried.
    self.confirming = result == .confirm;
    return result;
}

test {
    _ = @import("controller_simulation.zig");
}
