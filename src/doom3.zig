//! REMOX Matrix Nano-Host Client for Signed Live-Reloadable Doom 3 Service (`sys/services/doom3.rms`)!
//! Keeps `kernel7.img` tiny & immutable while the ENTIRE Doom 3 engine (textures, lighting, 3D world,
//! AI, weapons, HUD, audio synth) lives in `sys/services/doom3.rms` — Ed25519 signature verified,
//! Stage-2 W^X sealed by PL2 Foundation, and hot-swappable in 0.1s via `remo.py fs-put` with ZERO reboot!
const std = @import("std");
const hw = @import("hw.zig");
const abi = @import("service_abi.zig");
const services = @import("matrix_services.zig");
const v3d = @import("v3d.zig");
const mailbox = @import("mailbox.zig");
const uhd = @import("uhd.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const multikernel = @import("multikernel.zig");
const net_mod = @import("net.zig");
const usb_eth = @import("usb_eth.zig");
const log_mod = @import("log.zig");
const console = @import("console.zig");
const sched = @import("sched.zig");
const smp = @import("smp.zig");

pub const LaunchMode = enum(u8) {
    play = 0,
    bench = 1,
};

pub var req_mode: LaunchMode = .play;
pub var req_width: u32 = 1280;
pub var req_height: u32 = 720;
pub var req_mt_qpu: bool = true;
pub var pending_hotload_sz: usize = 0;

fn api() *const abi.Doom3 {
    return @ptrFromInt(abi.Role.doom3.constants());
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

fn hostTexAtlas() callconv(.c) [*]volatile u32 {
    return v3d.texAtlasBuffer();
}

fn hostVtxBuf(buf_idx: u32) callconv(.c) [*]volatile abi.NvVertexTex {
    return v3d.texVertexBuffer(buf_idx);
}

fn hostMaxTris() callconv(.c) u32 {
    return v3d.maxTexTriangles();
}

fn hostDrawText(fb: [*]volatile u32, pitch: u32, w: u32, h: u32, x: u32, y: u32, ptr: [*]const u8, len: u32, col: u32, sc: u32) callconv(.c) void {
    console.drawStringXY(fb, pitch, w, h, x, y, ptr[0..len], col, null, sc, sc);
}

fn hostAudioBuffered() callconv(.c) u32 {
    return @intCast(hdmi_audio.userPcmBufferedFrames());
}

fn hostAudioPush(stereo_44k: [*]const i16, frames: u32) callconv(.c) u32 {
    const bytes: [*]const u8 = @ptrCast(stereo_44k);
    return @intCast(hdmi_audio.pushUserPcmBytes(bytes[0 .. @as(usize, frames) * 4]) / 4);
}

const host_table: abi.Doom3Host = .{
    .now = hostNow,
    .log = hostLog,
    .tex_atlas = hostTexAtlas,
    .vtx_buf = hostVtxBuf,
    .max_tris = hostMaxTris,
    .draw_text = hostDrawText,
    .audio_buffered = hostAudioBuffered,
    .audio_push = hostAudioPush,
};

// Lock-free Core 1 Async T&L Worker state (Priority 2, non-kernel -> round-robins cleanly with lan9514-rx!)
var g_tl_req_seq: u32 align(32) = 0;
var g_tl_done_seq: u32 align(32) = 0;
var g_tl_stop: u32 align(32) = 0;
var g_tl_stopped: u32 align(32) = 0;
var g_tl_out_tris: u32 align(32) = 0;
var g_tl_out_us: u32 align(32) = 0;

fn doom3Core1TlWorker(_: usize) callconv(.c) void {
    while (@atomicLoad(u32, &g_tl_stop, .acquire) == 0) {
        if (smp.isParkRequested()) smp.enterParkStub(1);
        const req = @atomicLoad(u32, &g_tl_req_seq, .acquire);
        const done = @atomicLoad(u32, &g_tl_done_seq, .acquire);
        if (req != done) {
            const t0 = hw.nowUs();
            const tris = api().build_frame();
            hw.dsb();
            @atomicStore(u32, &g_tl_out_tris, tris, .release);
            @atomicStore(u32, &g_tl_out_us, @truncate(hw.nowUs() -% t0), .release);
            @atomicStore(u32, &g_tl_done_seq, req, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
        } else {
            sched.posixYield();
        }
    }
    @atomicStore(u32, &g_tl_stopped, 1, .release);
}

inline fn cleanInvCacheRange(start: usize, byte_len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + byte_len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[addr], c7, c14, 1"
            :
            : [addr] "r" (a),
            : .{ .memory = true });
    }
    hw.dsb();
}

inline fn invCacheRange(start: usize, byte_len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + byte_len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[addr], c7, c6, 1"
            :
            : [addr] "r" (a),
            : .{ .memory = true });
    }
    hw.dsb();
}

pub fn run(stats: *net_mod.LiveStats, net_stack: *net_mod.NetStack) u8 {
    if (!hw.IS_ARMV7) return 0;
    if (!services.acquire(.doom3)) {
        log_mod.logFmt("[DOOM3] sys/services/doom3.rms not installed on REMOXFS v3! Run: remo.py fs-put zig-out/bin/doom3.rms sys/services/doom3.rms", .{});
        return 0;
    }
    if (!v3d.info.available and !v3d.init()) {
        log_mod.logFmt("[DOOM3] VideoCore IV 12-QPU GPU unavailable!", .{});
        return 0;
    }

    const w = req_width;
    const h = req_height;
    const native_4k = (w == uhd.width and h == uhd.height);
    const bench_mode = (req_mode == .bench);
    const mt_qpu = req_mt_qpu;

    const svc = api();
    const quads = svc.init(&host_table, w, h, @intFromBool(native_4k), @intFromBool(v3d.info.tex_mode == 1));
    hw.dsb();
    if (!bench_mode) svc.pump_audio();
    hdmi_audio.resetAudioQuality();

    var uhd_second = false;
    if (native_4k) {
        _ = mailbox.flipUhd(false);
        _ = mailbox.uhdPlane(true);
    } else {
        _ = mailbox.setUhdPlaneScaled(uhd.base, w, h, w * 4);
    }
    stats.testcard_on = false;
    stats.stage_label = if (native_4k)
        "REMOX: MARS HELL .rms NATIVE 4K UHD (3840x2160, 12-QPU)"
    else
        "REMOX: MARS HELL .rms (Live-Swappable Matrix Service + 12-QPU)";

    @atomicStore(u32, &g_tl_req_seq, 0, .release);
    @atomicStore(u32, &g_tl_done_seq, 0, .release);
    @atomicStore(u32, &g_tl_stop, 0, .release);
    @atomicStore(u32, &g_tl_stopped, 0, .release);
    const use_c1_tl: bool = smp.isCoreOnline(1) and (sched.spawn("doom3-tl", doom3Core1TlWorker, 0, 2, 1, false) != 0);
    var c1_primed = false;
    var c1_in_flight_buf: u32 = 0;

    net_stack.eth.desktop_pad_mouse = false;
    defer {
        if (use_c1_tl) {
            @atomicStore(u32, &g_tl_stop, 1, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
            const wt0 = hw.nowUs();
            while (@atomicLoad(u32, &g_tl_stopped, .acquire) == 0 and (hw.nowUs() -% wt0) < 80_000) hw.delayUs(100);
        }
        net_stack.eth.desktop_pad_mouse = true;
        net_stack.eth.setDualSenseFeedback(.{ .r = 0, .g = 195, .b = 255, .player_leds = 0x1B }, 0);
        _ = mailbox.uhdPlane(true);
    }

    log_mod.logFmt("[DOOM3] MARS HELL .rms ONLINE ({d}x{d} -> 4K UHD HVS, 12-QPU HW-Z+EarlyZ, mt_qpu={d}, quads={d}, mode={s})", .{
        w, h, @intFromBool(mt_qpu), quads, @tagName(req_mode),
    });

    var prev_us = hw.nowUs();
    var last_net_us = prev_us;
    var esc_count: u8 = 0;
    var last_esc_us: u64 = 0;
    var prev_ps_down = false;
    var ps_count: u8 = 0;
    var last_ps_us: u64 = 0;
    var prev_pad_btns: u32 = 0;
    var last_fb_us: u64 = 0;
    var key_w = false;
    var key_s = false;
    var key_a = false;
    var key_d = false;
    var mouse_l = false;

    const bench_frames: u32 = if (native_4k) 120 else 600;
    var frame_idx: u32 = 0;
    const bench_t0: u64 = hw.nowUs();
    var sum_cpu_us: u64 = 0;
    var sum_bin_us: u64 = 0;
    var sum_ren_us: u64 = 0;
    var sum_tris: u64 = 0;
    var fps_t0: u64 = prev_us;
    var fps_frames: u32 = 0;
    var live_fps_x10: u32 = 0;
    var vtx_buf_idx: u32 = 0;
    var v3d_err_streak: u32 = 0;

    while (true) {
        multikernel.beat(0);
        const now = hw.nowUs();
        const raw_dt = @as(f32, @floatFromInt(@min(now -% prev_us, 100_000))) * 1e-6;
        prev_us = now;
        const dt: f32 = if (bench_mode) (1.0 / 60.0) else std.math.clamp(raw_dt, 0.002, 0.05);

        var move_f: f32 = 0;
        var move_s: f32 = 0;
        var dyaw: f32 = 0;
        var dpitch: f32 = 0;
        var want_fire: u32 = 0;
        var toggle_light: u32 = 0;
        var weapon_req: i32 = -1;

        if (!bench_mode) {
            const hid = net_stack.eth.pollHid();
            if (hid.has_event) {
                const k = hid.key_pressed;
                if (k == 0x29 and !hid.key_repeat) {
                    if ((now -% last_esc_us) < 600_000) {
                        esc_count += 1;
                        if (esc_count >= 2) return 0;
                    } else esc_count = 1;
                    last_esc_us = now;
                }
                if (k == 0x09 and !hid.key_repeat) toggle_light = 1;
                if (k == 0x1E) weapon_req = 0;
                if (k == 0x1F) weapon_req = 1;
                if (k == 0x20) weapon_req = 2;
                key_w = (k == 0x1A or k == 0x52);
                key_s = (k == 0x16 or k == 0x51);
                key_a = (k == 0x04 or k == 0x50);
                key_d = (k == 0x07 or k == 0x4F);
                mouse_l = (hid.mouse_buttons & 1) != 0;
                if (hid.mouse_click_right) toggle_light = 1;
                dyaw += @as(f32, @floatFromInt(hid.mouse_dx)) * 0.0045;
                dpitch -= @as(f32, @floatFromInt(hid.mouse_dy)) * 0.0038;
            } else {
                key_w = false;
                key_s = false;
                key_a = false;
                key_d = false;
            }

            move_f = (if (key_w) @as(f32, 1.0) else 0.0) - (if (key_s) @as(f32, 1.0) else 0.0);
            move_s = (if (key_d) @as(f32, 1.0) else 0.0) - (if (key_a) @as(f32, 1.0) else 0.0);
            if (mouse_l) want_fire = 1;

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

                const rising = pad.buttons & ~prev_pad_btns;
                prev_pad_btns = pad.buttons;
                if ((rising & usb_eth.PadBtn.TRIANGLE) != 0) toggle_light = 1;
                if ((rising & usb_eth.PadBtn.R1) != 0) weapon_req = 1;
                if ((rising & usb_eth.PadBtn.L1) != 0) weapon_req = 0;

                if (@abs(pad.ly) > 16) move_f -= @as(f32, @floatFromInt(pad.ly)) / 127.0;
                if (@abs(pad.lx) > 16) move_s += @as(f32, @floatFromInt(pad.lx)) / 127.0;
                if (@abs(pad.rx) > 16) dyaw += (@as(f32, @floatFromInt(pad.rx)) / 127.0) * 2.6 * dt;
                if (@abs(pad.ry) > 16) dpitch -= (@as(f32, @floatFromInt(pad.ry)) / 127.0) * 1.9 * dt;
                if (pad.l2 > 45) {
                    dyaw -= @as(f32, @floatFromInt(pad.gyro_yaw)) * 0.000045;
                    dpitch += @as(f32, @floatFromInt(pad.gyro_pitch)) * 0.000040;
                }
                if (pad.r2 > 60 or (pad.buttons & usb_eth.PadBtn.R2_DIG) != 0) want_fire = 1;
            }
        }

        // 1. Async Physical Core 1 <-> 12-QPU Double-Buffered Pipeline via Signed Service `doom3.rms`!
        var render_buf: u32 = 0;
        var render_tris: u32 = 0;
        var cpu_us: u32 = 0;
        var feedback_bits: u32 = 0;

        if (!use_c1_tl) {
            vtx_buf_idx ^= 1;
            feedback_bits = svc.step_and_snap(dt, @intFromBool(bench_mode), move_f, move_s, dyaw, dpitch, want_fire, toggle_light, weapon_req, vtx_buf_idx);
            const t0 = hw.nowUs();
            render_tris = svc.build_frame();
            hw.dsb();
            cpu_us = @truncate(hw.nowUs() -% t0);
            render_buf = vtx_buf_idx;
        } else {
            if (!c1_primed) {
                feedback_bits = svc.step_and_snap(dt, @intFromBool(bench_mode), move_f, move_s, dyaw, dpitch, want_fire, toggle_light, weapon_req, 0);
                const t0 = hw.nowUs();
                render_tris = svc.build_frame();
                hw.dsb();
                cpu_us = @truncate(hw.nowUs() -% t0);
                render_buf = 0;
                c1_primed = true;
            } else {
                const target_seq = @atomicLoad(u32, &g_tl_req_seq, .acquire);
                while (@atomicLoad(u32, &g_tl_done_seq, .acquire) != target_seq) asm volatile ("nop");
                render_buf = c1_in_flight_buf;
                render_tris = @atomicLoad(u32, &g_tl_out_tris, .acquire);
                cpu_us = @atomicLoad(u32, &g_tl_out_us, .acquire);
            }
            const next_buf: u32 = render_buf ^ 1;
            c1_in_flight_buf = next_buf;
            feedback_bits = svc.step_and_snap(dt, @intFromBool(bench_mode), move_f, move_s, dyaw, dpitch, want_fire, toggle_light, weapon_req, next_buf);
            hw.dsb();
            @atomicStore(u32, &g_tl_req_seq, @atomicLoad(u32, &g_tl_req_seq, .acquire) +% 1, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
        }

        if (!bench_mode and net_stack.eth.gamepad.present and (now -% last_fb_us) >= 45_000) {
            last_fb_us = now;
            const hp_i = feedback_bits & 0xFF;
            const wep = (feedback_bits >> 8) & 3;
            const muzzle = (feedback_bits & (1 << 10)) != 0;
            const dmg = (feedback_bits & (1 << 11)) != 0;
            net_stack.eth.setDualSenseFeedback(.{
                .r = if (dmg or hp_i < 35) 255 else if (wep == 0) 255 else if (wep == 1) 20 else 40,
                .g = if (dmg or hp_i < 35) 20 else if (wep == 0) 110 else if (wep == 1) 210 else 255,
                .b = if (dmg or hp_i < 35) 20 else if (wep == 0) 20 else if (wep == 1) 255 else 70,
                .player_leds = 0x1B,
                .rumble_right = if (muzzle) 170 else 0,
                .rumble_left = if (dmg) 210 else 0,
                .r2_mode = if (wep == 1) 0x06 else 0x02,
                .r2_p0 = if (wep == 1) 28 else 0x24,
                .r2_p1 = if (wep == 1) 0xB0 else 0x62,
                .r2_p2 = if (wep == 1) 0x28 else 0xFF,
                .l2_mode = 0x01,
                .l2_p0 = 0x30,
                .l2_p1 = 0x45,
            }, if (muzzle or dmg) 85 else 0);
        }

        // 2. Submit directly to all 12 VideoCore IV QPUs + Hardware Bilinear TMU0 + 24-bit Z-Buffer + Early-Z!
        const draw_second = if (bench_mode) uhd_second else !uhd_second;
        const page_arm: usize = if (draw_second) uhd.back else uhd.base;
        const page_bus: u32 = hw.toBusUncached(page_arm);
        const ok = if (native_4k)
            v3d.renderDirectUhd4K(page_bus, render_buf, render_tris, true, mt_qpu, true)
        else
            v3d.renderDirectTextured(page_bus, w, h, render_buf, render_tris, mt_qpu);
        if (!ok) {
            v3d_err_streak += 1;
            log_mod.logFmt("[DOOM3] V3D timeout/error #{d} ct0=0x{X} ct1=0x{X} pcs=0x{X} dbge=0x{X} fdbgs=0x{X} err=0x{X} tris={d}", .{
                v3d_err_streak, v3d.info.last_ct0cs, v3d.info.last_ct1cs, v3d.info.last_pcs, v3d.info.last_dbge, v3d.info.last_fdbgs, v3d.info.last_errstat, render_tris,
            });
            _ = v3d.hardReset();
            if (v3d_err_streak >= 2) return 0;
            _ = net_stack.poll(stats);
            continue;
        }
        v3d_err_streak = 0;

        // 3. Cache-coherent HUD + Flip Zero-Flicker 4K UHD Plane!
        if (!bench_mode) {
            fps_frames += 1;
            const f_elapsed = hw.nowUs() -% fps_t0;
            if (f_elapsed >= 500_000) {
                live_fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / @max(f_elapsed, 1));
                stats.fps_x10 = live_fps_x10;
                fps_frames = 0;
                fps_t0 = hw.nowUs();
            }
            const sc: u32 = if (w >= 3000) 4 else 2;
            const top_h: u32 = 13 * sc + 6;
            const bot_rows: u32 = 44 * sc;
            const row_bytes: usize = @as(usize, w) * 4;
            const cy = h >> 1;
            invCacheRange(page_arm, @as(usize, top_h) * row_bytes);
            invCacheRange(page_arm + @as(usize, h - bot_rows) * row_bytes, @as(usize, bot_rows) * row_bytes);
            invCacheRange(page_arm + @as(usize, cy - 16) * row_bytes, 32 * row_bytes);
            svc.draw_hud(@ptrFromInt(page_arm), w, h, live_fps_x10, cpu_us, v3d.info.last_bin_us + v3d.info.last_ren_us, render_tris);
            cleanInvCacheRange(page_arm, @as(usize, top_h) * row_bytes);
            cleanInvCacheRange(page_arm + @as(usize, h - bot_rows) * row_bytes, @as(usize, bot_rows) * row_bytes);
            cleanInvCacheRange(page_arm + @as(usize, cy - 16) * row_bytes, 32 * row_bytes);

            uhd_second = draw_second;
            if (native_4k) {
                _ = mailbox.flipUhd(uhd_second);
            } else {
                _ = mailbox.setUhdPlaneScaled(page_arm, w, h, w * 4);
            }
            stats.fb_arm_addr = page_arm;
            stats.fb_width = w;
            stats.fb_height = h;
            stats.fb_pitch = w * 4;
            multikernel.publishFb(page_arm, w, h, w * 4);
            stats.page_flips +%= 1;
            svc.pump_audio();
        } else {
            sum_cpu_us += cpu_us;
            sum_bin_us += v3d.info.last_bin_us;
            sum_ren_us += v3d.info.last_ren_us;
            sum_tris += render_tris;
            frame_idx += 1;
            if (frame_idx >= bench_frames) {
                const total_us = @max(hw.nowUs() -% bench_t0, 1);
                const fps_x10: u32 = @intCast((@as(u64, bench_frames) * 10_000_000) / total_us);
                log_mod.logFmt("[DOOM3-BENCH] RESULT res={d}x{d}->4K-HVS mt_qpu={d} frames={d} | {d}.{d} FPS | CPU_TL={d}us V3D_BIN={d}us V3D_12QPU={d}us | avg_tris={d}", .{
                    w, h, @intFromBool(mt_qpu), bench_frames, fps_x10 / 10, fps_x10 % 10, sum_cpu_us / bench_frames, sum_bin_us / bench_frames, sum_ren_us / bench_frames, sum_tris / bench_frames,
                });
                return 0;
            }
        }

        stats.ren_us = @max(cpu_us, v3d.info.last_bin_us + v3d.info.last_ren_us);
        if (!bench_mode or (now -% last_net_us) >= 25_000) {
            last_net_us = now;
            const max_polls: usize = if (bench_mode) 4 else 48;
            for (0..max_polls) |pi| {
                if (!bench_mode and (pi & 7) == 7) svc.pump_audio();
                switch (net_stack.poll(stats)) {
                    .none => break,
                    .set_app => |m| return m,
                    .reboot => return 254,
                    .exec_hotload => |sz| {
                        pending_hotload_sz = sz;
                        return 255;
                    },
                    else => {},
                }
            }
        }
    }
}
