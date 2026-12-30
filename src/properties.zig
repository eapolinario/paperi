const std = @import("std");

/// Each case has its own stream, so earlier cases cannot perturb its choices.
pub fn check(count: u32, comptime property: fn (std.Random) anyerror!void) !void {
    const seed = std.testing.random_seed;
    for (0..count) |i| {
        var prng = std.Random.DefaultPrng.init((@as(u64, seed) << 32) | i);
        errdefer std.debug.print("Property case {d}: replay with zig build test --seed={d}\n", .{ i, seed });
        try property(prng.random());
    }
}
