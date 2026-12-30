const std = @import("std");
const Io = std.Io;
const DocumentFile = @This();

allocator: std.mem.Allocator,
io: Io,
dir: Io.Dir,
path: []const u8,
loaded: ?Version = null,

const Version = struct {
    stat: Io.File.Stat,
    hash: u64,

    fn init(stat: Io.File.Stat, bytes: []const u8) Version {
        return .{ .stat = stat, .hash = std.hash.Wyhash.hash(0, bytes) };
    }
};

/// Borrows io and dir. Only a successful read establishes a save baseline.
pub fn open(allocator: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !DocumentFile {
    _ = try regularStat(io, dir, path);
    return .{ .allocator = allocator, .io = io, .dir = dir, .path = try allocator.dupe(u8, path) };
}

pub fn deinit(self: *DocumentFile) void {
    self.allocator.free(self.path);
    self.* = undefined;
}

// Check before opening: opening a FIFO for reading could block indefinitely.
fn regularStat(io: Io, dir: Io.Dir, path: []const u8) !Io.File.Stat {
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.nlink != 1) return error.HardLinkedFile;
    return stat;
}

fn checkStat(expected: Io.File.Stat, actual: Io.File.Stat) !void {
    if (actual.kind != .file or actual.nlink != 1 or actual.inode != expected.inode or
        actual.size != expected.size or actual.permissions != expected.permissions or
        actual.mtime.nanoseconds != expected.mtime.nanoseconds) return error.FileChanged;
}

/// Caller owns the raw bytes and frees them with the allocator passed to open.
pub fn read(self: *DocumentFile) ![]u8 {
    const stat = try regularStat(self.io, self.dir, self.path);
    const file = try self.dir.openFile(self.io, self.path, .{ .follow_symlinks = false });
    defer file.close(self.io);
    try checkStat(stat, try file.stat(self.io));

    const bytes = try self.allocator.alloc(u8, std.math.cast(usize, stat.size) orelse return error.FileTooBig);
    errdefer self.allocator.free(bytes);
    if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.FileChanged;
    try checkStat(stat, try file.stat(self.io));
    self.loaded = .init(stat, bytes);
    return bytes;
}

pub fn save(self: *DocumentFile, bytes: []const u8) !void {
    const loaded = self.loaded orelse return error.NotLoaded;
    try checkStat(loaded.stat, try regularStat(self.io, self.dir, self.path));
    const file = try self.dir.openFile(self.io, self.path, .{ .mode = .read_write, .follow_symlinks = false });
    defer file.close(self.io);
    try checkStat(loaded.stat, try file.stat(self.io));

    var tmp = try self.dir.createFileAtomic(self.io, self.path, .{ .replace = true, .permissions = loaded.stat.permissions });
    defer tmp.deinit(self.io);
    try tmp.file.writeStreamingAll(self.io, bytes);
    try tmp.file.setPermissions(self.io, loaded.stat.permissions);
    try tmp.file.sync(self.io);
    const next = Version.init(try tmp.file.stat(self.io), bytes);

    // Coarse timestamps can miss same-size edits. Verify without allocating a second document.
    var hash = std.hash.Wyhash.init(0);
    var buf: [16384]u8 = undefined;
    var offset: u64 = 0;
    while (offset < loaded.stat.size) {
        const chunk = buf[0..@min(buf.len, loaded.stat.size - offset)];
        if (try file.readPositionalAll(self.io, chunk, offset) != chunk.len) return error.FileChanged;
        hash.update(chunk);
        offset += chunk.len;
    }
    if (hash.final() != loaded.hash) return error.FileChanged;
    try checkStat(loaded.stat, try regularStat(self.io, self.dir, self.path));
    try tmp.replace(self.io);
    self.loaded = next;
}

const testing = std.testing;

test "owned relative path, raw bytes, permissions and repeat atomic saves" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const original = "a\r\nb\x00\xff";
    try tmp.dir.writeFile(io, .{ .sub_path = "doc", .data = original });
    try tmp.dir.setFilePermissions(io, "doc", .fromMode(0o640), .{});
    const before = try tmp.dir.statFile(io, "doc", .{});
    var path = "doc".*;
    var doc = try open(testing.allocator, io, tmp.dir, &path);
    defer doc.deinit();
    path[0] = 'x';
    try testing.expectError(error.NotLoaded, doc.save("unread"));
    const content = try doc.read();
    defer testing.allocator.free(content);
    try testing.expectEqualStrings(original, content);
    try testing.expectEqual(before.inode, (try tmp.dir.statFile(io, "doc", .{})).inode);
    try doc.save("");
    try testing.expectEqual(0, (try tmp.dir.statFile(io, "doc", .{})).size);
    var large: [32769]u8 = undefined;
    @memset(&large, 'x');
    try doc.save(&large);
    try doc.save(content);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings(original, try tmp.dir.readFile(io, "doc", &buf));
    try testing.expectEqual(before.permissions, (try tmp.dir.statFile(io, "doc", .{})).permissions);
    var it = tmp.dir.iterate();
    try testing.expectEqualStrings("doc", (try it.next(io)).?.name);
    try testing.expect(try it.next(io) == null);
}

test "absolute path to an empty file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "doc", testing.allocator);
    defer testing.allocator.free(path);
    var doc = try open(testing.allocator, io, tmp.dir, path);
    defer doc.deinit();
    const bytes = try doc.read();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("", bytes);
    try doc.save("line\r\nlast");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("line\r\nlast", try tmp.dir.readFile(io, "doc", &buf));
}

test "reject missing, directory, symlink, hard link and FIFO paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, open(testing.allocator, io, tmp.dir, "missing"));
    try testing.expectError(error.NotRegularFile, open(testing.allocator, io, tmp.dir, "."));
    try tmp.dir.writeFile(io, .{ .sub_path = "doc", .data = "text" });
    try tmp.dir.symLink(io, "doc", "link", .{});
    try testing.expectError(error.NotRegularFile, open(testing.allocator, io, tmp.dir, "link"));
    try tmp.dir.hardLink("doc", tmp.dir, "other", io, .{});
    try testing.expectError(error.HardLinkedFile, open(testing.allocator, io, tmp.dir, "doc"));
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "fifo", linux.S.IFIFO | 0o600, 0)));
        try testing.expectError(error.NotRegularFile, open(testing.allocator, io, tmp.dir, "fifo"));
    }
}

test "save refuses external edits, replacement, new links and deletion" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc", .data = "first" });
    var doc = try open(testing.allocator, io, tmp.dir, "doc");
    defer doc.deinit();
    testing.allocator.free(try doc.read());
    const before = try tmp.dir.statFile(io, "doc", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "doc", .data = "other" });
    // Force the content check after the temporary file has been created.
    const changed = try tmp.dir.openFile(io, "doc", .{});
    defer changed.close(io);
    try changed.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
    try testing.expectError(error.FileChanged, doc.save("mine"));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("other", try tmp.dir.readFile(io, "doc", &buf));
    testing.allocator.free(try doc.read());
    try tmp.dir.writeFile(io, .{ .sub_path = "new", .data = "other" });
    try tmp.dir.rename("new", tmp.dir, "doc", io);
    try testing.expectError(error.FileChanged, doc.save("mine"));
    testing.allocator.free(try doc.read());
    try tmp.dir.hardLink("doc", tmp.dir, "other", io, .{});
    try testing.expectError(error.HardLinkedFile, doc.save("mine"));
    try tmp.dir.deleteFile(io, "doc");
    try tmp.dir.symLink(io, "other", "doc", .{});
    try testing.expectError(error.NotRegularFile, doc.save("mine"));
    try tmp.dir.deleteFile(io, "doc");
    try testing.expectError(error.FileNotFound, doc.save("mine"));
    try testing.expectEqualStrings("other", try tmp.dir.readFile(io, "other", &buf));
    var it = tmp.dir.iterate();
    try testing.expectEqualStrings("other", (try it.next(io)).?.name);
    try testing.expect(try it.next(io) == null);
}
