const std = @import("std");
const c = @import("native");

pub const Action = enum {
    toggle,
    save,
    close,
    page_up,
    page_down,
    scroll_up,
    scroll_down,
    start,
    end,
    line_start,
    line_end,
    left,
    right,
    up,
    down,
    select_all,
    copy,
    cut,
    paste,
    undo,
    redo,
    newline,
    tab,
    backspace,
    delete,
};

/// Unhandled keys propagate to the focused widget and its input method.
pub fn action(key: c_uint, state: c.GdkModifierType, editing: bool, focused: bool) ?Action {
    if (state & (c.GDK_ALT_MASK | c.GDK_SUPER_MASK | c.GDK_META_MASK) != 0) return null;
    const shift = state & c.GDK_SHIFT_MASK != 0;
    if (state & c.GDK_CONTROL_MASK != 0) {
        const lower = c.gdk_keyval_to_lower(key);
        if (!shift) switch (lower) {
            'e' => return .toggle,
            's' => return .save,
            'w', 'q' => return .close,
            else => {},
        };
        if (!focused) return null;
        if (key == c.GDK_KEY_Home or key == c.GDK_KEY_KP_Home) return .start;
        if (key == c.GDK_KEY_End or key == c.GDK_KEY_KP_End) return .end;
        if (!editing) return null;
        if (shift) return if (lower == 'z') .redo else null;
        return switch (lower) {
            'a' => .select_all,
            'c' => .copy,
            'x' => .cut,
            'v' => .paste,
            'z' => .undo,
            'y' => .redo,
            else => null,
        };
    }

    if (!focused) return null;
    return switch (key) {
        c.GDK_KEY_Page_Up, c.GDK_KEY_KP_Page_Up => .page_up,
        c.GDK_KEY_Page_Down, c.GDK_KEY_KP_Page_Down => .page_down,
        c.GDK_KEY_Up, c.GDK_KEY_KP_Up => if (editing) .up else .scroll_up,
        c.GDK_KEY_Down, c.GDK_KEY_KP_Down => if (editing) .down else .scroll_down,
        c.GDK_KEY_Home, c.GDK_KEY_KP_Home => if (editing) .line_start else .start,
        c.GDK_KEY_End, c.GDK_KEY_KP_End => if (editing) .line_end else .end,
        c.GDK_KEY_space => if (editing) null else if (shift) .page_up else .page_down,
        else => if (editing) switch (key) {
            c.GDK_KEY_Left, c.GDK_KEY_KP_Left => .left,
            c.GDK_KEY_Right, c.GDK_KEY_KP_Right => .right,
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => .newline,
            c.GDK_KEY_Tab => .tab,
            c.GDK_KEY_BackSpace => .backspace,
            c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete => .delete,
            else => null,
        } else null,
    };
}

test "View only accepts navigation, mode, save and close for any modifier combination" {
    try @import("properties.zig").check(128, viewKeys);
}

fn viewKeys(random: std.Random) !void {
    const state = random.int(u8);
    for ([_]c_uint{
        'a',          'e',            's',              'z',           'Z',                 'v',              'x',           'y',             'w', 'q', ' ',
        c.GDK_KEY_Up, c.GDK_KEY_Down, c.GDK_KEY_Return, c.GDK_KEY_Tab, c.GDK_KEY_BackSpace, c.GDK_KEY_Delete, c.GDK_KEY_End, random.int(u16),
    }) |key| {
        const command = action(key, state, false, true) orelse continue;
        switch (command) {
            .toggle, .save, .close, .page_up, .page_down, .scroll_up, .scroll_down, .start, .end => {},
            else => return error.EditInView,
        }
    }
}
