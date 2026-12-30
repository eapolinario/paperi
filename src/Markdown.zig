//! Inert text and byte ranges for the reader. No node or source pointer escapes parsing.
const std = @import("std");
const c = @import("native");
const Buffer = @import("Buffer.zig");
const Markdown = @This();
const Allocator = std.mem.Allocator;

allocator: Allocator,
blocks: std.ArrayList(Block) = .empty,

pub const Style = struct {
    italic: bool = false,
    bold: bool = false,
    mono: bool = false,
    link: bool = false,
};

pub const Run = struct {
    start: usize,
    end: usize,
    source_start: usize,
    source_end: usize,
    style: Style,
};

pub const Marker = struct {
    number: ?usize,
    delimiter: u8,
};

pub const Block = struct {
    pub const Kind = union(enum) { prose, heading: u8, code, rule };

    kind: Kind,
    source: usize,
    quotes: usize = 0,
    lists: usize = 0,
    marker: ?Marker = null,
    tight: bool = false,
    text: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,

    fn append(self: *Block, allocator: Allocator, text: []const u8, start: usize, end: usize, style: Style) !void {
        if (text.len == 0) return;
        const at = self.text.items.len;
        try self.text.appendSlice(allocator, text);
        // cmark omits positions on breaks and can adjust columns after tabs or escapes.
        const previous = if (self.runs.getLastOrNull()) |run| run.source_end else self.source;
        try self.runs.append(allocator, .{
            .start = at,
            .end = at + text.len,
            .source_start = @max(previous, start),
            .source_end = @max(previous, start, end),
            .style = style,
        });
    }

    /// Ordinary text maps byte for byte. Entities and escapes only have a
    /// source range, so interpolate within their run, never across hidden URLs.
    pub fn sourceAt(self: *const Block, index: usize) usize {
        if (index == 0 or self.runs.items.len == 0) return self.source;
        const n = std.sort.partitionPoint(Run, self.runs.items, index, startsBefore);
        const run = self.runs.items[n - 1];
        const delta = @as(u128, index - run.start) * (run.source_end - run.source_start);
        return run.source_start + @as(usize, @intCast(delta / (run.end - run.start)));
    }

    fn startsBefore(index: usize, run: Run) bool {
        return run.start <= index;
    }
};

pub fn init(allocator: Allocator, buffer: *const Buffer) !Markdown {
    const bytes = buffer.bytes();
    if (bytes.len == 0) return .{ .allocator = allocator };
    const root = c.cmark_parse_document(bytes.ptr, bytes.len, c.CMARK_OPT_DEFAULT) orelse
        return plain(allocator, bytes);
    defer c.cmark_node_free(root);
    const iter = c.cmark_iter_new(root) orelse return plain(allocator, bytes);
    defer c.cmark_iter_free(iter);

    var doc: Markdown = .{ .allocator = allocator };
    errdefer doc.deinit();
    var state: State = .{};
    defer state.lists.deinit(allocator);
    var emphasis: usize = 0;
    var strong: usize = 0;
    var links: usize = 0;
    while (true) {
        const event = c.cmark_iter_next(iter);
        if (event == c.CMARK_EVENT_DONE) break;
        const enter = event == c.CMARK_EVENT_ENTER;
        const node = c.cmark_iter_get_node(iter).?;
        const kind = c.cmark_node_get_type(node);
        switch (kind) {
            c.CMARK_NODE_BLOCK_QUOTE => {
                changeDepth(&state.quotes, enter);
                if (enter and c.cmark_node_first_child(node) == null)
                    try state.begin(&doc, .prose, lineStart(buffer, node));
            },
            c.CMARK_NODE_LIST => if (enter) {
                // An item can start with another list instead of a paragraph.
                if (state.marker != null) try state.begin(&doc, .prose, state.item_start);
                try state.lists.append(allocator, .{
                    .number = if (c.cmark_node_get_list_type(node) == c.CMARK_ORDERED_LIST)
                        @intCast(c.cmark_node_get_list_start(node))
                    else
                        null,
                    .delimiter = if (c.cmark_node_get_list_delim(node) == c.CMARK_PAREN_DELIM) ')' else '.',
                    .tight = c.cmark_node_get_list_tight(node) != 0,
                });
            } else {
                _ = state.lists.pop();
            },
            c.CMARK_NODE_ITEM => if (enter) {
                const list = &state.lists.items[state.lists.items.len - 1];
                state.item_start = lineStart(buffer, node);
                state.marker = .{ .number = list.number, .delimiter = list.delimiter };
                if (list.number) |*n| n.* += 1;
                if (c.cmark_node_first_child(node) == null)
                    try state.begin(&doc, .prose, state.item_start);
            },
            c.CMARK_NODE_PARAGRAPH, c.CMARK_NODE_HEADING => if (enter) {
                const level = c.cmark_node_get_heading_level(node);
                try state.begin(&doc, if (level == 0) .prose else .{ .heading = @intCast(level) }, lineStart(buffer, node));
            },
            c.CMARK_NODE_THEMATIC_BREAK => try state.begin(&doc, .rule, lineStart(buffer, node)),
            c.CMARK_NODE_CODE_BLOCK, c.CMARK_NODE_HTML_BLOCK => {
                try state.begin(&doc, .code, lineStart(buffer, node));
                try doc.literalLines(buffer, node);
            },
            c.CMARK_NODE_EMPH, c.CMARK_NODE_IMAGE => changeDepth(&emphasis, enter),
            c.CMARK_NODE_STRONG => changeDepth(&strong, enter),
            c.CMARK_NODE_LINK => changeDepth(&links, enter),
            c.CMARK_NODE_TEXT, c.CMARK_NODE_CODE, c.CMARK_NODE_HTML_INLINE, c.CMARK_NODE_LINEBREAK, c.CMARK_NODE_SOFTBREAK => {
                const text = switch (kind) {
                    c.CMARK_NODE_SOFTBREAK => " ",
                    c.CMARK_NODE_LINEBREAK => "\n",
                    else => std.mem.span(c.cmark_node_get_literal(node)),
                };
                const start = position(buffer, c.cmark_node_get_start_line(node), c.cmark_node_get_start_column(node) - 1);
                const end = position(buffer, c.cmark_node_get_end_line(node), c.cmark_node_get_end_column(node));
                try doc.last().append(allocator, text, start, end, .{
                    .italic = emphasis > 0,
                    .bold = strong > 0,
                    .mono = kind == c.CMARK_NODE_CODE or kind == c.CMARK_NODE_HTML_INLINE,
                    .link = links > 0,
                });
            },
            else => {},
        }
    }
    return doc;
}

pub fn deinit(self: *Markdown) void {
    for (self.blocks.items) |*block| {
        block.text.deinit(self.allocator);
        block.runs.deinit(self.allocator);
    }
    self.blocks.deinit(self.allocator);
}

const State = struct {
    const List = struct { number: ?usize, delimiter: u8, tight: bool };
    lists: std.ArrayList(List) = .empty,
    quotes: usize = 0,
    marker: ?Marker = null,
    item_start: usize = 0,

    fn begin(self: *State, doc: *Markdown, kind: Block.Kind, source: usize) !void {
        try doc.blocks.append(doc.allocator, .{
            .kind = kind,
            .source = if (self.marker != null) self.item_start else source,
            .quotes = self.quotes,
            .lists = self.lists.items.len,
            .marker = self.marker,
            .tight = if (self.lists.getLastOrNull()) |list| list.tight else false,
        });
        self.marker = null;
    }
};

fn changeDepth(depth: *usize, enter: bool) void {
    if (enter) depth.* += 1 else depth.* -= 1;
}

fn last(self: *Markdown) *Block {
    return &self.blocks.items[self.blocks.items.len - 1];
}

fn lineStart(buffer: *const Buffer, node: *c.cmark_node) usize {
    return position(buffer, c.cmark_node_get_start_line(node), 0);
}

// cmark uses one-based lines and byte columns in normalized input. Buffer
// already knows the actual line starts, including mixed CR, LF and CRLF.
fn position(buffer: *const Buffer, line: c_int, column: c_int) usize {
    if (line <= 0) return 0;
    const bytes = buffer.bytes();
    const n: usize = @intCast(line);
    const start = buffer.lineStart(n - 1) orelse return bytes.len;
    const limit = buffer.lineStart(n) orelse bytes.len;
    var at = @min(limit, start + @as(usize, @intCast(@max(0, column))));
    while (at < bytes.len and bytes[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

fn literalLines(self: *Markdown, buffer: *const Buffer, node: *c.cmark_node) !void {
    const literal = std.mem.span(c.cmark_node_get_literal(node));
    var rest = std.mem.cutSuffix(u8, literal, "\n") orelse literal;
    var line: usize = @intCast(c.cmark_node_get_start_line(node));
    const start = position(buffer, @intCast(line), c.cmark_node_get_start_column(node) - 1);
    const source = buffer.bytes()[start..];
    // Indented code can itself start with a fence. Only skip an opener
    // when the node spans an extra source line beyond its literal text.
    const marker = std.mem.startsWith(u8, source, "```") or std.mem.startsWith(u8, source, "~~~");
    if (marker and line + std.mem.countScalar(u8, rest, '\n') < c.cmark_node_get_end_line(node)) line += 1;
    while (rest.len > 0) : (line += 1) {
        const n = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        const from = buffer.lineStart(line - 1) orelse buffer.bytes().len;
        const to = buffer.lineStart(line) orelse buffer.bytes().len;
        try self.last().append(self.allocator, rest[0..n], from, to, .{});
        rest = rest[n..];
    }
}

fn plain(allocator: Allocator, text: []const u8) !Markdown {
    var doc: Markdown = .{ .allocator = allocator };
    errdefer doc.deinit();
    try doc.blocks.append(allocator, .{ .kind = .code, .source = 0 });
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, text, start, 0)) |i| {
        try doc.last().append(allocator, text[start..i], start, i, .{});
        try doc.last().append(allocator, "�", i, i + 1, .{});
        start = i + 1;
    }
    try doc.last().append(allocator, text[start..], start, text.len, .{});
    return doc;
}

const testing = std.testing;

test "native text contains labels, image descriptions and literal HTML, never destinations" {
    const note =
        \\# A *quiet **note***
        \\
        \\[read](https://example.invalid) ![my `cat`](file:cat)
        \\<b>both</b> &amp; two\
        \\lines
        \\
        \\<script>literal()</script>
    ;
    var buffer = try Buffer.init(testing.allocator, note);
    defer buffer.deinit();
    var doc = try init(testing.allocator, &buffer);
    defer doc.deinit();
    const blocks = doc.blocks.items;
    try testing.expectEqual(3, blocks.len);
    try testing.expectEqual(1, blocks[0].kind.heading);
    try testing.expectEqualStrings("A quiet note", blocks[0].text.items);
    try testing.expectEqual(Style{ .italic = true, .bold = true }, blocks[0].runs.getLast().style);
    try testing.expectEqualStrings("read my cat <b>both</b> & two\nlines", blocks[1].text.items);
    try testing.expect(blocks[1].runs.items[0].style.link);
    try testing.expectEqual(Style{ .italic = true, .mono = true }, blocks[1].runs.items[3].style);
    try testing.expectEqualStrings("<script>literal()</script>", blocks[2].text.items);
}

test "nested lists keep their own counters and quoted code keeps its lines" {
    const note = "> 8) first\r\n>    - inside\r> 9) second\n>\n> ```zig\r\n> a\n> b\r\n> ```\n\n---";
    var buffer = try Buffer.init(testing.allocator, note);
    defer buffer.deinit();
    var doc = try init(testing.allocator, &buffer);
    defer doc.deinit();
    const blocks = doc.blocks.items;
    try testing.expectEqual(5, blocks.len);
    try testing.expectEqual(8, blocks[0].marker.?.number);
    try testing.expectEqual(2, blocks[1].lists);
    try testing.expectEqual(null, blocks[1].marker.?.number);
    try testing.expectEqual(9, blocks[2].marker.?.number);
    try testing.expectEqual(')', blocks[2].marker.?.delimiter);
    try testing.expectEqual(1, blocks[3].quotes);
    try testing.expect(blocks[3].kind == .code);
    try testing.expectEqualStrings("a\nb", blocks[3].text.items);
    try testing.expectEqual(std.mem.find(u8, note, "> b").?, blocks[3].sourceAt(2));
    try testing.expect(blocks[4].kind == .rule);
}

test "parser fallback keeps markup inert and renders past embedded NUL" {
    var doc = try plain(testing.allocator, "<b>\x00**raw**");
    defer doc.deinit();
    try testing.expectEqualStrings("<b>�**raw**", doc.last().text.items);
}
