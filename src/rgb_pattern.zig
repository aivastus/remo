const std = @import("std");
pub const uhd = @import("uhd.zig");
const colors = 1 << 24;
pub const period = (colors + uhd.height - 1) / uhd.height;
// 32 columns advance the counter by 0x10e00. Blue stays stable while
// green changes by 14, avoiding a rapid blue flicker on alternate frames.
pub const step = 32;
pub const stride = uhd.stripStride(period);

pub fn scanline(row: *[stride]u32, y: u32) void {
    // The tail repeats the beginning so one scanout can straddle the wrap.
    for (row, 0..) |*pixel, x| {
        const rgb = @as(u32, @intCast(x % period)) * uhd.height + y;
        pixel.* = 0xff000000 | (rgb & 0x00ffffff);
    }
}

test "column order, exact black and white and overlap at wrap" {
    const t = std.testing;
    var row: [stride]u32 = undefined;
    scanline(&row, 0);
    try t.expectEqual(0xff000000, row[0]);
    try t.expectEqual(0xff000870, row[1]);
    scanline(&row, 2);
    try t.expectEqual(0xff000002, row[0]);
    scanline(&row, (colors - 1) % uhd.height);
    try t.expectEqual(0xffffffff, row[period - 1]);
    scanline(&row, colors % uhd.height);
    try t.expectEqual(0xff000000, row[period - 1]);
    try t.expectEqualSlices(u32, row[0..uhd.width], row[period..][0..uhd.width]);
}

test "every 24-bit RGB code occurs in a visible column of the sweep" {
    const plan = uhd.Strip.init(period, step).?;
    var visible: [period]bool = @splat(false);
    var x: u32 = 0;
    for (0..period) |_| {
        for (0..uhd.width) |col| visible[(x + col) % period] = true;
        x = plan.next(x);
        if (x == 0) break;
    }
    try std.testing.expectEqual(0, x);
    for (visible) |seen| try std.testing.expect(seen);
    var row: [stride]u32 = undefined;
    var checked: usize = 0;
    for (0..uhd.height) |y| {
        scanline(&row, @intCast(y));
        for (0..period) |col| {
            const expected = col * uhd.height + y;
            if (expected >= colors) break;
            try std.testing.expectEqual(expected, row[col] & 0x00ffffff);
            checked += 1;
        }
    }
    try std.testing.expectEqual(colors, checked);
}

/// Count down each column, continuing the same 24-bit counter across
/// frame boundaries, including the partial column containing white.
pub fn pageRow(row: *[uhd.width]u32, page: u16, y: u32) void {
    const first = @as(u32, page) *% (uhd.width * uhd.height);
    for (row, 0..) |*pixel, x| {
        const offset = @as(u32, @intCast(x)) * uhd.height + y;
        pixel.* = 0xff000000 | (first +% offset);
    }
}

test "all page boundaries follow the preceding pixel, forward and backward" {
    const t = std.testing;
    var row: [uhd.width]u32 = undefined;
    var previous: u32 = 0xffffffff;
    for (0..4096) |page| {
        pageRow(&row, @intCast(page), 0);
        try t.expectEqual(0xff000000 | (previous +% 1), row[0]);
        pageRow(&row, @intCast(page), uhd.height - 1);
        previous = row[uhd.width - 1];
    }
    try t.expectEqual(0xffffffff, previous);
    pageRow(&row, 65535, uhd.height - 1);
    try t.expectEqual(0xffffffff, row[uhd.width - 1]);
}

test "first three pages include the full counter, with no gaps at the wrap" {
    var row: [uhd.width]u32 = undefined;
    for (0..3) |page| {
        for (0..uhd.height) |y| {
            pageRow(&row, @intCast(page), @intCast(y));
            for (row, 0..) |pixel, x| {
                const expected = (page * uhd.width + x) * uhd.height + y;
                try std.testing.expectEqual(expected % colors, pixel & 0x00ffffff);
            }
        }
    }
}
