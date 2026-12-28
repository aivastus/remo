//! Column-major 24-bit RGB pages or a continuous HVS sweep.
const std = @import("std");
const posix = @import("remox_posix.zig");
const pattern = @import("pattern");
const uhd = pattern.uhd;

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("rgb4k"),
    .desc = posix.padDesc("RGB pages"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

export fn _rapp_entry(mode: usize) linksection(".text.entry") callconv(.c) void {
    if (mode == 0) {
        var row: [pattern.stride]u32 align(64) = undefined;
        for (0..uhd.height) |y| {
            pattern.scanline(&row, @intCast(y));
            submit(&row, pattern.period, pattern.step);
        }
        posix.exit(0);
    }
    var row: [uhd.width]u32 align(64) = undefined;
    while (true) {
        const request = asm volatile ("svc #0"
            : [ret] "={r0}" (-> i32),
            : [nr] "{r7}" (uhd.page_call),
            : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true });
        if (request < 0) posix.exit(0);
        if (request == 0) {
            posix.usleep(8_000);
            continue;
        }
        for (0..uhd.height) |y| {
            pattern.pageRow(&row, @intCast(request - 1), @intCast(y));
            submit(&row, 0, 0);
        }
    }
}

fn submit(row: [*]const u32, period: u32, step: u32) void {
    const result = asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [nr] "{r7}" (uhd.strip_call),
          [p] "{r0}" (@intFromPtr(row)),
          [period] "{r1}" (period),
          [speed] "{r2}" (step),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true });
    if (result != 0) posix.exit(result);
}
