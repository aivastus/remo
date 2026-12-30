//! Boot and runtime display overlays, independent of OS mode selection.
const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const console_mod = @import("console.zig");
const vector = @import("vector.zig");
const net_mod = @import("net.zig");
const testcard = @import("testcard.zig");
const uhd = @import("uhd.zig");

pub const FB_W: u32 = 640;
pub const FB_H: u32 = 360;
pub const RENDER_W: usize = 480;
pub const RENDER_H: usize = 360;
const WING_W: usize = (FB_W - RENDER_W) / 2; // 80px pure OLED black pillars
const HUD_H: usize = 12;

/// Fast burst blit of exact 4:3 480x360 core centered inside 640x360 with pure OLED black pillars,
/// clipped cleanly inside the calibrated visible TV margins (converted from 1080p -> 360p by /3).
pub fn blitFrame(
    src: [*]const u32,
    dst_arm_addr: usize,
    pitch_u32: usize,
    hud_on: bool,
    cal: *const testcard.CalibRect,
) void {
    const dst: [*]u32 = @ptrFromInt(dst_arm_addr);

    const fw: i32 = @intCast(@max(cal.fb_w, 1));
    const fh: i32 = @intCast(@max(cal.fb_h, 1));
    const ml: usize = @intCast(@max(@divTrunc(cal.left * @as(i32, FB_W), fw), 0));
    const mr: usize = @intCast(@max(@divTrunc(cal.right * @as(i32, FB_W), fw), 0));
    const mt: usize = @intCast(@max(@divTrunc(cal.top * @as(i32, FB_H), fh), 0));
    const mb: usize = @intCast(@max(@divTrunc(cal.bottom * @as(i32, FB_H), fh), 0));

    const y_start: usize = @min(mt + (if (hud_on) HUD_H else 0), FB_H);
    const y_end: usize = if (mb < FB_H) FB_H - mb else 0;
    const x_end: usize = if (mr < FB_W) FB_W - mr else 0;

    if (!hud_on and mt > 0) {
        var y: usize = 0;
        while (y < mt) : (y += 1) @memset(dst[y * pitch_u32 ..][0..FB_W], 0xFF00_0000);
    }
    var yb: usize = y_end;
    while (yb < FB_H) : (yb += 1) @memset(dst[yb * pitch_u32 ..][0..FB_W], 0xFF00_0000);

    var y: usize = y_start;
    while (y < y_end) : (y += 1) {
        const srow = src[y * RENDER_W ..][0..RENDER_W];
        const drow = dst[y * pitch_u32 ..][0..FB_W];

        @memset(drow[0..WING_W], 0xFF00_0000);
        @memcpy(drow[WING_W .. WING_W + RENDER_W], srow);
        @memset(drow[WING_W + RENDER_W .. FB_W], 0xFF00_0000);

        if (ml > WING_W) @memset(drow[0..@min(ml, FB_W)], 0xFF00_0000);
        if (x_end < WING_W + RENDER_W) @memset(drow[x_end..FB_W], 0xFF00_0000);
    }
}

pub fn drawCompactHud(
    ip: [4]u8,
    dst: [*]volatile u32,
    pitch_u32: usize,
    stats: *const net_mod.LiveStats,
    cal: *const testcard.CalibRect,
) void {
    const ml: usize = @intCast(@max(@divTrunc(cal.left, 3), 0));
    const mt: usize = @intCast(@max(@divTrunc(cal.top, 3), 0));
    if (mt > 0) {
        console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, 0, 0, FB_W, mt, 0xFF00_0000);
    }
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, 0, mt, FB_W, HUD_H, 0xFF08_1020);
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, 0, mt + HUD_H - 1, FB_W, 1, 0xFF30_90E0);

    var line: [96]u8 = undefined;
    const text = std.fmt.bufPrint(
        &line,
        "{d}.{d}.{d}.{d} | {d}.{d}fps R:{d}.{d} B:{d}.{d} | ${X:0>2}:{X:0>2} | {s}",
        .{
            ip[0],
            ip[1],
            ip[2],
            ip[3],
            stats.fps_x10 / 10,
            stats.fps_x10 % 10,
            stats.ren_us / 1000,
            (stats.ren_us % 1000) / 100,
            stats.blt_us / 1000,
            (stats.blt_us % 1000) / 100,
            stats.sync_word >> 8,
            stats.sync_word & 0xFF,
            stats.stage_label,
        },
    ) catch line[0..];
    console_mod.drawStringXY(dst, pitch_u32, FB_W, FB_H, @max(ml + 4, 8), mt + 2, text, 0xFF80_F4FF, 0xFF08_1020, 1, 1);
}

pub fn drawExitPill(dst: [*]volatile u32, pitch_u32: usize, taps: u8, cal: *const testcard.CalibRect) void {
    const mr: usize = @intCast(@max(@divTrunc(cal.right, 3), 0));
    const mb: usize = @intCast(@max(@divTrunc(cal.bottom, 3), 0));
    const pw: usize = 216;
    const ph: usize = 18;
    const px: usize = if (FB_W > mr + pw + 8) FB_W - mr - pw - 8 else 8;
    const py: usize = if (FB_H > mb + ph + 8) FB_H - mb - ph - 8 else 8;

    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, px, py, pw, ph, 0xFF28_1018);
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, px, py, pw, 1, 0xFFFF_6070);
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, px, py + ph - 1, pw, 1, 0xFFFF_6070);

    var buf: [48]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "Exit to REMO OS: {d}/5 taps", .{taps}) catch buf[0..];
    console_mod.drawStringXY(dst, pitch_u32, FB_W, FB_H, px + 8, py + 5, txt, 0xFFFF_E080, 0xFF28_1018, 1, 1);
}

/// Full-Screen 1080p Minimal True-OLED Vector Hot-Reload Screen (matches REMOX boot screen seamlessly!).
pub fn drawUploadOverlay(fb: mailbox.Framebuffer, page_ptr: *u32, up: *const net_mod.UploadState) void {
    if (!fb.ok) return;
    const fw: usize = fb.width;
    const fh: usize = fb.height;
    // A single UHD surface is visible throughout the transfer. Repeated
    // full-screen clears here would starve the network receive loop.
    if (fw == uhd.width) return;
    const hd: usize = if (fw >= 1600) 2 else 1;
    const fhd: f32 = @floatFromInt(hd);

    const pct: u32 = if (up.total_size > 0) @intCast((@as(u64, up.bytes_written) * 100) / up.total_size) else 0;
    var msg1: [96]u8 = undefined;
    var msg2: [96]u8 = undefined;
    const stats_line = std.fmt.bufPrint(&msg1, "STAGED {d:>5} / {d:>5} KiB   |   {d:>3}%   |   CHUNKS {d:>5}   |   WDOG {d}s", .{
        up.bytes_written / 1024,
        up.total_size / 1024,
        pct,
        up.chunks_rx,
        @import("foundation_policy.zig").hotload_watchdog_seconds,
    }) catch msg1[0..0];
    const sub_line = std.fmt.bufPrint(&msg2, "KERNEL UPDATE   |   {s}   |   {d} KiB UNPACKED   |   CRC32 VERIFY", .{
        if (up.base_size != 0) "DELTA LZ4" else if (up.is_lz4) "LZ4" else "RAW", up.raw_size / 1024,
    }) catch msg2[0..0];

    const num_pages: u32 = if (fb.virt_height >= fb.height * 3) 3 else if (fb.virt_height >= fb.height * 2) 2 else 1;
    const next_page: u32 = if (num_pages > 1) (page_ptr.* + 1) % num_pages else page_ptr.*;
    const page_addr = fb.arm_addr + @as(usize, next_page) * @as(usize, fb.height) * @as(usize, fb.pitch);
    const dst: [*]u32 = @ptrFromInt(page_addr);
    const vdst: [*]volatile u32 = @ptrFromInt(page_addr);
    const p32: usize = @as(usize, fb.pitch) / 4;

    // Clean full-screen pure OLED #000000 canvas (zero flicker, matches boot screen!)
    console_mod.fillRect(vdst, p32, fw, fh, 0, 0, fw, fh, 0xFF00_0000);

    const m: usize = 42 * hd;
    const bw: usize = if (fw > m * 2) fw - m * 2 else fw;
    const bh: usize = if (fh > m * 2) fh - m * 2 else fh;
    // Outer 1px #777777 architectural frame (identical to boot screen!)
    console_mod.fillRect(vdst, p32, fw, fh, m, m, bw, 1, 0xFF77_7777);
    console_mod.fillRect(vdst, p32, fw, fh, m, m + bh - 1, bw, 1, 0xFF77_7777);
    console_mod.fillRect(vdst, p32, fw, fh, m, m, 1, bh, 0xFF77_7777);
    console_mod.fillRect(vdst, p32, fw, fh, m + bw - 1, m, 1, bh, 0xFF77_7777);

    // Top-left vermilion badge + scalable minimal Sans-Serif header
    const tx: i32 = @intCast(m + 32 * hd);
    const ty: i32 = @intCast(m + 28 * hd);
    console_mod.fillRect(vdst, p32, fw, fh, m + 32 * hd, m + 34 * hd, 10 * hd, 10 * hd, 0xFFE0_4828);
    vector.drawTextProp(dst, p32, fw, fh, tx + @as(i32, @intCast(22 * hd)), ty, "REMOX OS  //  LIVE KERNEL HOT-RELOAD", 0xFFEB_EBEB, 18.0 * fhd, 1.6 * fhd);
    console_mod.fillRect(vdst, p32, fw, fh, m + 1, m + 64 * hd, bw - 2, 1, 0xFF33_3333);

    // Centered progress block with fixed monospace columns (zero horizontal jitter!)
    const bar_w: usize = @min(620 * hd, bw - 64 * hd);
    const bar_x: usize = (fw - bar_w) / 2;
    const bar_y: usize = fh / 2;
    vector.drawTextMono(dst, p32, fw, fh, @intCast(bar_x), @intCast(bar_y - 34 * hd), stats_line, 0xFFEB_EBEB, 11.0 * fhd, 1.0 * fhd);
    console_mod.fillRect(vdst, p32, fw, fh, bar_x, bar_y, bar_w, 1, 0xFF77_7777);
    console_mod.fillRect(vdst, p32, fw, fh, bar_x, bar_y + 10 * hd, bar_w, 1, 0xFF77_7777);
    console_mod.fillRect(vdst, p32, fw, fh, bar_x, bar_y, 1, 10 * hd, 0xFF77_7777);
    console_mod.fillRect(vdst, p32, fw, fh, bar_x + bar_w - 1, bar_y, 1, 10 * hd, 0xFF77_7777);
    const fill_w = ((bar_w - 4) * @min(pct, 100)) / 100;
    if (fill_w > 0) console_mod.fillRect(vdst, p32, fw, fh, bar_x + 2, bar_y + 2, fill_w, 10 * hd - 4, 0xFFE0_4828);
    vector.drawTextMono(dst, p32, fw, fh, @intCast(bar_x), @intCast(bar_y + 24 * hd), sub_line, 0xFF7A_7A7A, 9.5 * fhd, 0.9 * fhd);

    hw.dsb();
    if (num_pages > 1) {
        page_ptr.* = next_page;
        _ = mailbox.setVirtualOffset(0, next_page * fb.height);
    }
}
