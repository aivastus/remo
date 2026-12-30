//! Wall-clock intervals between consecutive completed frames, in microseconds.
const std = @import("std");

pub const Intervals = struct {
    samples: [600]u32 = undefined,
    count: usize = 0,
    previous: ?u64 = null,
    elapsed: u64 = 0,
    longest: u32 = 0,
    late: u32 = 0,

    /// The first frame supplies the baseline, excluding startup from every metric.
    pub fn record(self: *Intervals, now: u64, limit: u32) bool {
        const previous = self.previous;
        self.previous = now;
        const delta = now -% (previous orelse return false);
        const us: u32 = @intCast(@min(delta, std.math.maxInt(u32)));
        self.samples[self.count] = us;
        self.count += 1;
        self.elapsed += delta;
        self.longest = @max(self.longest, us);
        if (us > limit) self.late += 1;
        return true;
    }

    pub fn fpsTenths(self: *const Intervals) u32 {
        return @intCast((@as(u64, self.count) * 10_000_000) / @max(self.elapsed, 1));
    }

    /// Nearest-rank p99 is floor(N / 100) positions below the maximum.
    /// Only sort the slow tail, in place, after sampling has finished.
    pub fn p99(self: *Intervals) u32 {
        std.debug.assert(self.count != 0);
        const rank = self.count / 100;
        for (0..rank + 1) |i| {
            var slowest = i;
            for (i + 1..self.count) |j| {
                if (self.samples[j] > self.samples[slowest]) slowest = j;
            }
            std.mem.swap(u32, &self.samples[i], &self.samples[slowest]);
        }
        return self.samples[rank];
    }
};

test "full frame intervals exclude startup, include stalls and use nearest-rank p99" {
    const t = std.testing;
    var stats = Intervals{};
    var end: u64 = 5_000_000;
    try t.expect(!stats.record(end, 19_000));
    for (0..360) |i| {
        end += if (i < 3) @as(u64, 40_000) else 16_000;
        try t.expect(stats.record(end, 19_000));
    }
    try t.expectEqual(360, stats.count);
    try t.expectEqual(3, stats.late);
    try t.expectEqual(40_000, stats.longest);
    try t.expectEqual(16_000, stats.p99());
    try t.expectEqual(617, stats.fpsTenths());
}
