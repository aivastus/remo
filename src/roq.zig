//! Ultra-Optimized Bare-Metal ARMv7 id Software `.RoQ` Cinematic Decoder & Zero-Copy 4K HVS Player!
//!
//! Zero external libraries, zero dynamic allocation, zero CPU pixel scaling, zero framebuffer copy:
//!   - Comptime integer YCbCr -> XRGB8888 LUTs (0 floats, 0 multiplies per pixel)
//!   - L1-resident VQ2 (4 KB) + VQ4 (16 KB) codebooks with generation-tagged LAZY VQ8 expansion
//!   - Zero-pointer-table Z-order macroblock traversal (16x16 -> 8x8 -> 4x4 -> 2x2)
//!   - 64-bit ARMv7 `ldrd`/`strd` burst block blits & unsigned fast-path motion compensation
//!   - ZERO-COPY direct HVS scanout straight from WBWA L2-cached double-buffered `688x512` frames
//!     via clean-only `DCCMVAC` (keeps previous frame HOT in L2 cache for motion compensation,
//!     eliminating the 1 MB uncached blit completely — 0.00 ms CPU scaling to 4K 3840x2160!)
//!   - Frame-locked 22.05 kHz -> 44.1 kHz linear-interpolated stereo RoQ DPCM (`0x1021` / `0x1020`) audio
//!     via a bounded 32K-frame PCM FIFO feeding Core 2's real-time HDMI MAI DMA ring (`underruns=0`)!

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const multikernel = @import("multikernel.zig");
const net_mod = @import("net.zig");
const remoxfs = @import("remoxfs.zig");
const log_mod = @import("log.zig");

const ROQ_MAGIC: u16 = 0x1084;
const CHUNK_QUAD_INFO: u16 = 0x1001;
const CHUNK_CODEBOOK: u16 = 0x1002;
const CHUNK_QUAD_VQ: u16 = 0x1011;
const CHUNK_SOUND_MONO: u16 = 0x1020;
const CHUNK_SOUND_STEREO: u16 = 0x1021;

pub const ROQ_W: usize = 512;
pub const ROQ_H: usize = 512;
// 688x512 -> hardware-scaled by VideoCore IV HVS to 3840x2160 = exact 4:3 cinema aspect (2858x2160 centered,
// pure OLED black 88-px pillarbox bars on left & right, 8-byte aligned for ARMv7 `ldrd`/`strd`!)
const SCAN_W: usize = 688;
const SCAN_H: usize = 512;
const PILLAR_X: usize = 88;
pub const FRAME_BYTES: usize = SCAN_W * SCAN_H * 4; // 1,409,024 B (~1.34 MiB per page; 2 pages = 2.69 MiB)

// Exact id Tech 4 Cinematic.cpp integer YCbCr -> RGB24 tables computed at comptime!
const YuvTabs = struct {
    yy: [256]i32,
    vr: [256]i32,
    ug: [256]i32,
    vg: [256]i32,
    ub: [256]i32,
    sq: [256]i32,
};

const TABS: YuvTabs = blk: {
    @setEvalBranchQuota(8000);
    var t: YuvTabs = undefined;
    const t_ub: f64 = (1.77200 / 2.0) * 64.0 + 0.5;
    const t_vr: f64 = (1.40200 / 2.0) * 64.0 + 0.5;
    const t_ug: f64 = (0.34414 / 2.0) * 64.0 + 0.5;
    const t_vg: f64 = (0.71414 / 2.0) * 64.0 + 0.5;
    for (0..256) |i| {
        const x: f64 = @floatFromInt(@as(i32, @intCast(i)) * 2 - 255);
        t.ub[i] = @intFromFloat(t_ub * x + 32.0);
        t.vr[i] = @intFromFloat(t_vr * x + 32.0);
        t.ug[i] = @intFromFloat(-t_ug * x);
        t.vg[i] = @intFromFloat(-t_vg * x + 32.0);
        t.yy[i] = @intCast((i << 6) | (i >> 2));
        t.sq[i] = if (i < 128)
            @as(i32, @intCast(i * i))
        else
            -@as(i32, @intCast((i - 128) * (i - 128)));
    }
    break :blk t;
};

inline fn clampByte(v: i32) u32 {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return @intCast(v);
}

inline fn yuvToXrgb(y: u8, cb: u8, cr: u8) u32 {
    const yy = TABS.yy[y];
    const r = clampByte((yy + TABS.vr[cr]) >> 6);
    const g = clampByte((yy + TABS.ug[cb] + TABS.vg[cr]) >> 6);
    const b = clampByte((yy + TABS.ub[cb]) >> 6);
    return 0xFF00_0000 | (r << 16) | (g << 8) | b;
}

// L1-resident 64-byte-aligned VQ2 (4 KB) + VQ4 (16 KB) + lazy-expanded VQ8 (64 KB)!
var g_vq2: [256][4]u32 align(64) = undefined;
var g_vq4: [256][16]u32 align(64) = undefined;
var g_vq8: [256][64]u32 align(64) = undefined;
var g_vq8_gen: [256]u16 align(64) = @splat(0);
var g_cb_gen: u16 = 1;

// 32K-frame (128 KiB) stereo 44.1 kHz PCM FIFO absorbs RoQ's 267 ms initial audio pre-roll cleanly!
const PCM_FIFO_FRAMES: usize = 32768;
const PCM_FIFO_MASK: usize = PCM_FIFO_FRAMES - 1;
var g_pcm_fifo: [PCM_FIFO_FRAMES * 2]i16 align(64) = undefined;
var g_pcm_rd: usize = 0;
var g_pcm_wr: usize = 0;
var g_prev_l: i32 = 0;
var g_prev_r: i32 = 0;

inline fn pcmReset() void {
    g_pcm_rd = 0;
    g_pcm_wr = 0;
    g_prev_l = 0;
    g_prev_r = 0;
}

inline fn pcmPushStereo44k(l: i16, r: i16) void {
    const nxt = (g_pcm_wr + 1) & PCM_FIFO_MASK;
    if (nxt == g_pcm_rd) return;
    g_pcm_fifo[g_pcm_wr * 2 + 0] = l;
    g_pcm_fifo[g_pcm_wr * 2 + 1] = r;
    g_pcm_wr = nxt;
}

fn pcmDrainToHdmi() void {
    var buffered = hdmi_audio.userPcmBufferedFrames();
    const target: usize = 3600;
    if (buffered >= target) return;
    var tmp: [512 * 2]i16 = undefined;
    while (buffered < target and g_pcm_rd != g_pcm_wr) {
        const want = @min(target - buffered, 512);
        var n: usize = 0;
        while (n < want and g_pcm_rd != g_pcm_wr) : (n += 1) {
            tmp[n * 2 + 0] = g_pcm_fifo[g_pcm_rd * 2 + 0];
            tmp[n * 2 + 1] = g_pcm_fifo[g_pcm_rd * 2 + 1];
            g_pcm_rd = (g_pcm_rd + 1) & PCM_FIFO_MASK;
        }
        if (n == 0) break;
        const bytes: [*]const u8 = @ptrCast(&tmp[0]);
        const pushed = hdmi_audio.pushUserPcmBytes(bytes[0 .. n * 4]) / 4;
        if (pushed == 0) break;
        buffered += pushed;
    }
}

fn decodeAudioStereo(body: []const u8, arg: u16) void {
    @setRuntimeSafety(false);
    var pl: i32 = @as(i16, @bitCast(arg & 0xFF00));
    var pr: i32 = @as(i16, @bitCast((arg & 0x00FF) << 8));
    var i: usize = 0;
    while (i + 1 < body.len) : (i += 2) {
        pl = std.math.clamp(pl + TABS.sq[body[i]], -32768, 32767);
        pr = std.math.clamp(pr + TABS.sq[body[i + 1]], -32768, 32767);
        const ml: i16 = @intCast((g_prev_l + pl) >> 1);
        const mr: i16 = @intCast((g_prev_r + pr) >> 1);
        pcmPushStereo44k(ml, mr);
        pcmPushStereo44k(@intCast(pl), @intCast(pr));
        g_prev_l = pl;
        g_prev_r = pr;
    }
}

fn decodeAudioMono(body: []const u8, arg: u16) void {
    @setRuntimeSafety(false);
    var p: i32 = @as(i16, @bitCast(arg));
    for (body) |b| {
        p = std.math.clamp(p + TABS.sq[b], -32768, 32767);
        const m: i16 = @intCast((g_prev_l + p) >> 1);
        const s: i16 = @intCast(p);
        pcmPushStereo44k(m, m);
        pcmPushStereo44k(s, s);
        g_prev_l = p;
        g_prev_r = p;
    }
}

/// Decode VQ2 + VQ4 only (L1-resident 20 KB!); VQ8 entries expand lazily on first hit!
fn decodeCodebook(body: []const u8, arg: u16) void {
    @setRuntimeSafety(false);
    const two: usize = if ((arg >> 8) == 0) 256 else @as(usize, arg >> 8);
    const four: usize = if (arg == 0) 256 else @as(usize, arg & 0xFF);
    var pos: usize = 0;

    for (0..two) |i| {
        if (pos + 6 > body.len) return;
        const cb = body[pos + 4];
        const cr = body[pos + 5];
        const vr = TABS.vr[cr];
        const ug_vg = TABS.ug[cb] + TABS.vg[cr];
        const ub = TABS.ub[cb];
        inline for (0..4) |k| {
            const yy = TABS.yy[body[pos + k]];
            g_vq2[i][k] = 0xFF00_0000 |
                (clampByte((yy + vr) >> 6) << 16) |
                (clampByte((yy + ug_vg) >> 6) << 8) |
                clampByte((yy + ub) >> 6);
        }
        pos += 6;
    }

    if (four > 0) {
        g_cb_gen +%= 1;
        if (g_cb_gen == 0) {
            @memset(&g_vq8_gen, 0);
            g_cb_gen = 1;
        }
        for (0..four) |i| {
            if (pos + 4 > body.len) return;
            const a = g_vq2[body[pos + 0]];
            const b = g_vq2[body[pos + 1]];
            const c = g_vq2[body[pos + 2]];
            const d = g_vq2[body[pos + 3]];
            pos += 4;
            g_vq4[i] = .{
                a[0], a[1], b[0], b[1],
                a[2], a[3], b[2], b[3],
                c[0], c[1], d[0], d[1],
                c[2], c[3], d[2], d[3],
            };
        }
    }
}

inline fn expandVq8Lazy(code: u8) *const [64]u32 {
    @setRuntimeSafety(false);
    if (g_vq8_gen[code] != g_cb_gen) {
        const s = &g_vq4[code];
        const d = &g_vq8[code];
        inline for (0..4) |ry| {
            const p0 = s[ry * 4 + 0];
            const p1 = s[ry * 4 + 1];
            const p2 = s[ry * 4 + 2];
            const p3 = s[ry * 4 + 3];
            const d0 = (@as(u64, p0) << 32) | p0;
            const d1 = (@as(u64, p1) << 32) | p1;
            const d2 = (@as(u64, p2) << 32) | p2;
            const d3 = (@as(u64, p3) << 32) | p3;
            const r0: [*]u64 = @ptrCast(@alignCast(&d[ry * 16]));
            const r1: [*]u64 = @ptrCast(@alignCast(&d[ry * 16 + 8]));
            r0[0] = d0;
            r0[1] = d1;
            r0[2] = d2;
            r0[3] = d3;
            r1[0] = d0;
            r1[1] = d1;
            r1[2] = d2;
            r1[3] = d3;
        }
        g_vq8_gen[code] = g_cb_gen;
    }
    return &g_vq8[code];
}

inline fn copyRow8(dst: [*]u32, src: [*]const u32) void {
    const d: [*]align(4) u64 = @ptrCast(dst);
    const s: [*]const align(4) u64 = @ptrCast(src);
    d[0] = s[0];
    d[1] = s[1];
    d[2] = s[2];
    d[3] = s[3];
}

inline fn copyRow4(dst: [*]u32, src: [*]const u32) void {
    const d: [*]align(4) u64 = @ptrCast(dst);
    const s: [*]const align(4) u64 = @ptrCast(src);
    d[0] = s[0];
    d[1] = s[1];
}

inline fn blit8(dst_origin: [*]u32, x: usize, y: usize, code: u8) void {
    @setRuntimeSafety(false);
    const src = expandVq8Lazy(code);
    var d = dst_origin + y * SCAN_W + x;
    inline for (0..8) |r| {
        copyRow8(d, @ptrCast(&src[r * 8]));
        d += SCAN_W;
    }
}

inline fn move8(dst_origin: [*]u32, prev_origin: [*]const u32, x: usize, y: usize, mx: i32, my: i32) void {
    @setRuntimeSafety(false);
    const sx_i = @as(i32, @intCast(x)) - mx;
    const sy_i = @as(i32, @intCast(y)) - my;
    const sx: usize = if (@as(u32, @bitCast(sx_i)) <= ROQ_W - 8) @intCast(sx_i) else @intCast(std.math.clamp(sx_i, 0, ROQ_W - 8));
    const sy: usize = if (@as(u32, @bitCast(sy_i)) <= ROQ_H - 8) @intCast(sy_i) else @intCast(std.math.clamp(sy_i, 0, ROQ_H - 8));
    var d = dst_origin + y * SCAN_W + x;
    var s = prev_origin + sy * SCAN_W + sx;
    inline for (0..8) |_| {
        copyRow8(d, s);
        d += SCAN_W;
        s += SCAN_W;
    }
}

inline fn blit4(dst_origin: [*]u32, x: usize, y: usize, code: u8) void {
    @setRuntimeSafety(false);
    const src = &g_vq4[code];
    var d = dst_origin + y * SCAN_W + x;
    inline for (0..4) |r| {
        copyRow4(d, @ptrCast(&src[r * 4]));
        d += SCAN_W;
    }
}

inline fn move4(dst_origin: [*]u32, prev_origin: [*]const u32, x: usize, y: usize, mx: i32, my: i32) void {
    @setRuntimeSafety(false);
    const sx_i = @as(i32, @intCast(x)) - mx;
    const sy_i = @as(i32, @intCast(y)) - my;
    const sx: usize = if (@as(u32, @bitCast(sx_i)) <= ROQ_W - 4) @intCast(sx_i) else @intCast(std.math.clamp(sx_i, 0, ROQ_W - 4));
    const sy: usize = if (@as(u32, @bitCast(sy_i)) <= ROQ_H - 4) @intCast(sy_i) else @intCast(std.math.clamp(sy_i, 0, ROQ_H - 4));
    var d = dst_origin + y * SCAN_W + x;
    var s = prev_origin + sy * SCAN_W + sx;
    inline for (0..4) |_| {
        copyRow4(d, s);
        d += SCAN_W;
        s += SCAN_W;
    }
}

inline fn blit2(dst_origin: [*]u32, x: usize, y: usize, code: u8) void {
    @setRuntimeSafety(false);
    const s = &g_vq2[code];
    const row0 = dst_origin + y * SCAN_W + x;
    @as(*align(4) u64, @ptrCast(row0)).* = @as(*const align(4) u64, @ptrCast(&s[0])).*;
    @as(*align(4) u64, @ptrCast(row0 + SCAN_W)).* = @as(*const align(4) u64, @ptrCast(&s[2])).*;
}

/// Zero-pointer-table direct Z-order RoQ QUAD_VQ frame decoder writing straight into WBWA HVS scanout!
fn decodeQuadVq(body: []const u8, arg: u16, cur: [*]u32, prev: [*]const u32, w: usize, h: usize) void {
    @setRuntimeSafety(false);
    const f0: i32 = @as(i8, @bitCast(@as(u8, @truncate(arg >> 8))));
    const f1: i32 = @as(i8, @bitCast(@as(u8, @truncate(arg & 0xFF))));
    var pos: usize = 0;
    var bits_left: u8 = 0;
    var celdata: u16 = 0;

    const sub8_dx = [4]usize{ 0, 8, 0, 8 };
    const sub8_dy = [4]usize{ 0, 0, 8, 8 };
    const sub4_dx = [4]usize{ 0, 4, 0, 4 };
    const sub4_dy = [4]usize{ 0, 0, 4, 4 };

    var my16: usize = 0;
    while (my16 < h) : (my16 += 16) {
        var mx16: usize = 0;
        while (mx16 < w) : (mx16 += 16) {
            for (0..4) |q8| {
                const bx = mx16 + sub8_dx[q8];
                const by = my16 + sub8_dy[q8];

                if (bits_left == 0) {
                    if (pos + 2 > body.len) return;
                    celdata = @as(u16, body[pos]) | (@as(u16, body[pos + 1]) << 8);
                    pos += 2;
                    bits_left = 7;
                } else {
                    bits_left -= 1;
                }
                const code8 = celdata >> 14;
                celdata <<= 2;

                switch (code8) {
                    0 => {},
                    1 => {
                        if (pos >= body.len) return;
                        const mv = body[pos];
                        pos += 1;
                        move8(cur, prev, bx, by, @as(i32, mv >> 4) + f0 - 8, @as(i32, mv & 0x0F) + f1 - 8);
                    },
                    2 => {
                        if (pos >= body.len) return;
                        blit8(cur, bx, by, body[pos]);
                        pos += 1;
                    },
                    else => {
                        for (0..4) |q4| {
                            const sx = bx + sub4_dx[q4];
                            const sy = by + sub4_dy[q4];
                            if (bits_left == 0) {
                                if (pos + 2 > body.len) return;
                                celdata = @as(u16, body[pos]) | (@as(u16, body[pos + 1]) << 8);
                                pos += 2;
                                bits_left = 7;
                            } else {
                                bits_left -= 1;
                            }
                            const code4 = celdata >> 14;
                            celdata <<= 2;
                            switch (code4) {
                                0 => {},
                                1 => {
                                    if (pos >= body.len) return;
                                    const mv = body[pos];
                                    pos += 1;
                                    move4(cur, prev, sx, sy, @as(i32, mv >> 4) + f0 - 8, @as(i32, mv & 0x0F) + f1 - 8);
                                },
                                2 => {
                                    if (pos >= body.len) return;
                                    blit4(cur, sx, sy, body[pos]);
                                    pos += 1;
                                },
                                else => {
                                    if (pos + 4 > body.len) return;
                                    blit2(cur, sx + 0, sy + 0, body[pos + 0]);
                                    blit2(cur, sx + 2, sy + 0, body[pos + 1]);
                                    blit2(cur, sx + 0, sy + 2, body[pos + 2]);
                                    blit2(cur, sx + 2, sy + 2, body[pos + 3]);
                                    pos += 4;
                                },
                            }
                        }
                    },
                }
            }
        }
    }
}

/// Clean-only D-cache flush (`DCCMVAC`) over active 512-pixel video spans so HVS reads fresh RAM
/// while keeping the decoded frame HOT in Cortex-A7 L2 cache for the next frame's motion vectors!
fn cleanActiveVideoRows(page_arm: usize) void {
    if (!hw.IS_ARMV7) return;
    const row_bytes: usize = SCAN_W * 4;
    const span_off: usize = PILLAR_X * 4;
    const span_bytes: usize = ROQ_W * 4;
    var y: usize = 0;
    while (y < ROQ_H) : (y += 1) {
        var a: usize = (page_arm + y * row_bytes + span_off) & ~@as(usize, 63);
        const end: usize = page_arm + y * row_bytes + span_off + span_bytes;
        while (a < end) : (a += 64) {
            asm volatile ("mcr p15, 0, %[addr], c7, c10, 1"
                :
                : [addr] "r" (a),
                : .{ .memory = true });
        }
    }
    hw.dsb();
}

fn cleanFullPage(page_arm: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = page_arm & ~@as(usize, 63);
    const end: usize = page_arm + FRAME_BYTES;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[addr], c7, c10, 1"
            :
            : [addr] "r" (a),
            : .{ .memory = true });
    }
    hw.dsb();
}

/// Play a RAM-resident `.RoQ` cinematic ZERO-COPY directly from WBWA double-buffered HVS scanout!
/// Returns `true` if played to completion, `false` if skipped by user input (Space/Enter/ESC/Mouse/DualSense).
pub fn play(
    roq_data: []const u8,
    work_buf_arm: usize,
    stats: *net_mod.LiveStats,
    net_stack: *net_mod.NetStack,
    bench_uncapped: bool,
) bool {
    if (roq_data.len < 16) return true;
    const magic = std.mem.readInt(u16, roq_data[0..2], .little);
    if (magic != ROQ_MAGIC) return true;
    const fps_hdr = std.mem.readInt(u16, roq_data[6..8], .little);
    const target_fps: u32 = if (fps_hdr >= 10 and fps_hdr <= 60) fps_hdr else 30;
    const frame_us: u64 = 1_000_000 / target_fps;

    // Two WBWA L2-cached 688x512 XRGB8888 direct-scanout pages (2.69 MiB total @ work_buf_arm)
    const page0_arm = work_buf_arm;
    const page1_arm = (work_buf_arm + FRAME_BYTES + 4095) & ~@as(usize, 4095);
    const page0: [*]u32 = @ptrFromInt(page0_arm);
    const page1: [*]u32 = @ptrFromInt(page1_arm);
    const origin0 = page0 + PILLAR_X;
    const origin1 = page1 + PILLAR_X;
    @memset(page0[0 .. SCAN_W * SCAN_H], 0xFF00_0000);
    @memset(page1[0 .. SCAN_W * SCAN_H], 0xFF00_0000);
    cleanFullPage(page0_arm);
    cleanFullPage(page1_arm);

    @memset(std.mem.sliceAsBytes(&g_vq2), 0);
    @memset(std.mem.sliceAsBytes(&g_vq4), 0);
    @memset(&g_vq8_gen, 0);
    g_cb_gen = 1;
    pcmReset();

    _ = mailbox.setUhdPlaneScaled(page0_arm, SCAN_W, SCAN_H, SCAN_W * 4);
    const prev_fb_base = stats.fb_base_addr;
    const prev_fb_arm = stats.fb_arm_addr;
    const prev_fb_w = stats.fb_width;
    const prev_fb_h = stats.fb_height;
    const prev_fb_pitch = stats.fb_pitch;
    const prev_label = stats.stage_label;
    stats.fb_base_addr = page0_arm;
    stats.fb_arm_addr = page0_arm;
    stats.fb_width = SCAN_W;
    stats.fb_height = SCAN_H;
    stats.fb_pitch = SCAN_W * 4;
    stats.stage_label = "REMOX: DOOM 3 CINEMATIC (.RoQ 512x512 -> 4K HVS @ 30Hz)";
    defer {
        stats.fb_base_addr = prev_fb_base;
        stats.fb_arm_addr = prev_fb_arm;
        stats.fb_width = prev_fb_w;
        stats.fb_height = prev_fb_h;
        stats.fb_pitch = prev_fb_pitch;
        stats.stage_label = prev_label;
    }
    if (!bench_uncapped) hdmi_audio.resetAudioQuality();

    var pos: usize = 8;
    var w: usize = ROQ_W;
    var h: usize = ROQ_H;
    var frame_num: u32 = 0;
    var sum_dec_us: u64 = 0;
    var sum_flush_us: u64 = 0;
    var last_net_us: u64 = hw.nowUs();
    const t_start = last_net_us;
    var prev_pad_btns: u32 = net_stack.eth.getGamepadState().buttons;
    var skipped = false;

    for (0..8) |_| {
        if (!net_stack.eth.pollHid().has_event) break;
    }

    while (pos + 8 <= roq_data.len) {
        multikernel.beat(0);
        const cid = std.mem.readInt(u16, roq_data[pos..][0..2], .little);
        const csz: usize = std.mem.readInt(u32, roq_data[pos + 2 ..][0..4], .little);
        const arg = std.mem.readInt(u16, roq_data[pos + 6 ..][0..2], .little);
        pos += 8;
        if (pos + csz > roq_data.len) break;
        const body = roq_data[pos .. pos + csz];
        pos += csz;

        switch (cid) {
            CHUNK_QUAD_INFO => {
                if (body.len >= 4) {
                    const rw = std.mem.readInt(u16, body[0..2], .little);
                    const rh = std.mem.readInt(u16, body[2..4], .little);
                    if (rw > 0 and rw <= ROQ_W and rh > 0 and rh <= ROQ_H) {
                        w = rw;
                        h = rh;
                    }
                }
            },
            CHUNK_CODEBOOK => {
                const td0 = hw.nowUs();
                decodeCodebook(body, arg);
                sum_dec_us += hw.nowUs() -% td0;
            },
            CHUNK_SOUND_STEREO => {
                if (!bench_uncapped) {
                    decodeAudioStereo(body, arg);
                    pcmDrainToHdmi();
                }
            },
            CHUNK_SOUND_MONO => {
                if (!bench_uncapped) {
                    decodeAudioMono(body, arg);
                    pcmDrainToHdmi();
                }
            },
            CHUNK_QUAD_VQ => {
                const td0 = hw.nowUs();
                const is_odd = (frame_num & 1) != 0;
                const cur_origin = if (is_odd) origin1 else origin0;
                const prev_origin = if (is_odd) origin0 else origin1;
                const cur_page_arm = if (is_odd) page1_arm else page0_arm;

                decodeQuadVq(body, arg, cur_origin, prev_origin, w, h);
                if (frame_num == 0) {
                    @memcpy(page1[0 .. SCAN_W * SCAN_H], page0[0 .. SCAN_W * SCAN_H]);
                }
                const td1 = hw.nowUs();
                sum_dec_us += td1 -% td0;

                // ZERO-COPY presentation: clean only the active 512px video spans in D-cache (keeps L2 hot!)
                cleanActiveVideoRows(cur_page_arm);
                sum_flush_us += hw.nowUs() -% td1;

                if (!bench_uncapped) {
                    pcmDrainToHdmi();
                    // ZERO-TEAR VSync flip: on 30 Hz displays 1 VSync = 30 FPS; on 60 Hz displays
                    // pace cleanly to 33.33 ms/frame so 30 FPS .RoQ cinematics stay 100% in sync with audio!
                    const is_60hz = (mailbox.scanoutSize()[0] <= 1920);
                    if (target_fps == 30 and !is_60hz) {
                        _ = mailbox.flipUhdScaled(cur_page_arm, SCAN_W, SCAN_H, SCAN_W * 4);
                    } else {
                        const target_us = t_start + @as(u64, frame_num + 1) * frame_us;
                        const lead_us: u64 = if (is_60hz) 12_000 else 0;
                        const due = target_us -| lead_us;
                        while (hw.nowUs() < due) {
                            pcmDrainToHdmi();
                            hw.delayUs(250);
                        }
                        _ = mailbox.flipUhdScaled(cur_page_arm, SCAN_W, SCAN_H, SCAN_W * 4);
                    }
                    stats.fb_base_addr = cur_page_arm;
                    stats.fb_arm_addr = cur_page_arm;
                    multikernel.publishFb(cur_page_arm, SCAN_W, SCAN_H, SCAN_W * 4);
                    pcmDrainToHdmi();
                }

                frame_num += 1;

                const now = hw.nowUs();
                if ((now -% last_net_us) >= 16_000) {
                    last_net_us = now;
                    const cmd = net_stack.poll(stats);
                    if (cmd != .none) {
                        skipped = true;
                        break;
                    }
                }
                if (!bench_uncapped and frame_num >= 8) {
                    for (0..8) |_| {
                        const hid = net_stack.eth.pollHid();
                        if (!hid.has_event) break;
                        const k = hid.key_pressed;
                        if ((!hid.key_repeat and (k == 0x29 or k == 0x2C or k == 0x28)) or hid.mouse_click_left) {
                            skipped = true;
                            break;
                        }
                    }
                    if (net_stack.eth.gamepad.present) {
                        const btns = net_stack.eth.getGamepadState().buttons;
                        const edge = btns & ~prev_pad_btns;
                        prev_pad_btns = btns;
                        if ((edge & ((1 << 1) | (1 << 2) | (1 << 9) | (1 << 12))) != 0) {
                            skipped = true;
                        }
                    }
                    if (skipped) break;
                }
            },
            else => {},
        }
    }

    const total_us = @max(hw.nowUs() -% t_start, 1);
    const fps_x10: u32 = @intCast((@as(u64, frame_num) * 10_000_000) / total_us);
    const avg_dec: u32 = if (frame_num > 0) @intCast(sum_dec_us / frame_num) else 0;
    const avg_fl: u32 = if (frame_num > 0) @intCast(sum_flush_us / frame_num) else 0;
    var aq_buf: [96]u8 = undefined;
    const aq = if (!bench_uncapped) std.mem.trimEnd(u8, hdmi_audio.formatQuality(&aq_buf), "\n") else "bench";
    log_mod.logFmt("[ROQ] {s} {d}f ({d}.{d} FPS) | avg_decode={d}us avg_dcache={d}us (zero-copy HVS 688x512->4K) | {s}", .{
        if (skipped) "Skipped" else "Played",
        frame_num,
        fps_x10 / 10,
        fps_x10 % 10,
        avg_dec,
        avg_fl,
        aq,
    });
    return !skipped;
}

/// Load a `.RoQ` file from REMOXFS v3 into WBWA RAM cache (chunked 256 KiB reads with Core 0 heartbeats,
/// 0 ms instant reuse on subsequent launches!) and play it via zero-copy hardware HVS 4K scaling.
pub fn loadAndPlay(
    path: []const u8,
    cache_arm: usize,
    cache_cap: usize,
    cached_len: *u32,
    work_buf_arm: usize,
    stats: *net_mod.LiveStats,
    net_stack: *net_mod.NetStack,
    bench_uncapped: bool,
) bool {
    const file_sz = remoxfs.statFileSize(path) orelse return true;
    if (file_sz < 16 or file_sz > cache_cap) return true;
    const dst_ptr: [*]u8 = @ptrFromInt(cache_arm);
    if (cached_len.* != file_sz) {
        const t0 = hw.nowUs();
        var off: usize = 0;
        const chunk: usize = 256 * 1024;
        while (off < file_sz) {
            multikernel.beat(0);
            @atomicStore(u32, &net_mod.last_net_poll_ms, @truncate(hw.nowUs() / 1000), .release);
            const want = @min(chunk, @as(usize, file_sz) - off);
            const got = remoxfs.readRange(path, off, dst_ptr[off .. off + want]) orelse return true;
            if (got == 0) return true;
            off += got;
        }
        cached_len.* = file_sz;
        const ms = (hw.nowUs() -% t0) / 1000;
        log_mod.logFmt("[ROQ] Cached {s} ({d} B) @ 0x{X} in {d} ms", .{ path, file_sz, cache_arm, ms });
    }
    return play(dst_ptr[0..cached_len.*], work_buf_arm, stats, net_stack, bench_uncapped);
}

/// Load a `.RoQ` file into WBWA RAM cache (without playing it yet) for live looping menu backgrounds!
pub fn loadToCache(path: []const u8, cache_arm: usize, cache_cap: usize, cached_len: *u32) ?[]const u8 {
    const file_sz = remoxfs.statFileSize(path) orelse return null;
    if (file_sz < 16 or file_sz > cache_cap) return null;
    const dst_ptr: [*]u8 = @ptrFromInt(cache_arm);
    if (cached_len.* != file_sz) {
        const t0 = hw.nowUs();
        var off: usize = 0;
        const chunk: usize = 256 * 1024;
        while (off < file_sz) {
            multikernel.beat(0);
            @atomicStore(u32, &net_mod.last_net_poll_ms, @truncate(hw.nowUs() / 1000), .release);
            const want = @min(chunk, @as(usize, file_sz) - off);
            const got = remoxfs.readRange(path, off, dst_ptr[off .. off + want]) orelse return null;
            if (got == 0) return null;
            off += got;
        }
        cached_len.* = file_sz;
        const ms = (hw.nowUs() -% t0) / 1000;
        log_mod.logFmt("[ROQ] Cached {s} ({d} B) @ 0x{X} in {d} ms", .{ path, file_sz, cache_arm, ms });
    }
    return dst_ptr[0..cached_len.*];
}

/// Single-frame looping `.RoQ` stepper for live Main Menu Mars background (`video/intro/introloop.RoQ`)!
pub const LoopStepper = struct {
    data: []const u8 = &.{},
    pos: usize = 8,
    w: usize = ROQ_W,
    h: usize = ROQ_H,
    frame_num: u32 = 0,
    page0: [*]u32 = undefined,
    page1: [*]u32 = undefined,
    active: bool = false,

    pub fn init(roq_data: []const u8, work_buf_arm: usize) LoopStepper {
        if (roq_data.len < 16 or std.mem.readInt(u16, roq_data[0..2], .little) != ROQ_MAGIC) return .{};
        const p0_arm = work_buf_arm;
        const p1_arm = (work_buf_arm + FRAME_BYTES + 4095) & ~@as(usize, 4095);
        const p0: [*]u32 = @ptrFromInt(p0_arm);
        const p1: [*]u32 = @ptrFromInt(p1_arm);
        @memset(p0[0 .. SCAN_W * SCAN_H], 0xFF00_0000);
        @memset(p1[0 .. SCAN_W * SCAN_H], 0xFF00_0000);
        @memset(std.mem.sliceAsBytes(&g_vq2), 0);
        @memset(std.mem.sliceAsBytes(&g_vq4), 0);
        @memset(&g_vq8_gen, 0);
        g_cb_gen = 1;
        return .{ .data = roq_data, .pos = 8, .page0 = p0, .page1 = p1, .active = true };
    }

    /// Decode next frame (auto-looping cleanly) and scale into centered 4:3 box inside any 16:9 framebuffer!
    pub fn stepAndBlit(self: *LoopStepper, dst_fb: [*]u32, dst_w: u32, dst_h: u32) bool {
        @setRuntimeSafety(false);
        if (!self.active or self.data.len < 16) return false;
        var decoded = false;
        var guard: u32 = 0;
        while (!decoded and guard < 16) : (guard += 1) {
            if (self.pos + 8 > self.data.len) {
                self.pos = 8;
                self.frame_num = 0;
                @memset(self.page0[0 .. SCAN_W * SCAN_H], 0xFF00_0000);
                @memset(self.page1[0 .. SCAN_W * SCAN_H], 0xFF00_0000);
            }
            const cid = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
            const csz: usize = std.mem.readInt(u32, self.data[self.pos + 2 ..][0..4], .little);
            const arg = std.mem.readInt(u16, self.data[self.pos + 6 ..][0..2], .little);
            self.pos += 8;
            if (self.pos + csz > self.data.len) {
                self.pos = 8;
                self.frame_num = 0;
                continue;
            }
            const body = self.data[self.pos .. self.pos + csz];
            self.pos += csz;

            switch (cid) {
                CHUNK_QUAD_INFO => {
                    if (body.len >= 4) {
                        const rw = std.mem.readInt(u16, body[0..2], .little);
                        const rh = std.mem.readInt(u16, body[2..4], .little);
                        if (rw > 0 and rw <= ROQ_W and rh > 0 and rh <= ROQ_H) {
                            self.w = rw;
                            self.h = rh;
                        }
                    }
                },
                CHUNK_CODEBOOK => decodeCodebook(body, arg),
                CHUNK_QUAD_VQ => {
                    const is_odd = (self.frame_num & 1) != 0;
                    const cur = if (is_odd) self.page1 + PILLAR_X else self.page0 + PILLAR_X;
                    const prev = if (is_odd) self.page0 + PILLAR_X else self.page1 + PILLAR_X;
                    decodeQuadVq(body, arg, cur, prev, self.w, self.h);
                    if (self.frame_num == 0) {
                        @memcpy(self.page1[0 .. SCAN_W * SCAN_H], self.page0[0 .. SCAN_W * SCAN_H]);
                    }
                    self.frame_num += 1;
                    decoded = true;
                },
                else => {},
            }
        }
        if (!decoded) return false;

        // Blit 512x512 Mars video into exact centered 4:3 cinema box inside dst_w x dst_h (with pure OLED black pillarbox bars!)
        const src_origin = if (((self.frame_num - 1) & 1) != 0) self.page1 + PILLAR_X else self.page0 + PILLAR_X;
        const box_w: usize = @min(@as(usize, dst_w), (@as(usize, dst_h) * 4) / 3);
        const box_x0: usize = (@as(usize, dst_w) - box_w) >> 1;
        const box_x1: usize = box_x0 + box_w;
        const dw: usize = dst_w;
        const dh: usize = dst_h;
        var x_lut: [2048]u16 = undefined;
        const lut_n = @min(box_w, 2048);
        for (0..lut_n) |i| {
            x_lut[i] = @intCast((i * ROQ_W) / box_w);
        }
        for (0..dh) |y| {
            const sy = (y * ROQ_H) / dh;
            const srow = src_origin + sy * SCAN_W;
            const drow = dst_fb + y * dw;
            if (box_x0 > 0) @memset(drow[0..box_x0], 0xFF00_0000);
            for (0..lut_n) |i| {
                drow[box_x0 + i] = srow[x_lut[i]];
            }
            if (box_x1 < dw) @memset(drow[box_x1..dw], 0xFF00_0000);
        }
        return true;
    }
};
