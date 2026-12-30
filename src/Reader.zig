//! Read-only Markdown column. All coordinates are in document pixels.
const std = @import("std");
const c = @import("native");
const Editor = @import("Editor.zig");
const Markdown = @import("Markdown.zig");
const Reader = @This();
const Allocator = std.mem.Allocator;

editor: ?*const Editor = null,
revision: u64 = 0,
document: ?Markdown = null,
page: ?Page = null,

pub fn update(self: *Reader, allocator: Allocator, context: *c.PangoContext, editor: *const Editor, width: c_int) !void {
    const column = std.math.clamp(width, 1, @divTrunc(std.math.maxInt(c_int), c.PANGO_SCALE));
    if (self.editor == editor and self.revision == editor.revision) {
        const page = &self.page.?;
        if (page.width == column and page.context == context and page.serial == c.pango_context_get_serial(context)) return;
        const resized = try Page.init(allocator, context, column, &self.document.?, editor.bytes());
        page.deinit();
        page.* = resized;
        return;
    }

    var document = try Markdown.init(allocator, &editor.buffer);
    errdefer document.deinit();
    const page = try Page.init(allocator, context, column, &document, editor.bytes());
    self.deinit();
    self.* = .{ .editor = editor, .revision = editor.revision, .document = document, .page = page };
}

pub fn deinit(self: *Reader) void {
    if (self.page) |*page| page.deinit();
    if (self.document) |*doc| doc.deinit();
    self.* = .{};
}

pub fn height(self: *const Reader) f64 {
    return if (self.page) |*page| page.total else 0;
}

pub fn anchorAt(self: *const Reader, y: f64) usize {
    const page = &(self.page orelse return 0);
    if (page.lines.items.len == 0) return 0;
    return page.lines.items[page.lineAt(y)].source;
}

pub fn yAt(self: *const Reader, offset: usize) f64 {
    const page = &(self.page orelse return 0);
    if (page.lines.items.len == 0) return 0;
    const n = std.sort.partitionPoint(Line, page.lines.items, offset, Line.beforeByte);
    return page.lines.items[n -| 1].top;
}

pub fn draw(self: *const Reader, cr: *c.cairo_t, top: f64, bottom: f64) void {
    const page = &(self.page orelse return);
    if (bottom <= top or top >= page.total or bottom <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, 0, top, pixels(page.width), bottom - top);
    c.cairo_clip(cr);
    var current: ?usize = null;
    for (page.lines.items[page.lineAt(top)..]) |line| {
        if (line.top >= bottom) break;
        if (current != line.block) {
            current = line.block;
            const block = &self.document.?.blocks.items[line.block];
            page.blocks.items[line.block].paint(cr, block, pixels(page.width));
            if (block.kind == .cell) {
                const row = page.blocks.items[line.block..][0..block.kind.cell.columns];
                for (row) |cell| cell.paintCell(cr);
            }
        }
        if (line.text) |text| {
            c.cairo_move_to(cr, line.x, line.baseline);
            c.pango_cairo_show_layout_line(cr, text);
        }
    }
}

const Line = struct {
    // Borrowed from the block's immutable layout. Table lines only anchor
    // the row; its cells paint their own layouts once per visible row.
    text: ?*c.PangoLayoutLine = null,
    block: usize,
    source: usize,
    top: f64,
    x: f64 = 0,
    baseline: f64 = 0,

    fn beforeY(y: f64, line: Line) bool {
        return line.top <= y;
    }

    fn beforeByte(offset: usize, line: Line) bool {
        return line.source <= offset;
    }
};

const Page = struct {
    allocator: Allocator,
    context: *c.PangoContext,
    serial: c_uint,
    width: c_int,
    blocks: std.ArrayList(Box) = .empty,
    lines: std.ArrayList(Line) = .empty,
    total: f64 = 0,

    fn init(allocator: Allocator, context: *c.PangoContext, width: c_int, doc: *const Markdown, source: []const u8) !Page {
        var page: Page = .{
            .allocator = allocator,
            .context = context,
            .serial = c.pango_context_get_serial(context),
            .width = width,
        };
        errdefer page.deinit();
        var anchors: Anchors = .{ .iter = .{ .bytes = source, .i = 0 } };
        const blocks = doc.blocks.items;
        try page.blocks.ensureTotalCapacity(allocator, blocks.len);
        var i: usize = 0;
        while (i < blocks.len) {
            if (i > 0) page.total += gap(&blocks[i - 1], &blocks[i]);
            var end = i + 1;
            if (blocks[i].kind == .cell) {
                // cmark pads short rows and truncates long ones to the header.
                const columns = blocks[i].kind.cell.columns;
                end = i + columns;
                while (end < blocks.len and blocks[end].kind == .cell and !blocks[end].kind.cell.header)
                    end += columns;
            }
            for (blocks[i..end]) |*block| {
                page.blocks.appendAssumeCapacity(.{
                    .text = try layoutText(context, block),
                    .top = page.total,
                });
            }
            try page.wrap(i, blocks[i..end], &anchors);
            i = end;
        }
        return page;
    }

    fn deinit(self: *Page) void {
        for (self.blocks.items) |box| {
            c.g_object_unref(box.text);
            if (box.marker) |marker| c.g_object_unref(marker);
        }
        self.blocks.deinit(self.allocator);
        self.lines.deinit(self.allocator);
    }

    fn lineAt(self: *const Page, y: f64) usize {
        return std.sort.partitionPoint(Line, self.lines.items, y, Line.beforeY) -| 1;
    }

    fn wrap(self: *Page, start: usize, blocks: []const Markdown.Block, anchors: *Anchors) !void {
        const block = &blocks[0];
        const box = &self.blocks.items[start];
        var marker_width: c_int = 0;
        if (block.marker) |marker| {
            var buffer: [32]u8 = undefined;
            const label = if (marker.number) |n|
                try std.fmt.bufPrint(&buffer, "{d}{c}", .{ n, marker.delimiter })
            else
                "•";
            box.marker = try layout(self.context, label, "Sans", 17, c.PANGO_WEIGHT_NORMAL);
            c.pango_layout_get_pixel_size(box.marker, &marker_width, null);
        }

        // Keep room for text even with a very narrow column or deep nesting.
        const quote: c_int = @intCast(@min(block.quotes * 22, @divTrunc(self.width, 3)));
        const list: c_int = @intCast(@min(block.lists * 32, self.width));
        const indent = @min(@divTrunc(self.width, 2), quote + @max(list, if (marker_width > 0) marker_width + 10 else 0));
        box.x = pixels(indent);
        box.quote = pixels(quote);
        box.marker_x = box.x - pixels(marker_width) - 10;
        if (block.kind == .cell) return self.wrapTable(start, blocks, indent, anchors);
        const pad = if (block.kind == .code) @min(15, @divTrunc(self.width - indent, 5)) else 0;
        const available = self.width - indent - 2 * pad;
        c.pango_layout_set_width(box.text, available * c.PANGO_SCALE);
        c.pango_layout_set_wrap(box.text, c.PANGO_WRAP_WORD_CHAR);
        const iter = c.pango_layout_get_iter(box.text) orelse return error.OutOfMemory;
        defer c.pango_layout_iter_free(iter);
        const leading: f64 = if (block.kind == .prose) 8 else 4;
        self.total += pixels(pad);
        var first = true;
        while (true) : (first = false) {
            const text = c.pango_layout_iter_get_line_readonly(iter).?;
            const index: usize = @intCast(c.pango_layout_line_get_start_index(text));
            var rect: c.PangoRectangle = undefined;
            c.pango_layout_line_get_pixel_extents(text, null, &rect);
            const rtl = c.pango_layout_line_get_resolved_direction(text) == c.PANGO_DIRECTION_RTL;
            const baseline = self.total - pixels(rect.y);
            if (first) box.placeMarker(baseline);
            try self.lines.append(self.allocator, .{
                .text = text,
                .block = start,
                .source = anchors.floor(block.sourceAt(index)),
                .top = if (first) box.top else self.total,
                .x = pixels(indent + pad + if (rtl) @max(0, available - rect.width) else 0),
                .baseline = baseline,
            });
            self.total += pixels(@max(1, rect.height));
            if (c.pango_layout_iter_next_line(iter) == 0) break;
            self.total += leading;
        }
        self.total += pixels(pad);
        box.bottom = self.total;
    }

    fn wrapTable(self: *Page, start: usize, blocks: []const Markdown.Block, indent: c_int, anchors: *Anchors) !void {
        const columns = blocks[0].kind.cell.columns;
        const boxes = self.blocks.items[start..][0..blocks.len];
        sizeColumns(boxes, columns, self.width - indent);
        var i: usize = 0;
        while (i < blocks.len) : (i += columns) {
            const row = boxes[i..][0..columns];
            row[0].quote = boxes[0].quote;
            var x = indent;
            var row_height: c_int = 0;
            var tallest: usize = 0;
            for (row, 0..) |*box, j| {
                box.x = pixels(x);
                box.top = self.total;
                box.cell_width = boxes[j].cell_width;
                x += box.cell_width;
                const h = box.wrapCell(blocks[i + j].kind.cell);
                if (h > row_height) {
                    row_height = h;
                    tallest = j;
                }
            }
            row[0].placeMarker(self.total + row_pad + pixels(c.pango_layout_get_baseline(row[0].text)) / c.PANGO_SCALE);
            try self.lines.append(self.allocator, .{
                .block = start + i,
                .source = anchors.floor(blocks[i].source),
                .top = self.total,
            });

            // Independent columns can wrap in different orders. Follow a
            // single cell down the row to keep both anchor searches monotone.
            const iter = c.pango_layout_get_iter(row[tallest].text) orelse return error.OutOfMemory;
            defer c.pango_layout_iter_free(iter);
            while (c.pango_layout_iter_next_line(iter) != 0) {
                const line = c.pango_layout_iter_get_line_readonly(iter).?;
                const index: usize = @intCast(c.pango_layout_line_get_start_index(line));
                const source = anchors.floor(blocks[i + tallest].sourceAt(index));
                if (source == self.lines.getLast().source) continue;
                var y: c_int = 0;
                c.pango_layout_iter_get_line_yrange(iter, &y, null);
                try self.lines.append(self.allocator, .{
                    .block = start + i,
                    .source = source,
                    .top = self.total + row_pad + pixels(y) / c.PANGO_SCALE,
                });
            }
            self.total += 2 * row_pad + pixels(@max(1, row_height));
            for (row) |*box| box.bottom = self.total;
        }
    }
};

const row_pad = 9;
const column_pad = 12;

// Keep a readable minimum when possible, then distribute remaining pixels
// according to each column's widest unwrapped cell. Reuse the header as scratch.
fn sizeColumns(boxes: []Box, columns: u16, available: c_int) void {
    const header = boxes[0..columns];
    const minimum: c_int = @min(84, @divTrunc(available, columns));
    for (boxes, 0..) |box, i| {
        var width: c_int = 0;
        c.pango_layout_get_pixel_size(box.text, &width, null);
        const weight = &header[i % columns].cell_width;
        weight.* = @max(weight.*, std.math.clamp(width, 0, available) + 2 * column_pad);
    }
    var total: i64 = 0;
    for (header) |box| total += box.cell_width;
    var extra = available - minimum * columns;
    for (header) |*box| {
        const share: c_int = @intCast(@divTrunc(@as(i64, extra) * box.cell_width, total));
        total -= box.cell_width;
        extra -= share;
        box.cell_width = minimum + share;
    }
}

const Box = struct {
    text: *c.PangoLayout,
    marker: ?*c.PangoLayout = null,
    marker_x: f64 = 0,
    marker_y: f64 = 0,
    top: f64,
    bottom: f64 = 0,
    x: f64 = 0,
    quote: f64 = 0,
    cell_width: c_int = 0,

    fn placeMarker(self: *Box, baseline: f64) void {
        if (self.marker) |marker| self.marker_y = baseline - pixels(c.pango_layout_get_baseline(marker)) / c.PANGO_SCALE;
    }

    fn inset(self: Box) c_int {
        return @min(column_pad, @divTrunc(self.cell_width, 6));
    }

    fn wrapCell(self: Box, cell: Markdown.Cell) c_int {
        const available = @max(1, self.cell_width - 2 * self.inset());
        c.pango_layout_set_width(self.text, available * c.PANGO_SCALE);
        c.pango_layout_set_wrap(self.text, c.PANGO_WRAP_WORD_CHAR);
        c.pango_layout_set_spacing(self.text, 4 * c.PANGO_SCALE);
        c.pango_layout_set_auto_dir(self.text, @intFromBool(cell.alignment == .auto));
        c.pango_layout_set_alignment(self.text, switch (cell.alignment) {
            .auto, .left => c.PANGO_ALIGN_LEFT,
            .center => c.PANGO_ALIGN_CENTER,
            .right => c.PANGO_ALIGN_RIGHT,
        });
        var h: c_int = 0;
        c.pango_layout_get_pixel_size(self.text, null, &h);
        return h;
    }

    fn paintCell(self: Box, cr: *c.cairo_t) void {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        // A single grapheme may still exceed a very narrow column.
        c.cairo_rectangle(cr, self.x, self.top, pixels(self.cell_width), self.bottom - self.top);
        c.cairo_clip(cr);
        c.cairo_move_to(cr, self.x + pixels(self.inset()), self.top + row_pad);
        c.pango_cairo_show_layout(cr, self.text);
    }

    fn paint(self: Box, cr: *c.cairo_t, block: *const Markdown.Block, width: f64) void {
        const h = self.bottom - self.top;
        if (block.kind == .code) {
            c.cairo_set_source_rgb(cr, 0.071, 0.067, 0.059);
            c.cairo_rectangle(cr, self.x, self.top, width - self.x, h);
            c.cairo_fill(cr);
        } else if (block.kind == .rule) {
            c.cairo_set_source_rgb(cr, 0.30, 0.28, 0.24);
            c.cairo_rectangle(cr, self.x, @floor(self.top + h / 2), width - self.x, 1);
            c.cairo_fill(cr);
        } else if (block.kind == .cell) {
            if (block.kind.cell.header) {
                c.cairo_set_source_rgb(cr, 0.10, 0.09, 0.075);
                c.cairo_rectangle(cr, self.x, self.top, width - self.x, h);
                c.cairo_fill(cr);
                c.cairo_set_source_rgb(cr, 0.42, 0.37, 0.29);
            } else {
                c.cairo_set_source_rgb(cr, 0.18, 0.17, 0.15);
            }
            c.cairo_rectangle(cr, self.x, self.bottom - 1, width - self.x, 1);
            c.cairo_fill(cr);
        }
        if (self.quote > 0) {
            c.cairo_set_source_rgb(cr, 0.42, 0.37, 0.29);
            var x: f64 = 0;
            while (x < self.quote) : (x += 22)
                c.cairo_rectangle(cr, x, self.top, 2, h);
            c.cairo_fill(cr);
        }
        if (self.marker) |marker| {
            c.cairo_set_source_rgb(cr, 0.78, 0.69, 0.54);
            c.cairo_move_to(cr, self.marker_x, self.marker_y);
            c.pango_cairo_show_layout(cr, marker);
        }
        if (block.kind == .heading)
            c.cairo_set_source_rgb(cr, 0.99, 0.96, 0.90)
        else if (block.quotes > 0)
            c.cairo_set_source_rgb(cr, 0.82, 0.79, 0.73)
        else
            c.cairo_set_source_rgb(cr, 0.93, 0.91, 0.86);
    }
};

fn gap(previous: *const Markdown.Block, block: *const Markdown.Block) f64 {
    if (block.kind == .heading) return 32;
    if (previous.kind == .heading) return if (previous.kind.heading == 1) 20 else 12;
    if (previous.lists > 0 and block.lists > 0) return if (block.tight) 7 else 14;
    return 19;
}

fn pixels(value: c_int) f64 {
    return @floatFromInt(value);
}

fn layout(context: *c.PangoContext, text: []const u8, family: [*:0]const u8, size: f64, weight: c.PangoWeight) !*c.PangoLayout {
    const len = std.math.cast(c_int, text.len) orelse return error.TextTooLong;
    const font = c.pango_font_description_new() orelse return error.OutOfMemory;
    defer c.pango_font_description_free(font);
    c.pango_font_description_set_family(font, family);
    c.pango_font_description_set_weight(font, weight);
    c.pango_font_description_set_absolute_size(font, size * c.PANGO_SCALE);
    const result = c.pango_layout_new(context) orelse return error.OutOfMemory;
    c.pango_layout_set_font_description(result, font);
    c.pango_layout_set_text(result, text.ptr, len);
    return result;
}

fn layoutText(context: *c.PangoContext, block: *const Markdown.Block) !*c.PangoLayout {
    const text = block.text.items;
    const sizes = [_]f64{ 36, 29, 25, 22, 20, 19 };
    const result = switch (block.kind) {
        .heading => |level| try layout(context, text, "Serif", sizes[level - 1], c.PANGO_WEIGHT_BOLD),
        .code => return layout(context, text, "Monospace", 16, c.PANGO_WEIGHT_NORMAL),
        .cell => |cell| try layout(context, text, "Sans", 17, if (cell.header) c.PANGO_WEIGHT_BOLD else c.PANGO_WEIGHT_NORMAL),
        .prose, .rule => try layout(context, text, "Sans", 19, c.PANGO_WEIGHT_NORMAL),
    };
    errdefer c.g_object_unref(result);
    const attrs = c.pango_attr_list_new() orelse return error.OutOfMemory;
    defer c.pango_attr_list_unref(attrs);
    for (block.runs.items) |run| {
        if (run.style.bold) attribute(attrs, run, c.pango_attr_weight_new(c.PANGO_WEIGHT_BOLD));
        if (run.style.italic) attribute(attrs, run, c.pango_attr_style_new(c.PANGO_STYLE_ITALIC));
        if (run.style.mono) {
            attribute(attrs, run, c.pango_attr_family_new("Monospace"));
            attribute(attrs, run, c.pango_attr_scale_new(0.9));
            attribute(attrs, run, c.pango_attr_background_new(0x1e1e, 0x1b1b, 0x1616));
        }
        if (run.style.link) {
            attribute(attrs, run, c.pango_attr_foreground_new(0xeaea, 0xcbcb, 0x9797));
            attribute(attrs, run, c.pango_attr_underline_new(c.PANGO_UNDERLINE_SINGLE));
        }
    }
    c.pango_layout_set_attributes(result, attrs);
    return result;
}

fn attribute(attrs: *c.PangoAttrList, run: Markdown.Run, attr: [*c]c.PangoAttribute) void {
    attr.*.start_index = @intCast(run.start);
    attr.*.end_index = @intCast(run.end);
    c.pango_attr_list_insert(attrs, attr);
}

// Interpolated positions can fall inside a grapheme. Scan once in display
// order instead of rescanning a long source line for every soft wrap.
const Anchors = struct {
    iter: std.unicode.Utf8Iterator,
    boundary: usize = 0,
    previous: i32 = 0,
    state: i32 = 0,

    extern fn utf8proc_grapheme_break_stateful(left: i32, right: i32, state: *i32) bool;

    fn floor(self: *Anchors, offset: usize) usize {
        while (self.iter.i <= offset) {
            const at = self.iter.i;
            const right = self.iter.nextCodepoint() orelse {
                self.boundary = at;
                break;
            };
            if (at == 0 or utf8proc_grapheme_break_stateful(self.previous, right, &self.state))
                self.boundary = at;
            self.previous = right;
        }
        return self.boundary;
    }
};

const testing = std.testing;

fn testContext() !*c.PangoContext {
    return c.pango_font_map_create_context(c.pango_cairo_font_map_get_default()) orelse error.OutOfMemory;
}

test "README shortcuts render as separate rows without pipe or delimiter syntax" {
    const source =
        \\| Action | Shortcut |
        \\| --- | --- |
        \\| Switch between View and Edit | `Ctrl+E` |
        \\| Scroll in View | Arrow keys, `Space`, `Shift+Space`, `Page Up` / `Page Down` |
        \\| Move and select in Edit | Arrows, `Home` / `End`, hold `Shift` to extend, or drag |
        \\| Select all, copy, cut, paste in Edit | `Ctrl+A`, `Ctrl+C`, `Ctrl+X`, `Ctrl+V` |
        \\| Undo or redo in Edit | `Ctrl+Z`, `Ctrl+Shift+Z` or `Ctrl+Y` |
        \\| Save to the original file | `Ctrl+S` |
        \\| Close | `Ctrl+W` or `Ctrl+Q` |
    ;
    const context = try testContext();
    defer c.g_object_unref(context);
    var editor = try Editor.init(testing.allocator, source);
    defer editor.deinit();
    var view: Reader = .{};
    defer view.deinit();
    try view.update(testing.allocator, context, &editor, 700);
    for (view.document.?.blocks.items) |block| {
        try testing.expectEqual(null, std.mem.findScalar(u8, block.text.items, '|'));
        try testing.expectEqual(null, std.mem.find(u8, block.text.items, "---"));
    }
    const header = view.page.?.blocks.items[0..2];
    try testing.expectEqual(header[0].top, header[1].top);
    try testing.expect(header[0].x < header[1].x);
    const wide = view.height();
    try view.update(testing.allocator, context, &editor, 320);
    try testing.expect(view.height() > wide);
    var previous = view.yAt(0);
    for (2..editor.buffer.lineCount()) |i| {
        const start = editor.buffer.lineStart(i).?;
        const y = view.yAt(start);
        try testing.expect(y > previous);
        try testing.expectEqual(start, view.anchorAt(y));
        previous = y;
    }
    const scroll = editor.buffer.lineStart(3).?;
    const move = editor.buffer.lineStart(4).?;
    const anchor = view.anchorAt(view.yAt(move) - 1);
    try testing.expect(anchor > scroll and anchor < move);
    try view.update(testing.allocator, context, &editor, 700);
    try testing.expect(view.yAt(anchor) >= view.yAt(scroll) and view.yAt(anchor) < view.yAt(move));
    try testing.expectEqualStrings(source, editor.bytes());
}

test "View paints body text on the left, center and right of its columns" {
    const context = try testContext();
    defer c.g_object_unref(context);
    var editor = try Editor.init(testing.allocator, "A | B | C\n:--- | :---: | ---:\nX | X | X");
    defer editor.deinit();
    var view: Reader = .{};
    defer view.deinit();
    try view.update(testing.allocator, context, &editor, 600);
    const row = view.page.?.blocks.items[3..6];
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_A8, 600, @intFromFloat(view.height())).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    view.draw(cr, row[0].top, row[0].bottom - 1);
    c.cairo_surface_flush(surface);
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const data = c.cairo_image_surface_get_data(surface);
    for (row, 0..) |cell, alignment| {
        const left: usize = @intFromFloat(cell.x);
        const w: usize = @intCast(cell.cell_width);
        const top: usize = @intFromFloat(cell.top);
        const bottom: usize = @intFromFloat(cell.bottom - 1);
        var ink = false;
        for (top..bottom) |y| {
            for (0..w) |x| {
                if (data[y * stride + left + x] == 0) continue;
                try testing.expectEqual(alignment, 3 * x / w);
                ink = true;
            }
        }
        try testing.expect(ink);
    }
}

test "scrolling reuses layouts, resizing reflows long words and undo refreshes text" {
    const context = try testContext();
    defer c.g_object_unref(context);
    const word: [800][2]u8 = @splat("ï".*);
    const source = "# Title\r\n\r\n" ++ std.mem.asBytes(&word);
    var editor = try Editor.init(testing.allocator, source);
    defer editor.deinit();
    var view: Reader = .{};
    defer view.deinit();
    try view.update(testing.allocator, context, &editor, 700);
    const wide = view.height();
    const text = view.document.?.blocks.items.ptr;
    const lines = view.page.?.lines.items.ptr;
    try editor.select(0, 7);
    try view.update(testing.allocator, context, &editor, 700);
    try testing.expect(lines == view.page.?.lines.items.ptr);
    try view.update(testing.allocator, context, &editor, 120);
    try testing.expect(text == view.document.?.blocks.items.ptr);
    try testing.expect(view.height() > wide);
    const offset = view.anchorAt(view.height() / 2);
    try testing.expect(offset > source.len / 3 and offset < 2 * source.len / 3);
    try testing.expectEqual(offset, view.anchorAt(view.yAt(offset)));
    try editor.select(0, source.len);
    try editor.replaceSelection("");
    try view.update(testing.allocator, context, &editor, 120);
    try testing.expectEqual(0, view.height());
    try testing.expectEqual(0, view.anchorAt(100));
    try testing.expectEqual(0, view.yAt(source.len));
    try testing.expect(try editor.undo());
    try view.update(testing.allocator, context, &editor, 700);
    try testing.expectEqual(wide, view.height());
}

test "draw paints the visible passage without touching the rest of the surface" {
    const context = try testContext();
    defer c.g_object_unref(context);
    var editor = try Editor.init(testing.allocator, "# Above\n\n> - [*shown*](url) `here`\n\n---\n\n    below");
    defer editor.deinit();
    var view: Reader = .{};
    defer view.deinit();
    try view.update(testing.allocator, context, &editor, 320);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 320, 240).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    const top = view.yAt(std.mem.find(u8, editor.bytes(), ">").?);
    const bottom = view.yAt(std.mem.find(u8, editor.bytes(), "---").?);
    view.draw(cr, top, bottom);
    try testing.expect(c.cairo_status(cr) == c.CAIRO_STATUS_SUCCESS);
    c.cairo_surface_flush(surface);
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const data = c.cairo_image_surface_get_data(surface)[0 .. stride * 240];
    const start = @as(usize, @intFromFloat(top)) * stride;
    const end = @as(usize, @intFromFloat(bottom)) * stride;
    try testing.expect(std.mem.allEqual(u8, data[0..start], 0));
    try testing.expect(!std.mem.allEqual(u8, data[start..end], 0));
    try testing.expect(std.mem.allEqual(u8, data[end..], 0));
}

test "generated CommonMark preserves source, ordered runs and stable grapheme anchors after reflow" {
    try @import("properties.zig").check(128, documentCase);
}

test "generated pipe tables share column positions and row bounds after reflow" {
    try @import("properties.zig").check(64, tableCase);
}

fn tableCase(random: std.Random) !void {
    const delimiters = [_][]const u8{ "---", ":---", "---:", ":---:" };
    const cells = [_][]const u8{ "", "x", "e\u{301}東京", "👩🏽‍💻", "שלום", "one two three four five", "unbreakablelongword", "`x\\|y`", "**bold**", "[link](url)", "a \\| b" };
    const endings = [_][]const u8{ "\r", "\n", "\r\n" };
    const columns = random.intRangeAtMost(usize, 1, 5);
    const rows = random.intRangeAtMost(usize, 2, 6);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    for (0..rows) |i| {
        if (i > 0) try input.appendSlice(testing.allocator, endings[random.uintLessThan(usize, endings.len)]);
        try input.append(testing.allocator, '|');
        for (0..columns) |_| {
            const choices: []const []const u8 = if (i == 1) &delimiters else &cells;
            try input.appendSlice(testing.allocator, choices[random.uintLessThan(usize, choices.len)]);
            try input.append(testing.allocator, '|');
        }
    }
    try checkDocument(input.items, random.intRangeAtMost(c_int, 1, 700), (rows - 1) * columns);
}

fn documentCase(random: std.Random) !void {
    const prefixes = [_][]const u8{ "", "# ", "### ", "- ", "42) ", "> ", "> - ", "- > ", "    ", "```", "    ~~~", "---", "<div>" };
    const fragments = [_][]const u8{ "a", " ação ", "東京", "e\u{301}", "\u{308}", "🇧🇷", "👩🏽‍💻", "שלום", "عربي", "\x00", "\t", "\u{2028}" } ++
        [_][]const u8{ "**", "_", "`", "[", "![", "](url)", "[x](y)", "<b>", "&amp;", "\\*", "  ", " *a* ", "**`b`**", "==" };
    const endings = [_][]const u8{ "\r", "\n", "\r\n" };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    const count = random.uintLessThan(usize, 14);
    for (0..count) |i| {
        for (0..random.uintLessThan(usize, 4)) |_|
            try input.appendSlice(testing.allocator, if (random.boolean()) "> " else "- ");
        try input.appendSlice(testing.allocator, prefixes[random.uintLessThan(usize, prefixes.len)]);
        for (0..random.uintLessThan(usize, 10)) |_|
            try input.appendSlice(testing.allocator, fragments[random.uintLessThan(usize, fragments.len)]);
        if (i + 1 < count or random.boolean())
            try input.appendSlice(testing.allocator, endings[random.uintLessThan(usize, endings.len)]);
    }
    const width = if (random.boolean()) random.intRangeAtMost(c_int, 0, 100) else random.intRangeAtMost(c_int, 101, 850);
    try checkDocument(input.items, width, null);
}

fn checkDocument(source: []const u8, width: c_int, expected_cells: ?usize) !void {
    var editor = try Editor.init(testing.allocator, source);
    defer editor.deinit();
    try editor.select(source.len, 0);
    const context = try testContext();
    defer c.g_object_unref(context);
    var fresh: Reader = .{};
    defer fresh.deinit();
    var resized: Reader = .{};
    defer resized.deinit();
    try fresh.update(testing.allocator, context, &editor, width);
    try resized.update(testing.allocator, context, &editor, width + 200);
    try resized.update(testing.allocator, context, &editor, width);
    try testing.expectEqualStrings(source, editor.bytes());
    try testing.expectEqual(Editor.Selection{ .anchor = source.len, .cursor = 0 }, editor.selection);
    try testing.expectEqual(0, editor.revision);

    const blocks = fresh.document.?.blocks.items;
    const other = resized.document.?.blocks.items;
    try testing.expectEqual(blocks.len, other.len);
    if (expected_cells) |n| try testing.expectEqual(n, blocks.len);
    var source_end: usize = 0;
    for (blocks, other, 0..) |block, copy, i| {
        try testing.expectEqual(block.kind, copy.kind);
        try testing.expectEqualStrings(block.text.items, copy.text.items);
        const boxes = fresh.page.?.blocks.items;
        const box = boxes[i];
        if (expected_cells != null) {
            try testing.expect(block.kind == .cell);
            const columns = block.kind.cell.columns;
            if (i % columns > 0) {
                try testing.expectEqual(boxes[i - 1].top, box.top);
                try testing.expectEqual(boxes[i - 1].bottom, box.bottom);
                try testing.expectEqual(boxes[i - 1].x + pixels(boxes[i - 1].cell_width), box.x);
            }
            if ((i + 1) % columns == 0) try testing.expectEqual(pixels(width), box.x + pixels(box.cell_width));
            if (i >= columns) {
                try testing.expectEqual(boxes[i - columns].x, box.x);
                try testing.expect(boxes[i - columns].bottom <= box.top);
            }
            try testing.expectEqual(box.top, fresh.yAt(block.source));
            try testing.expectEqual(box.x, resized.page.?.blocks.items[i].x);
        }
        const laid_out = c.pango_layout_get_text(box.text);
        try testing.expectEqualStrings(block.text.items, std.mem.span(laid_out));
        try testing.expectEqual(block.runs.items.len, copy.runs.items.len);
        var end: usize = 0;
        for (block.runs.items, copy.runs.items) |run, again| {
            try testing.expectEqual(run, again);
            try testing.expectEqual(end, run.start);
            try testing.expect(run.start < run.end and run.end <= block.text.items.len);
            try testing.expect(std.unicode.utf8ValidateSlice(block.text.items[run.start..run.end]));
            try testing.expect(source_end <= run.source_start and run.source_start <= run.source_end);
            try testing.expect(run.source_end <= source.len);
            try testing.expect(std.unicode.utf8ValidateSlice(source[run.source_start..run.source_end]));
            end = run.end;
            source_end = run.source_end;
        }
        try testing.expectEqual(block.text.items.len, end);
    }

    try testing.expectEqual(fresh.height(), resized.height());
    const lines = fresh.page.?.lines.items;
    try testing.expectEqual(lines.len, resized.page.?.lines.items.len);
    var last_y: f64 = -1;
    var last_source: usize = 0;
    for (lines, resized.page.?.lines.items) |line, copy| {
        try testing.expectEqual(line.top, copy.top);
        try testing.expectEqual(line.x, copy.x);
        try testing.expectEqual(line.source, copy.source);
        try testing.expect(line.top > last_y and line.top < fresh.height());
        try testing.expect(line.source >= last_source and line.source <= source.len);
        try testing.expect(@import("grapheme.zig").isBoundary(source, line.source));
        try testing.expectEqual(line.source, fresh.anchorAt(line.top));
        try testing.expectEqual(line.source, fresh.anchorAt(fresh.yAt(line.source)));
        last_y = line.top;
        last_source = line.source;
    }
    last_y = 0;
    for (0..source.len + 1) |offset| {
        const y = fresh.yAt(offset);
        try testing.expect(y >= last_y and y <= fresh.height());
        last_y = y;
    }
}
