//! BCM283x hardware random FIFO. Core 0 is the only consumer. No raw
//! samples leave the driver except as input to SSH and authenticated REMO-NET.
const std = @import("std");
const hw = @import("hw.zig");
const base = hw.PERIPH_BASE + 0x0010_4000;
const control = base;
const status = base + 4;
const data = base + 8;
const enable = 1;
const warmup_count = 0x40000;
const timeout_us = 50_000;
pub var good_words: u32 = 0;
pub var failures: u32 = 0;
var previous: ?u32 = null;

pub fn init() void {
    hw.write32(control, 0);
    hw.write32(status, warmup_count);
    hw.write32(control, enable);
    hw.dsb();
}

fn word(start: u64) ?u32 {
    while (hw.nowUs() -% start < timeout_us) {
        if (hw.read32(status) >> 24 == 0) continue;
        const value = hw.read32(data);
        // Catch a stuck peripheral. This is a fault check, not an
        // estimate of entropy per hardware word.
        if (previous == value) return null;
        previous = value;
        good_words +%= 1;
        return value;
    }
    return null;
}

pub fn fill(out: []u8) bool {
    const start = hw.nowUs();
    var pos: usize = 0;
    while (pos < out.len) {
        const value = word(start) orelse {
            failures +%= 1;
            @memset(out, 0);
            return false;
        };
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        const n = @min(4, out.len - pos);
        @memcpy(out[pos..][0..n], bytes[0..n]);
        pos += n;
    }
    return true;
}

pub fn probe() bool {
    var discard: [16]u8 = undefined;
    return fill(&discard);
}
