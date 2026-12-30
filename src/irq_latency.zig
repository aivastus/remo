//! Signed CNTP_TVAL sampled on IRQ entry. Access under the scheduler lock.
const std = @import("std");

pub const Stats = struct {
    min_ticks: u32 = std.math.maxInt(u32),
    max_ticks: u32 = 0,
    sum_ticks: u64 = 0,
    samples: u32 = 0,

    pub fn record(self: *Stats, tval: i32) void {
        // Positive countdowns are unrelated interrupts. Preserve all late
        // samples, including the largest representable negative countdown.
        if (tval > 0 or self.samples == std.math.maxInt(u32)) return;
        const lag = @abs(tval);
        self.min_ticks = @min(self.min_ticks, lag);
        self.max_ticks = @max(self.max_ticks, lag);
        self.sum_ticks += lag;
        self.samples += 1;
    }

    pub const Report = struct { min: u64 = 0, avg: u64 = 0, max: u64 = 0 };
    pub fn nanoseconds(self: Stats, hz: u32) Report {
        if (self.samples == 0 or hz == 0) return .{};
        const scale: u64 = 1_000_000_000;
        const whole = self.sum_ticks / self.samples;
        const fraction = (self.sum_ticks % self.samples) * scale / self.samples;
        return .{
            .min = self.min_ticks * scale / hz,
            .avg = (whole * scale + fraction) / hz,
            .max = self.max_ticks * scale / hz,
        };
    }
};

test "positive countdowns, fractional averages and extreme delays" {
    var s = Stats{};
    s.record(1);
    try std.testing.expectEqual(0, s.samples);
    s.record(0);
    s.record(-1);
    try std.testing.expectEqual(500, s.nanoseconds(1_000_000).avg);
    s.record(-50_000);
    try std.testing.expectEqual(50_000_000, s.nanoseconds(1_000_000).max);
    s.record(std.math.minInt(i32));
    try std.testing.expectEqual(2_147_483_648_000, s.nanoseconds(1_000_000).max);
    try std.testing.expectEqual(4, s.samples);
}
