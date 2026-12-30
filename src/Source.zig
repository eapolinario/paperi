//! Shaped source rows in document coordinates. Update after edits or resizing.
const std = @import("std");
const c = @import("native");
const Editor = @import("Editor.zig");
const grapheme = @import("grapheme.zig");
const Source = @This();

pub const Caret = struct { x: f64, y: f64, height: f64 };
pub const Motion = enum { up, down, home, end };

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
    x_units: c_int,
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
            c.cairo_rectangle(cr, left, row.y, @max(1, right - left), row.height);
        }
        c.cairo_fill(cr);
    }
};

fn pixels(units: c_int) f64 {
    return @as(f64, @floatFromInt(units)) / c.PANGO_SCALE;
}

fn setBreaks(layout: *c.PangoLayout, text: []const u8) void {
    const attrs = c.pango_attr_list_new().?;
    defer c.pango_attr_list_unref(attrs);
    c.pango_attr_list_insert(attrs, c.pango_attr_insert_hyphens_new(0));
    // Pango may wrap after a space even when followed by a combining mark.
    // Keep multi-codepoint graphemes together according to the editor.
    var start: usize = 0;
    while (start < text.len) {
        const end = start + grapheme.next(text[start..], 0);
        const first = std.unicode.utf8ByteSequenceLength(text[start]) catch unreachable;
        if (end > start + first and text[start] != '\r') {
            const keep = c.pango_attr_allow_breaks_new(0);
            keep.*.start_index = @intCast(start);
            keep.*.end_index = @intCast(end);
            c.pango_attr_list_insert(attrs, keep);
        }
        start = end;
    }
    c.pango_layout_set_attributes(layout, attrs);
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
    setBreaks(layout, text);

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
        if (y0 < 0 or y1 <= y0) return error.FileTooBig;
        row.* = .{
            .line = line,
            .start = start,
            .end = text.len,
            .x_units = logical.x,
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

fn cursorX(self: *const Source, offset: usize) f64 {
    var strong: c.PangoRectangle = undefined;
    c.pango_layout_get_cursor_pos(self.layout, @intCast(offset), &strong, null);
    return pixels(strong.x);
}

pub fn caret(self: *const Source, offset: usize) Caret {
    if (self.rows.len == 0) return .{ .x = 0, .y = 0, .height = 0 };
    const row = self.rows[self.rowOf(offset)];
    return .{ .x = self.cursorX(@min(offset, row.end)), .y = row.y, .height = row.height };
}

fn hitEdges(self: *const Source, row: Row, local_x: c_int) [2]usize {
    var index: c_int = undefined;
    var trailing: c_int = undefined;
    _ = c.pango_layout_line_x_to_index(row.line, local_x, &index, &trailing);

    // Pango's trailing count is in characters, not bytes. Snap either
    // edge to the editor's extended grapheme, staying on this visual row.
    const text = c.pango_layout_get_text(self.layout)[row.start..row.end];
    const at = std.math.clamp(@as(usize, @intCast(index)), row.start, row.end) - row.start;
    const before = row.start + if (grapheme.isBoundary(text, at)) at else grapheme.previous(text, at);
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = at };
    var remaining = trailing;
    while (remaining > 1) : (remaining -= 1) {
        _ = it.nextCodepoint() orelse break;
    }
    const after = row.start + grapheme.next(text, it.i);
    return if (trailing != 0) .{ after, before } else .{ before, after };
}

fn hitRow(self: *const Source, row: Row, x: f64) usize {
    const units = @round(x * c.PANGO_SCALE);
    const target: c_int = @intFromFloat(std.math.clamp(units, std.math.minInt(c_int), std.math.maxInt(c_int)));
    const local_x = target -| row.x_units;
    const right = self.hitEdges(row, local_x);
    var nearest = right[0];
    var distance = @abs(self.cursorX(nearest) - x);
    if (distance == 0) return nearest;
    // At a bidi run boundary the two adjacent glyphs can give different
    // offsets. Prefer the edge corresponding to the displayed strong caret.
    const left = self.hitEdges(row, local_x -| 1);
    for ([_]usize{ right[1], left[0], left[1] }) |edge| {
        if (edge == nearest) continue;
        const d = @abs(self.cursorX(edge) - x);
        if (d < distance) {
            nearest = edge;
            distance = d;
        }
    }
    return nearest;
}

pub fn hit(self: *const Source, x: f64, y: f64) usize {
    if (self.rows.len == 0 or y < 0) return 0;
    if (y >= self.height()) return self.rows[self.rows.len - 1].end;
    return self.hitRow(self.rows[self.rowAt(y)], x);
}

pub fn navigate(self: *const Source, offset: usize, motion: Motion, preferred_x: f64) usize {
    if (self.rows.len == 0) return 0;
    const i = self.rowOf(offset);
    return switch (motion) {
        .home => self.rows[i].start,
        .end => self.rows[i].end,
        .up => if (i == 0) 0 else self.hitRow(self.rows[i - 1], preferred_x),
        .down => if (i + 1 == self.rows.len) self.rows[i].end else self.hitRow(self.rows[i + 1], preferred_x),
    };
}

pub fn draw(self: *const Source, cr: *c.cairo_t, editor: *const Editor, top: f64, bottom: f64) void {
    if (bottom <= top or top >= self.height() or bottom <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    for (self.rows[self.rowAt(top)..]) |row| {
        if (row.y >= bottom) break;
        row.drawSelection(cr, editor.selection);
        c.cairo_set_source_rgb(cr, 0.94, 0.92, 0.86);
        c.cairo_move_to(cr, pixels(row.x_units), row.baseline);
        c.pango_cairo_show_layout_line(cr, row.line);
        const cursor = editor.selection.cursor;
        if (row.start <= cursor and cursor <= row.end) {
            c.cairo_rectangle(cr, self.cursorX(cursor), row.y, 1.5, row.height);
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

test "vertical motion retains preferred x past a short row and respects soft wraps" {
    const context = c.pango_font_map_create_context(c.pango_cairo_font_map_get_default()).?;
    defer c.g_object_unref(context);
    var editor = try Editor.init(testing.allocator, "abcdef\r\nx\rfedcba\n");
    defer editor.deinit();
    var source: Source = .{};
    defer source.deinit();
    try source.update(testing.allocator, context, &editor, 400);
    const x = source.caret(4).x;
    try testing.expectEqual(9, source.navigate(4, .down, x));
    try testing.expectEqual(14, source.navigate(9, .down, x));
    try testing.expectEqual(9, source.navigate(14, .up, x));
    try testing.expectEqual(4, source.navigate(9, .up, x));
    try testing.expectEqual(10, source.navigate(14, .home, x));
    try testing.expectEqual(6, source.navigate(4, .end, x));
    try source.update(testing.allocator, context, &editor, @intFromFloat(source.caret(3).x + 1));
    const wrap = source.anchorAt(source.caret(0).height);
    try testing.expect(wrap > 0 and wrap < 6);
    try testing.expectEqual(wrap, source.navigate(0, .down, 0));
    try testing.expectEqual(wrap, source.navigate(wrap, .home, 0));
    try testing.expectEqual(wrap - 1, source.navigate(0, .end, 0));
}

test "combining marks on spaces, ZWJ emoji and bidi text after a NUL retain their source positions" {
    const context = c.pango_font_map_create_context(c.pango_cairo_font_map_get_default()).?;
    defer c.g_object_unref(context);
    const prefix = " \u{301}#\r\n";
    const emoji = "👩🏽‍💻";
    const text = prefix ++ emoji ++ "e\u{301}\x00aשלום!🇨🇧🇷🇨\n";
    var editor = try Editor.init(testing.allocator, text);
    defer editor.deinit();
    var source: Source = .{};
    defer source.deinit();
    for ([_]c_int{ 1, 256 }) |width| {
        try source.update(testing.allocator, context, &editor, width);
        try expectGeometry(&source, text);
        if (width == 1) try testing.expect(source.yAt(prefix.len) < source.yAt(prefix.len + emoji.len));
        try testing.expectEqual(text.len, source.anchorAt(source.height() - 1));
        try testing.expectEqualStrings(text, editor.bytes());
    }
}

fn expectGeometry(source: *const Source, text: []const u8) !void {
    var top: f64 = 0;
    while (top < source.height()) {
        errdefer std.debug.print("visual row at y={d}\n", .{top});
        const start = source.anchorAt(top);
        try testing.expect(grapheme.isBoundary(text, start));
        try testing.expect(grapheme.isBoundary(text, source.navigate(start, .end, 0)));
        const pos = source.caret(start);
        try testing.expect(pos.y == top and pos.height > 0);
        top += pos.height;
    }
    var offset: usize = 0;
    while (true) {
        errdefer std.debug.print("source byte {d}\n", .{offset});
        const pos = source.caret(offset);
        try testing.expect(pos.height > 0 and pos.y >= 0 and pos.y + pos.height <= source.height());
        const y = pos.y + pos.height / 2;
        const anchor = source.anchorAt(y);
        try testing.expect(anchor <= offset and grapheme.isBoundary(text, anchor));
        try testing.expectEqual(pos.y, source.yAt(anchor));
        const back = source.hit(pos.x, y);
        try testing.expect(grapheme.isBoundary(text, back));
        // Several legal offsets may have exactly the same caret geometry.
        if (back != offset) try testing.expectEqual(pos, source.caret(back));
        if (offset == text.len) break;
        offset = grapheme.next(text, offset);
    }
}

test "generated source geometry, hit tests and movement preserve grapheme boundaries and bytes" {
    try @import("properties.zig").check(128, sourceCase);
}

fn sourceCase(random: std.Random) !void {
    const tokens = [_][]const u8{
        "#",       "*x*",      " ",        "\t",       "abc",      "e\u{301}",
        "ç",
        "界",
        "🇧🇷",
        "👩🏽‍💻",
        "שלום",
        "\n",      "\r",       "\r\n",     "\x00",
        "क्षि",
        "🇨",
        "🧑‍🤝‍🧑",
        "\u{301}", "\u{200d}", "\u{200b}", "\u{2028}", "\u{2029}",
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    for (0..random.intRangeAtMost(usize, 0, 32)) |_| {
        try bytes.appendSlice(testing.allocator, tokens[random.uintLessThan(usize, tokens.len)]);
    }
    const text = bytes.items;
    const width = random.intRangeAtMost(c_int, 1, 280);
    errdefer std.debug.print("source width {d}, bytes {any}\n", .{ width, text });
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, width, 120).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    const context = c.pango_cairo_create_context(cr).?;
    defer c.g_object_unref(context);
    var editor = try Editor.init(testing.allocator, text);
    defer editor.deinit();
    var source: Source = .{};
    defer source.deinit();
    try source.update(testing.allocator, context, &editor, width);
    try expectGeometry(&source, text);
    const layout = source.layout;
    const width_px: f64 = @floatFromInt(width);
    var preferred_x = random.float(f64) * width_px;
    for (0..24) |step| {
        const x = random.float(f64) * (width_px + 80) - 40;
        const y = random.float(f64) * (source.height() + 80) - 40;
        const cursor = editor.selection.cursor;
        const motion = random.enumValue(Motion);
        errdefer std.debug.print("movement {d}: {s} at byte {d}, hit ({d}, {d})\n", .{ step, @tagName(motion), cursor, x, y });
        const anchor = source.hit(x, y);
        const moved = source.navigate(cursor, motion, preferred_x);
        try testing.expect(grapheme.isBoundary(text, anchor) and grapheme.isBoundary(text, moved));
        const before = source.caret(cursor);
        const after = source.caret(moved);
        switch (motion) {
            .up => try testing.expect(after.y + after.height == before.y or moved == 0),
            .down => try testing.expect(after.y == before.y + before.height or moved == text.len),
            .home => try testing.expect(after.y == before.y and moved <= cursor),
            .end => try testing.expect(after.y == before.y and moved >= cursor),
        }
        if (motion == .home or motion == .end) preferred_x = after.x;
        try editor.select(anchor, moved);
        const selected = editor.selection;
        try source.update(testing.allocator, context, &editor, width);
        try testing.expectEqual(layout, source.layout);
        c.cairo_save(cr);
        c.cairo_translate(cr, 0, -y);
        source.draw(cr, &editor, y, y + 120);
        c.cairo_restore(cr);
        try testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
        try testing.expectEqual(selected, editor.selection);
        try testing.expectEqualStrings(text, editor.bytes());
    }
}
