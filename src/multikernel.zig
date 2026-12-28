//! REMOX 4-Core Barrelfish-Style Multikernel Coordinator & Core 3 Immortal Debugger!
//! Instead of a single fragile SMP blob where a Core 0 panic kills the whole machine:
//!   - Core 0 (OS-0): UI / Graphics / Audio / Primary Network
//!   - Core 1 (OS-1): Isolated ARMv7 USR-mode Sandbox Compute OS
//!   - Core 2 (OS-2): Storage Vault & Compute Worker OS
//!   - Core 3 (OS-3): IMMORTAL ISOLATED DEBUGGER & WATCHDOG OS
//!       Monitors Core 0's live heartbeat; if Core 0 panics or hangs > 3.5s,
//!       Core 3 seizes the framebuffer + LAN9514 Ethernet NIC, renders a Swiss-Red
//!       post-mortem crash debugger on TV, and stays reachable via SSH & REMO-NET!

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");
const vector = @import("vector.zig");
const log_mod = @import("log.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const hotload = @import("hotload.zig");
const vchiq = @import("vchiq.zig");
const hls = @import("hls.zig");
const foundation = @import("foundation.zig");

pub const CoreRole = enum(u8) {
    ui_graphics = 0, // Core 0
    usr_compute = 1, // Core 1
    storage_vault = 2, // Core 2
    immortal_dbg = 3, // Core 3
};

pub fn roleName(core: usize) []const u8 {
    return switch (core) {
        0 => "OS-0: UI/GFX/NET",
        1 => "OS-1: 3D/COMPUTE",
        2 => "OS-2: AUDIO-DSP",
        3 => "OS-3: DBG+STREAM",
        else => "UNKNOWN",
    };
}

pub const CrashSnapshot = struct {
    active: u32 = 0, // 1 = Core 0 panicked or hung!
    crashed_core: u32 = 0,
    timestamp_us: u64 = 0,
    pc: u32 = 0,
    lr: u32 = 0,
    sp: u32 = 0,
    cpsr: u32 = 0,
    dfsr: u32 = 0,
    dfar: u32 = 0,
    reason_len: usize = 0,
    reason: [128]u8 = @splat(0),
};

// Hardware-coherent SMP cross-core heartbeat & crash mailbox (cached Shareable RAM across Cores 0..3!)
pub var core_hb_ms: [4]u32 align(32) = .{ 0, 0, 0, 0 };
pub var core_ticks: [4]u32 align(32) = .{ 0, 0, 0, 0 };
pub var core0_watchdog_armed: u32 align(32) = 0;
pub var rescue_active: u32 align(32) = 0;
pub var crash: CrashSnapshot align(32) = .{};

// Live Self-Healing Reincarnation Server (OS-3 -> OS-0, inspired by Minix 3 & Barrelfish!)
pub var core0_reincarnate_req: u32 align(32) = 0;
pub var core0_reincarnate_count: u32 align(32) = 0;
pub var last_heal_reason_len: usize = 0;
pub var last_heal_reason: [128]u8 = @splat(0);
pub var last_heal_pc: u32 = 0;
pub var last_heal_lr: u32 = 0;
pub var last_heal_sp: u32 = 0;
pub var last_heal_cpsr: u32 = 0;
pub var last_heal_dfsr: u32 = 0;
pub var last_heal_dfar: u32 = 0;
pub var last_heal_ts_us: u64 = 0;

pub inline fn isCore0ReincarnateRequested() bool {
    return @atomicLoad(u32, &core0_reincarnate_req, .acquire) != 0;
}

/// Called by Core 0 after reporting a panic or kernel fault: parks cleanly in WFE until
/// OS-3 (Core 3) silences audio, records the post-mortem, and signals live resurrection!
pub fn waitForCore3Reincarnation() noreturn {
    if (hw.IS_ARMV7) {
        while (@atomicLoad(u32, &core0_reincarnate_req, .acquire) == 0) {
            asm volatile ("wfe");
        }
        const reinc = @extern(*const fn () callconv(.c) noreturn, .{ .name = "remox_core0_reincarnate" });
        reinc();
    }
    while (true) {}
}

// Live 100Hz JTAG-like PC/LR/SP/CPSR sampler for Core 0 so hangs report exact frozen PC!
pub var core0_last_pc: u32 align(32) = 0;
pub var core0_last_lr: u32 align(32) = 0;
pub var core0_last_sp: u32 align(32) = 0;
pub var core0_last_cpsr: u32 align(32) = 0;

pub inline fn sampleCore0Regs(pc: u32, lr: u32, sp: u32, cpsr: u32) void {
    @atomicStore(u32, &core0_last_pc, pc, .monotonic);
    @atomicStore(u32, &core0_last_lr, lr, .monotonic);
    @atomicStore(u32, &core0_last_sp, sp, .monotonic);
    @atomicStore(u32, &core0_last_cpsr, cpsr, .monotonic);
}

// Shared active framebuffer geometry so Core 3 can draw post-mortem screen AND stream live video!
pub var rescue_fb_addr: usize align(32) = 0;
pub var rescue_fb_w: u32 align(32) = 960;
pub var rescue_fb_h: u32 align(32) = 540;
pub var rescue_fb_pitch: u32 align(32) = 960 * 4;

// Core 3 Live Video Streamer (OS-3 -> 640x360 / 960x540 / 1920x1080 Native Full HD RGB565 + RLE16!)
// Triple-buffered in cached WBWA RAM at 0x0500_0000 (3 x 2 MB = 6 MB, zero .bss bloat!)
pub const STREAM_MAX_W: u32 = 1920;
pub const STREAM_MAX_H: u32 = 1080;
pub const STREAM_SLOT_WORDS: usize = 1024 * 1024; // 2 MB per slot (1,048,576 u16 words)
const STREAM_RAM_BASE: usize = 0x0500_0000;

pub var stream_mode: u32 align(32) = 1; // 0=640x360, 1=960x540 (default HD!), 2=1920x1080 (Full HD!)
pub var stream_rle_bytes: [3]u32 align(32) = .{ 0, 0, 0 };
pub var stream_slot_w: [3]u32 align(32) = .{ 960, 960, 960 };
pub var stream_slot_h: [3]u32 align(32) = .{ 540, 540, 540 };
pub var stream_ready_idx: u32 align(32) = 0;
pub var stream_tx_idx: u32 align(32) = 0;
pub var stream_frame_seq: u32 align(32) = 0;
pub var stream_last_req_ms: u32 align(32) = 0;
pub var stream_capture_us: u32 align(32) = 0;
var stream_row_tmp: [STREAM_MAX_W]u16 align(32) = undefined;

pub inline fn streamSlotPtr(slot: usize) [*]u16 {
    return @ptrFromInt(STREAM_RAM_BASE + (slot % 3) * (STREAM_SLOT_WORDS * 2));
}

pub fn setStreamMode(m: u32) void {
    @atomicStore(u32, &stream_mode, @min(m, 2), .release);
}

pub fn touchVideoStream() void {
    @atomicStore(u32, &stream_last_req_ms, nowMs32(), .release);
}

pub fn latchStreamTxSlot() u32 {
    const r = @atomicLoad(u32, &stream_ready_idx, .acquire) % 3;
    @atomicStore(u32, &stream_tx_idx, r, .release);
    return r;
}

// ============================================================================
// Core 3 Hardware H.264 Streamer (VideoCore IV Silicon via VCHIQ + SMEM Zero-Copy!)
// Triple-buffered in cached RAM at 0x0560_0000 (3 x 256 KB = 768 KB, clear of RLE16 & sandboxes!)
// ============================================================================
const H264_RAM_BASE: usize = 0x0560_0000;
pub const H264_SLOT_BYTES: usize = 512 * 1024;
pub var h264_slot_len: [3]u32 align(32) = .{ 0, 0, 0 };
pub var h264_slot_flags: [3]u32 align(32) = .{ 0, 0, 0 };
pub var h264_ready_idx: u32 align(32) = 0;
pub var h264_tx_idx: u32 align(32) = 0;
pub var h264_frame_seq: u32 align(32) = 0;
pub var h264_last_req_ms: u32 align(32) = 0;
pub var h264_want_keyframe: u32 align(32) = 0;
pub var h264_res_mode: u32 align(32) = 1; // 0=1280x720 Fast HD, 1=1920x1080 Full HD!

pub inline fn h264SlotPtr(slot: usize) [*]u8 {
    return @ptrFromInt(H264_RAM_BASE + (slot % 3) * H264_SLOT_BYTES);
}

pub fn setH264ResMode(m: u32) void {
    @atomicStore(u32, &h264_res_mode, @min(m, 1), .release);
    @atomicStore(u32, &h264_want_keyframe, 1, .release);
}

pub fn touchH264Stream() void {
    @atomicStore(u32, &h264_last_req_ms, nowMs32(), .release);
}

pub fn requestH264Keyframe() void {
    @atomicStore(u32, &h264_want_keyframe, 1, .release);
}

pub fn latchH264TxSlot() u32 {
    const r = @atomicLoad(u32, &h264_ready_idx, .acquire) % 3;
    @atomicStore(u32, &h264_tx_idx, r, .release);
    return r;
}

pub fn captureH264FrameOnCore3() void {
    if (!hw.IS_ARMV7) return;
    const fb_addr = @atomicLoad(usize, &rescue_fb_addr, .acquire);
    const fw = @atomicLoad(u32, &rescue_fb_w, .acquire);
    const fh = @atomicLoad(u32, &rescue_fb_h, .acquire);
    const pitch = @atomicLoad(u32, &rescue_fb_pitch, .acquire);
    if (fb_addr == 0 or fw < 160 or fh < 90 or pitch < fw * 4) return;

    const rm = @atomicLoad(u32, &h264_res_mode, .acquire);
    const enc_w: u32 = if (rm == 0) 1280 else 1920;
    const enc_h: u32 = if (rm == 0) 720 else 1080;
    const enc_br: u32 = if (rm == 0) 4_000_000 else 6_000_000;
    if (!vchiq.hw_enc.ready or !vchiq.hw_enc.is_h264 or vchiq.hw_enc.width != enc_w or vchiq.hw_enc.height != enc_h) {
        if (!vchiq.initHwEncoder(true, enc_w, enc_h, enc_br)) return;
    }

    const rdy = @atomicLoad(u32, &h264_ready_idx, .acquire) % 3;
    const txi = @atomicLoad(u32, &h264_tx_idx, .acquire) % 3;
    var wr_idx: usize = 0;
    while (wr_idx < 3) : (wr_idx += 1) {
        if (wr_idx != rdy and wr_idx != txi) break;
    }
    if (wr_idx >= 3) wr_idx = (rdy + 1) % 3;

    const want_idr = (@atomicRmw(u32, &h264_want_keyframe, .Xchg, 0, .acq_rel) != 0) or hls.shouldForceKeyframe();
    const dst = h264SlotPtr(wr_idx)[0..H264_SLOT_BYTES];
    const n = vchiq.encodeFrameEx(fb_addr, fw, fh, pitch / 4, dst, want_idr) orelse return;
    if (n == 0) return;

    // Feed live Apple HLS 188-byte MPEG-TS muxer with exact capture timestamp for tight A/V lip-sync!
    hw.dmb();
    const cap_us = vchiq.last_capture_us;
    hls.pushH264Frame(dst[0..n], vchiq.hw_enc.last_flags, if (cap_us != 0) cap_us else hw.nowUs());

    hw.dsb();
    @atomicStore(u32, &h264_slot_len[wr_idx], @intCast(n), .release);
    @atomicStore(u32, &h264_slot_flags[wr_idx], vchiq.hw_enc.last_flags, .release);
    @atomicStore(u32, &h264_ready_idx, @intCast(wr_idx), .release);
    const prev = @atomicLoad(u32, &h264_frame_seq, .monotonic);
    @atomicStore(u32, &h264_frame_seq, prev +% 1, .release);
}

inline fn flushRleRun(dst: [*]u16, out_w: *usize, run_px: u16, run_len: u32, lit_start_out: *usize, lit_len: *u32) void {
    if (run_len == 0) return;
    if (run_len >= 3) {
        if (lit_len.* > 0) {
            dst[lit_start_out.*] = @intCast(lit_len.* - 1);
            lit_len.* = 0;
        }
        var rem = run_len;
        while (rem > 0) {
            const take: u32 = @min(rem, 32768);
            if (out_w.* + 2 <= STREAM_SLOT_WORDS) {
                dst[out_w.*] = @as(u16, 0x8000) | @as(u16, @intCast(take - 1));
                dst[out_w.* + 1] = run_px;
                out_w.* += 2;
            }
            rem -= take;
        }
    } else {
        var k: u32 = 0;
        while (k < run_len) : (k += 1) {
            if (lit_len.* == 0 or lit_len.* >= 32768) {
                if (lit_len.* > 0) dst[lit_start_out.*] = @intCast(lit_len.* - 1);
                lit_start_out.* = out_w.*;
                out_w.* += 1;
                lit_len.* = 0;
            }
            if (out_w.* < STREAM_SLOT_WORDS) {
                dst[out_w.*] = run_px;
                out_w.* += 1;
                lit_len.* += 1;
            }
        }
    }
}

/// Downscale or 1:1 capture active HDMI framebuffer on Physical Core 3 -> 640x360 / 960x540 / 1920x1080 RLE16!
/// Uses 8-word burst loads (@Vector(8, u32)) + instant 8-pixel pure-OLED black skip for maximum AXI speed!
pub fn captureStreamFrameOnCore3() void {
    const fb_addr = @atomicLoad(usize, &rescue_fb_addr, .acquire);
    const fw = @atomicLoad(u32, &rescue_fb_w, .acquire);
    const fh = @atomicLoad(u32, &rescue_fb_h, .acquire);
    const pitch = @atomicLoad(u32, &rescue_fb_pitch, .acquire);
    if (fb_addr == 0 or fw < 160 or fh < 90 or pitch < fw * 4) return;

    const mode = @atomicLoad(u32, &stream_mode, .acquire);
    const target_w: u32 = switch (mode) {
        0 => 640,
        2 => if (fw >= 1920) 1920 else fw,
        else => if (fw >= 960) 960 else fw,
    };
    const target_h: u32 = switch (mode) {
        0 => 360,
        2 => if (fh >= 1080) 1080 else fh,
        else => if (fh >= 540) 540 else fh,
    };

    const t0 = hw.nowUs();
    const rdy = @atomicLoad(u32, &stream_ready_idx, .acquire) % 3;
    const txi = @atomicLoad(u32, &stream_tx_idx, .acquire) % 3;
    var wr_idx: usize = 0;
    while (wr_idx < 3) : (wr_idx += 1) {
        if (wr_idx != rdy and wr_idx != txi) break;
    }
    if (wr_idx >= 3) wr_idx = (rdy + 1) % 3;

    const dst = streamSlotPtr(wr_idx);
    var out_w: usize = 0;
    const p32: usize = @as(usize, pitch) / 4;
    const src_base: [*]const u32 = @ptrFromInt(fb_addr);

    const exact_1x = (fw == target_w and fh == target_h);
    const exact_2x = (fw == target_w * 2 and fh == target_h * 2);
    const exact_3x = (fw == target_w * 3 and fh == target_h * 3);
    const rgb_mask: @Vector(8, u32) = @splat(0x00FF_FFFF);

    var run_px: u16 = 0;
    var run_len: u32 = 0;
    var lit_start_out: usize = 0;
    var lit_len: u32 = 0;

    var dy: u32 = 0;
    while (dy < target_h) : (dy += 1) {
        const sy: usize = if (exact_1x) @as(usize, dy) else if (exact_2x) @as(usize, dy) * 2 else if (exact_3x) @as(usize, dy) * 3 else (@as(usize, dy) * @as(usize, fh)) / target_h;
        const srow = src_base + sy * p32;

        if (exact_1x) {
            // Ultra-fast 1920x1080 Full HD path: 8-pixel burst load + instant all-black skip!
            var sx: usize = 0;
            while (sx + 8 <= target_w) : (sx += 8) {
                const v8: @Vector(8, u32) = srow[sx..][0..8].*;
                if (@reduce(.Or, v8 & rgb_mask) == 0) {
                    if (run_len > 0 and run_px == 0) {
                        run_len += 8;
                    } else {
                        flushRleRun(dst, &out_w, run_px, run_len, &lit_start_out, &lit_len);
                        run_px = 0;
                        run_len = 8;
                    }
                    continue;
                }
                const arr: [8]u32 = v8;
                inline for (arr) |px| {
                    const p16: u16 = @as(u16, @truncate((px >> 19) & 0x1F)) << 11 |
                        @as(u16, @truncate((px >> 10) & 0x3F)) << 5 |
                        @as(u16, @truncate((px >> 3) & 0x1F));
                    if (run_len > 0 and p16 == run_px) {
                        run_len += 1;
                    } else {
                        flushRleRun(dst, &out_w, run_px, run_len, &lit_start_out, &lit_len);
                        run_px = p16;
                        run_len = 1;
                    }
                }
            }
            continue;
        } else if (exact_2x) {
            // Ultra-fast 960x540 HD path (exact 2x2 off 1080p): 8-word burst -> 4 output pixels + instant all-black skip!
            var sx: usize = 0;
            while (sx + 8 <= fw) : (sx += 8) {
                const v8: @Vector(8, u32) = srow[sx..][0..8].*;
                if (@reduce(.Or, v8 & rgb_mask) == 0) {
                    if (run_len > 0 and run_px == 0) {
                        run_len += 4;
                    } else {
                        flushRleRun(dst, &out_w, run_px, run_len, &lit_start_out, &lit_len);
                        run_px = 0;
                        run_len = 4;
                    }
                    continue;
                }
                const arr: [8]u32 = v8;
                inline for ([_]usize{ 0, 2, 4, 6 }) |idx| {
                    const px = arr[idx];
                    const p16: u16 = @as(u16, @truncate((px >> 19) & 0x1F)) << 11 |
                        @as(u16, @truncate((px >> 10) & 0x3F)) << 5 |
                        @as(u16, @truncate((px >> 3) & 0x1F));
                    if (run_len > 0 and p16 == run_px) {
                        run_len += 1;
                    } else {
                        flushRleRun(dst, &out_w, run_px, run_len, &lit_start_out, &lit_len);
                        run_px = p16;
                        run_len = 1;
                    }
                }
            }
            continue;
        }

        // Generic / 3x3 (640x360) path
        var dx: u32 = 0;
        if (exact_3x) {
            var sx: usize = 0;
            while (dx < target_w) : ({
                dx += 1;
                sx += 3;
            }) {
                const px = srow[sx];
                stream_row_tmp[dx] = @as(u16, @truncate((px >> 19) & 0x1F)) << 11 |
                    @as(u16, @truncate((px >> 10) & 0x3F)) << 5 |
                    @as(u16, @truncate((px >> 3) & 0x1F));
            }
        } else {
            while (dx < target_w) : (dx += 1) {
                const sx: usize = (@as(usize, dx) * @as(usize, fw)) / target_w;
                const px = srow[sx];
                stream_row_tmp[dx] = @as(u16, @truncate((px >> 19) & 0x1F)) << 11 |
                    @as(u16, @truncate((px >> 10) & 0x3F)) << 5 |
                    @as(u16, @truncate((px >> 3) & 0x1F));
            }
        }
        var i: usize = 0;
        while (i < target_w) : (i += 1) {
            const p16 = stream_row_tmp[i];
            if (run_len > 0 and p16 == run_px) {
                run_len += 1;
            } else {
                flushRleRun(dst, &out_w, run_px, run_len, &lit_start_out, &lit_len);
                run_px = p16;
                run_len = 1;
            }
        }
    }

    flushRleRun(dst, &out_w, run_px, run_len, &lit_start_out, &lit_len);
    if (lit_len > 0) {
        dst[lit_start_out] = @intCast(lit_len - 1);
    }

    hw.dsb();
    @atomicStore(u32, &stream_slot_w[wr_idx], target_w, .release);
    @atomicStore(u32, &stream_slot_h[wr_idx], target_h, .release);
    @atomicStore(u32, &stream_rle_bytes[wr_idx], @intCast(out_w * 2), .release);
    @atomicStore(u32, &stream_ready_idx, @intCast(wr_idx), .release);
    const prev_seq = @atomicLoad(u32, &stream_frame_seq, .monotonic);
    @atomicStore(u32, &stream_frame_seq, prev_seq +% 1, .release);
    @atomicStore(u32, &stream_capture_us, @truncate(hw.nowUs() -% t0), .monotonic);
}

// Callback pointer registered by main.zig so Core 3 can seize Ethernet + SSH in rescue mode!
pub const RescueLoopFn = *const fn () callconv(.c) noreturn;
pub var rescue_net_loop: ?RescueLoopFn = null;

inline fn nowMs32() u32 {
    return @truncate(hw.nowUs() / 1000);
}

var last_vote_ms: [4]u32 align(32) = .{ 0, 0, 0, 0 };

pub fn init() void {
    const now = nowMs32();
    for (0..4) |i| {
        @atomicStore(u32, &core_hb_ms[i], now, .release);
        @atomicStore(u32, &core_ticks[i], 0, .release);
        last_vote_ms[i] = 0;
    }
    @atomicStore(u32, &core0_watchdog_armed, 0, .release);
    @atomicStore(u32, &rescue_active, 0, .release);
    @atomicStore(u32, &core0_reincarnate_req, 0, .release);
    @atomicStore(u32, &core0_reincarnate_count, 0, .release);
    last_heal_reason_len = 0;
    last_heal_pc = 0;
    crash = .{};
    foundation.init();
}

pub fn armCore0Watchdog() void {
    @atomicStore(u32, &core_hb_ms[0], nowMs32(), .release);
    @atomicStore(u32, &core0_watchdog_armed, 1, .release);
}

pub fn disarmCore0Watchdog() void {
    @atomicStore(u32, &core0_watchdog_armed, 0, .release);
}

pub inline fn beat(core_id: usize) void {
    if (core_id < 4) {
        const now = nowMs32();
        @atomicStore(u32, &core_hb_ms[core_id], now, .release);
        const prev = @atomicLoad(u32, &core_ticks[core_id], .monotonic);
        @atomicStore(u32, &core_ticks[core_id], prev +% 1, .monotonic);
        // Publish signed 64-byte SWMR vote into The Foundation Quorum Matrix (every >= 10ms per core!)
        if ((now -% last_vote_ms[core_id]) >= 10 or last_vote_ms[core_id] == 0) {
            last_vote_ms[core_id] = now;
            foundation.publishVote(core_id, 0, 0, .{
                @bitCast(prev +% 1),
                @bitCast(@atomicLoad(u32, &h264_frame_seq, .monotonic)),
                @bitCast(@atomicLoad(u32, &hls.published_seq, .monotonic)),
                @bitCast(@atomicLoad(u32, &core0_reincarnate_count, .monotonic)),
                @bitCast(@atomicLoad(u32, &vchiq.v3d_running, .monotonic)),
                @bitCast(@atomicLoad(u32, &foundation.sin_city_total, .monotonic)),
            });
        }
    }
}

pub fn publishFb(arm_addr: usize, w: u32, h: u32, pitch: u32) void {
    @atomicStore(usize, &rescue_fb_addr, arm_addr, .release);
    @atomicStore(u32, &rescue_fb_w, w, .release);
    @atomicStore(u32, &rescue_fb_h, h, .release);
    @atomicStore(u32, &rescue_fb_pitch, pitch, .release);
}

/// Called by Core 0 on kernel panic or fatal fault — captures register snapshot and hands control to Core 3!
pub fn reportCore0Crash(reason: []const u8, pc: u32, lr: u32, sp: u32, cpsr: u32, dfsr: u32, dfar: u32) void {
    crash.crashed_core = 0;
    crash.timestamp_us = hw.nowUs();
    crash.pc = pc;
    crash.lr = lr;
    crash.sp = sp;
    crash.cpsr = cpsr;
    crash.dfsr = dfsr;
    crash.dfar = dfar;
    const n = @min(reason.len, crash.reason.len);
    @memcpy(crash.reason[0..n], reason[0..n]);
    crash.reason_len = n;
    hw.dsb();
    @atomicStore(u32, &crash.active, 1, .release);
    hw.dsb();
}

/// Render an extreme minimalist OLED post-mortem crash screen directly from Core 3!
pub fn drawCore3RescueScreen() void {
    const fb_addr = @atomicLoad(usize, &rescue_fb_addr, .acquire);
    const fw = @atomicLoad(u32, &rescue_fb_w, .acquire);
    const fh = @atomicLoad(u32, &rescue_fb_h, .acquire);
    const pitch = @atomicLoad(u32, &rescue_fb_pitch, .acquire);
    if (fb_addr == 0 or fw < 320 or fh < 200) return;

    const buf: [*]u32 = @ptrFromInt(fb_addr);
    const p32: usize = @as(usize, pitch) / 4;

    const BLACK: u32 = 0xFF00_0000;
    const BORDER: u32 = 0xFF77_7777;
    const RED: u32 = 0xFFE0_4828;
    const INK: u32 = 0xFFEB_EBEB;
    const MUTED: u32 = 0xFF82_8282;

    var y: usize = 0;
    while (y < fh) : (y += 1) {
        @memset((buf + y * p32)[0..fw], BLACK);
    }
    const sf: f32 = @as(f32, @floatFromInt(fw)) / 960.0;
    const m: usize = @intFromFloat(28.0 * sf);
    const hdr_off: usize = @intFromFloat(38.0 * sf);
    if (fw > m * 2 + 20 and fh > m * 2 + hdr_off + 20) {
        const bw: usize = fw - m * 2;
        const bh: usize = fh - m * 2;
        @memset((buf + m * p32)[m .. m + bw], BORDER);
        @memset((buf + (m + bh - 1) * p32)[m .. m + bw], BORDER);
        @memset((buf + (m + hdr_off) * p32)[m + 1 .. m + bw - 1], RED);
        var ry: usize = m;
        while (ry < m + bh) : (ry += 1) {
            (buf + ry * p32)[m] = BORDER;
            (buf + ry * p32)[m + bw - 1] = BORDER;
        }
    }

    const tx: i32 = @intFromFloat(46.0 * sf);
    const ty0: i32 = @intFromFloat(41.0 * sf);
    const th: f32 = 11.5 * sf;
    const ts: f32 = @max(1.1 * sf, 1.0);
    vector.drawTextProp(buf, p32, fw, fh, tx, ty0, "CORE 3 IMMORTAL DEBUGGER  //  CORE 0 HALTED", RED, th, ts);

    var b: [140]u8 = undefined;
    var ly: i32 = @intFromFloat(84.0 * sf);
    const step_s: i32 = @intFromFloat(22.0 * sf);
    const bh_px: f32 = 9.5 * sf;
    const bs_px: f32 = @max(0.95 * sf, 0.9);
    const rsn = crash.reason[0..crash.reason_len];
    const l0 = std.fmt.bufPrint(&b, "REASON : {s}", .{if (rsn.len > 0) rsn else "CORE 0 HEARTBEAT TIMEOUT (>4.5s)"}) catch b[0..0];
    vector.drawTextProp(buf, p32, fw, fh, tx, ly, l0, RED, bh_px, bs_px);
    ly += step_s;

    const l1 = std.fmt.bufPrint(&b, "STATUS : CORE 0 FROZEN  |  CORE 3 RESCUE OS ACTIVE (AUDIO MUTED, NET SEIZED)", .{}) catch b[0..0];
    vector.drawTextProp(buf, p32, fw, fh, tx, ly, l1, INK, bh_px, bs_px);
    ly += step_s + @as(i32, @intFromFloat(6.0 * sf));

    const l2a = std.fmt.bufPrint(&b, "PC=0x{X:0>8}  LR=0x{X:0>8}  SP=0x{X:0>8}", .{
        crash.pc, crash.lr, crash.sp,
    }) catch b[0..0];
    vector.drawTextMono(buf, p32, fw, fh, tx, ly, l2a, INK, bh_px, bs_px);
    ly += step_s;

    const l2b = std.fmt.bufPrint(&b, "CPSR=0x{X:0>8}  DFSR=0x{X:0>8}  DFAR=0x{X:0>8}", .{
        crash.cpsr, crash.dfsr, crash.dfar,
    }) catch b[0..0];
    vector.drawTextMono(buf, p32, fw, fh, tx, ly, l2b, MUTED, bh_px, bs_px);
    ly += step_s;

    const l3 = std.fmt.bufPrint(&b, "UPTIME={d}s  CORE 3 WATCHDOG=ONLINE", .{
        crash.timestamp_us / 1_000_000,
    }) catch b[0..0];
    vector.drawTextProp(buf, p32, fw, fh, tx, ly, l3, MUTED, bh_px, bs_px);
    ly += step_s + @as(i32, @intFromFloat(10.0 * sf));

    vector.drawTextProp(buf, p32, fw, fh, tx, ly, "REMOTE RECOVERY ONLINE ON CORE 3:", INK, bh_px, bs_px);
    ly += step_s;
    const tx2 = tx + @as(i32, @intFromFloat(14.0 * sf));
    vector.drawTextProp(buf, p32, fw, fh, tx2, ly, "1. ssh remox@remox.local \"crashdump\"   (inspect post-mortem & log)", MUTED, bh_px, bs_px);
    ly += step_s;
    vector.drawTextProp(buf, p32, fw, fh, tx2, ly, "2. ./tools/remo.py sd-put ...          (remotely patch SD card)", MUTED, bh_px, bs_px);
    ly += step_s;
    vector.drawTextProp(buf, p32, fw, fh, tx2, ly, "3. ssh remox@remox.local \"reboot\"      (clean remote hardware reboot)", MUTED, bh_px, bs_px);
    hw.dsb();
}

/// Dedicated OS-3 (Physical Core 3) Immortal Debugger & Watchdog main loop!
/// Never runs untrusted user .rapp apps; monitors Core 0 every 25ms and seizes control on crash/hang!
pub fn core3ImmortalDebuggerMain(_: usize) callconv(.c) void {
    log_mod.logFmt("MULTIKERNEL: OS-3 Immortal Debugger ONLINE on Core 3 (monitoring Core 0 + PM_WDOG silicon watchdog!)", .{});
    while (true) {
        if (smp.isParkRequested()) smp.enterParkStub(3);
        beat(3);
        // Evaluate 4-Core Avionics Foundation Quorum! Feed BCM2836 Silicon Watchdog ONLY while Quorum holds!
        const quorum_ok = foundation.evaluateQuorum();
        if (quorum_ok) {
            hotload.feedWatchdog(12);
        } else {
            hdmi_audio.emergencyMute();
        }

        // Check if Core 0 explicitly reported a panic/fault OR stopped beating for > 4.5 seconds!
        const panicked = @atomicLoad(u32, &crash.active, .acquire) != 0;
        var hung = false;
        if (@atomicLoad(u32, &core0_watchdog_armed, .acquire) != 0) {
            const now = nowMs32();
            const last0 = @atomicLoad(u32, &core_hb_ms[0], .acquire);
            if ((now -% last0) > 4500) {
                hung = true;
                reportCore0Crash(
                    "Core 0 Watchdog Hang (>4.5s without heartbeat!)",
                    @atomicLoad(u32, &core0_last_pc, .monotonic),
                    @atomicLoad(u32, &core0_last_lr, .monotonic),
                    @atomicLoad(u32, &core0_last_sp, .monotonic),
                    @atomicLoad(u32, &core0_last_cpsr, .monotonic),
                    0,
                    0,
                );
            }
        }

        if (panicked or hung) {
            // 1. INSTANTLY silence HDMI DMA audio so zero repeating crash noise plays!
            hdmi_audio.emergencyMute();

            // Record full post-mortem register dump for Notepad + SSH crashdump
            const n = @min(crash.reason_len, last_heal_reason.len);
            @memcpy(last_heal_reason[0..n], crash.reason[0..n]);
            last_heal_reason_len = n;
            last_heal_pc = crash.pc;
            last_heal_lr = crash.lr;
            last_heal_sp = crash.sp;
            last_heal_cpsr = crash.cpsr;
            last_heal_dfsr = crash.dfsr;
            last_heal_dfar = crash.dfar;
            last_heal_ts_us = crash.timestamp_us;

            hw.uartPuts("\n!!! [OS-3 SELF-HEALER] CORE 0 FAULTED/HUNG -> AUDIO MUTED, REINCARNATING OS-0 LIVE !!!\n");
            log_mod.logFmt("[OS-3 HEALER] OS-0 fault/hang ({s} PC=0x{X:0>8}) -> audio muted, resurrecting OS-0 live!", .{
                crash.reason[0..crash.reason_len], crash.pc,
            });

            // 2. Signal Core 0 to live-reincarnate (catches BOTH WFE panics AND hung loops via 10ms timer IRQ!)
            @atomicStore(u32, &core0_reincarnate_req, 1, .release);
            hw.dsb();
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });

            // 3. Wait up to 1.5s for OS-0 to resurrect cleanly back into Desktop!
            var healed = false;
            var waited_ms: u32 = 0;
            while (waited_ms < 1500) : (waited_ms += 25) {
                if (smp.isParkRequested()) smp.enterParkStub(3);
                beat(3);
                if (@atomicLoad(u32, &core0_reincarnate_req, .acquire) == 0) {
                    healed = true;
                    break;
                }
                hw.delayMs(25);
            }

            if (healed) {
                const prev = @atomicLoad(u32, &core0_reincarnate_count, .monotonic);
                @atomicStore(u32, &core0_reincarnate_count, prev +% 1, .release);
                @atomicStore(u32, &crash.active, 0, .release);
                @atomicStore(u32, &rescue_active, 0, .release);
                armCore0Watchdog();
                log_mod.logFmt("[OS-3 HEALER] OS-0 REINCARNATED LIVE (heal #{d})! Zero reboot, SSH & Cores 1-2 untouched!", .{prev +% 1});
                hw.delayMs(100);
                continue;
            }

            // 4. Only if OS-0 is truly hard-wedged (IRQs masked & dead): take over Display + Ethernet!
            @atomicStore(u32, &rescue_active, 1, .release);
            hw.uartPuts("\n!!! [OS-3 IMMORTAL DEBUGGER] CORE 0 HARD-WEDGED -> SEIZING DISPLAY & ETHERNET !!!\n");
            log_mod.logFmt("[OS-3 DEBUGGER] Core 0 hard-wedged! Core 3 seized display & network!", .{});
            drawCore3RescueScreen();
            if (rescue_net_loop) |loop_fn| {
                loop_fn();
            }
            while (true) {
                beat(3);
                hw.delayMs(100);
            }
        }

        // Core 3 Live Video Streamers: Hardware H.264 Silicon (VideoCore IV!) & RLE16 Direct Stream!
        const now_ms = nowMs32();
        const last_h264 = @atomicLoad(u32, &h264_last_req_ms, .acquire);
        const last_req = @atomicLoad(u32, &stream_last_req_ms, .acquire);
        const h264_active = (last_h264 != 0 and (now_ms -% last_h264) < 10_000);
        const rle_active = (last_req != 0 and (now_ms -% last_req) < 10_000);

        if (h264_active) {
            captureH264FrameOnCore3();
        } else if (rle_active) {
            captureStreamFrameOnCore3();
            hw.delayMs(2);
        } else {
            hw.delayMs(25);
        }
    }
}

pub fn formatStatus(out: []u8) []const u8 {
    const now = nowMs32();
    var pos: usize = 0;
    const heals = @atomicLoad(u32, &core0_reincarnate_count, .acquire);
    const hdr = std.fmt.bufPrint(out[pos..], "REMOX 4-CORE BARRELFISH MULTIKERNEL (Rescue={s}, LiveHeals={d}):\n", .{
        if (@atomicLoad(u32, &rescue_active, .acquire) != 0) "CORE-3 ACTIVE!" else "self-healing",
        heals,
    }) catch return out[0..0];
    pos += hdr.len;

    for (0..4) |c| {
        const hb = @atomicLoad(u32, &core_hb_ms[c], .acquire);
        const age_ms: u32 = now -% hb;
        const ticks = @atomicLoad(u32, &core_ticks[c], .acquire);
        const online = smp.isCoreOnline(c);
        const line = std.fmt.bufPrint(out[pos..], "  Core {d}  {s:<20}  {s}  hb={d}ms ago  beats={d}\n", .{
            c, roleName(c), if (online) "ONLINE " else "OFFLINE", age_ms, ticks,
        }) catch break;
        pos += line.len;
    }

    if (@atomicLoad(u32, &crash.active, .acquire) != 0 or heals > 0) {
        const rsn = if (crash.reason_len > 0) crash.reason[0..crash.reason_len] else last_heal_reason[0..last_heal_reason_len];
        const cl = std.fmt.bufPrint(
            out[pos..],
            "\nLAST OS-0 FAULT / LIVE HEAL POST-MORTEM:\n  Reason: {s}\n  PC=0x{X:0>8} LR=0x{X:0>8} SP=0x{X:0>8} CPSR=0x{X:0>8}\n  DFSR=0x{X:0>8} DFAR=0x{X:0>8}\n",
            .{ rsn, crash.pc, crash.lr, crash.sp, crash.cpsr, crash.dfsr, crash.dfar },
        ) catch return out[0..pos];
        pos += cl.len;
    }
    return out[0..pos];
}
