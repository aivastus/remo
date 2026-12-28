//! Single foreground display lease. The disk process supplies the overlay
//! contents. Only the driver sees the framebuffers and hardware counters.
const std = @import("std");
const hw = @import("hw.zig");
const uhd = @import("uhd.zig");
const mailbox = @import("mailbox.zig");
const vector = @import("vector.zig");
const v3d = @import("v3d.zig");

const width = 832;
const height = 832;
const left = 192;
const top = 160;
var scratch: [height * width]u32 align(64) = undefined;
var last: uhd.Overlay = .{};
var first = true;
pub var preview_fb: u32 = 0;

fn render(panel: *const uhd.Overlay, scale: usize, preview: bool) void {
    const w = width / scale;
    const h = height / scale;
    @memset(scratch[0 .. w * h], 0xff000000);
    for (panel.lines) |row| {
        if (row.size < 18 or row.size > 96 or row.x > width - 12 or row.y > height - 12) continue;
        const size: f32 = @as(f32, @floatFromInt(row.size)) / @as(f32, @floatFromInt(scale));
        vector.drawTextMono(&scratch, w, w, h, @intCast((row.x + 8) / scale), @intCast(row.y / scale), std.mem.sliceTo(&row.text, 0), row.color | 0xff000000, size, size * 0.095);
    }
    const pitch = uhd.width / scale;
    const base: [*]u32 = @ptrFromInt(if (scale == 1) @as(usize, uhd.base) else @as(usize, uhd.tile));
    for (0..h) |y| {
        const offset = (y + top / scale) * pitch + left / scale;
        const src = scratch[y * w ..][0..w];
        uhd.copy(base[offset..][0..w], src);
        if (preview and scale == 2 and preview_fb != 0) {
            const fb: [*]u32 = @ptrFromInt(preview_fb);
            uhd.copy(fb[offset..][0..w], src);
        }
    }
    hw.dsb();
}

pub const Meter = struct {
    start: u64,
    edge: u64,
    frame: u32,
    scans: u32 = 0,
    previous: u32 = 0,
    stamp: u64 = 0,
    pixel_hz: u32,
    pub fn init(pixel: u32) Meter {
        first = true;
        const now = hw.nowUs();
        return .{ .start = now, .edge = now, .frame = mailbox.currentHvsFrame() orelse 0, .pixel_hz = pixel };
    }

    pub fn tick(self: *Meter, preview: bool, test_mode: bool) void {
        const now = hw.nowUs();
        if (mailbox.currentHvsFrame()) |frame| {
            const steps = (frame -% self.frame) & 63;
            if (steps > 0) {
                self.scans +%= steps;
                self.frame = frame;
                const since = now -% self.edge;
                if ((self.stamp == 0 and since > 200_000) or since >= 990_000) {
                    const size = mailbox.scanoutSize();
                    const secs: u32 = @truncate((now -% self.start) / 1_000_000);
                    if (uhd.publish(.{
                        .w = size[0],
                        .h = size[1],
                        .refresh_mhz = @intCast((@as(u64, self.scans -% self.previous) * 1_000_000_000 + since / 2) / since),
                        .pixel_khz = (self.pixel_hz + 500) / 1000,
                        .triangles = v3d.info.last_tris,
                        .qpus = v3d.info.total_qpus,
                        .gpu_mhz = v3d.info.v3d_hz / 1_000_000,
                        .gpu_us = v3d.info.last_bin_us + v3d.info.last_ren_us,
                        .frames = self.scans,
                        .seconds = secs,
                        .remaining = if (test_mode) 60 -| secs else 0,
                    })) {
                        self.stamp = now;
                        self.previous = self.scans;
                        self.edge = now;
                    }
                }
            }
        }
        if (uhd.collect()) |panel| {
            if (!first and std.mem.eql(u8, std.mem.asBytes(&last), std.mem.asBytes(&panel))) return;
            last = panel;
            render(&panel, 1, preview);
            render(&panel, 2, preview);
            first = false;
        }
    }
};
