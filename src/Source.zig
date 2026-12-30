//! Shaped source rows in document coordinates. Update after edits or resizing.
const std = @import("std");
const c = @import("native");
const Editor = @import("Editor.zig");
const grapheme = @import("grapheme.zig");
const Source = @This();

pub const Caret = struct { x: f64, y: f64, height: f64 };

allocator: std.mem.Allocator = undefined,
layout: ?*c.PangoLayout = null,
editor: ?*const Editor = null,
revision: u64 = 0,
context_serial: c_uint = 0,
rows: []Row = &.{},

const Row = struct {
    line: *c.PangoLayoutLine, // Borrowed from the immutable layout.
    start: usize,
    end: usize,
    x: f64,
    y: f64,
    height: f64,
    baseline: f64,

    fn startsBeforeY(y: f64, row: Row) bool {
        return row.y <= y;
    }

    fn startsBeforeByte(offset: usize, row: Row) bool {
        return row.start <= offset;
    }

    fn drawSelection(row: Row, cr: *c.cairo_t, selection: Editor.Selection) void {
        const start = selection.start();
        const end = selection.end();
        if (start == end or start > row.end or end <= row.start) return;

        // A logical selection can span disjoint visual runs. Passing the full
        // range also highlights selected line endings, including blank lines.
        var ranges: [*c]c_int = undefined;
        var count: c_int = undefined;
        c.pango_layout_line_get_x_ranges(row.line, @intCast(start), @intCast(end), &ranges, &count);
        defer c.g_free(ranges);
        c.cairo_set_source_rgb(cr, 0.17, 0.31, 0.43);
        for (0..@intCast(count)) |i| {
            const left = pixels(ranges[i * 2]);
            const right = pixels(ranges[i * 2 + 1]);
            c.cairo_rectangle(cr, left, row.y, right - left, row.height);
        }
        c.cairo_fill(cr);
    }
};

fn pixels(units: c_int) f64 {
    return @as(f64, @floatFromInt(units)) / c.PANGO_SCALE;
}

pub fn deinit(self: *Source) void {
    if (self.layout) |layout| {
        self.allocator.free(self.rows);
        c.g_object_unref(layout);
    }
    self.* = .{};
}

pub fn update(self: *Source, allocator: std.mem.Allocator, context: *c.PangoContext, editor: *const Editor, width: c_int) !void {
    const units = @max(1, width) *| c.PANGO_SCALE;
    const serial = c.pango_context_get_serial(context);
    if (self.layout) |layout| {
        if (self.editor == editor and self.revision == editor.revision and
            c.pango_layout_get_width(layout) == units and c.pango_layout_get_context(layout) == context and
            self.context_serial == serial) return;
    }

    const text = editor.bytes();
    const len = std.math.cast(c_int, text.len) orelse return error.FileTooBig;
    const layout = c.pango_layout_new(context).?;
    errdefer c.g_object_unref(layout);
    const font = c.pango_font_description_from_string("Monospace 17px").?;
    defer c.pango_font_description_free(font);
    c.pango_layout_set_font_description(layout, font);
    c.pango_layout_set_width(layout, units);
    c.pango_layout_set_spacing(layout, 2 * c.PANGO_SCALE);
    c.pango_layout_set_wrap(layout, c.PANGO_WRAP_WORD_CHAR);
    const attrs = c.pango_attr_list_new().?;
    defer c.pango_attr_list_unref(attrs);
    c.pango_attr_list_insert(attrs, c.pango_attr_insert_hyphens_new(0));
    c.pango_layout_set_attributes(layout, attrs);

    if (std.mem.findScalar(u8, text, 0) != null) {
        // Pango stops at NUL even with an explicit length. The one-byte SUB
        // control preserves every following byte offset and grapheme break.
        const visible = try allocator.dupe(u8, text);
        defer allocator.free(visible);
        std.mem.replaceScalar(u8, visible, 0, 0x1a);
        c.pango_layout_set_text(layout, visible.ptr, len);
    } else {
        c.pango_layout_set_text(layout, if (len == 0) "" else text.ptr, len);
    }

    const iter = c.pango_layout_get_iter(layout).?;
    defer c.pango_layout_iter_free(iter);
    const rows = try allocator.alloc(Row, @intCast(c.pango_layout_get_line_count(layout)));
    errdefer allocator.free(rows);
    for (rows, 0..) |*row, i| {
        const line = c.pango_layout_iter_get_line_readonly(iter).?;
        const start: usize = @intCast(c.pango_layout_line_get_start_index(line));
        var logical: c.PangoRectangle = undefined;
        var y0: c_int = undefined;
        var y1: c_int = undefined;
        c.pango_layout_iter_get_line_extents(iter, null, &logical);
        c.pango_layout_iter_get_line_yrange(iter, &y0, &y1);
        if (y1 <= y0) return error.FileTooBig;
        row.* = .{
            .line = line,
            .start = start,
            .end = text.len,
            .x = pixels(logical.x),
            .y = pixels(y0),
            .height = pixels(y1 - y0),
            .baseline = pixels(c.pango_layout_iter_get_baseline(iter)),
        };
        if (i != 0) {
            // A wrap boundary belongs to the next row. At a hard break
            // the preceding grapheme is the entire LF, CR or CRLF.
            const prev = &rows[i - 1];
            const span = text[prev.start..start];
            prev.end = prev.start + grapheme.previous(span, span.len);
        }
        _ = c.pango_layout_iter_next_line(iter);
    }

    self.deinit();
    self.* = .{
        .allocator = allocator,
        .layout = layout,
        .editor = editor,
        .revision = editor.revision,
        .context_serial = serial,
        .rows = rows,
    };
}

fn rowAt(self: *const Source, y: f64) usize {
    return std.sort.partitionPoint(Row, self.rows, y, Row.startsBeforeY) -| 1;
}

fn rowOf(self: *const Source, offset: usize) usize {
    return std.sort.partitionPoint(Row, self.rows, offset, Row.startsBeforeByte) - 1;
}

pub fn height(self: *const Source) f64 {
    if (self.rows.len == 0) return 0;
    const last = self.rows[self.rows.len - 1];
    return last.y + last.height;
}

pub fn anchorAt(self: *const Source, y: f64) usize {
    if (self.rows.len == 0) return 0;
    return self.rows[self.rowAt(y)].start;
}

pub fn yAt(self: *const Source, offset: usize) f64 {
    if (self.rows.len == 0) return 0;
    return self.rows[self.rowOf(offset)].y;
}

pub fn caret(self: *const Source, offset: usize) Caret {
    if (self.rows.len == 0) return .{ .x = 0, .y = 0, .height = 0 };
    const row = self.rows[self.rowOf(offset)];
    var strong: c.PangoRectangle = undefined;
    c.pango_layout_get_cursor_pos(self.layout, @intCast(@min(offset, row.end)), &strong, null);
    return .{ .x = pixels(strong.x), .y = row.y, .height = row.height };
}

pub fn draw(self: *const Source, cr: *c.cairo_t, editor: *const Editor, top: f64, bottom: f64) void {
    if (bottom <= top or top >= self.height() or bottom <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    for (self.rows[self.rowAt(top)..]) |row| {
        if (row.y >= bottom) break;
        row.drawSelection(cr, editor.selection);
        c.cairo_set_source_rgb(cr, 0.94, 0.92, 0.86);
        c.cairo_move_to(cr, row.x, row.baseline);
        c.pango_cairo_show_layout_line(cr, row.line);
        const cursor = editor.selection.cursor;
        if (row.start <= cursor and cursor <= row.end) {
            const pos = self.caret(cursor);
            c.cairo_rectangle(cr, pos.x, pos.y, 1.5, pos.height);
            c.cairo_fill(cr);
        }
    }
}

const testing = std.testing;

test "blank and final source rows retain mixed break offsets across selection, resize and edit" {
    const context = c.pango_font_map_create_context(c.pango_cairo_font_map_get_default()).?;
    defer c.g_object_unref(context);
    const text = "# *a*\r\n\r\nb\rc\n";
    var editor = try Editor.init(testing.allocator, text);
    defer editor.deinit();
    var source: Source = .{};
    defer source.deinit();
    try source.update(testing.allocator, context, &editor, 400);
    var y: f64 = 0;
    for ([_]usize{ 0, 7, 9, 11, 13 }) |start| {
        try testing.expectEqual(start, source.anchorAt(y));
        try testing.expectEqual(y, source.yAt(start));
        y += source.caret(start).height;
    }
    try testing.expectEqual(y, source.height());
    const layout = source.layout;
    try editor.select(5, 2);
    try source.update(testing.allocator, context, &editor, 400);
    try testing.expectEqual(layout, source.layout);
    try source.update(testing.allocator, context, &editor, 1);
    try testing.expect(source.height() > y);
    try testing.expectEqualStrings(text, editor.bytes());
    try editor.select(0, text.len);
    try editor.replaceSelection("");
    try source.update(testing.allocator, context, &editor, 1);
    try testing.expectEqual(source.caret(0).height, source.height());
}

test "offscreen source draws selection and caret only on visible rows" {
    var image: [128][256]u32 = @splat(@splat(0));
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(&image), c.CAIRO_FORMAT_ARGB32, 256, 128, 256 * 4).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    const context = c.pango_cairo_create_context(cr).?;
    defer c.g_object_unref(context);
    var editor = try Editor.init(testing.allocator, "  \n\n#");
    defer editor.deinit();
    var source: Source = .{};
    defer source.deinit();
    try source.update(testing.allocator, context, &editor, 256);
    try editor.select(4, 0);
    source.draw(cr, &editor, 0, source.yAt(4));
    c.cairo_surface_flush(surface);
    try testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    const selection = image[1][@intFromFloat(source.caret(1).x)];
    try testing.expect(selection != 0);
    try testing.expect(image[1][0] != 0 and image[1][0] != selection);
    try testing.expectEqual(selection, image[@intFromFloat(source.yAt(3) + 1)][10]);
    const last_row: usize = @intFromFloat(@ceil(source.yAt(4)));
    const last_pixels = std.mem.sliceAsBytes(image[last_row..]);
    try testing.expect(std.mem.allEqual(u8, last_pixels, 0));
    source.draw(cr, &editor, source.yAt(4), source.height());
    c.cairo_surface_flush(surface);
    try testing.expect(!std.mem.allEqual(u8, last_pixels, 0));
}
