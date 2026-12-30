const std = @import("std");
const Buffer = @This();

allocator: std.mem.Allocator,
text: std.ArrayList(u8) = .empty,
line_starts: std.ArrayList(usize) = .empty,

pub fn init(allocator: std.mem.Allocator, initial: []const u8) !Buffer {
    var self: Buffer = .{ .allocator = allocator };
    errdefer self.deinit();
    try self.replace(0, 0, initial);
    return self;
}

pub fn deinit(self: *Buffer) void {
    self.text.deinit(self.allocator);
    self.line_starts.deinit(self.allocator);
}

/// Borrowed until the next successful replace or deinit.
pub fn bytes(self: *const Buffer) []const u8 {
    return self.text.items;
}

/// Replaces [start, end) at UTF-8 code point boundaries, including within CRLF.
pub fn replace(self: *Buffer, start: usize, end: usize, inserted: []const u8) !void {
    const text = self.bytes();
    if (start > end or end > text.len) return error.InvalidRange;
    if (!isBoundary(text, start) or !isBoundary(text, end)) return error.InvalidBoundary;
    if (!std.unicode.utf8ValidateSlice(inserted)) return error.InvalidUtf8;

    // Moving the tail can overwrite a self-source even without reallocation.
    const aliases = inserted.len != 0 and @intFromPtr(inserted.ptr) -% @intFromPtr(text.ptr) < text.len;
    const source = if (aliases) try self.allocator.dupe(u8, inserted) else inserted;
    defer if (aliases) self.allocator.free(source);

    // Reserve before changing text so rebuilding cannot fail. One extra start
    // covers splitting an existing CRLF, or the first line during init.
    var extra: usize = 1;
    var pos: usize = 0;
    while (nextLineStart(source, pos)) |next| {
        extra += 1;
        pos = next;
    }
    try self.line_starts.ensureUnusedCapacity(self.allocator, extra);
    try self.text.replaceRange(self.allocator, start, end - start, source);

    self.line_starts.clearRetainingCapacity();
    self.line_starts.appendAssumeCapacity(0);
    pos = 0;
    while (nextLineStart(self.bytes(), pos)) |next| {
        self.line_starts.appendAssumeCapacity(next);
        pos = next;
    }
}

fn isBoundary(text: []const u8, offset: usize) bool {
    return offset == text.len or text[offset] & 0xc0 != 0x80;
}

fn nextLineStart(text: []const u8, pos: usize) ?usize {
    const i = std.mem.findAnyPos(u8, text, pos, "\r\n") orelse return null;
    if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') return i + 2;
    return i + 1;
}

pub fn lineCount(self: *const Buffer) usize {
    return self.line_starts.items.len;
}

pub fn lineStart(self: *const Buffer, line: usize) ?usize {
    if (line >= self.lineCount()) return null;
    return self.line_starts.items[line];
}

/// Both bytes of CRLF belong to the preceding line. EOF is on the last line.
pub fn lineAt(self: *const Buffer, offset: usize) ?usize {
    if (offset > self.bytes().len) return null;
    return std.sort.partitionPoint(usize, self.line_starts.items, offset, startsAtOrBefore) - 1;
}

fn startsAtOrBefore(offset: usize, start: usize) bool {
    return start <= offset;
}

const testing = std.testing;

fn expectBuffer(buffer: *const Buffer, text: []const u8, starts: []const usize) !void {
    try testing.expectEqualStrings(text, buffer.bytes());
    try testing.expectEqual(starts.len, buffer.lineCount());
    for (starts, 0..) |start, line| {
        try testing.expectEqual(start, buffer.lineStart(line));
        const end = if (line + 1 < starts.len) starts[line + 1] else text.len + 1;
        for (start..end) |offset| try testing.expectEqual(line, buffer.lineAt(offset));
    }
    try testing.expectEqual(null, buffer.lineStart(starts.len));
    try testing.expectEqual(null, buffer.lineAt(text.len + 1));
}

test "empty buffer, edits at start, middle and EOF, and deletion" {
    var buffer = try Buffer.init(testing.allocator, "");
    defer buffer.deinit();
    try expectBuffer(&buffer, "", &.{0});
    try buffer.replace(0, 0, "two");
    try buffer.replace(0, 0, "one ");
    try buffer.replace(7, 7, " three");
    try buffer.replace(4, 7, "2");
    try expectBuffer(&buffer, "one 2 three", &.{0});
    try buffer.replace(0, buffer.bytes().len, "");
    try expectBuffer(&buffer, "", &.{0});
}

test "mixed line breaks, empty lines and multiline replacement" {
    var buffer = try Buffer.init(testing.allocator, "\na\r\nb\rc\n\n");
    defer buffer.deinit();
    try expectBuffer(&buffer, "\na\r\nb\rc\n\n", &.{ 0, 1, 4, 6, 8, 9 });
    try buffer.replace(1, 8, "x\ry\n");
    try expectBuffer(&buffer, "\nx\ry\n\n", &.{ 0, 1, 3, 5, 6 });
}

test "split and join CRLF across edit boundaries" {
    var buffer = try Buffer.init(testing.allocator, "a\r\n");
    defer buffer.deinit();
    try buffer.replace(2, 2, "b");
    try expectBuffer(&buffer, "a\rb\n", &.{ 0, 2, 4 });
    try buffer.replace(2, 3, "");
    try expectBuffer(&buffer, "a\r\n", &.{ 0, 3 });
    try buffer.replace(2, 3, "");
    try expectBuffer(&buffer, "a\r", &.{ 0, 2 });
    try buffer.replace(2, 2, "\n");
    try expectBuffer(&buffer, "a\r\n", &.{ 0, 3 });
}

test "code point edits within a grapheme preserve UTF-8 byte offsets" {
    var buffer = try Buffer.init(testing.allocator, "📝e\u{301}\n界");
    defer buffer.deinit();
    try expectBuffer(&buffer, "📝e\u{301}\n界", &.{ 0, 8 });
    try buffer.replace(5, 7, "");
    try expectBuffer(&buffer, "📝e\n界", &.{ 0, 6 });
}

test "invalid UTF-8, ranges and boundaries leave bytes and lines intact" {
    try testing.expectError(error.InvalidUtf8, Buffer.init(testing.allocator, "\xff"));
    var buffer = try Buffer.init(testing.allocator, "a\né");
    defer buffer.deinit();
    try testing.expectError(error.InvalidRange, buffer.replace(2, 1, ""));
    try testing.expectError(error.InvalidRange, buffer.replace(4, 5, ""));
    try testing.expectError(error.InvalidBoundary, buffer.replace(3, 4, ""));
    try testing.expectError(error.InvalidBoundary, buffer.replace(0, 3, ""));
    try testing.expectError(error.InvalidUtf8, buffer.replace(0, 4, "\xc3"));
    try expectBuffer(&buffer, "a\né", &.{ 0, 2 });
}

test "self-source survives a tail move" {
    var buffer = try Buffer.init(testing.allocator, "abcdef");
    defer buffer.deinit();
    try buffer.replace(0, 1, buffer.bytes()[3..]);
    try expectBuffer(&buffer, "defbcdef", &.{0});
}

test "large multiline paste" {
    var buffer = try Buffer.init(testing.allocator, "ab");
    defer buffer.deinit();
    const rows: [16384][6]u8 = @splat("line\r\n".*);
    const paste = std.mem.asBytes(&rows);
    try buffer.replace(1, 1, paste);
    try testing.expectEqualStrings(paste, buffer.bytes()[1..][0..paste.len]);
    try testing.expectEqual(16385, buffer.lineCount());
    try testing.expectEqual(1 + paste.len, buffer.lineStart(16384));
    try testing.expectEqual(16384, buffer.lineAt(buffer.bytes().len));
}

fn checkSelfInsertion(allocator: std.mem.Allocator) !void {
    const rows: [128][4]u8 = @splat("abc\n".*);
    const initial = std.mem.asBytes(&rows);
    var buffer = try Buffer.init(allocator, initial);
    defer buffer.deinit();
    buffer.replace(0, 0, buffer.bytes()) catch |err| {
        try testing.expectEqualStrings(initial, buffer.bytes());
        try testing.expectEqual(129, buffer.lineCount());
        for (0..129) |line| try testing.expectEqual(line * 4, buffer.lineStart(line));
        return err;
    };
    try testing.expectEqualStrings(initial ++ initial, buffer.bytes());
    try testing.expectEqual(257, buffer.lineCount());
}

test "allocation failures during init and growing self-insertion are atomic" {
    try testing.checkAllAllocationFailures(testing.allocator, checkSelfInsertion, .{});
}
