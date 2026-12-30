//! Extended grapheme navigation over valid UTF-8. All offsets count bytes.
const std = @import("std");

extern fn utf8proc_grapheme_break_stateful(left: i32, right: i32, state: *i32) bool;

pub fn isBoundary(text: []const u8, offset: usize) bool {
    if (offset >= text.len) return offset == text.len;
    return clusterAt(text, offset).start == offset;
}

pub fn next(text: []const u8, offset: usize) usize {
    if (offset >= text.len) return text.len;
    return clusterAt(text, offset).end;
}

pub fn previous(text: []const u8, offset: usize) usize {
    if (offset == 0) return 0;
    if (offset > text.len) return text.len;
    return clusterAt(text, offset - 1).start;
}

const Cluster = struct { start: usize, end: usize };

fn clusterAt(text: []const u8, byte: usize) Cluster {
    // LF always ends a cluster. Exclude the target byte from the search
    // so that an LF at that byte can still pair with a preceding CR.
    var start = if (std.mem.findScalarLast(u8, text[0..byte], '\n')) |lf| lf + 1 else 0;
    var iter: std.unicode.Utf8Iterator = .{ .bytes = text, .i = start };
    var left = iter.nextCodepoint().?;
    var state: i32 = 0;
    while (iter.i < text.len) {
        const pos = iter.i;
        const right = iter.nextCodepoint().?;
        if (utf8proc_grapheme_break_stateful(left, right, &state)) {
            if (pos > byte) return .{ .start = start, .end = pos };
            start = pos;
        }
        left = right;
    }
    return .{ .start = start, .end = text.len };
}

fn expectNavigation(text: []const u8, boundaries: []const usize) !void {
    try std.testing.expectEqual(0, previous(text, 0));
    try std.testing.expectEqual(text.len, next(text, text.len));
    try std.testing.expect(isBoundary(text, text.len));
    try std.testing.expect(!isBoundary(text, text.len + 1));
    for (boundaries[1..], 0..) |end, i| {
        const start = boundaries[i];
        for (start..end) |byte| {
            try std.testing.expectEqual(byte == start, isBoundary(text, byte));
            try std.testing.expectEqual(end, next(text, byte));
            try std.testing.expectEqual(start, previous(text, byte + 1));
        }
    }
}

test "empty and ASCII" {
    try expectNavigation("", &.{0});
    try expectNavigation("abc", &.{ 0, 1, 2, 3 });
}

test "decomposed accent and interior UTF-8 bytes" {
    try expectNavigation("e\u{301}é", &.{ 0, 3, 5 });
}

test "regional indicators pair from the start of the run" {
    try expectNavigation("a🇺🇸🇨🇦🇬", &.{ 0, 1, 9, 17, 21 });
}

test "ZWJ emoji with skin tone modifier" {
    try expectNavigation("👩🏽‍💻!", &.{ 0, 15, 16 });
}

test "CRLF and consecutive line breaks" {
    try expectNavigation("a\r\n\n\r\nb\r", &.{ 0, 1, 3, 4, 6, 7, 8 });
}

test "movement roundtrips across lines" {
    const text = "🇫🇮\r\ne\u{301}\n👩‍💻";
    var pos: usize = 0;
    while (pos < text.len) {
        const after = next(text, pos);
        try std.testing.expect(after > pos);
        try std.testing.expectEqual(pos, previous(text, after));
        pos = after;
    }
}
