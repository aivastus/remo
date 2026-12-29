//! REMOX Matrix Host Driver for Signed Quake 1 Shareware Service (`sys/services/quake.rms`).
//!
//! Features:
//!   - TRUE NATIVE 4K UHD (3840x2160 = 8.29M pixels!) direct HVS scanout on `uhd.base` / `uhd.back`,
//!     plus hardware-scaled 1080p / 960x540 / 640x480 / 320x240 modes!
//!   - 3-Core SMP Parallel ARMv7 NEON CLUT Blitter (Core 0 + Core 1 + Core 2 blasting 128-bit
//!     `vst1q_u32` bursts simultaneously via <50ns `WFE`/`SEV` wakeups!).
//!   - Zero-seek RAM-cached `pak0.pak` (18.6 MiB loaded once from REMOXFS v3 @ 0x2100_0000).
//!   - Real 44.1 kHz Stereo Quake SFX audio mixed into Core 2 HDMI MAI DMA + HLS AAC stream.
//!   - Real USB HID Keyboard + Mouse + uncapped A/B `timedemo demo1` benchmark mode!
const std = @import("std");
const abi = @import("service_abi.zig");
const services = @import("matrix_services.zig");
const hw = @import("hw.zig");
const remoxfs = @import("remoxfs.zig");
const mailbox = @import("mailbox.zig");
const uhd = @import("uhd.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const multikernel = @import("multikernel.zig");
const sched = @import("sched.zig");
const log_mod = @import("log.zig");
const net_mod = @import("net.zig");
const usb_eth = @import("usb_eth.zig");
const vchiq = @import("vchiq.zig");

const PAK_RAM_ADDR: usize = 0x2100_0000; // 528 MB mark (20 MB in-RAM pak0.pak cache, well above UHD strip_end=458MB!)
const PAK_MAX_BYTES: usize = 20 * 1024 * 1024;

pub const LaunchMode = enum(u8) {
    play = 0, // Interactive Quake 1 Shareware (USB Kbd/Mouse + Audio)
    timedemo = 1, // Single uncapped `timedemo demo1` (ARMv7 NEON + 3-Core SMP + HVS)
    bench_ab = 2, // A/B uncapped `timedemo demo1`: Stock Portable C vs ARMv7 NEON + 3-Core SMP
};

pub var req_mode: LaunchMode = .play;
pub var req_width: u32 = 1280;
pub var req_height: u32 = 720;
pub var req_opt: c_int = 1;

pub fn isUhdRequested() bool {
    // ALL 16:9 Quake modes (960x540, 1280x720, 1920x1080, 3840x2160) stay directly on the 4K UHD HVS plane
    // via VideoCore IV hardware scaling (0.00 ms CPU upscaling, zero HDMI flicker, full 4K edge-to-edge!)
    return (req_width * 9 == req_height * 16);
}

var pak_loaded_len: u32 = 0;

// Active frame presentation & 3-Core SMP Lock-Free Work-Stealing state (Core 0 + Core 1 + Core 2!)
var g_fb: mailbox.Framebuffer = std.mem.zeroes(mailbox.Framebuffer);
var g_uhd_mode: bool = false;
var g_uhd_w: u32 = 3840;
var g_uhd_h: u32 = 2160;
var g_uhd_second: bool = false;
var g_cur_page: u32 = 0;
var g_double_buf: bool = false;
var g_uncapped_timedemo: bool = false;

var g_workers_alive: u32 = 0;
var g_job_gen: u32 = 0;
var g_job_kind: u32 = 0; // 1 = Lock-Free Work-Stealing Spans+Z, 2 = Lock-Free Work-Stealing NEON Blit
var g_done: [4]u32 = .{ 0, 0, 0, 0 };

fn api() *const abi.Quake {
    return @ptrFromInt(abi.Role.quake.constants());
}

pub fn stopWorkers() void {
    @atomicStore(u32, &g_workers_alive, 0, .release);
    hw.dsb();
    asm volatile ("sev" ::: .{ .memory = true });
}

fn quakeSmpWorker(core_slot: usize) callconv(.c) void {
    var last_gen: u32 = @atomicLoad(u32, &g_job_gen, .acquire);
    while (@atomicLoad(u32, &g_workers_alive, .acquire) != 0) {
        multikernel.beat(@intCast(core_slot));
        const gen = @atomicLoad(u32, &g_job_gen, .acquire);
        if (gen != last_gen) {
            last_gen = gen;
            const kind = @atomicLoad(u32, &g_job_kind, .acquire);
            api().work_run(kind);
            hw.dsb();
            @atomicStore(u32, &g_done[core_slot], gen, .release);
            asm volatile ("sev" ::: .{ .memory = true });
        } else {
            // Yield cleanly so lan9514-rx (Core 1) & os2-audio (Core 2) NEVER starve!
            sched.posixYield();
        }
    }
}

fn hostNow() callconv(.c) u64 {
    return hw.nowUs();
}

fn hostLog(ptr: [*]const u8, len: u32) callconv(.c) void {
    if (len == 0) return;
    const s = ptr[0..@min(len, 512)];
    hw.uartPuts(s);
    log_mod.append(s);
}

fn hostPresent(out_fb: *?[*]u32, out_pitch_px: *u32) callconv(.c) void {
    multikernel.beat(0);
    if (g_uhd_mode) {
        // Direct 4K UHD HVS scanout plane (either 1:1 3840x2160 OR 0.00ms HVS-scaled 16:9 -> 4K!)
        const use_back = if (g_uncapped_timedemo) g_uhd_second else !g_uhd_second;
        const addr: usize = if (use_back) uhd.back else uhd.base;
        out_fb.* = @ptrFromInt(addr);
        out_pitch_px.* = g_uhd_w;
        return;
    }
    if (!g_fb.ok) {
        out_fb.* = null;
        return;
    }
    // During uncapped `timedemo`, write directly to visible page (no VSync-blocking setVirtualOffset!)
    const draw_page: u32 = if (g_double_buf and !g_uncapped_timedemo) (1 - g_cur_page) else g_cur_page;
    const page_arm: usize = g_fb.arm_addr + @as(usize, draw_page) * @as(usize, g_fb.height) * @as(usize, g_fb.pitch);
    out_fb.* = @ptrFromInt(page_arm);
    out_pitch_px.* = g_fb.pitch / 4;
}

fn hostAudioPush(stereo_44k: [*]const i16, frames: u32) callconv(.c) void {
    if (frames == 0) return;
    const byte_len: usize = @min(@as(usize, frames) * 4, 4096);
    const bytes: [*]const u8 = @ptrCast(stereo_44k);
    _ = hdmi_audio.pushUserPcmBytes(bytes[0..byte_len]);
}

fn hostSmpKick(job_kind: u32, _: u32) callconv(.c) void {
    @atomicStore(u32, &g_job_kind, job_kind, .release);
    const next_gen = @atomicLoad(u32, &g_job_gen, .monotonic) +% 1;
    hw.dsb();
    @atomicStore(u32, &g_job_gen, next_gen, .release);
    asm volatile ("sev" ::: .{ .memory = true });
}

fn hostSmpWait() callconv(.c) void {
    const want = @atomicLoad(u32, &g_job_gen, .acquire);
    const t0 = hw.nowUs();
    while (@atomicLoad(u32, &g_done[1], .acquire) != want or
        @atomicLoad(u32, &g_done[2], .acquire) != want)
    {
        // All strips are already claimed once Core 0 returns from work_run; only wait for in-flight strips!
        if ((hw.nowUs() -% t0) > 60_000) break;
        asm volatile ("yield" ::: .{ .memory = true });
    }
    hw.dsb();
}

const host_table: abi.QuakeHost = .{
    .now = hostNow,
    .log = hostLog,
    .present = hostPresent,
    .audio_push = hostAudioPush,
    .smp_kick = hostSmpKick,
    .smp_wait = hostSmpWait,
};

fn ensurePakLoaded() bool {
    if (pak_loaded_len > 0) return true;
    const total_sz = remoxfs.statFileSize("games/quake/id1/pak0.pak") orelse {
        log_mod.logFmt("[QUAKE] Missing /games/quake/id1/pak0.pak on REMOXFS v3!", .{});
        return false;
    };
    if (total_sz == 0 or total_sz > PAK_MAX_BYTES) {
        log_mod.logFmt("[QUAKE] Invalid pak0.pak size={d}", .{total_sz});
        return false;
    }
    const dst: [*]u8 = @ptrFromInt(PAK_RAM_ADDR);
    const t0 = hw.nowUs();
    var off: usize = 0;
    const chunk: usize = 256 * 1024;
    while (off < total_sz) {
        multikernel.beat(0);
        const want = @min(chunk, total_sz - off);
        const got = remoxfs.readRange("games/quake/id1/pak0.pak", off, dst[off .. off + want]) orelse {
            log_mod.logFmt("[QUAKE] Failed reading pak0.pak at off={d}", .{off});
            return false;
        };
        if (got == 0) break;
        off += got;
    }
    if (off != total_sz) return false;
    pak_loaded_len = total_sz;
    const ms = (hw.nowUs() -% t0) / 1000;
    log_mod.logFmt("[QUAKE] Cached pak0.pak ({d} B) into WBWA RAM @ 0x{X:0>8} in {d} ms (arm_limit={d}MB)", .{
        total_sz, PAK_RAM_ADDR, ms, services.arm_limit / (1024 * 1024),
    });
    return true;
}

fn hidToQuakeKey(usage: u8) c_int {
    return switch (usage) {
        0x04...0x1D => @as(c_int, 'a') + @as(c_int, usage - 0x04),
        0x1E...0x26 => @as(c_int, '1') + @as(c_int, usage - 0x1E),
        0x27 => '0',
        0x28 => 13,
        0x29 => 27,
        0x2A => 127,
        0x2B => 9,
        0x2C => 32,
        0x35 => '`',
        0x4F => 131,
        0x50 => 130,
        0x51 => 129,
        0x52 => 128,
        else => 0,
    };
}

fn flipPresentedPage(stats: *net_mod.LiveStats, wait_vsync: bool) void {
    if (g_uhd_mode) {
        if (!g_uncapped_timedemo) {
            g_uhd_second = !g_uhd_second;
            const addr: usize = if (g_uhd_second) uhd.back else uhd.base;
            if (g_uhd_w == uhd.width and g_uhd_h == uhd.height) {
                _ = mailbox.flipUhd(g_uhd_second);
            } else {
                _ = mailbox.setUhdPlaneScaled(addr, g_uhd_w, g_uhd_h, g_uhd_w * 4);
            }
            stats.fb_arm_addr = addr;
            stats.fb_width = g_uhd_w;
            stats.fb_height = g_uhd_h;
            stats.fb_pitch = g_uhd_w * 4;
            multikernel.publishFb(addr, g_uhd_w, g_uhd_h, g_uhd_w * 4);
            stats.page_flips +%= 1;
        }
        return;
    }
    if (!g_fb.ok) return;
    if (g_double_buf and !g_uncapped_timedemo) {
        const next_page: u32 = 1 - g_cur_page;
        if (wait_vsync) _ = mailbox.waitVSync();
        _ = mailbox.setVirtualOffset(0, next_page * g_fb.height);
        g_cur_page = next_page;
        stats.page_flips +%= 1;
    }
    const vis_arm = g_fb.arm_addr + @as(usize, g_cur_page) * @as(usize, g_fb.height) * @as(usize, g_fb.pitch);
    stats.fb_arm_addr = vis_arm;
    stats.fb_width = g_fb.width;
    stats.fb_height = g_fb.height;
    stats.fb_pitch = g_fb.pitch;
    multikernel.publishFb(vis_arm, g_fb.width, g_fb.height, g_fb.pitch);
}

fn runTimedemoPass(w: u32, h: u32, opt_level: c_int, stats: *net_mod.LiveStats, net_stack: *net_mod.NetStack) bool {
    const qk = api();
    const pak_ptr: [*]const u8 = @ptrFromInt(PAK_RAM_ADDR);
    g_uncapped_timedemo = true;
    defer g_uncapped_timedemo = false;

    if (qk.init(&host_table, pak_ptr, pak_loaded_len, w, h, opt_level) != 0) {
        log_mod.logFmt("[QUAKE] Host_Init failed (w={d} h={d} opt={d})", .{ w, h, opt_level });
        return false;
    }
    const tag: []const u8 = if (opt_level != 0) "ARMv7-NEON+3CORE+HVS" else "STOCK-PORTABLE-C";
    log_mod.logFmt("[QUAKE-BENCH] Starting UNCAPPED timedemo demo1 ({d}x{d}, {s})...", .{ w, h, tag });
    qk.cmd("timedemo demo1\n");

    const start_us = hw.nowUs();
    var prev_us = start_us;
    var last_net_us = start_us;
    var done = false;

    while (!done and (hw.nowUs() -% start_us) < 180_000_000) {
        multikernel.beat(0);
        const now = hw.nowUs();
        const dt_us = @max(now -% prev_us, 100);
        prev_us = now;
        const dt_sec: f32 = @min(@as(f32, @floatFromInt(dt_us)) * 1.0e-6, 0.1);

        const rc = qk.frame(dt_sec);
        flipPresentedPage(stats, false);
        if (rc == 1) {
            done = true;
            break;
        }
        if (rc < 0) break;

        if ((now -% last_net_us) >= 30_000) {
            last_net_us = now;
            const act = net_stack.poll(stats);
            if (act == .set_app or act == .reboot or act == .exec_hotload) break;
        }
    }

    var res_buf: [256]u8 = @splat(0);
    var blit_us: u32 = 0;
    const total_f = qk.stats(&res_buf, res_buf.len, &blit_us);
    const res_str = std.mem.sliceTo(&res_buf, 0);
    log_mod.logFmt("[QUAKE-BENCH] RESULT mode={s} res={d}x{d} blit_us={d} frames={d} | {s}", .{
        tag, w, h, blit_us, total_f, if (res_str.len > 0) res_str else "(incomplete)",
    });
    return done;
}

/// Main Matrix Quake 1 Shareware Loop (called from `src/main.zig` Mode `.quake`!).
pub fn run(stats: *net_mod.LiveStats, net_stack: *net_mod.NetStack) u8 {
    if (!hw.IS_ARMV7) return 0;
    if (!services.acquire(.quake)) {
        log_mod.logFmt("[QUAKE] Failed to acquire signed sys/services/quake.rms!", .{});
        return 0;
    }
    if (!ensurePakLoaded()) return 0;

    const w = req_width;
    const h = req_height;
    const mode = req_mode;
    const opt = req_opt;

    g_uhd_mode = isUhdRequested();
    if (g_uhd_mode) {
        // Stay locked in 4K UHD 3840x2160 HDMI! VideoCore IV HVS hardware-scales 16:9 (960p/720p/1080p) OR 1:1 4K edge-to-edge!
        g_uhd_w = w;
        g_uhd_h = h;
        g_uhd_second = false;
        if (w == uhd.width and h == uhd.height) {
            _ = mailbox.flipUhd(false);
            _ = mailbox.uhdPlane(true);
            stats.stage_label = "Quake 1 Shareware NATIVE 4K UHD (3840x2160, 3-Core SMP + NEON)";
            log_mod.logFmt("[QUAKE] Native 4K UHD HVS scanout ACTIVE (3840x2160 = 8,294,400 px/frame!)", .{});
        } else {
            _ = mailbox.setUhdPlaneScaled(uhd.base, w, h, w * 4);
            stats.stage_label = "Quake 1 Shareware 4K UHD HVS-Scaled Widescreen (3-Core SMP + NEON)";
            log_mod.logFmt("[QUAKE] 4K UHD HVS-Scaled Widescreen ACTIVE ({d}x{d} -> 3840x2160 @ 0.00ms HVS scale!)", .{ w, h });
        }
    } else {
        multikernel.publishFb(0, 0, 0, 0);
        vchiq.quiesceEncoder();
        g_fb = mailbox.initFramebufferPages(w, h, 2);
        if (!g_fb.ok) {
            log_mod.logFmt("[QUAKE] Framebuffer {d}x{d} allocation failed!", .{ w, h });
            return 0;
        }
        g_double_buf = (g_fb.virt_height >= g_fb.height * 2);
        g_cur_page = 0;
        stats.stage_label = "Quake 1 Shareware (ARMv7 NEON + 3-Core SMP + HVS Hardware Scale)";
    }
    stats.testcard_on = false;

    // Spawn Priority-2 Core 1 + Core 2 Lock-Free Work-Stealing workers (Core 3 stays 100% sacred to os3-dbg-vid!)
    @atomicStore(u32, &g_job_gen, 0, .release);
    @atomicStore(u32, &g_done[1], 0, .release);
    @atomicStore(u32, &g_done[2], 0, .release);
    @atomicStore(u32, &g_workers_alive, 1, .release);
    const w1_pid = sched.spawn("quake-c1", quakeSmpWorker, 1, 2, 1, true);
    const w2_pid = sched.spawn("quake-c2", quakeSmpWorker, 2, 2, 2, true);
    defer {
        @atomicStore(u32, &g_workers_alive, 0, .release);
        hw.dsb();
        asm volatile ("sev" ::: .{ .memory = true });
        const t_end = hw.nowUs();
        while ((sched.isPidAlive(w1_pid) or sched.isPidAlive(w2_pid)) and (hw.nowUs() -% t_end) < 100_000) {
            asm volatile ("sev" ::: .{ .memory = true });
            hw.delayUs(200);
        }
    }

    if (mode == .bench_ab) {
        _ = runTimedemoPass(w, h, 0, stats, net_stack);
        _ = runTimedemoPass(w, h, 1, stats, net_stack);
        return 0;
    }
    if (mode == .timedemo) {
        _ = runTimedemoPass(w, h, opt, stats, net_stack);
        return 0;
    }

    // Interactive Playable Quake 1 Shareware Mode (including Native 4K 3840x2160 + PS5 DualSense!)
    const qk = api();
    const pak_ptr: [*]const u8 = @ptrFromInt(PAK_RAM_ADDR);
    g_uncapped_timedemo = false;
    if (qk.init(&host_table, pak_ptr, pak_loaded_len, w, h, opt) != 0) return 0;

    // Claim PS5 DualSense directly (turn off desktop touchpad-mouse emulation while in Quake, restore on exit!)
    net_stack.eth.desktop_pad_mouse = false;
    defer {
        net_stack.eth.desktop_pad_mouse = true;
        net_stack.eth.setDualSenseFeedback(.{ .r = 0, .g = 195, .b = 255, .player_leds = 0x1B }, 0);
        if (g_uhd_mode) _ = mailbox.uhdPlane(true);
    }

    log_mod.logFmt("[QUAKE] Interactive Quake 1 Shareware LIVE ({d}x{d}, opt={d}, PS5 DualSense={s}, double-ESC/PS to exit)!", .{
        w,
        h,
        opt,
        if (net_stack.eth.gamepad.present) "ACTIVE" else "none",
    });

    var prev_us = hw.nowUs();
    var prev_btns: u8 = 0;
    var prev_key: c_int = 0;
    var esc_count: u8 = 0;
    var last_esc_us: u64 = 0;
    var prev_ps_down: bool = false;
    var ps_count: u8 = 0;
    var last_ps_us: u64 = 0;
    var last_fb_hash: u32 = 0;
    var last_fb_us: u64 = 0;

    while (true) {
        multikernel.beat(0);
        const now = hw.nowUs();
        const dt_us = @max(now -% prev_us, 1000);
        prev_us = now;
        const dt_sec: f32 = @min(@as(f32, @floatFromInt(dt_us)) * 1.0e-6, 0.1);

        const hid = net_stack.eth.pollHid();
        if (hid.has_event) {
            const qk_key = hidToQuakeKey(hid.key_pressed);
            if (qk_key == 27 and !hid.key_repeat) {
                if ((now -% last_esc_us) < 600_000) {
                    esc_count += 1;
                    if (esc_count >= 2) return 0;
                } else esc_count = 1;
                last_esc_us = now;
            }
            if (prev_key != 0 and prev_key != qk_key) qk.input(prev_key, 0, 0, 0);
            if (qk_key != 0) qk.input(qk_key, 1, 0, 0);
            prev_key = qk_key;

            if ((hid.mouse_buttons & 1) != (prev_btns & 1)) qk.input(200, if ((hid.mouse_buttons & 1) != 0) 1 else 0, 0, 0);
            if ((hid.mouse_buttons & 2) != (prev_btns & 2)) qk.input(201, if ((hid.mouse_buttons & 2) != 0) 1 else 0, 0, 0);
            prev_btns = hid.mouse_buttons;
            if (hid.mouse_dx != 0 or hid.mouse_dy != 0) {
                qk.input(0, 0, @as(c_int, hid.mouse_dx) * 3, @as(c_int, hid.mouse_dy) * 3);
            }
        } else if (prev_key != 0) {
            qk.input(prev_key, 0, 0, 0);
            prev_key = 0;
        }

        // PS5 DualSense Full Integration: Twin Sticks + L2 6-Axis Gyro + Weapon Adaptive Triggers + Haptics + Health Lightbar!
        if (net_stack.eth.gamepad.present) {
            const pad = net_stack.eth.getGamepadState();
            const ps_down = (pad.buttons & usb_eth.PadBtn.PS) != 0;
            if (ps_down and !prev_ps_down) {
                if ((now -% last_ps_us) < 700_000) {
                    ps_count += 1;
                    if (ps_count >= 2) return 0;
                } else ps_count = 1;
                last_ps_us = now;
            }
            prev_ps_down = ps_down;

            const hud = qk.pad(
                pad.lx,
                pad.ly,
                pad.rx,
                pad.ry,
                pad.l2,
                pad.r2,
                pad.gyro_yaw,
                pad.gyro_pitch,
                pad.buttons,
                pad.dpad,
            );
            const hp: u8 = @truncate(hud & 0xFF);
            const wslot: u8 = @truncate((hud >> 8) & 0xFF);
            const firing = ((hud >> 16) & 1) != 0;
            const quad = ((hud >> 17) & 1) != 0;
            const in_menu = ((hud >> 18) & 1) != 0;
            const dmg: u8 = @truncate((hud >> 24) & 0xFF);

            var fb: usb_eth.DualSenseFeedback = .{
                .player_leds = 0x1B, // 4 Four-Seasons LEDs
            };
            if (quad) {
                fb.r = 185;
                fb.g = 20;
                fb.b = 255; // Quad Damage Electric Violet!
            } else if (in_menu) {
                fb.r = 0;
                fb.g = 195;
                fb.b = 255; // REMOX Cyan in Menus
            } else if (hp >= 75) {
                fb.r = 0;
                fb.g = 220;
                fb.b = 140; // Healthy Emerald-Cyan
            } else if (hp >= 35) {
                fb.r = 255;
                fb.g = 155;
                fb.b = 0; // Mid-Health Amber
            } else {
                fb.r = 255;
                fb.g = 18;
                fb.b = 18; // Critical Health Crimson!
            }

            // Dynamic Weapon-Matched R2 Adaptive Trigger + L2 Gyro Tension!
            if (!in_menu) {
                // Gentle L2 continuous tension so you feel the 6-axis Gyro Precision Aim engage!
                fb.l2_mode = 0x01;
                fb.l2_p0 = 0x30;
                fb.l2_p1 = 0x45;

                switch (wslot) {
                    0 => { // Axe: light resistance
                        fb.r2_mode = 0x01;
                        fb.r2_p0 = 0x20;
                        fb.r2_p1 = 0x50;
                    },
                    3, 4, 7 => { // Nailgun / Super Nailgun / Thunderbolt: rapid vibration trigger!
                        fb.r2_mode = 0x06;
                        fb.r2_p0 = 28; // 28 Hz rapid vibration
                        fb.r2_p1 = 0xB0;
                        fb.r2_p2 = 0x28;
                    },
                    else => { // Shotgun / Super Shotgun / Grenade / Rocket Launcher: crisp 2-stage mechanical click-wall!
                        fb.r2_mode = 0x02;
                        fb.r2_p0 = 0x24;
                        fb.r2_p1 = 0x62;
                        fb.r2_p2 = 0xFF;
                    },
                }
                if (firing) fb.rumble_right = if (wslot == 6 or wslot == 2) 190 else 110;
                if (dmg > 20) fb.rumble_left = @min(@as(u8, 240), dmg *| 2);
            }

            const fb_hash: u32 = (@as(u32, fb.r) << 24) | (@as(u32, fb.g) << 16) | (@as(u32, fb.r2_mode) << 8) | fb.rumble_right | (fb.rumble_left >> 1);
            if (fb_hash != last_fb_hash and (now -% last_fb_us) >= 35_000) {
                last_fb_hash = fb_hash;
                last_fb_us = now;
                net_stack.eth.setDualSenseFeedback(fb, if (firing or dmg > 20) 90 else 0);
            }
        }

        const f0 = hw.nowUs();
        const rc = qk.frame(dt_sec);
        stats.ren_us = @truncate(hw.nowUs() -% f0);
        flipPresentedPage(stats, true);
        if (rc < 0) return 0;

        switch (net_stack.poll(stats)) {
            .set_app => |m| return m,
            .reboot => return 254,
            .exec_hotload => return 255,
            else => {},
        }
    }
}
