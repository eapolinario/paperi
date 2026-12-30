const std = @import("std");
const Viewport = @This();

pub const max_width = 700;
const padding = 28;

width: c_int = 1,
left: f64 = 0,
height: f64 = 1,
scroll: f64 = 0,
limit: f64 = 0,

pub fn resize(self: *Viewport, width: c_int, height: c_int) void {
    const gutter = @min(32, @divTrunc(width, 12));
    self.width = std.math.clamp(width - 2 * gutter, 1, max_width);
    self.left = @floatFromInt(@divTrunc(width - self.width, 2));
    self.height = @floatFromInt(@max(1, height));
}

pub fn fit(self: *Viewport, content_height: f64) void {
    self.limit = @max(0, content_height + 2 * padding - self.height);
    self.scrollTo(self.scroll);
}

pub fn scrollTo(self: *Viewport, position: f64) void {
    self.scroll = std.math.clamp(position, 0, self.limit);
}

/// Document coordinate at the top of the window, including the leading gutter.
pub fn top(self: Viewport) f64 {
    return self.scroll - padding;
}

pub fn reveal(self: *Viewport, y: f64, line_height: f64) void {
    const margin = @min(padding, @max(0, (self.height - line_height) / 2));
    const start = y + padding - margin;
    const end = y + padding + line_height + margin;
    self.scrollTo(@min(start, @max(self.scroll, end - self.height)));
}

test "scrolling, resizing and revealing a line keep the column and caret in bounds" {
    try @import("properties.zig").check(64, viewportCase);
}

fn viewportCase(random: std.Random) !void {
    const expect = std.testing.expect;
    var view: Viewport = .{};
    for (0..64) |_| {
        const width = random.intRangeAtMost(c_int, 1, 3840);
        const height = random.intRangeAtMost(c_int, 1, 2400);
        view.resize(width, height);
        try expect(view.width > 0 and view.width <= width and view.width <= max_width);
        try expect(view.left >= 0 and 2 * view.left + @as(f64, @floatFromInt(view.width)) <= @as(f64, @floatFromInt(width)));
        const extent: f64 = @floatFromInt(random.uintLessThan(u32, 8000));
        view.fit(extent);
        try expect(view.scroll >= 0 and view.scroll <= view.limit);
        view.scrollTo(random.float(f64) * 20000 - 5000);
        const line: f64 = @floatFromInt(random.intRangeAtMost(u8, 1, 50));
        const y = random.float(f64) * extent;
        view.fit(extent + line);
        view.reveal(y, line);
        try expect(view.scroll >= 0 and view.scroll <= view.limit);
        try expect(view.top() <= y + 0.0001);
        try expect(view.top() + view.height + 0.0001 >= y + @min(line, view.height));
    }
}
