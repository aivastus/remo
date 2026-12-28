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

fn drawLine(row: *const uhd.Line, scale: usize) void {
    if (row.size < 18 or row.size > 96 or row.x > width - 12 or row.y > height - 12) return;
    const size: f32 = @as(f32, @floatFromInt(row.size)) / @as(f32, @floatFromInt(scale));
    vector.drawTextMono(&scratch, width / scale, width / scale, height / scale, @intCast((row.x + 8) / scale), @intCast(row.y / scale), std.mem.sliceTo(&row.text, 0), row.color | 0xff000000, size, size * 0.095);
}

fn draw(panel: *const uhd.Overlay, scale: usize) void {
    @memset(scratch[0 .. width / scale * (height / scale)], 0xff000000);
    for (&panel.lines) |*row| drawLine(row, scale);
}

fn copyPanel(addr: usize, scale: usize, preview: bool) void {
    const w = width / scale;
    const h = height / scale;
    const pitch = uhd.width / scale;
    const base: [*]u32 = @ptrFromInt(addr);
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
    flips: u32 = 0,
    fps_mhz: u32 = 0,
    pending_pages: u2 = 0,
    next_line: usize = last.lines.len,
    presented: u32 = 0,
    overlay: bool = true,
    pub fn init(pixel: u32) Meter {
        first = true;
        const now = hw.nowUs();
        return .{ .start = now, .edge = now, .frame = mailbox.currentHvsFrame() orelse 0, .pixel_hz = pixel };
    }

    pub fn resumeMeter(self: *Meter) void {
        self.edge = hw.nowUs();
        self.frame = mailbox.currentHvsFrame() orelse self.frame;
        self.previous = self.scans;
        self.flips = 0;
        self.fps_mhz = 0;
    }

    pub fn updateBackPanel(self: *Meter, second: bool) void {
        const bit: u2 = if (second) 2 else 1;
        if (self.pending_pages & bit == 0) return;
        copyPanel(if (second) uhd.back else uhd.base, 1, false);
        self.pending_pages &= ~bit;
    }

    pub fn tick(self: *Meter, preview: bool, test_mode: bool, live: bool) void {
        if (live) {
            self.flips +%= 1;
            self.presented +%= 1;
        }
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
                    const fps: u32 = @intCast((@as(u64, self.flips) * 1_000_000_000 + since / 2) / since);
                    if (!self.overlay or uhd.publish(.{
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
                        .remaining = if (live) fps else if (test_mode) 60 -| secs else 0,
                    })) {
                        self.fps_mhz = fps;
                        self.flips = 0;
                        self.stamp = now;
                        self.previous = self.scans;
                        self.edge = now;
                    }
                }
            }
        }
        if (!self.overlay) return;
        // Stage a single line per refresh. Present only complete panels,
        // once on each page while that page is hidden.
        if (live and self.next_line < last.lines.len) {
            drawLine(&last.lines[self.next_line], 1);
            self.next_line += 1;
            if (self.next_line == last.lines.len) self.pending_pages = 3;
            return;
        }
        if (self.pending_pages != 0) return;
        if (uhd.collect()) |panel| {
            if (!first and std.mem.eql(u8, std.mem.asBytes(&last), std.mem.asBytes(&panel))) return;
            last = panel;
            if (live) {
                @memset(&scratch, 0xff000000);
                self.next_line = 0;
            } else {
                draw(&panel, 1);
                copyPanel(uhd.base, 1, preview);
                draw(&panel, 2);
                copyPanel(uhd.tile, 2, preview);
            }
            first = false;
        }
    }
};
