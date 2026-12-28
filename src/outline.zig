//! A drag leaves the compositor's cached canvas untouched. Restore the
//! previous footprint from that canvas, then paint only the new perimeter.
const std = @import("std");

pub const Box = extern struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn paint(box: Box, dst: []u32, canvas: []const u32, pitch: usize, erase: bool) void {
        const height: i32 = @intCast(dst.len / pitch);
        const width: i32 = @intCast(pitch);
        const x0: usize = @intCast(std.math.clamp(box.x, 0, width));
        const x1: usize = @intCast(std.math.clamp(box.x +| box.w, 0, width));
        const y0: usize = @intCast(std.math.clamp(box.y, 0, height));
        const y1: usize = @intCast(std.math.clamp(box.y +| box.h, 0, height));
        if (x1 <= x0 or y1 <= y0) return;
        for (y0..y1) |y| {
            const row = y * pitch;
            const margin = @min(y - y0, y1 - 1 - y);
            const left = row + x0;
            const right = row + x1;
            if (margin < 2 or x1 - x0 <= 4) {
                if (erase) {
                    @memcpy(dst[left..right], canvas[left..right]);
                } else {
                    @memset(dst[left..right], if (margin == 0) 0xff000000 else 0xff78dfff);
                }
            } else if (erase) {
                dst[left..][0..2].* = canvas[left..][0..2].*;
                dst[right - 2 ..][0..2].* = canvas[right - 2 ..][0..2].*;
            } else {
                dst[left..][0..2].* = .{ 0xff000000, 0xff78dfff };
                dst[right - 2 ..][0..2].* = .{ 0xff78dfff, 0xff000000 };
            }
        }
    }
};

test "moving and cancelling a clipped outline restores every pixel" {
    var canvas: [32 * 20]u32 = undefined;
    for (&canvas, 0..) |*v, i| v.* = @intCast(i);
    var screen = canvas;
    const cases = [_]Box{
        .{ .x = 0, .y = 0, .w = 32, .h = 20 },
        .{ .x = -2, .y = -3, .w = 14, .h = 12 },
        .{ .x = 21, .y = 12, .w = 33, .h = 55 },
        .{ .x = 31, .y = 19, .w = 8, .h = 8 },
    };
    for (cases) |b| {
        b.paint(&screen, &canvas, 32, false);
        try std.testing.expect(!std.mem.eql(u32, &canvas, &screen));
        try std.testing.expectEqual(canvas[10 * 32 + 16], screen[10 * 32 + 16]);
        b.paint(&screen, &canvas, 32, true);
        try std.testing.expectEqualSlices(u32, &canvas, &screen);
    }
}
