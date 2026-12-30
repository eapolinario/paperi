const std = @import("std");

const usage =
    \\Paperi — a single-file text editor
    \\Usage: paperi [--help | --version]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len <= 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "paperi 0.1.0-dev\n");
        return 0;
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, usage);
    return 2;
}
