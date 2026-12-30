const std = @import("std");
const c = @import("native");
const Controller = @import("Controller.zig");
const Session = @import("Session.zig");
const Reader = @import("Reader.zig");
const Source = @import("Source.zig");
const Viewport = @import("Viewport.zig");
const keys = @import("keys.zig");
const Desktop = @This();

session: *Session,
controller: Controller = .{},
reader: Reader = .{},
source: Source = .{},
viewport: Viewport = .{},
ready: bool = false,
preferred_x: ?f64 = null,

window: *c.GtkWindow,
canvas: *c.GtkWidget,
toggle: *c.GtkButton,
title: [*c]const u8,
dirty_title: [*c]const u8,
im: *c.GtkIMContext,
input: *c.GtkEventController,
paste: [*c]c.GCancellable = null,
confirming: bool = false,
finished: bool = false,

pub fn run(session: *Session) !void {
    c.g_set_prgname("paperi");
    c.g_set_application_name("Paperi");
    if (c.gtk_init_check() == 0) return error.NoDisplay;

    const allocator = session.editor.allocator;
    const path = try allocator.dupeSentinel(u8, session.file.path, 0);
    defer allocator.free(path);
    const title = c.g_filename_display_basename(path);
    defer c.g_free(title);
    const dirty_title = c.g_strdup_printf("* %s", title);
    defer c.g_free(dirty_title);

    const css = c.gtk_css_provider_new();
    defer c.g_object_unref(css);
    c.gtk_css_provider_load_from_string(css, @embedFile("desktop.css"));
    const display = c.gdk_display_get_default();
    c.gtk_style_context_add_provider_for_display(display, @ptrCast(css), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    defer c.gtk_style_context_remove_provider_for_display(display, @ptrCast(css));

    var self: Desktop = .{
        .session = session,
        .window = @ptrCast(c.gtk_window_new()),
        .canvas = c.gtk_drawing_area_new(),
        .toggle = @ptrCast(c.gtk_button_new_with_label("Edit")),
        .title = title,
        .dirty_title = dirty_title,
        .im = c.gtk_im_multicontext_new(),
        .input = c.gtk_event_controller_key_new().?,
    };
    defer self.reader.deinit();
    defer self.source.deinit();
    defer c.g_object_unref(self.im);
    defer c.gtk_window_destroy(self.window);
    defer c.gtk_im_context_set_client_widget(self.im, null);

    self.setup();
    c.gtk_window_present(self.window);
    // Keep the callback target alive until any cancelled clipboard read returns.
    while (!self.finished or self.paste != null) {
        _ = c.g_main_context_iteration(null, 1);
    }
}

fn connect(self: *Desktop, instance: c.gpointer, signal: [*:0]const u8, comptime callback: anytype) void {
    _ = c.g_signal_connect_data(instance, signal, @ptrCast(&callback), self, null, c.G_CONNECT_DEFAULT);
}

fn setup(self: *Desktop) void {
    const window: *c.GtkWidget = @ptrCast(self.window);
    c.gtk_widget_add_css_class(window, "paperi");
    c.gtk_window_set_default_size(self.window, 920, 760);
    c.gtk_window_set_title(self.window, self.title);
    self.connect(self.window, "close-request", closeRequest);

    const header = c.gtk_header_bar_new();
    const button: *c.GtkWidget = @ptrCast(self.toggle);
    c.gtk_widget_add_css_class(button, "mode");
    c.gtk_widget_set_tooltip_text(button, "Switch between View and Edit (Ctrl+E)");
    c.gtk_header_bar_pack_end(@ptrCast(header), button);
    c.gtk_window_set_titlebar(self.window, header);
    self.connect(button, "clicked", toggleClicked);

    c.gtk_widget_set_focusable(self.canvas, 1);
    c.gtk_window_set_child(self.window, self.canvas);
    c.gtk_window_set_focus(self.window, self.canvas);
    c.gtk_drawing_area_set_draw_func(@ptrCast(self.canvas), draw, self, null);
    self.connect(self.canvas, "resize", resize);

    const keyboard = c.gtk_event_controller_key_new().?;
    c.gtk_event_controller_set_propagation_phase(keyboard, c.GTK_PHASE_CAPTURE);
    self.connect(keyboard, "key-pressed", keyPressed);
    c.gtk_widget_add_controller(window, keyboard);
    c.gtk_im_context_set_client_widget(self.im, self.canvas);
    c.gtk_im_context_set_use_preedit(self.im, 0);
    self.connect(self.im, "commit", commitText);
    c.gtk_widget_add_controller(self.canvas, self.input);

    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL).?;
    self.connect(scroll, "scroll", scrolled);
    c.gtk_widget_add_controller(self.canvas, scroll);
    const drag = c.gtk_gesture_drag_new().?;
    self.connect(drag, "drag-begin", dragBegin);
    self.connect(drag, "drag-update", dragUpdate);
    c.gtk_widget_add_controller(self.canvas, @ptrCast(drag));
}

fn editing(self: *const Desktop) bool {
    return self.controller.mode == .edit;
}

const Anchor = struct { offset: usize, y: f64 };

fn anchor(self: *Desktop) ?Anchor {
    if (!self.ready or self.viewport.scroll == 0) return null;
    const y = @max(0, self.viewport.top());
    const offset = if (self.editing()) self.source.anchorAt(y) else self.reader.anchorAt(y);
    const start = if (self.editing()) self.source.yAt(offset) else self.reader.yAt(offset);
    return .{ .offset = offset, .y = start };
}

fn layout(self: *Desktop, pin: ?Anchor, change: Viewport.Change) !void {
    self.ready = false;
    const editor = &self.session.editor;
    const context = c.gtk_widget_get_pango_context(self.canvas).?;
    switch (self.controller.mode) {
        .view => try self.reader.update(editor.allocator, context, editor, self.viewport.width),
        .edit => try self.source.update(editor.allocator, context, editor, self.viewport.width),
    }
    const height = if (self.editing()) self.source.height() else self.reader.height();
    const shift = if (pin) |p| (if (self.editing()) self.source.yAt(p.offset) else self.reader.yAt(p.offset)) - p.y else 0;
    self.viewport.fit(height, shift, change);
    self.ready = true;
}

fn redraw(self: *Desktop, reveal: bool) void {
    if (self.ready and self.editing()) {
        const cursor = self.source.caret(self.session.editor.selection.cursor);
        if (reveal) self.viewport.reveal(cursor.y, cursor.height);
        c.gtk_im_context_set_cursor_location(self.im, &.{
            .x = @intFromFloat(self.viewport.left + cursor.x),
            .y = @intFromFloat(cursor.y - self.viewport.top()),
            .width = 1,
            .height = @intFromFloat(cursor.height),
        });
    }
    c.gtk_widget_queue_draw(self.canvas);
}

fn resize(_: *c.GtkDrawingArea, width: c_int, height: c_int, self: *Desktop) callconv(.c) void {
    const pin = self.anchor();
    self.viewport.resize(width, height);
    self.layout(pin, .reflow) catch |err| return self.report(err);
    self.redraw(false);
}

fn draw(_: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, _: c_int, _: c_int, data: c.gpointer) callconv(.c) void {
    const self: *Desktop = @ptrCast(@alignCast(data.?));
    c.cairo_set_source_rgb(cr, 0, 0, 0);
    c.cairo_paint(cr);
    if (!self.ready) return;
    const top = self.viewport.top();
    const bottom = top + self.viewport.height;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, self.viewport.left, -top);
    switch (self.controller.mode) {
        .view => self.reader.draw(cr.?, top, bottom),
        .edit => self.source.draw(cr.?, &self.session.editor, top, bottom),
    }
}

fn scrollTo(self: *Desktop, position: f64) void {
    self.viewport.scrollTo(position);
    self.redraw(false);
}

fn scrolled(scroll: *c.GtkEventControllerScroll, _: f64, dy: f64, self: *Desktop) callconv(.c) c.gboolean {
    const unit: f64 = if (c.gtk_event_controller_scroll_get_unit(scroll) == c.GDK_SCROLL_UNIT_WHEEL) 64 else 1.5;
    self.scrollTo(self.viewport.scroll + dy * unit);
    return 1;
}

fn dragBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, self: *Desktop) callconv(.c) void {
    _ = c.gtk_widget_grab_focus(self.canvas);
    if (!self.editing() or !self.ready) return;
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(gesture));
    const offset = self.source.hit(x - self.viewport.left, y + self.viewport.top());
    self.select(offset, state & c.GDK_SHIFT_MASK != 0);
}

fn dragUpdate(gesture: *c.GtkGestureDrag, dx: f64, dy: f64, self: *Desktop) callconv(.c) void {
    if (!self.editing() or !self.ready) return;
    var x: f64 = undefined;
    var y: f64 = undefined;
    if (c.gtk_gesture_drag_get_start_point(gesture, &x, &y) == 0) return;
    self.select(self.source.hit(x + dx - self.viewport.left, y + dy + self.viewport.top()), true);
}

fn select(self: *Desktop, offset: usize, extend: bool) void {
    const start = if (extend) self.session.editor.selection.anchor else offset;
    self.dispatch(.{ .select = .{ .anchor = start, .cursor = offset } });
}

fn keyPressed(_: *c.GtkEventControllerKey, key: c_uint, _: c_uint, state: c.GdkModifierType, self: *Desktop) callconv(.c) c.gboolean {
    const focused = c.gtk_window_get_focus(self.window) == self.canvas;
    const command = keys.action(key, state, self.editing(), focused) orelse return 0;
    const extend = state & c.GDK_SHIFT_MASK != 0;
    const editor = &self.session.editor;
    const view = self.viewport;
    const page = @max(1, view.height - 48);
    switch (command) {
        .toggle => self.dispatch(.toggle),
        .save => self.dispatch(.save),
        .close => self.dispatch(.close),
        .scroll_up => self.scrollTo(view.scroll - 40),
        .scroll_down => self.scrollTo(view.scroll + 40),
        .page_up => self.scrollTo(view.scroll - page),
        .page_down => self.scrollTo(view.scroll + page),
        .start => if (self.editing()) self.select(0, extend) else self.scrollTo(0),
        .end => if (self.editing()) self.select(editor.bytes().len, extend) else self.scrollTo(view.limit),
        .select_all => self.dispatch(.{ .select = .{ .anchor = 0, .cursor = editor.bytes().len } }),
        .left => self.dispatch(.{ .left = extend }),
        .right => self.dispatch(.{ .right = extend }),
        .up, .down, .line_start, .line_end => if (self.ready) {
            const cursor = editor.selection.cursor;
            const x = self.preferred_x orelse self.source.caret(cursor).x;
            const motion: Source.Motion = switch (command) {
                .up => .up,
                .down => .down,
                .line_start => .home,
                .line_end => .end,
                else => unreachable,
            };
            self.select(self.source.navigate(cursor, motion, x), extend);
            if (command == .up or command == .down) self.preferred_x = x;
        },
        .undo => self.dispatch(.undo),
        .redo => self.dispatch(.redo),
        .newline => self.dispatch(.newline),
        .tab => self.dispatch(.{ .insert = "\t" }),
        .backspace => self.dispatch(.backspace),
        .delete => self.dispatch(.delete),
        .copy, .cut => self.copy(command == .cut),
        .paste => self.readClipboard(),
    }
    return 1;
}

fn commitText(_: *c.GtkIMContext, text: [*:0]const u8, self: *Desktop) callconv(.c) void {
    if (self.editing() and text[0] != 0) self.dispatch(.{ .insert = std.mem.span(text) });
}

fn copy(self: *Desktop, cut: bool) void {
    const text = self.session.editor.selectedText();
    if (text.len == 0) return;
    if (std.mem.findScalar(u8, text, 0) != null) return self.report(error.ClipboardContainsNul);
    const copy_z = c.g_strndup(text.ptr, text.len);
    defer c.g_free(copy_z);
    c.gdk_clipboard_set_text(c.gtk_widget_get_clipboard(self.canvas), copy_z);
    if (cut) self.dispatch(.delete);
}

fn readClipboard(self: *Desktop) void {
    if (self.paste != null or self.finished or self.confirming) return;
    self.paste = c.g_cancellable_new();
    c.gdk_clipboard_read_text_async(c.gtk_widget_get_clipboard(self.canvas), self.paste, pasteReady, self);
}

fn pasteReady(object: [*c]c.GObject, result: ?*c.GAsyncResult, data: c.gpointer) callconv(.c) void {
    const self: *Desktop = @ptrCast(@alignCast(data.?));
    const request = self.paste;
    self.paste = null;
    defer c.g_object_unref(request);
    const text = c.gdk_clipboard_read_text_finish(@ptrCast(object), result, null);
    defer c.g_free(text);
    if (c.g_cancellable_is_cancelled(request) != 0 or !self.editing()) return;
    if (text != null and text[0] != 0) self.dispatch(.{ .insert = std.mem.span(text) });
}

fn toggleClicked(_: *c.GtkButton, self: *Desktop) callconv(.c) void {
    self.dispatch(.toggle);
}

fn closeRequest(_: *c.GtkWindow, self: *Desktop) callconv(.c) c.gboolean {
    self.dispatch(.close);
    return 1;
}

fn dispatch(self: *Desktop, event: Controller.Event) void {
    if (self.finished or self.confirming) return;
    if (self.paste != null) c.g_cancellable_cancel(self.paste);
    const editor = &self.session.editor;
    const revision = editor.revision;
    const dirty = editor.isDirty();
    const pin = if (event == .toggle) self.anchor() else null;
    const result = self.controller.dispatch(self.session, event) catch |err| return self.report(err);
    switch (result) {
        .close => {
            self.finished = true;
            return;
        },
        .confirm => return self.confirmClose(),
        .stay => {},
    }

    if (dirty != editor.isDirty())
        c.gtk_window_set_title(self.window, if (editor.isDirty()) self.dirty_title else self.title);
    if (event == .toggle) {
        const edit = self.editing();
        c.gtk_button_set_label(self.toggle, if (edit) "View" else "Edit");
        c.gtk_widget_set_cursor_from_name(self.canvas, if (edit) "text" else "default");
        if (!edit) c.gtk_im_context_focus_out(self.im);
        c.gtk_event_controller_key_set_im_context(@ptrCast(self.input), if (edit) self.im else null);
        if (edit and c.gtk_widget_has_focus(self.canvas) != 0) c.gtk_im_context_focus_in(self.im);
        _ = c.gtk_widget_grab_focus(self.canvas);
    }
    if (event == .toggle or revision != editor.revision or !self.ready)
        self.layout(pin, if (event == .toggle) .toggle else .reflow) catch |err| return self.report(err);
    self.preferred_x = null;
    self.redraw(event != .toggle and event != .save and event != .cancel);
}

fn confirmClose(self: *Desktop) void {
    self.confirming = true;
    const dialog = c.gtk_alert_dialog_new("Save changes before closing?");
    defer c.g_object_unref(dialog);
    c.gtk_alert_dialog_set_detail(dialog, "Discarding will lose your unsaved edits.");
    const labels = [_][*c]const u8{ "Cancel", "Discard", "Save", null };
    c.gtk_alert_dialog_set_buttons(dialog, &labels);
    c.gtk_alert_dialog_set_cancel_button(dialog, 0);
    c.gtk_alert_dialog_set_default_button(dialog, 2);
    c.gtk_alert_dialog_choose(dialog, self.window, null, closeChoice, self);
}

fn closeChoice(object: [*c]c.GObject, result: ?*c.GAsyncResult, data: c.gpointer) callconv(.c) void {
    const self: *Desktop = @ptrCast(@alignCast(data.?));
    self.confirming = false;
    const button = c.gtk_alert_dialog_choose_finish(@ptrCast(object), result, null);
    self.dispatch(switch (button) {
        1 => .discard,
        2 => .save_and_close,
        else => .cancel,
    });
}

fn report(self: *Desktop, err: anyerror) void {
    const dialog = c.gtk_alert_dialog_new("Paperi could not complete this action");
    defer c.g_object_unref(dialog);
    c.gtk_alert_dialog_set_detail(dialog, switch (err) {
        error.FileChanged => "The file changed on disk. Your edits are still open and the file was not overwritten.",
        error.ClipboardContainsNul => "The selection contains a NUL character and cannot be copied as text.",
        else => @errorName(err),
    });
    c.gtk_alert_dialog_show(dialog, self.window);
}
