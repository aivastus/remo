const std = @import("std");
const engine = if (hw.IS_ARMV7) @import("player_client.zig") else @import("engine");
const hw = @import("hw.zig");
const mmu = @import("mmu.zig");
const mailbox = @import("mailbox.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const console_mod = @import("console.zig");
const vector = @import("vector.zig");
const net_mod = @import("net.zig");
const hotload = @import("hotload.zig");
const log_mod = @import("log.zig");
const testcard = @import("testcard.zig");
const desktop_mod = @import("desktop.zig");
const usb_eth = @import("usb_eth.zig");
const smp = @import("smp.zig");
const sched = @import("sched.zig");
const app_loader = @import("app_loader.zig");
const js_runtime = @import("js_runtime.zig");
const rex_lang = @import("rex_lang.zig");
const v3d = @import("v3d.zig");
const vchiq = @import("vchiq.zig");
const n7_assets = @import("nexus7_assets.zig");
const services = @import("matrix_services.zig");
const emmc = @import("emmc.zig");
const fat32 = @import("fat32.zig");
const remoxfs = @import("remoxfs.zig");
const multikernel = @import("multikernel.zig");
const hyp_el2 = @import("hyp_el2.zig");
const hls = @import("hls.zig");
const quake_client = @import("quake_client.zig");
const doom3 = @import("doom3.zig");

const OsMode = enum { desktop, nexus7, js_nexus7, rex_demo, v3d_demo, quake, doom3, testcard, still_uhd, still_preview, still_test };

// Static in-place Nexus 7 engine & 4:3 480x360 render buffer (zero heap!)
var demo_engine: engine.DemoEngine = undefined;
var pending_stage: ?u8 = null;
const FB_W: u32 = 640;
const FB_H: u32 = 360;
const RENDER_W: usize = 480;
const RENDER_H: usize = 360;
const WING_W: usize = (FB_W - RENDER_W) / 2; // 80px pure OLED black pillars
const HUD_H: usize = 12;

var render_buf: [RENDER_W * RENDER_H]u32 align(32) = undefined;
var silent_audio_step_buf: [engine.AUDIO_SAMPLES_PER_VBL * 2]i16 = undefined;
var audio_dev: hdmi_audio.HdmiAudio = .{};
var net_stack: net_mod.NetStack = .{};
var tc_state: testcard.TestCardState = .{};
var desk: if (hw.IS_ARMV7) @import("desktop_client.zig").Client else desktop_mod.Desktop = .{};

var g_cal: testcard.CalibRect = .{};
// TV overscan is a property of the output mode. Keep HD and 4K edits
// independent, including when a display lease falls back to HD.
const profiles = @import("display_profile.zig");
var display_profiles: profiles.Profiles = .{};
fn selectCalibration(cal: *testcard.CalibRect, native: bool, stats: *net_mod.LiveStats) void {
    cal.* = display_profiles.select(cal.*, native);
    syncCalStats(stats, cal);
}
var g_stats: net_mod.LiveStats = .{};
var g_clk_pixel: u32 = 148_500_000;

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    hdmi_audio.emergencyMute();
    audio_dev.active = false;
    hw.uartPuts("\n!!! REMO KERNEL PANIC: ");
    hw.uartPuts(msg);
    hw.uartPuts(" !!!\n");
    log_mod.append("PANIC: ");
    log_mod.appendLine(msg);
    const sp_val = asm volatile ("mov %[r], sp"
        : [r] "=r" (-> u32),
    );
    const lr_val = asm volatile ("mov %[r], lr"
        : [r] "=r" (-> u32),
    );
    const cpsr_val = asm volatile ("mrs %[r], cpsr"
        : [r] "=r" (-> u32),
    );
    const pc_val: u32 = if (ret_addr) |ra| @truncate(ra) else lr_val;
    if (smp.coreId() == 0) {
        // Hand control to OS-3 Self-Healing Reincarnation Server on Core 3!
        multikernel.reportCore0Crash(msg, pc_val, lr_val, sp_val, cpsr_val, 0, 0);
        smp.disableIrq();
        smp.disableCoreTimer(0);
        multikernel.waitForCore3Reincarnation();
    }
    while (true) {
        asm volatile ("wfi");
    }
}

/// Live Self-Healing Reincarnation entry point for OS-0 (called from `remox_core0_reincarnate` on fresh stack!).
/// Restores Core 0 timers/IRQs, re-initializes quiet HDMI audio, and resurrects Desktop GUI with ZERO reboot!
export fn remoxCore0RecoverMain() callconv(.c) noreturn {
    hdmi_audio.emergencyMute();
    audio_dev.active = false;
    @atomicStore(u32, &multikernel.core0_reincarnate_req, multikernel.recovering, .release);
    hw.dsb();

    // Re-arm Core 0 timer + IRQs cleanly
    smp.initCoreTimer(0);
    smp.enableIrq();

    uhd.active = false;
    if (hw.IS_ARMV7) @import("pointer.zig").stop();
    uhd.close();
    if (hw.IS_ARMV7 and restore_timing != null) {
        restoreDisplay();
    } else {
        _ = audio_dev.init(g_clk_pixel);
    }
    if (hw.IS_ARMV7) {
        desk.recovered = true;
    } else {
        desk.dragging_win = null;
        desk.win_sys.visible = true;
        desk.openCrashdumpNotepad();
    }

    runOsModeLoop(.desktop);
}

var g_core2_audio_mode: u32 align(32) = 0; // 0 = silence, 1 = Nexus 7 MOD music, 2 = paused (Core 0 mutating engine!)
var g_core2_in_pump: u32 align(32) = 0;

/// Core 2 services the HDMI ring every 4 ms independently of rendering.
fn core2AudioPump() callconv(.c) void {
    const mode = @atomicLoad(u32, &g_core2_audio_mode, .acquire);
    if (mode == 2 or !audio_dev.active) return;
    @atomicStore(u32, &g_core2_in_pump, 1, .release);
    hw.dsb();
    if (@atomicLoad(u32, &g_core2_audio_mode, .acquire) == 1) {
        audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
    } else if (@atomicLoad(u32, &g_core2_audio_mode, .acquire) == 0) {
        audio_dev.pumpEngine(&demo_engine, mixSilence);
    }
    @atomicStore(u32, &g_core2_in_pump, 0, .release);
}

fn setCore2AudioMode(mode: u32) void {
    @atomicStore(u32, &g_core2_audio_mode, mode, .release);
    hw.dsb();
    if (mode == 2 and hw.IS_ARMV7) {
        var wait: u32 = 0;
        while (@atomicLoad(u32, &g_core2_in_pump, .acquire) != 0 and wait < 5000) : (wait += 1) {
            hw.delayUs(10);
        }
    }
}

noinline fn runOsModeLoop(initial: OsMode) noreturn {
    var mode: OsMode = initial;
    while (true) {
        if (mode != .quake) quake_client.stopWorkers();
        mode = switch (mode) {
            .desktop => runDesktopLoop(&g_cal, &g_stats),
            .testcard => runTestCardLoop(&g_cal, &g_stats),
            .nexus7 => runNexus7Loop(&g_cal, &g_stats),
            .js_nexus7 => runJsNexus7Loop(&g_cal, &g_stats),
            .rex_demo => runRexDemoLoop(&g_cal, &g_stats),
            .still_uhd, .still_preview, .still_test => runUhd(&g_cal, &g_stats, mode),
            .v3d_demo => runV3dDemoLoop(&g_cal, &g_stats),
            .quake => runQuakeMode(&g_stats),
            .doom3 => runDoom3Mode(&g_stats),
        };
        if (hw.IS_ARMV7 and (force_hd or (mode != .desktop and mode != .testcard and mode != .doom3 and !(mode == .quake and quake_client.isUhdRequested())))) {
            restoreDisplay();
            // The demos share the HD output, even when their render buffers are smaller.
            selectCalibration(&g_cal, false, &g_stats);
        }
    }
}

fn mixEngineAudio(eng: *engine.DemoEngine, out: []i16) void {
    eng.mixAudio(out);
}

fn mixSilence(_: *engine.DemoEngine, out: []i16) void {
    hdmi_audio.popUserPcmMix(out);
}

noinline fn runQuakeMode(stats: *net_mod.LiveStats) OsMode {
    setCore2AudioMode(0);
    const next = quake_client.run(stats, &net_stack);
    if (next == 254) doReboot();
    return switch (next) {
        1 => .nexus7,
        2 => .testcard,
        3 => .js_nexus7,
        4 => .rex_demo,
        5 => .v3d_demo,
        12 => .quake,
        13 => .doom3,
        else => .desktop,
    };
}

noinline fn runDoom3Mode(stats: *net_mod.LiveStats) OsMode {
    // Switch HDMI0 cleanly from 4K30 Desktop -> 1080p @ 60 Hz (CEA VIC 16, 148.5 MHz + synced HDMI audio!)
    // so Doom 3 runs at buttery-smooth 60 FPS VSync! (Native 4K mode stays on 4K30.)
    const want_hd60 = hw.IS_ARMV7 and desktop_uhd and !(doom3.req_width == uhd.width and doom3.req_height == uhd.height);
    if (want_hd60) {
        restoreDisplay();
        log_mod.logFmt("[DOOM3] Switched HDMI0 -> 1080p60 (1920x1080 @ 60Hz, 148.5MHz audio synced) for 60 FPS gameplay!", .{});
    }
    setCore2AudioMode(0);
    const next = doom3.run(stats, &net_stack);
    if (next == 254) doReboot();
    if (next == 255 and doom3.pending_hotload_sz != 0) doHotload(doom3.pending_hotload_sz);
    if (want_hd60) {
        _ = mailbox.uhdPlane(false);
        if (!presentUhd(uhd.desktop, false)) {
            log_mod.logFmt("[DOOM3] Warning: failed restoring 4K30 Desktop after 1080p60 exit; staying on 1080p60", .{});
        }
    }
    return switch (next) {
        1 => .nexus7,
        2 => .testcard,
        3 => .js_nexus7,
        4 => .rex_demo,
        5 => .v3d_demo,
        12 => .quake,
        13 => .doom3,
        else => .desktop,
    };
}

fn doHotload(sz: usize) noreturn {
    if (hw.IS_ARMV7) restoreDisplay();
    setCore2AudioMode(2);
    vchiq.quiesceEncoder();
    hw.delayMs(25);
    audio_dev.stop();
    net_stack.eth.shutdown();
    hotload.execStagedKernel(sz);
}

fn doReboot() noreturn {
    if (hw.IS_ARMV7) restoreDisplay();
    setCore2AudioMode(2);
    vchiq.quiesceEncoder();
    hw.delayMs(25);
    audio_dev.stop();
    net_stack.eth.shutdown();
    hotload.hardReboot();
}

/// Safe QEMU-only automated storage self-test (ONLY executes if virtual SD contains QEMUTEST.TXT!).
noinline fn runQemuStorageSelfTest() void {
    hw.uartPuts("\n=== QEMU STORAGE SELF-TEST (EMMC + FAT32 + REMOXFS v1) ===\n");
    var buf: [1024]u8 = undefined;
    hw.uartPuts(remoxfs.formatInfo(&buf));
    hw.uartPuts(fat32.listRoot(&buf));

    // 1. Test FAT32 read + CoW-safe overwrite + read-back
    const new_cfg = "hdmi_group=1\nhdmi_mode=16\n# written by REMOX FAT32 CoW!\n";
    if (!fat32.writeFile("config.txt", new_cfg)) {
        hw.uartPuts("FAIL: fat32.writeFile(config.txt)\n");
        return;
    }
    const rlen = fat32.readFile("config.txt", &buf) orelse {
        hw.uartPuts("FAIL: fat32.readFile(config.txt)\n");
        return;
    };
    if (!std.mem.eql(u8, buf[0..rlen], new_cfg)) {
        hw.uartPuts("FAIL: fat32 config.txt content mismatch\n");
        return;
    }
    hw.uartPuts("PASS: FAT32 CoW write & read-back verified!\n");

    // 2. Test REMOXFS format + CoW writes + v2 overwrite + cold remount + CRC32 read!
    if (!remoxfs.format(4)) {
        hw.uartPuts("FAIL: remoxfs.format(4)\n");
        return;
    }
    if (!remoxfs.writeFile("hello.rex", "fn main() { return 42; }\n", .rex, "selftest")) {
        hw.uartPuts("FAIL: remoxfs.writeFile v1\n");
        return;
    }
    const v2_body = "fn main() { return 1994; } // updated CoW v2!\n";
    if (!remoxfs.writeFile("hello.rex", v2_body, .rex, "selftest")) {
        hw.uartPuts("FAIL: remoxfs.writeFile v2\n");
        return;
    }
    // Cold remount from SD card to prove Dual Ping-Pong Superblock persistence!
    if (!remoxfs.mount()) {
        hw.uartPuts("FAIL: remoxfs cold remount\n");
        return;
    }
    const rfs_len = remoxfs.readFile("hello.rex", &buf) orelse {
        hw.uartPuts("FAIL: remoxfs.readFile(hello.rex)\n");
        return;
    };
    if (!std.mem.eql(u8, buf[0..rfs_len], v2_body)) {
        hw.uartPuts("FAIL: remoxfs content mismatch\n");
        return;
    }
    hw.uartPuts(remoxfs.formatLs(&buf));
    hw.uartPuts("PASS: REMOXFS v1 CoW + Dual Superblock + CRC32 verified!\n");
    hw.uartPuts("=== ALL STORAGE SELF-TESTS PASSED ===\n");
}

/// Fast burst blit of exact 4:3 480x360 core centered inside 640x360 with pure OLED black pillars,
/// clipped cleanly inside the calibrated visible TV margins (converted from 1080p -> 360p by /3).
fn blitFrame(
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

fn drawCompactHud(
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
            net_stack.ip[0],
            net_stack.ip[1],
            net_stack.ip[2],
            net_stack.ip[3],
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

fn drawExitPill(dst: [*]volatile u32, pitch_u32: usize, taps: u8, cal: *const testcard.CalibRect) void {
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
fn drawUploadOverlay(fb: mailbox.Framebuffer, page_ptr: *u32, up: *const net_mod.UploadState) void {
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

fn quiesceMixer() bool {
    setCore2AudioMode(2);
    return @atomicLoad(u32, &g_core2_in_pump, .acquire) == 0;
}

fn playerReady() bool {
    if (!hw.IS_ARMV7) return true;
    if (!quiesceMixer()) return false;
    // Keep the HDMI clock and tap fed through slow SD reads. The silence
    // callback never touches the player or its service memory.
    setCore2AudioMode(0);
    defer setCore2AudioMode(2);
    return n7_assets.ensurePakLoaded() and services.acquire(.nexus7);
}

fn setPlayerPaused(paused: bool) void {
    if (hw.IS_ARMV7) demo_engine.setPaused(paused) else demo_engine.paused = paused;
}

fn jumpStageByNumber(eng: *engine.DemoEngine, stage_num: u8) void {
    if (hw.IS_ARMV7) return eng.jumpSelection(stage_num);
    switch (stage_num) {
        1 => eng.jumpToStage(.part1_intro),
        2 => eng.jumpToStage(.part2_glitch),
        3 => eng.jumpToStage(.part2_voxel),
        4 => eng.jumpToStage(.part3_title),
        5 => eng.jumpToStage(.part4_sphere),
        6 => eng.jumpToStage(.part5_gouraud),
        7 => eng.jumpToStage(.part6_crack),
        8 => eng.jumpToStage(.part7_beams),
        9 => eng.jumpToStage(.part8_void),
        10 => eng.jumpToPerception(),
        11 => eng.jumpToStage(.part9_warper),
        12 => eng.jumpToStage(.part10_flash),
        13 => eng.jumpToStage(.part11_morph),
        14 => eng.jumpToBall(),
        15 => eng.jumpToStage(.part12_plasma),
        16 => eng.jumpToStage(.part13_scroller),
        17 => eng.jumpToStage(.part14_fly),
        18 => eng.jumpToStage(.part14_end),
        else => {},
    }
}

fn syncCalStats(stats: *net_mod.LiveStats, cal: *const testcard.CalibRect) void {
    stats.cal_left = cal.left;
    stats.cal_right = cal.right;
    stats.cal_top = cal.top;
    stats.cal_bottom = cal.bottom;
    stats.cal_vis_w = cal.activeW();
    stats.cal_vis_h = cal.activeH();
}

fn syncFbStats(stats: *net_mod.LiveStats, fb: mailbox.Framebuffer, page: u32) void {
    if (!fb.ok) return;
    stats.fb_base_addr = fb.arm_addr;
    stats.fb_arm_addr = fb.arm_addr + @as(usize, page) * @as(usize, fb.height) * @as(usize, fb.pitch);
    stats.fb_width = fb.width;
    stats.fb_height = fb.height;
    stats.fb_virt_height = fb.virt_height;
    stats.fb_pitch = fb.pitch;
    multikernel.publishFb(stats.fb_arm_addr, fb.width, fb.height, fb.pitch);
}

var desktop_uhd = false;
var force_hd = false;
fn nativeDesktop() bool {
    if (!hw.IS_ARMV7 or !desktop_uhd or force_hd) return false;
    if (showing_plane and mailbox.uhdPrimary() and mailbox.matchesTiming(uhd.desktop)) return true;
    restoreDisplay();
    if (presentUhd(uhd.desktop, false)) return true;
    restoreDisplay();
    log_mod.appendLine("Display: falling back to HD desktop");
    return false;
}

noinline fn runDesktopLoop(
    cal: *testcard.CalibRect,
    stats: *net_mod.LiveStats,
) OsMode {
    multikernel.publishFb(0, 0, 0, 0);
    vchiq.quiesceEncoder();
    const native = nativeDesktop();
    selectCalibration(cal, native, stats);
    if (hw.IS_ARMV7 and !services.acquire(.desktop)) {
        // Keep the provisioning channel usable on a blank or damaged disk.
        const txg = remoxfs.currentTxg();
        stats.desktop = true;
        defer stats.desktop = false;
        stats.stage_label = "Matrix recovery / install sys/services/desktop.rms";
        log_mod.appendLine(stats.stage_label);
        multikernel.desktopReady();
        const fb = desktop_mod.allocate(native);
        if (fb.ok) {
            var console = console_mod.Console.initCalibrated(fb, 0, 0, 0, 0);
            console.printLine(0xfffbc78a, 1, "Matrix recovery / install sys/services/desktop.rms", .{});
            syncFbStats(stats, fb, 0);
        }
        while (txg == remoxfs.currentTxg()) {
            multikernel.beat(0);
            switch (net_stack.poll(stats)) {
                .exec_hotload => |sz| doHotload(sz),
                .reboot => doReboot(),
                .set_app => |m| if (m == 2) return .testcard,
                else => {},
            }
        }
        return .desktop;
    }
    if (!desk.enter(cal, native)) {
        if (native) force_hd = true;
        return .desktop;
    }
    defer if (native) @import("pointer.zig").stop();
    multikernel.desktopReady();
    syncFbStats(stats, desk.fb, desk.page);
    setCore2AudioMode(0);
    stats.testcard_on = false;
    stats.desktop = true;
    defer stats.desktop = false;
    stats.stage_label = if (native) "REMOX Vector Desktop (4K 3840x2160 30Hz)" else "REMOX Vector Desktop (HD)";
    stats.hdmi_status = @tagName(audio_dev.diag.status);
    stats.fps_x10 = 0;
    log_mod.logFmt("Entered REMO Desktop GUI ({d}x{d} SVG Vector)", .{ desk.fb.width, desk.fb.height });

    var last_refresh_us: u64 = 0;
    var last_upload_ui_us: u64 = 0;

    while (true) {
        multikernel.beat(0);
        if (!hw.IS_ARMV7) audio_dev.pumpEngine(&demo_engine, mixSilence);

        if (net_stack.upload.active) {
            const act = net_stack.poll(stats);
            if (act == .exec_hotload) {
                drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                doHotload(act.exec_hotload);
            }
            const now = hw.nowUs();
            if (now -% last_upload_ui_us >= 80_000) {
                last_upload_ui_us = now;
                drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
            }
            continue;
        }

        if (@import("fs_transfer.zig").busy()) {
            // Keep the Ethernet receive FIFO draining during large transfers.
            _ = net_stack.poll(stats);
            continue;
        }
        remoxfs.scrubPump();
        const hid = net_stack.eth.pollHid();
        if (hid.has_event) {
            switch (desk.handleHid(hid, cal)) {
                .none => {},
                .launch_nexus7 => return .nexus7,
                .launch_js_nexus7 => return .js_nexus7,
                .launch_rex_demo => return .rex_demo,
                .launch_v3d_demo => return .v3d_demo,
                .launch_testcard => return .testcard,
                .reboot_rover => doReboot(),
            }
            if (!hw.IS_ARMV7 and desk.cursor_dirty and !desk.dirty) {
                desk.fastUpdateCursor();
            }
        }

        const act = net_stack.poll(stats);
        if (net_stack.upload.active) {
            var last_ov_us: u64 = 0;
            while (net_stack.upload.active) {
                multikernel.beat(0);
                const uact = net_stack.poll(stats);
                if (uact == .exec_hotload) {
                    drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                    doHotload(uact.exec_hotload);
                }
                const now_ov = hw.nowUs();
                if (last_ov_us == 0 or (now_ov -% last_ov_us) >= 160_000) {
                    last_ov_us = now_ov;
                    drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                }
            }
            desk.dirty = true;
            continue;
        }
        switch (act) {
            .none => {},
            .set_app => |m| switch (m) {
                0, 11 => {
                    force_hd = m == 11;
                    // Re-enter at a safe boundary to acquire any new signed desktop.
                    return .desktop;
                },
                1 => return .nexus7,
                2 => return .testcard,
                3 => return .js_nexus7,
                4 => return .rex_demo,
                5 => return .v3d_demo,
                8 => return .still_uhd,
                9 => return .still_preview,
                10 => return .still_test,
                12 => return .quake,
                13 => return .doom3,
                6, 7 => if (v3d.has_corridor) {
                    @atomicStore(u32, &v3d.corridor_mode, m, .release);
                    return .v3d_demo;
                },
                else => {},
            },
            .set_testcard => |on| if (on) return .testcard,
            .jump_stage => |st| {
                pending_stage = st;
                return .nexus7;
            },
            .set_calib => |c| {
                cal.left = c.left;
                cal.right = c.right;
                cal.top = c.top;
                cal.bottom = c.bottom;
                cal.clamp();
                syncCalStats(stats, cal);
                desk.dirty = true;
            },
            .reboot => doReboot(),
            .crash_core0 => panic("Intentional Core 0 Panic Test (OS-3 Rescue Active!)", null, null),
            .exec_hotload => |sz| doHotload(sz),
            else => {},
        }

        const now = hw.nowUs();
        // Avoid all full-frame rendering during an outline drag.
        const dragging = if (hw.IS_ARMV7) desk.view.dragging else false;
        if (!dragging and (desk.dirty or (now -% last_refresh_us >= 500_000))) {
            const dinfo: desktop_mod.DesktopInfo = .{ .ip = net_stack.ip, .cal = cal.* };
            desk.render(&dinfo, stats);
            last_refresh_us = hw.nowUs();
            multikernel.publishFb(stats.fb_arm_addr, stats.fb_width, stats.fb_height, stats.fb_pitch);
        }
    }
}

/// TV calibration edits margins in the current physical pixel grid.
noinline fn runTestCardLoop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    const native = nativeDesktop();
    selectCalibration(cal, native, stats);
    const abi = @import("service_abi.zig");
    if (hw.IS_ARMV7 and !services.acquire(.tvcal)) return .desktop;
    const api: *const abi.TvCal = @ptrFromInt(abi.Role.tvcal.constants());
    if (!tc_state.enter(cal.*, native)) return .desktop;
    if (native) @import("pointer.zig").start(tc_state.cursor_x, tc_state.cursor_y, .{ 0, uhd.width - 1, 0, uhd.height - 1 }, true, desktop_mod.Desktop.drawCursorAt);
    defer if (native) @import("pointer.zig").stop();
    stats.testcard_on = true;
    stats.stage_label = if (native) "TV Calibration (4K 3840x2160 30Hz)" else "TV Calibration (HD)";
    syncFbStats(stats, tc_state.fb, 0);
    log_mod.logFmt("TV calibration: {d}x{d} L={d} R={d} T={d} B={d}", .{
        tc_state.fb.width, tc_state.fb.height,
        tc_state.cal.left, tc_state.cal.right,
        tc_state.cal.top,  tc_state.cal.bottom,
    });

    var last_upload_ui_us: u64 = 0;

    while (true) {
        multikernel.beat(0);
        if (!hw.IS_ARMV7) audio_dev.pumpEngine(&demo_engine, mixSilence);

        if (net_stack.upload.active) {
            const act = net_stack.poll(stats);
            if (act == .exec_hotload) {
                drawUploadOverlay(tc_state.fb, &tc_state.page, &net_stack.upload);
                doHotload(act.exec_hotload);
            }
            const now = hw.nowUs();
            if (now -% last_upload_ui_us >= 80_000) {
                last_upload_ui_us = now;
                drawUploadOverlay(tc_state.fb, &tc_state.page, &net_stack.upload);
            }
            continue;
        }

        if (tc_state.dirty) {
            cal.* = tc_state.cal;
            syncCalStats(stats, cal);
            if (hw.IS_ARMV7) api.render(&tc_state, @bitCast(net_stack.ip), stats.arm_mhz) else tc_state.render(net_stack.ip, stats.arm_mhz);
            tc_state.present();
            syncFbStats(stats, tc_state.fb, tc_state.page);
        }

        // Drain queued motion before repainting the full test pattern.
        for (0..256) |_| {
            const hid = net_stack.eth.pollHid();
            if (!hid.has_event) break;
            if (if (hw.IS_ARMV7) api.event(&tc_state, &hid) else tc_state.handleHid(hid)) {
                cal.* = tc_state.cal;
                syncCalStats(stats, cal);
                stats.testcard_on = false;
                const persisted = hw.IS_ARMV7 and profiles.save(cal.*);
                log_mod.logFmt("Calibration {s}: L={d} R={d} T={d} B={d} -> {d}x{d}", .{
                    if (persisted) @as([]const u8, "saved") else "session only",
                    cal.left,
                    cal.right,
                    cal.top,
                    cal.bottom,
                    cal.activeW(),
                    cal.activeH(),
                });
                return .desktop;
            }
        }

        const act = net_stack.poll(stats);
        if (net_stack.upload.active) {
            var last_ov_us: u64 = 0;
            while (net_stack.upload.active) {
                multikernel.beat(0);
                const uact = net_stack.poll(stats);
                if (uact == .exec_hotload) {
                    drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                    doHotload(uact.exec_hotload);
                }
                const now_ov = hw.nowUs();
                if (last_ov_us == 0 or (now_ov -% last_ov_us) >= 160_000) {
                    last_ov_us = now_ov;
                    drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                }
            }
            desk.dirty = true;
            continue;
        }
        switch (act) {
            .none => {},
            .set_testcard => |on| if (!on) {
                stats.testcard_on = false;
                return .desktop;
            },
            .set_app => |m| {
                stats.testcard_on = false;
                return switch (m) {
                    0, 11 => blk: {
                        force_hd = m == 11;
                        break :blk .desktop;
                    },
                    1 => .nexus7,
                    2 => .testcard,
                    else => .desktop,
                };
            },
            .set_calib => |c| {
                tc_state.cal.left = c.left;
                tc_state.cal.right = c.right;
                tc_state.cal.top = c.top;
                tc_state.cal.bottom = c.bottom;
                tc_state.cal.clamp();
                tc_state.dirty = true;
            },
            .reboot => doReboot(),
            .exec_hotload => |sz| doHotload(sz),
            else => {},
        }
    }
}

/// Mode 3: Full-screen 50 Hz PAL Andromeda Nexus 7 Demo.
/// Safe accidental-exit guard: hit ESC 5 times OR click both mouse buttons (L+R) 5 times to return to REMO Desktop!
noinline fn runNexus7Loop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    const stage = pending_stage;
    pending_stage = null;
    if (!playerReady()) return .desktop;
    const worker_audio = hw.IS_ARMV7 and audio_dev.active and smp.online_core_count == 4;
    multikernel.publishFb(0, 0, 0, 0);
    vchiq.quiesceEncoder();
    var fb = mailbox.initFramebuffer(FB_W, FB_H, true);
    if (!fb.ok or fb.width != FB_W or fb.height != FB_H or fb.pitch < FB_W * 4) return .desktop;
    var pitch_u32: usize = @as(usize, fb.pitch) / 4;
    var double_buf = (fb.virt_height >= fb.height * 2);
    var use_gpu = false;
    var gpu_failed = false;
    defer if (hw.IS_ARMV7) {
        @atomicStore(u32, &vchiq.v3d_running, 0, .release);
    };
    var cur_page: u32 = 0;

    if (fb.ok) {
        console_mod.fillRect(fb.backBuffer(0), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
        if (double_buf) {
            console_mod.fillRect(fb.backBuffer(1), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
        }
        hw.dsb();
    }
    syncFbStats(stats, fb, cur_page);
    demo_engine.initInPlace();
    if (stage) |st| jumpStageByNumber(&demo_engine, st);
    // Let the audio worker own DMA even when SD reads, verification
    // or a network poll keep Core 0 away for more than a full DMA ring.
    if (worker_audio) setCore2AudioMode(1);
    defer if (worker_audio) setCore2AudioMode(0);
    stats.paused = false;
    stats.testcard_on = false;
    log_mod.logFmt("Launched Nexus 7 (640x360 4:3 OLED; 5x ESC or 5x L+R mouse to exit)", .{});

    const pal_vbl_us: u64 = 20_000;
    var last_tick_us: u64 = hw.nowUs();
    var vbl_accum_us: u64 = pal_vbl_us;
    var fps_window_us: u64 = last_tick_us;
    var fps_frames: u32 = 0;
    var last_upload_ui_us: u64 = 0;

    // 5-tap safe exit guard (ESC x5 OR both mouse buttons L+R x5 within 2.5s window)
    var exit_taps: u8 = 0;
    var last_tap_us: u64 = 0;
    var both_btns_down = false;

    while (true) {
        multikernel.beat(0);
        if (net_stack.upload.active) {
            if (!worker_audio) audio_dev.pumpEngine(&demo_engine, mixSilence);
            const act = net_stack.poll(stats);
            if (act == .exec_hotload) {
                drawUploadOverlay(fb, &cur_page, &net_stack.upload);
                doHotload(act.exec_hotload);
            }
            const now_u = hw.nowUs();
            if (now_u -% last_upload_ui_us >= 80_000) {
                last_upload_ui_us = now_u;
                drawUploadOverlay(fb, &cur_page, &net_stack.upload);
            }
            last_tick_us = now_u;
            continue;
        }

        if (audio_dev.active and !worker_audio) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        while (true) {
            const now_p = hw.nowUs();
            if (exit_taps > 0 and (now_p -% last_tap_us) > 2_500_000) {
                exit_taps = 0;
            }

            const hid = net_stack.eth.pollHid();
            if (hid.has_event) {
                // Check 5-tap BOTH mouse buttons (L+R simultaneously)
                const both_now = (hid.mouse_buttons & 3) == 3;
                if (both_now and !both_btns_down) {
                    if (now_p -% last_tap_us > 2_500_000) exit_taps = 0;
                    exit_taps += 1;
                    last_tap_us = now_p;
                    if (exit_taps >= 5) return .desktop;
                }
                both_btns_down = both_now;

                // Check 5-tap ESC key (0x29)
                if (hid.key_pressed == 0x29) {
                    if (now_p -% last_tap_us > 2_500_000) exit_taps = 0;
                    exit_taps += 1;
                    last_tap_us = now_p;
                    if (exit_taps >= 5) return .desktop;
                } else if (hid.key_pressed != 0) {
                    if (worker_audio and !quiesceMixer()) return .desktop;
                    defer if (worker_audio) setCore2AudioMode(1);
                    switch (hid.key_pressed) {
                        0x2C => {
                            stats.paused = !stats.paused;
                            setPlayerPaused(stats.paused);
                        },
                        0x0B => stats.hud_on = !stats.hud_on, // 'H': HUD on/off
                        0x50 => demo_engine.seekSongPosDelta(-1),
                        0x4F => demo_engine.seekSongPosDelta(1),
                        0x1E => jumpStageByNumber(&demo_engine, 1),
                        0x1F => jumpStageByNumber(&demo_engine, 2),
                        0x20 => jumpStageByNumber(&demo_engine, 3),
                        0x21 => jumpStageByNumber(&demo_engine, 4),
                        0x22 => jumpStageByNumber(&demo_engine, 5),
                        0x23 => jumpStageByNumber(&demo_engine, 6),
                        0x24 => jumpStageByNumber(&demo_engine, 7),
                        0x25 => jumpStageByNumber(&demo_engine, 8),
                        0x26 => jumpStageByNumber(&demo_engine, 9),
                        0x27 => jumpStageByNumber(&demo_engine, 10),
                        0x14 => jumpStageByNumber(&demo_engine, 11),
                        0x1A => jumpStageByNumber(&demo_engine, 12),
                        0x08 => jumpStageByNumber(&demo_engine, 13),
                        0x15 => jumpStageByNumber(&demo_engine, 14),
                        0x17 => jumpStageByNumber(&demo_engine, 15),
                        0x1C => jumpStageByNumber(&demo_engine, 16),
                        0x18 => jumpStageByNumber(&demo_engine, 17),
                        0x0C => jumpStageByNumber(&demo_engine, 18),
                        else => {},
                    }
                }
            }

            const act = net_stack.poll(stats);
            switch (act) {
                .none => {},
                .jump_stage => |st| {
                    if (worker_audio and !quiesceMixer()) return .desktop;
                    jumpStageByNumber(&demo_engine, st);
                    if (worker_audio) setCore2AudioMode(1);
                },
                .set_config => |c| {
                    if (c.hud != 0xFF) stats.hud_on = (c.hud != 0);
                    if (c.paused != 0xFF) {
                        stats.paused = (c.paused != 0);
                        if (worker_audio and !quiesceMixer()) return .desktop;
                        setPlayerPaused(stats.paused);
                        if (worker_audio) setCore2AudioMode(1);
                    }
                },
                .set_app => |m| switch (m) {
                    0 => return .desktop,
                    2 => return .testcard,
                    3 => return .js_nexus7,
                    else => {},
                },
                .set_testcard => |on| if (on) return .testcard,
                .set_calib => |c| {
                    cal.left = c.left;
                    cal.right = c.right;
                    cal.top = c.top;
                    cal.bottom = c.bottom;
                    cal.clamp();
                    syncCalStats(stats, cal);
                },
                .reboot => doReboot(),
                .crash_core0 => panic("Core 0 Panic inside Nexus 7 (OS-3 Rescue Active!)", null, null),
                .exec_hotload => |sz| doHotload(sz),
            }
            if (net_stack.upload.active) break;

            const now = hw.nowUs();
            vbl_accum_us +%= now -% last_tick_us;
            last_tick_us = now;
            if (vbl_accum_us >= pal_vbl_us) break;
            if (audio_dev.active and !worker_audio) {
                audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
            }
        }
        if (net_stack.upload.active) continue;
        if (hw.IS_ARMV7 and !services.playerBoundary(quiesceMixer)) return .desktop;
        // Only the sequencer and status snapshot access mutable mixer state.
        // The native renderer uses the stage latched by stepVbl.
        if (worker_audio and !quiesceMixer()) return .desktop;

        var steps: u32 = 0;
        while (vbl_accum_us >= pal_vbl_us and steps < 4) : (steps += 1) {
            vbl_accum_us -= pal_vbl_us;
            if (!audio_dev.active) {
                demo_engine.mixAudio(&silent_audio_step_buf);
            }
            demo_engine.stepVbl();
        }
        if (vbl_accum_us > pal_vbl_us * 4) vbl_accum_us = 0;

        stats.vbl = demo_engine.vbl_count;
        stats.sync_word = demo_engine.syncWord();
        stats.hdmi_status = @tagName(audio_dev.diag.status);
        stats.hdmi_chunks = audio_dev.diag.chunks_filled;
        stats.stage_label = demo_engine.activePartLabel();
        if (worker_audio) setCore2AudioMode(1);

        // Use the high-resolution display only while this service offers
        // a native scene. The compact HUD and exit prompt use software.
        const scene = if (hw.IS_ARMV7 and !gpu_failed and !stats.hud_on and exit_taps == 0 and v3d.info.available)
            services.sceneRenderer()
        else
            null;
        if (hw.IS_ARMV7 and use_gpu != (scene != null)) {
            multikernel.publishFb(0, 0, 0, 0);
            @atomicStore(u32, &vchiq.v3d_running, 0, .release);
            vchiq.quiesceEncoder();
            use_gpu = scene != null;
            const width: u32 = if (use_gpu) 1920 else FB_W;
            const height: u32 = if (use_gpu) 1080 else FB_H;
            fb = mailbox.initFramebuffer(width, height, true);
            if (!fb.ok or fb.width != width or fb.height != height or fb.pitch != width * 4) return .desktop;
            double_buf = fb.virt_height >= height * 2;
            pitch_u32 = width;
            cur_page = 0;
            if (use_gpu) @atomicStore(u32, &vchiq.v3d_running, 1, .release);
            log_mod.logFmt("Matrix player {s} {d}x{d}", .{ if (use_gpu) "V3D" else "software", width, height });
        }
        const draw_page: u32 = if (double_buf) (1 - cur_page) else 0;
        const r0_us = hw.nowUs();
        if (hw.IS_ARMV7 and use_gpu) {
            const bus = fb.bus_addr + draw_page * fb.height * fb.pitch;
            const timeouts = v3d.info.timeouts;
            if (!v3d.renderPlayerFrame(bus, fb.width, fb.height, scene.?)) {
                if (v3d.info.timeouts != timeouts) _ = v3d.hardReset();
                gpu_failed = true;
                continue;
            }
        } else demo_engine.render(&render_buf, RENDER_W, RENDER_H);
        const r1_us = hw.nowUs();
        stats.ren_us = @intCast(r1_us -% r0_us);

        if (audio_dev.active and !worker_audio) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        if (fb.ok) {
            const b0_us = hw.nowUs();
            const page_arm_addr = fb.arm_addr + @as(usize, draw_page) * @as(usize, fb.height) * @as(usize, fb.pitch);
            const dst_vol: [*]volatile u32 = @ptrFromInt(page_arm_addr);

            if (!use_gpu) blitFrame(&render_buf, page_arm_addr, pitch_u32, stats.hud_on, cal);
            if (stats.hud_on) {
                drawCompactHud(dst_vol, pitch_u32, stats, cal);
            }
            if (exit_taps > 0 and exit_taps < 5) {
                drawExitPill(dst_vol, pitch_u32, exit_taps, cal);
            }
            hw.dsb();

            if (double_buf) {
                cur_page = draw_page;
                _ = mailbox.setVirtualOffset(0, cur_page * fb.height);
            }
            syncFbStats(stats, fb, cur_page);
            if (hw.IS_ARMV7 and use_gpu) vchiq.v3dServiceSnapshotIfRequested(page_arm_addr, fb.height * fb.pitch);
            stats.blt_us = @intCast(hw.nowUs() -% b0_us);
        }

        fps_frames += 1;
        const now_fps = hw.nowUs();
        const win_dt = now_fps -% fps_window_us;
        if (win_dt >= 1_000_000) {
            stats.fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now_fps;
        }
    }
}

/// Mode 4: Pure ES2023 JavaScript Nexus 7 (16:9 Widescreen 424x256 via QuickJS + wide_bg_wings.js + 44.1kHz HDMI Audio!)
noinline fn runJsNexus7Loop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    if (!hw.IS_ARMV7) return .desktop;

    if (!playerReady()) return .desktop;
    defer js_runtime.releasePlayer();
    // 442x268 framebuffer -> calibrated active 424x256 1:1 edge-to-edge 16:9 hardware-scaled to 1080p!
    const JS_FB_W: u32 = 442;
    const JS_FB_H: u32 = 268;
    multikernel.publishFb(0, 0, 0, 0);
    vchiq.quiesceEncoder();
    const fb = mailbox.initFramebuffer(JS_FB_W, JS_FB_H, true);
    if (!fb.ok) return .desktop;
    const pitch_u32: usize = @as(usize, fb.pitch) / 4;
    const double_buf = (fb.virt_height >= fb.height * 2);

    console_mod.fillRect(fb.backBuffer(0), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
    if (double_buf) {
        console_mod.fillRect(fb.backBuffer(1), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
    }
    const pad_x: u32 = @intCast(@min(@divTrunc(cal.left * @as(i32, JS_FB_W), @max(@as(i32, @intCast(cal.fb_w)), 1)), 18));
    const pad_y: u32 = @intCast(@min(@divTrunc(cal.top * @as(i32, JS_FB_H), @max(@as(i32, @intCast(cal.fb_h)), 1)), 12));

    console_mod.drawStringProp(@ptrFromInt(fb.arm_addr), pitch_u32, fb.width, fb.height, @intCast(pad_x + 12), @intCast(pad_y + 12), "BOOTING ES2023 JAVASCRIPT NEXUS 7 (QUICKJS 16:9 WIDE)...", 0xFFEB_EBEB, 1);
    hw.dsb();

    multikernel.beat(0);
    var err_buf: [192]u8 = @splat(0);
    if (!js_runtime.bootJsNexus7(&err_buf)) {
        log_mod.logFmt("JS-NEXUS7 boot error: {s}", .{std.mem.sliceTo(&err_buf, 0)});
        return .desktop;
    }

    js_runtime.bindJsNexus7Fb(fb.arm_addr, fb.width, fb.height, fb.virt_height, fb.pitch, pad_x, pad_y);
    setCore2AudioMode(2);
    demo_engine.initInPlace();
    setCore2AudioMode(1);
    stats.paused = false;
    stats.testcard_on = false;
    stats.wide_on = true;
    stats.hud_on = true;
    stats.stage_label = "JS-NEXUS7 (QuickJS ES2023 16:9)";
    log_mod.logFmt("Launched ES2023 JS Nexus 7 (Core 2 Real-Time Audio + 424x256 16:9 wide!)", .{});

    var fps_window_us: u64 = hw.nowUs();
    var fps_frames: u32 = 0;
    var last_tick_us: u64 = fps_window_us;
    var exit_taps: u8 = 0;
    var last_tap_us: u64 = 0;
    var both_btns_down = false;
    var lbl_buf: [96]u8 = @splat(0);
    var hud_buf: [96]u8 = undefined;

    while (true) {
        multikernel.beat(0);

        // Advance audio-locked syncWord on Core 2 (or fallback on Core 0 if HDMI audio inactive)
        const now_t = hw.nowUs();
        if (!audio_dev.active and (now_t -% last_tick_us) >= 20_000) {
            last_tick_us = now_t;
            demo_engine.mixAudio(&silent_audio_step_buf);
        }
        const sw: u32 = demo_engine.syncWord();

        if (stats.hud_on) {
            const htxt = std.fmt.bufPrint(&hud_buf, "JS-NEXUS7 ES2023 16:9 | {d}.{d} FPS | SW=${X:0>4} | 5xESC", .{
                stats.fps_x10 / 10, stats.fps_x10 % 10, sw,
            }) catch hud_buf[0..0];
            js_runtime.setJsHudText(htxt);
        } else {
            js_runtime.setJsHudText("");
        }

        const r0 = hw.nowUs();
        const stage_lbl = js_runtime.stepJsNexus7Frame(sw, &lbl_buf) orelse {
            setCore2AudioMode(0);
            log_mod.logFmt("QuickJS frame interrupted or failed, returning to desktop", .{});
            return .desktop;
        };
        const r1 = hw.nowUs();
        stats.ren_us = @intCast(r1 -% r0);
        stats.sync_word = @truncate(sw);
        stats.vbl +%= 1;
        if (stage_lbl.len > 0) stats.stage_label = stage_lbl;
        stats.fb_base_addr = fb.arm_addr;
        stats.fb_arm_addr = js_runtime.currentJsPageAddr();
        stats.fb_width = fb.width;
        stats.fb_height = fb.height;
        stats.fb_virt_height = fb.virt_height;
        stats.fb_pitch = fb.pitch;
        multikernel.publishFb(stats.fb_arm_addr, fb.width, fb.height, fb.pitch);

        // Poll USB HID (5x ESC or 5x L+R exits cleanly, H toggles HUD, 1..9/0/Q..I jump scenes!)
        const now_p = hw.nowUs();
        if (exit_taps > 0 and (now_p -% last_tap_us) > 2_500_000) exit_taps = 0;
        const hid = net_stack.eth.pollHid();
        if (hid.has_event) {
            const both_now = (hid.mouse_buttons & 3) == 3;
            if (both_now and !both_btns_down) {
                exit_taps += 1;
                last_tap_us = now_p;
                if (exit_taps >= 5) {
                    setCore2AudioMode(0);
                    return .desktop;
                }
            }
            both_btns_down = both_now;

            if (hid.key_pressed == 0x29) {
                exit_taps += 1;
                last_tap_us = now_p;
                if (exit_taps >= 5) {
                    setCore2AudioMode(0);
                    return .desktop;
                }
            } else if (hid.key_pressed != 0) {
                const jmp: u8 = switch (hid.key_pressed) {
                    0x0B => blk: {
                        stats.hud_on = !stats.hud_on;
                        break :blk 0;
                    },
                    0x1E => 1,
                    0x1F => 2,
                    0x20 => 3,
                    0x21 => 4,
                    0x22 => 5,
                    0x23 => 6,
                    0x24 => 7,
                    0x25 => 8,
                    0x26 => 9,
                    0x27 => 10,
                    0x14 => 11,
                    0x1A => 12,
                    0x08 => 13,
                    0x15 => 14,
                    0x17 => 15,
                    0x1C => 16,
                    0x18 => 17,
                    0x0C => 18,
                    else => 0,
                };
                if (jmp != 0) {
                    setCore2AudioMode(2);
                    jumpStageByNumber(&demo_engine, jmp);
                    setCore2AudioMode(1);
                }
            }
        }

        // Drain up to 8 network packets per JS frame so SSH & screenshots stay super responsive!
        var np: u32 = 0;
        while (np < 8) : (np += 1) {
            const act = net_stack.poll(stats);
            switch (act) {
                .none => break,
                .jump_stage => |st| {
                    setCore2AudioMode(2);
                    jumpStageByNumber(&demo_engine, st);
                    setCore2AudioMode(1);
                },
                .set_app => |m| switch (m) {
                    0 => {
                        setCore2AudioMode(0);
                        return .desktop;
                    },
                    1 => return .nexus7,
                    2 => {
                        setCore2AudioMode(0);
                        return .testcard;
                    },
                    4 => return .rex_demo,
                    else => {},
                },
                .set_testcard => |on| if (on) {
                    setCore2AudioMode(0);
                    return .testcard;
                },
                .reboot => doReboot(),
                .crash_core0 => panic("Core 0 Panic inside JS Nexus 7 (OS-3 Self-Heal!)", null, null),
                .exec_hotload => |sz| doHotload(sz),
                else => {},
            }
        }

        fps_frames += 1;
        const now_fps = hw.nowUs();
        const win_dt = now_fps -% fps_window_us;
        if (win_dt >= 1_000_000) {
            stats.fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now_fps;
        }
    }
}

/// Mode 5: REMOX-EBT Native Programming Language Demo (.rex compiled ON-DEVICE to ARMv7-A machine code!)
/// Compiles `nexus_wide.rex` in <0.5 ms and renders 60 FPS full 16:9 widescreen + Core 2 real-time MOD music!
var rex_fb_buf: [424 * 256]u32 align(64) = undefined;

noinline fn runRexDemoLoop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    if (!hw.IS_ARMV7) return .desktop;

    var src_buf: [8192]u8 = undefined;
    const n = remoxfs.readFile("nexus_wide.rex", &src_buf) orelse {
        log_mod.appendLine("REX: install nexus_wide.rex on REMOXFS");
        return .desktop;
    };
    const src = src_buf[0..n];
    const cr = rex_lang.compile(src);
    if (!cr.ok) {
        log_mod.logFmt("REX-EBT compile error: {s}", .{cr.errSlice()});
        return .desktop;
    }
    const render_fn = cr.entry.?;
    log_mod.logFmt("REX-EBT compiled nexus_wide.rex -> {d} ARMv7 insns ({d} B) in {d} us!", .{
        cr.insn_count, cr.insn_count * 4, cr.compile_us,
    });

    const REX_W: u32 = 424;
    const REX_H: u32 = 256;
    const JS_FB_W: u32 = 442;
    const JS_FB_H: u32 = 268;
    multikernel.publishFb(0, 0, 0, 0);
    vchiq.quiesceEncoder();
    const fb = mailbox.initFramebuffer(JS_FB_W, JS_FB_H, true);
    if (!fb.ok) return .desktop;
    const pitch_u32: usize = @as(usize, fb.pitch) / 4;
    const double_buf = (fb.virt_height >= fb.height * 2);
    var cur_page: u32 = 0;

    console_mod.fillRect(fb.backBuffer(0), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
    if (double_buf) {
        console_mod.fillRect(fb.backBuffer(1), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
    }
    const pad_x: u32 = @intCast(@min(@divTrunc(cal.left * @as(i32, JS_FB_W), @max(@as(i32, @intCast(cal.fb_w)), 1)), 18));
    const pad_y: u32 = @intCast(@min(@divTrunc(cal.top * @as(i32, JS_FB_H), @max(@as(i32, @intCast(cal.fb_h)), 1)), 12));

    if (!playerReady()) return .desktop;
    const sin_lut = n7_assets.findAsset("sin_lut.bin") orelse return .desktop;
    const sin_ptr: u32 = @truncate(@intFromPtr(sin_lut.ptr));
    const fb_ptr: u32 = @truncate(@intFromPtr(&rex_fb_buf[0]));

    setCore2AudioMode(2);
    demo_engine.initInPlace();
    setCore2AudioMode(1);

    stats.testcard_on = false;
    stats.wide_on = true;
    stats.hud_on = true;
    stats.stage_label = "REX-EBT (.rex -> ARMv7 Native 16:9)";

    var tick: u32 = 0;
    var fps_window_us: u64 = hw.nowUs();
    var fps_frames: u32 = 0;
    var exit_taps: u8 = 0;
    var last_tap_us: u64 = 0;
    var both_btns_down = false;
    var hud_buf: [96]u8 = undefined;

    while (true) {
        multikernel.beat(0);

        const r0 = hw.nowUs();
        // Execute our ON-DEVICE compiled native ARMv7-A machine code!
        _ = render_fn(fb_ptr, REX_W, REX_H, tick, sin_ptr);
        const r1 = hw.nowUs();
        stats.ren_us = @intCast(r1 -% r0);

        const draw_page: u32 = if (double_buf) (1 - cur_page) else 0;
        const page_addr = fb.arm_addr + @as(usize, draw_page) * @as(usize, fb.height) * @as(usize, fb.pitch);
        const dst: [*]u32 = @ptrFromInt(page_addr);
        var ry: usize = 0;
        while (ry < REX_H) : (ry += 1) {
            @memcpy(dst[(ry + pad_y) * pitch_u32 + pad_x ..][0..REX_W], rex_fb_buf[ry * REX_W ..][0..REX_W]);
        }

        if (stats.hud_on) {
            const htxt = std.fmt.bufPrint(&hud_buf, "REX-EBT ARMv7 | {d}.{d} FPS ({d}.{d}ms) | {d} insns ({d}us) | 5xESC", .{
                stats.fps_x10 / 10,  stats.fps_x10 % 10,
                stats.ren_us / 1000, (stats.ren_us % 1000) / 100,
                cr.insn_count,       cr.compile_us,
            }) catch hud_buf[0..0];
            const dst_vol: [*]volatile u32 = @ptrFromInt(page_addr);
            console_mod.fillRect(dst_vol, pitch_u32, fb.width, fb.height, pad_x + 4, pad_y + 4, @min(htxt.len * 6 + 10, REX_W - 8), 11, 0xFF00_0000);
            console_mod.drawStringProp(dst, pitch_u32, fb.width, fb.height, @intCast(pad_x + 8), @intCast(pad_y + 6), htxt, 0xFF6D_A37E, 1);
        }
        hw.dsb();
        _ = mailbox.waitVSync();
        if (double_buf) {
            cur_page = draw_page;
            _ = mailbox.setVirtualOffset(0, cur_page * fb.height);
        }
        syncFbStats(stats, fb, cur_page);
        tick +%= 1;

        const now_p = hw.nowUs();
        if (exit_taps > 0 and (now_p -% last_tap_us) > 2_500_000) exit_taps = 0;
        const hid = net_stack.eth.pollHid();
        if (hid.has_event) {
            const both_now = (hid.mouse_buttons & 3) == 3;
            if (both_now and !both_btns_down) {
                exit_taps += 1;
                last_tap_us = now_p;
                if (exit_taps >= 5) {
                    setCore2AudioMode(0);
                    return .desktop;
                }
            }
            both_btns_down = both_now;
            if (hid.key_pressed == 0x29) {
                exit_taps += 1;
                last_tap_us = now_p;
                if (exit_taps >= 5) {
                    setCore2AudioMode(0);
                    return .desktop;
                }
            } else if (hid.key_pressed == 0x0B) {
                stats.hud_on = !stats.hud_on;
            }
        }

        const act = net_stack.poll(stats);
        if (net_stack.upload.active) {
            var last_ov_us: u64 = 0;
            while (net_stack.upload.active) {
                multikernel.beat(0);
                const uact = net_stack.poll(stats);
                if (uact == .exec_hotload) {
                    drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                    doHotload(uact.exec_hotload);
                }
                const now_ov = hw.nowUs();
                if (last_ov_us == 0 or (now_ov -% last_ov_us) >= 160_000) {
                    last_ov_us = now_ov;
                    drawUploadOverlay(desk.fb, &desk.page, &net_stack.upload);
                }
            }
            desk.dirty = true;
            continue;
        }
        switch (act) {
            .none => {},
            .set_app => |m| switch (m) {
                0 => {
                    setCore2AudioMode(0);
                    return .desktop;
                },
                1 => return .nexus7,
                2 => {
                    setCore2AudioMode(0);
                    return .testcard;
                },
                3 => return .js_nexus7,
                5 => return .v3d_demo,
                else => {},
            },
            .reboot => doReboot(),
            .exec_hotload => |sz| doHotload(sz),
            else => {},
        }

        fps_frames += 1;
        const now_fps = hw.nowUs();
        const win_dt = now_fps -% fps_window_us;
        if (win_dt >= 1_000_000) {
            stats.fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now_fps;
        }
    }
}

const uhd = @import("uhd.zig");
const uhd_display = @import("uhd_display.zig");

// A still needs only one complete UHD render. Reuse its quadrant scratch
// for an independent, box-filtered HD preview for HLS and fallback HDMI.
fn makeUhdPreview() void {
    const src: [*]const u32 = @ptrFromInt(uhd.base);
    const dst: [*]u32 = @ptrFromInt(uhd.tile);
    for (0..uhd.half_h) |y| {
        if (y % 64 == 0) multikernel.beat(0);
        for (0..uhd.half_w) |x| {
            const i = 2 * y * uhd.width + 2 * x;
            const a = @Vector(4, u32){ src[i], src[i + 1], src[i + uhd.width], src[i + uhd.width + 1] };
            const rb = @reduce(.Add, a & @as(@Vector(4, u32), @splat(0xff00ff)));
            const g = @reduce(.Add, a & @as(@Vector(4, u32), @splat(0xff00)));
            dst[y * uhd.half_w + x] = 0xff000000 | ((rb >> 2) & 0xff00ff) | ((g >> 2) & 0xff00);
        }
    }
    hw.dsb();
}

fn showUhdPreview() bool {
    const fb = mailbox.initFramebuffer(uhd.half_w, uhd.half_h, false);
    if (!fb.ok or fb.width != uhd.half_w or fb.height != uhd.half_h or fb.pitch != uhd.half_w * 4 or fb.size < uhd.tile_bytes) return false;
    const dst: [*]u32 = @ptrFromInt(fb.arm_addr);
    uhd_display.preview_fb = fb.arm_addr;
    const preview: [*]const u32 = @ptrFromInt(uhd.tile);
    uhd.copy(dst[0 .. uhd.tile_bytes / 4], preview[0 .. uhd.tile_bytes / 4]);
    hw.dsb();
    return true;
}

var restore_timing: ?uhd.Timing = null;
var showing_plane = false;
fn restoreDisplay() void {
    restoreOutput(false);
}

fn restoreOutput(comptime cold: bool) void {
    const original = restore_timing orelse return;
    if (!cold) {
        setCore2AudioMode(2);
        audio_dev.stop();
    }
    if (showing_plane) _ = mailbox.uhdPlane(false);
    showing_plane = false;
    if (!mailbox.applyTiming(original)) {
        log_mod.appendLine("UHD: retrying HDMI0 recovery with CEA 16");
        _ = mailbox.applyTiming(uhd.hd);
    }
    if (!hdmi_audio.restoreHsm()) log_mod.appendLine("HDMI: HSM divider restore failed");
    restore_timing = null;
    if (!cold) {
        _ = audio_dev.init(g_clk_pixel);
        setCore2AudioMode(0);
    }
}

fn nextFrameEdge() ?u64 {
    const before = mailbox.currentHvsFrame() orelse return null;
    const start = hw.nowUs();
    while (mailbox.currentHvsFrame() == before) {
        if (hw.nowUs() -% start > 150_000) return null;
    }
    return hw.nowUs();
}

fn presentUhd(timing: uhd.Timing, comptime cold: bool) bool {
    if (mailbox.freesync_enabled or !mailbox.matchesTiming(uhd.hd)) return false;
    const original = mailbox.readTiming() orelse uhd.hd;
    if (!mailbox.matchesTiming(original) or (!cold and !quiesceMixer())) return false;
    restore_timing = original;
    if (!cold) audio_dev.stop();
    hdmi_audio.saveHsm();
    if (!mailbox.applyTiming(timing)) {
        log_mod.appendLine("UHD: PixelValve rejected timing");
        return false;
    }
    if (!cold) multikernel.beat(0);
    const adjusted = hdmi_audio.prepareHsm(timing.khz);
    log_mod.logFmt("HDMI: HSM={d} pixel={d} adjusted={d} ctl=0x{X}", .{ hdmi_audio.HdmiAudio.computeHsmClockHz(), hdmi_audio.HdmiAudio.computePixelClockHz(0), @intFromBool(adjusted), hw.read32(hw.CM_BASE + 0x088) });
    if (!adjusted) return false;
    showing_plane = true;
    _ = mailbox.uhdPlane(true);
    hw.delayMs(240);
    const ctrl = mailbox.scanoutSize();
    if (!mailbox.matchesTiming(timing) or ctrl[0] != uhd.width or ctrl[1] != uhd.height or !mailbox.uhdPrimary()) {
        log_mod.logFmt("UHD: plane verification failed HVS1 {d}x{d}", .{ ctrl[0], ctrl[1] });
        return false;
    }
    const start = nextFrameEdge() orelse return false;
    const end = nextFrameEdge() orelse return false;
    const period = end -% start;
    const expected = @as(u64, timing.ht) * timing.vt * 1000 / timing.khz;
    log_mod.logFmt("UHD: native plane, frame {d} us (target {d})", .{ period, expected });
    if (period < expected * 98 / 100 or period > expected * 102 / 100) return false;
    if (!cold) {
        _ = audio_dev.init(timing.khz * 1000);
        setCore2AudioMode(0);
    }
    return true;
}

var lease_base: usize = 0;
fn releaseUhdFrame() void {
    uhd.close();
    const start = hw.nowUs();
    while (lease_base != 0 and sched.sandboxBusy(lease_base) and hw.nowUs() -% start < 250_000) hw.delayUs(500);
    lease_base = 0;
}

fn requestUhdFrame() ?uhd.Frame {
    const disk = app_loader.stageSlice(app_loader.MAX_APP_SIZE);
    const size = remoxfs.readFile(uhd.path, disk) orelse {
        log_mod.appendLine("UHD: failed to load disk program");
        return null;
    };
    const slot = app_loader.installFromBytes(disk[0..size]) orelse return null;
    lease_base = app_loader.apps[slot].base_addr;
    const pid = app_loader.launchBound(slot, uhd.argument, uhd.expect);
    if (pid == 0) return null;
    const frame = awaitUhdFrame(pid) orelse return null;
    if (frame.strip) |plan| {
        log_mod.logFmt("UHD: PID {d} supplied {d} rows, pitch={d} period={d} step={d}", .{ pid, uhd.height, plan.pitch, plan.period, plan.step });
    } else {
        log_mod.logFmt("UHD: PID {d} submitted {d} vertices, {d} Hz {d} kHz", .{ pid, frame.vertices.len, frame.mode.hz, frame.mode.khz });
    }
    return frame;
}

fn awaitUhdFrame(pid: u32) ?uhd.Frame {
    const start = hw.nowUs();
    while (!uhd.received()) {
        multikernel.beat(0);
        if (hw.nowUs() -% start > 5_000_000 and uhd.cancel(pid)) {
            log_mod.logFmt("UHD: PID {d} submission timeout", .{pid});
            return null;
        }
        hw.delayUs(100);
    }
    return uhd.take();
}

fn turnPage(index: u16, stats: *net_mod.LiveStats) bool {
    const start = hw.nowUs();
    const primary = stats.fb_arm_addr == uhd.back;
    const pid = uhd.requestPage(index, primary) orelse return false;
    const frame = awaitUhdFrame(pid) orelse return false;
    if (frame.strip == null or frame.strip.?.period != 0) return false;
    const flip = hw.nowUs();
    if (!mailbox.flipUhd(!primary)) return false;
    stats.ren_us = @intCast(flip -% start);
    stats.blt_us = @intCast(hw.nowUs() -% flip);
    stats.fb_arm_addr = if (primary) uhd.base else uhd.back;
    stats.fb_base_addr = stats.fb_arm_addr;
    stats.page_flips +%= 1;
    return true;
}

noinline fn runUhd(cal: *testcard.CalibRect, stats: *net_mod.LiveStats, mode: OsMode) OsMode {
    if (!hw.IS_ARMV7) return .desktop;
    const arm = mailbox.queryPairU32(0x00010005);
    if (arm[0] != 0 or arm[1] < uhd.end_mb << 20) return .desktop;
    multikernel.publishFb(0, 0, 0, 0);
    vchiq.quiesceEncoder();
    const started = hw.nowUs();
    defer releaseUhdFrame();
    const scene = requestUhdFrame() orelse return .desktop;
    const raster = scene.strip != null;
    const paged = raster and scene.strip.?.period == 0;
    const pan = raster and !paged;
    if (raster and (mode != .still_uhd or arm[1] < uhd.back + scene.strip.?.pitch * uhd.height)) return .desktop;
    if (!raster and !v3d.info.available and !v3d.init()) return .desktop;
    const live = !raster and mode == .still_uhd and uhd.argument & uhd.live_flag != 0;
    var page_index: u16 = 0;
    var x: u32 = 0;
    var angle: f32 = 0.43;
    var second = false;
    if (live) {
        if (arm[1] < uhd.live_required or (scene.mode.hz != 30 and scene.mode.hz != 31) or !v3d.acquireScene()) return .desktop;
        @atomicStore(u32, &vchiq.v3d_running, 1, .release);
        v3d.resetAsyncPipeline();
        sched.core1_geom_pump = &v3d.core1GeomPump;
    }
    defer if (live) {
        @atomicStore(u32, &vchiq.v3d_running, 0, .release);
    };
    if (raster or live) {
        const blank: [*]u32 = @ptrFromInt(uhd.canvas);
        @memset(blank[0 .. uhd.page_bytes / 4], 0xff000000);
        const pages = [_]usize{ uhd.base, uhd.back };
        for (pages[0..if (live) @as(usize, 2) else 1]) |addr| {
            const dst: [*]u32 = @ptrFromInt(addr);
            uhd.copy(dst[0 .. uhd.page_bytes / 4], blank[0 .. uhd.page_bytes / 4]);
            multikernel.beat(0);
        }
        hw.dsb();
        stats.ren_us = @intCast(hw.nowUs() -% started);
        if (live and !v3d.renderHardware3DFrame(hw.toBusUncached(uhd.base + uhd.live_offset), uhd.live_size, uhd.live_size, angle)) {
            log_mod.appendLine("UHD: initial live render failed");
            return .desktop;
        }
    } else {
        if (!v3d.renderUhdStill(scene.vertices)) {
            log_mod.logFmt("UHD: render failed triangles={d} timeouts={d}", .{ v3d.info.last_tris, v3d.info.timeouts });
            return .desktop;
        }
        stats.ren_us = @intCast(hw.nowUs() -% started);
        multikernel.beat(0);
        makeUhdPreview();
        multikernel.beat(0);
        stats.blt_us = @intCast(hw.nowUs() -% started - stats.ren_us);
        log_mod.logFmt("UHD: 3840x2160 still {d} tris in {d} us, preview {d} us", .{ v3d.info.last_tris, stats.ren_us, stats.blt_us });
    }
    stats.fps_x10 = 0;
    stats.hud_on = !raster;
    stats.paused = false;
    stats.vbl = 0;
    stats.page_flips = 0;
    defer {
        stats.paused = false;
        stats.hud_on = false;
        stats.page_flips = 0;
        stats.vbl = 0;
    }
    stats.testcard_on = false;
    stats.fb_base_addr = uhd.base;
    stats.fb_arm_addr = uhd.base;
    stats.fb_width = uhd.width;
    stats.fb_height = uhd.height;
    stats.fb_virt_height = uhd.height;
    stats.fb_pitch = uhd.pitch;
    defer restoreDisplay();
    var direct = mode != .still_preview and presentUhd(scene.mode, false);
    if (!direct) {
        if (live or raster) return .desktop;
        restoreDisplay();
        if (!showUhdPreview()) return .desktop;
    }
    if (scene.strip) |plan| {
        const shown = if (paged) mailbox.flipUhd(true) else mailbox.panUhd(plan, x);
        if (!shown) {
            log_mod.appendLine("UHD: HVS did not accept the strip pitch");
            return .desktop;
        }
        stats.fb_arm_addr = uhd.back;
        stats.fb_base_addr = uhd.back;
        stats.fb_pitch = plan.pitch;
        stats.paused = paged or uhd.argument != 0;
    }
    selectCalibration(cal, direct, stats);
    uhd.active = true;
    defer uhd.active = false;
    const preview_label = "3840x2160 still / HDMI 1080p preview";
    stats.stage_label = if (paged) "3840x2160 paged raster / HVS" else if (pan) "3840x2160 scrolling raster / HVS" else if (live) "3840x2160 live / VC4 double buffer" else if (direct) "3840x2160 still / HDMI native" else preview_label;
    log_mod.appendLine(stats.stage_label);
    stats.hdmi_status = @tagName(audio_dev.diag.status);
    if (!live and !raster) multikernel.publishFb(uhd.tile, uhd.half_w, uhd.half_h, uhd.half_w * 4);
    var meter = uhd_display.Meter.init(audio_dev.diag.pixel_hz);
    meter.overlay = !raster;
    const start = hw.nowUs();
    while (true) {
        multikernel.beat(0);
        if ((live or pan) and !stats.paused and !net_stack.upload.active) {
            if (scene.strip) |plan| {
                const flip_start = hw.nowUs();
                x = plan.next(x);
                if (!mailbox.panUhd(plan, x)) {
                    log_mod.appendLine("UHD: HVS pan not confirmed");
                    return .desktop;
                }
                stats.fb_arm_addr = uhd.back + 4 * x;
                stats.blt_us = @intCast(hw.nowUs() -% flip_start);
            } else {
                const page: usize = if (second) uhd.base else uhd.back;
                angle += 0.025;
                if (!v3d.renderHardware3DFrame(hw.toBusUncached(page + uhd.live_offset), uhd.live_size, uhd.live_size, angle)) {
                    log_mod.appendLine("UHD: live render stalled, returning to desktop");
                    return .desktop;
                }
                stats.ren_us = v3d.info.last_bin_us + v3d.info.last_ren_us;
                const flip_start = hw.nowUs();
                meter.updateBackPanel(!second);
                if (!mailbox.flipUhd(!second)) {
                    log_mod.appendLine("UHD: page flip unconfirmed, returning to desktop");
                    return .desktop;
                }
                second = !second;
                stats.blt_us = @intCast(hw.nowUs() -% flip_start);
                stats.fb_arm_addr = page;
                stats.fb_base_addr = page;
            }
            meter.tick(false, false, true);
            stats.fps_x10 = (meter.fps_mhz + 50) / 100;
            stats.vbl = meter.scans;
            stats.page_flips = meter.presented;
        } else if (!live and !raster) meter.tick(!direct, direct and mode == .still_test, false);
        if (direct and mode == .still_test and hw.nowUs() -% start >= 60_000_000) {
            restoreDisplay();
            if (!showUhdPreview()) return .desktop;
            direct = false;
            selectCalibration(cal, false, stats);
            meter = uhd_display.Meter.init(audio_dev.diag.pixel_hz);
            stats.stage_label = preview_label;
            log_mod.appendLine("UHD: timed test ended, restored 1080p preview");
        }
        const hid = net_stack.eth.pollHid();
        if (hid.has_event and hid.key_pressed == 0x29) return .desktop;
        var target = if (paged and hid.has_event) uhd.pageInput(page_index, hid.key_pressed, hid.key_repeat, hid.mouse_click_left, hid.mouse_click_right) else null;
        if (hid.has_event and !hid.key_repeat and (pan or live)) {
            if (hid.key_pressed == 0x2c) { // Space
                stats.paused = !stats.paused;
                stats.fps_x10 = 0;
                if (!stats.paused) meter.resumeMeter();
            } else if (pan and hid.key_pressed == 0x4a) { // Home
                x = 0;
                if (!mailbox.panUhd(scene.strip.?, x)) return .desktop;
                stats.fb_arm_addr = uhd.back;
                stats.paused = true;
                stats.fps_x10 = 0;
            }
        }
        switch (net_stack.poll(stats)) {
            .jump_stage => |stage| if (paged and stage > 0) {
                target = stage - 1;
            },
            .set_config => |config| if ((live or pan) and config.paused != 0xff and stats.paused != (config.paused != 0)) {
                stats.paused = config.paused != 0;
                stats.fps_x10 = 0;
                if (!stats.paused) meter.resumeMeter();
            },
            .set_app => |m| return switch (m) {
                1 => .nexus7,
                2 => .testcard,
                3 => .js_nexus7,
                4 => .rex_demo,
                5 => .v3d_demo,
                0, 11 => blk: {
                    force_hd = m == 11;
                    break :blk .desktop;
                },
                8 => .still_uhd,
                9 => .still_preview,
                10 => .still_test,
                else => .desktop,
            },
            .reboot => doReboot(),
            .exec_hotload => |sz| {
                restoreDisplay();
                doHotload(sz);
            },
            else => {},
        }
        if (target) |index| {
            if (index != page_index and !turnPage(index, stats)) {
                log_mod.appendLine("UHD: page submission or flip failed");
                return .desktop;
            }
            page_index = index;
        }
        hw.delayUs(50);
    }
}

/// Mode 6: Bare-Metal VideoCore IV 12-QPU Hardware 3D Engine (1920x1080 @ 60 FPS, zero OpenGL!)
noinline fn runV3dDemoLoop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    const corridor = @atomicLoad(u32, &v3d.corridor_mode, .acquire) != 0;
    defer @atomicStore(u32, &v3d.corridor_mode, 0, .release);
    if (!v3d.acquireScene()) return .desktop;
    if (!v3d.info.available and !v3d.init()) {
        log_mod.logFmt("V3D 3D unavailable on this board (IDENT0=0x{X:0>8})", .{v3d.info.ident0});
        return .desktop;
    }

    @atomicStore(u32, &vchiq.v3d_running, 1, .release);
    defer @atomicStore(u32, &vchiq.v3d_running, 0, .release);
    // Reuse Desktop's already-allocated 1920x1080 double-buffered FB when present (saves 16.6 MB VC4 RAM & zero flicker!)
    var fb: mailbox.Framebuffer = undefined;
    if (desk.fb.ok and desk.fb.width == 1920 and desk.fb.height == 1080 and desk.double_buf) {
        fb = desk.fb;
    } else {
        multikernel.publishFb(0, 0, 0, 0);
        vchiq.quiesceEncoder();
        fb = mailbox.initFramebufferPages(1920, 1080, 2);
        if (!fb.ok) return .desktop;
    }
    syncFbStats(stats, fb, 0);
    const pitch_u32: usize = @as(usize, fb.pitch) / 4;
    const double_buf = (fb.virt_height >= fb.height * 2);
    var cur_page: u32 = 0;

    // The package renderer has no dependency on the demo or its audio.
    if (hw.IS_ARMV7 and !corridor and playerReady()) {
        setCore2AudioMode(2);
        demo_engine.initInPlace();
        setCore2AudioMode(1);
    } else {
        setCore2AudioMode(0);
    }
    v3d.resetAsyncPipeline();
    sched.core1_geom_pump = &v3d.core1GeomPump;

    stats.testcard_on = false;
    stats.wide_on = true;
    stats.hud_on = !corridor;
    stats.stage_label = if (corridor) "BFG Underground / VC4 Gouraud" else "V3D 12-QPU + Core 1 3D + Core 2 Audio + Core 3 Stream (1080p60)";
    log_mod.logFmt("Launched Split-Core V3D 12-QPU 3D (Core0=Submit/HUD Core1=3D-Geom Core2=Audio Core3=Stream V3D=12-QPU!)", .{});

    var angle: f32 = 0.0;
    var fps_window_us: u64 = hw.nowUs();
    var fps_frames: u32 = 0;
    var exit_taps: u8 = 0;
    var last_tap_us: u64 = 0;
    var both_btns_down = false;
    var consec_fails: u32 = 0;
    var hud_buf: [140]u8 = undefined;
    var title_buf: [32]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "REMOX 3D  /  {d} ARM", .{smp.online_core_count}) catch "REMOX 3D";
    var gpu_buf: [24]u8 = undefined;
    const gpu_label = std.fmt.bufPrint(&gpu_buf, "V3D {d} QPU", .{v3d.info.total_qpus}) catch "V3D";

    while (true) {
        multikernel.beat(0);

        const draw_page: u32 = if (double_buf) (1 - cur_page) else 0;
        const page_bus: u32 = fb.bus_addr + draw_page * fb.height * fb.pitch;
        const page_arm: usize = fb.arm_addr + @as(usize, draw_page) * @as(usize, fb.height) * @as(usize, fb.pitch);

        const ok = v3d.renderHardware3DFrame(page_bus, fb.width, fb.height, angle);
        stats.ren_us = v3d.info.last_bin_us + v3d.info.last_ren_us;
        if (ok) {
            consec_fails = 0;
        } else {
            consec_fails += 1;
            if (consec_fails == 3) {
                log_mod.logFmt("V3D GPU stall (CT1CS=0x{X:0>8} CT1={d}/{d} ERR=0x{X:0>8}) -> auto power-cycling QPU silicon!", .{
                    v3d.info.last_ct1cs, v3d.info.last_ct1_off, v3d.info.last_ct1_len, v3d.info.last_errstat,
                });
                _ = v3d.hardReset();
            } else if (consec_fails >= 6) {
                log_mod.logFmt("V3D GPU unrecoverable fault (CT1CS=0x{X:0>8} CT1={d}/{d}) -> safely returning to Desktop!", .{
                    v3d.info.last_ct1cs, v3d.info.last_ct1_off, v3d.info.last_ct1_len,
                });
                setCore2AudioMode(0);
                return .desktop;
            }
        }

        if (stats.hud_on) {
            // Fixed-column, zero-jitter aviation instrument HUD: static 1px | dividers + non-proportional tabular digits!
            const dst: [*]u32 = @ptrFromInt(page_arm);
            const vdst: [*]volatile u32 = @ptrFromInt(page_arm);
            const x0: i32 = cal.left + 20;
            const y0: i32 = cal.top + 20;
            const ink: u32 = if (ok) 0xFFEB_EBEB else 0xFFE0_4828;
            const muted: u32 = 0xFF7A_7A7A;
            const div_col: u32 = 0xFF4A_4A4A;

            // Static 1px column dividers (NEVER move by even 1 pixel!)
            const divs = [_]i32{ 268, 496, 738, 1006, 1184, 1468 };
            for (divs) |dx| {
                console_mod.fillRect(vdst, pitch_u32, fb.width, fb.height, @intCast(x0 + dx), @intCast(y0 - 2), 1, 22, div_col);
            }

            // Col 0: Title
            console_mod.fillRect(vdst, pitch_u32, fb.width, fb.height, @intCast(x0), @intCast(y0 + 5), 8, 8, 0xFFE0_4828);
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 18, y0, title, ink, 16.0, 1.5);

            // Col 1: FPS (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 284, y0, "1080p", muted, 15.0, 1.4);
            const fps_s = std.fmt.bufPrint(&hud_buf, "{d:>2}.{d} FPS", .{ stats.fps_x10 / 10, stats.fps_x10 % 10 }) catch hud_buf[0..0];
            vector.drawTextMono(dst, pitch_u32, fb.width, fb.height, x0 + 364, y0, fps_s, ink, 16.0, 1.5);

            // Col 2: Core 1 Geometry time (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 512, y0, "C1-GEOM", muted, 15.0, 1.4);
            const c1_s = std.fmt.bufPrint(&hud_buf, "{d:>4}us", .{v3d.info.last_c1_geom_us}) catch hud_buf[0..0];
            vector.drawTextMono(dst, pitch_u32, fb.width, fb.height, x0 + 622, y0, c1_s, ink, 16.0, 1.5);

            // Col 3: VideoCore IV 12-QPU GPU time (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 754, y0, gpu_label, muted, 15.0, 1.4);
            const gpu_s = std.fmt.bufPrint(&hud_buf, "{d:>2}.{d}ms", .{ stats.ren_us / 1000, (stats.ren_us % 1000) / 100 }) catch hud_buf[0..0];
            vector.drawTextMono(dst, pitch_u32, fb.width, fb.height, x0 + 894, y0, gpu_s, ink, 16.0, 1.5);

            // Col 4: Triangle count (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 1022, y0, "TRIS", muted, 15.0, 1.4);
            const tri_s = std.fmt.bufPrint(&hud_buf, "{d:>4}", .{v3d.info.last_tris}) catch hud_buf[0..0];
            vector.drawTextMono(dst, pitch_u32, fb.width, fb.height, x0 + 1094, y0, tri_s, ink, 16.0, 1.5);

            // Col 5 & Col 6: Subsystems + Exit hint
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 1200, y0, "C2=AUDIO  C3=STREAM", muted, 15.0, 1.4);
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 1484, y0, "5xESC", muted, 15.0, 1.4);
        }
        hw.dsb();
        if (double_buf) {
            cur_page = draw_page;
            _ = mailbox.setVirtualOffset(0, cur_page * fb.height);
        }
        // Safe synchronous V3D-idle polite DMA Ch 4 snapshot -> 100% tear-free + ZERO V3D L2 contention!
        vchiq.v3dServiceSnapshotIfRequested(page_arm, fb.height * fb.pitch);
        // Wait for HVS VBlank WHILE servicing Ethernet/UDP packets at full line speed (~0.4ms RTT -> 20-30 FPS live stream!)
        if (mailbox.currentHvsFrame()) |start_f| {
            const vt0 = hw.nowUs();
            while ((hw.nowUs() -% vt0) < 35_000) {
                if (mailbox.currentHvsFrame()) |cf| {
                    if (cf != start_f) {
                        mailbox.vsync_hw_count +%= 1;
                        break;
                    }
                } else break;
                const vact = net_stack.poll(stats);
                if (net_stack.upload.active) {
                    var last_ov_us: u64 = 0;
                    while (net_stack.upload.active) {
                        multikernel.beat(0);
                        const uact = net_stack.poll(stats);
                        if (uact == .exec_hotload) {
                            drawUploadOverlay(fb, &cur_page, &net_stack.upload);
                            doHotload(uact.exec_hotload);
                        }
                        const now_ov = hw.nowUs();
                        if (last_ov_us == 0 or (now_ov -% last_ov_us) >= 160_000) {
                            last_ov_us = now_ov;
                            drawUploadOverlay(fb, &cur_page, &net_stack.upload);
                        }
                    }
                    break;
                }
                switch (vact) {
                    .none => {},
                    .set_app => |m| switch (m) {
                        0 => {
                            setCore2AudioMode(0);
                            return .desktop;
                        },
                        1 => return .nexus7,
                        2 => {
                            setCore2AudioMode(0);
                            return .testcard;
                        },
                        3 => return .js_nexus7,
                        4 => return .rex_demo,
                        6, 7 => if (corridor) @atomicStore(u32, &v3d.corridor_mode, m, .release),
                        else => {},
                    },
                    .reboot => doReboot(),
                    .exec_hotload => |sz| doHotload(sz),
                    else => {},
                }
            }
        } else {
            _ = mailbox.waitVSync();
        }
        syncFbStats(stats, fb, cur_page);
        angle += 0.025;

        const now_p = hw.nowUs();
        if (exit_taps > 0 and (now_p -% last_tap_us) > 2_500_000) exit_taps = 0;
        const hid = net_stack.eth.pollHid();
        if (hid.has_event) {
            const both_now = (hid.mouse_buttons & 3) == 3;
            if (both_now and !both_btns_down) {
                exit_taps += 1;
                last_tap_us = now_p;
                if (exit_taps >= 5) {
                    setCore2AudioMode(0);
                    return .desktop;
                }
            }
            both_btns_down = both_now;
            if (hid.key_pressed == 0x29) {
                exit_taps += 1;
                last_tap_us = now_p;
                if (exit_taps >= 5) {
                    setCore2AudioMode(0);
                    return .desktop;
                }
            } else if (hid.key_pressed == 0x0B) {
                stats.hud_on = !stats.hud_on;
            }
        }

        // Drain up to 8 network packets per frame so SSH & Core 3 live stream stay ultra-fast!
        var np: u32 = 0;
        while (np < 8) : (np += 1) {
            const act = net_stack.poll(stats);
            if (net_stack.upload.active) {
                while (net_stack.upload.active) {
                    multikernel.beat(0);
                    const uact = net_stack.poll(stats);
                    if (uact == .exec_hotload) doHotload(uact.exec_hotload);
                }
                break;
            }
            switch (act) {
                .none => break,
                .set_app => |m| switch (m) {
                    0 => {
                        setCore2AudioMode(0);
                        return .desktop;
                    },
                    1 => return .nexus7,
                    2 => {
                        setCore2AudioMode(0);
                        return .testcard;
                    },
                    3 => return .js_nexus7,
                    4 => return .rex_demo,
                    6, 7 => if (corridor) @atomicStore(u32, &v3d.corridor_mode, m, .release),
                    else => {},
                },
                .reboot => doReboot(),
                .exec_hotload => |sz| doHotload(sz),
                else => {},
            }
        }

        fps_frames += 1;
        const now_fps = hw.nowUs();
        const win_dt = now_fps -% fps_window_us;
        if (win_dt >= 1_000_000) {
            stats.fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now_fps;
        }
    }
}

export fn kernelMain(r0: u32, r1: u32, r2: u32, boot_cpsr: u32) callconv(.c) noreturn {
    _ = r0;
    _ = r1;
    _ = r2;
    hw.uartInit();
    hw.uartPuts("\n=== REMOX v1.0 (SMP + POSIX + RAPP) ===\n");

    // CRITICAL: Keep all pre-MMU code strictly 32-bit aligned (no std.fmt / memcpy before MMU is on!)
    mailbox.boostTurboClocks();

    const midr = hw.readMidr();
    const board = mailbox.queryBoardInfo();
    const boot_w: u32 = if (hw.IS_ARMV7) 1920 else FB_W;
    const boot_h: u32 = if (hw.IS_ARMV7) 1080 else FB_H;
    var boot_fb = mailbox.initFramebuffer(boot_w, boot_h, false);
    const vc_base: usize = if (board.vc_mem_size > 0) board.vc_mem_base else boot_fb.arm_addr;
    const vc_size: usize = if (board.vc_mem_size > 0) board.vc_mem_size else boot_fb.size;
    _ = mmu.enable(vc_base, vc_size);

    // MMU + L1/L2 caches are now active — full Normal memory semantics (unaligned/NEON safe!)
    if (hw.IS_ARMV7) services.arm_limit = if (board.arm_mem_base == 0) board.arm_mem_size else 0;
    const hyp_ok = hyp_el2.initFromBootCpsr(boot_cpsr);
    if (hw.IS_ARMV7 and hyp_ok) {
        const reinc_fn = @extern(*const fn () callconv(.c) noreturn, .{ .name = "remox_core0_reincarnate" });
        _ = hyp_el2.latchResurrectEntry(@intFromPtr(reinc_fn));
        var boot_attest: @import("foundation_abi.zig").AttestReq align(64) = .{
            .nonce = .{ 0x5245_4D4F, 0x585F_464E, boot_cpsr, 0x0000_0002, 0xA5A5_5A5A, 0x1337_C0DE, 0xDEAD_BEEF, 0xCAFE_BABE },
        };
        _ = hyp_el2.callHvcVaultAttest(&boot_attest);
    }
    const hls_resumed = hls.initFromHandoff();
    log_mod.logFmt("=== REMOX v3.1 - THE FOUNDATION (EL2 HYP={s}, HLS_CONT={s} seq={d}) ===", .{
        if (hyp_ok) "ACTIVE" else "SVC-ONLY",
        if (hls_resumed) "RESUMED" else "FRESH",
        @atomicLoad(u32, &hls.published_seq, .acquire),
    });

    const board_name = mailbox.decodeBoardName(board.board_rev);
    const cpu_name = hw.decodeCpuPart(midr);
    const arm_mhz = board.clk_arm / 1_000_000;

    // Firmware starts in the recovery mode. Only switch a Pi 2 with
    // enough ARM RAM and an EDID advertising VIC 95 (3840x2160p30).
    desktop_uhd = hw.IS_ARMV7 and (board.board_rev >> 4) & 0xff == 4 and
        board.arm_mem_base == 0 and board.arm_mem_size >= uhd.required and
        mailbox.edidModes() & 4 != 0 and mailbox.matchesTiming(uhd.hd);
    if (hw.IS_ARMV7 and desktop_uhd) {
        const blank: [*]u32 = @ptrFromInt(uhd.canvas);
        @memset(blank[0 .. uhd.page_bytes / 4], 0xff000000);
        const dst: [*]u32 = @ptrFromInt(uhd.base);
        uhd.copy(dst[0 .. uhd.page_bytes / 4], blank[0 .. uhd.page_bytes / 4]);
        hw.dsb();
        if (presentUhd(uhd.desktop, true)) {
            boot_fb = mailbox.nativeFramebuffer();
        } else {
            restoreOutput(true);
            desktop_uhd = false;
        }
    }

    // The first native console fills the raster even without a mounted disk.
    const nat_w: u32 = if (desktop_uhd) uhd.width else if (board.disp_w >= 1280) board.disp_w else 1920;
    const nat_h: u32 = if (desktop_uhd) uhd.height else if (board.disp_h >= 720) board.disp_h else 1080;
    var cal = if (desktop_uhd) profiles.startup_uhd else display_profiles.hd.resized(nat_w, nat_h);
    var con = console_mod.Console.initCalibrated(
        boot_fb,
        @intCast(@divTrunc(cal.left * @as(i32, @intCast(boot_fb.width)), @as(i32, @intCast(nat_w)))),
        @intCast(@divTrunc(cal.right * @as(i32, @intCast(boot_fb.width)), @as(i32, @intCast(nat_w)))),
        @intCast(@divTrunc(cal.top * @as(i32, @intCast(boot_fb.height)), @as(i32, @intCast(nat_h)))),
        @intCast(@divTrunc(cal.bottom * @as(i32, @intCast(boot_fb.height)), @as(i32, @intCast(nat_h)))),
    );
    con.drawHeaderBar(if (desktop_uhd) "REMOX v3.2   /   THE FOUNDATION + MATRIX   /   4K   3840x2160   30 HZ" else "REMOX v3.2  //  THE FOUNDATION (EL2 HYP + STAGE-2 VTTBR) + MATRIX");
    log_mod.logFmt("Startup console: {d}x{d} pitch={d}", .{ boot_fb.width, boot_fb.height, boot_fb.pitch });
    con.printLine(0xFFFF_FFFF, 1, "Hardware : {s} | {s} @ {d}MHz (CPSR=0x{X:0>8})", .{ board_name, cpu_name, arm_mhz, boot_cpsr });
    con.printLine(
        if (hyp_ok) 0xFF6D_A37E else 0xFFFF_9080,
        1,
        "EL2 HYP  : {s} | HVBAR=0x{X:0>8} | HCR=0x{X:0>8} (FMO={d})",
        .{
            if (hyp_ok) "ACTIVE (REAL ARMv7 HYP 0x1A + HVC + CNTHP FIQ)" else "INACTIVE (booted in SVC 0x13)",
            hyp_el2.hyp_state.hvbar,
            hyp_el2.hyp_state.hcr,
            (hyp_el2.hyp_state.hcr >> 3) & 1,
        },
    );
    con.printLine(0xFF80_F4FF, 1, "Calib    : L={d} R={d} T={d} B={d} -> {d}x{d} OLED safe frame", .{
        cal.left, cal.right, cal.top, cal.bottom, cal.activeW(), cal.activeH(),
    });

    // Wake up Cores 1, 2, 3 + install ARMv7 Exception Vectors + 4-Core Barrelfish Multikernel!
    multikernel.init();
    sched.init();
    smp.initTimerFreq();
    smp.installVectors();
    // Arm ARMv7 LPAE Stage-2 Hardware Memory Wall (`VTTBR` + `HCR.VM=1`) on Core 0 BEFORE waking Cores 1..3!
    const s2_ok = hyp_el2.armStage2OnThisCore();
    const cores_up = smp.bootSecondaryCores();
    smp.initCoreTimer(0);
    _ = hyp_el2.armCnthpOnThisCore();
    smp.enableIrq();
    sched.startSystemDaemons();
    con.printLine(
        if (s2_ok) 0xFF6D_A37E else 0xFFFF_9080,
        1,
        "Stage-2  : {s} | VTTBR=0x{X:0>8} | HCR=0x{X:0>8} (mask=0x{X:0>2})",
        .{
            if (s2_ok) "SEALED (LPAE VTTBR + HCR.VM=1)" else "OFF (SVC-only)",
            hyp_el2.hyp_state.vttbr_lo,
            hyp_el2.hyp_state.hcr,
            hyp_el2.stage2Mask(),
        },
    );
    con.printLine(0xFF90_FFB0, 1, "SMP/Sched: {d}/{d} cores ONLINE | 100Hz Preemptive RR | POSIX SVC #0", .{
        cores_up, smp.MAX_CORES,
    });

    _ = audio_dev.init(if (desktop_uhd) uhd.desktop.khz * 1000 else board.clk_pixel);
    con.printLine(0xFF80_FF90, 1, "HDMI     : {s} (HSM={d}Hz Pix={d}Hz CTS={d})", .{
        @tagName(audio_dev.diag.status), audio_dev.diag.hsm_hz, audio_dev.diag.pixel_hz, audio_dev.diag.cts_reg,
    });

    con.printLine(0xFF40_C8FF, 1, "USB/Net  : Initializing DWC2 + LAN9514 + HID Keyboard/Mouse + DHCP...", .{});
    _ = net_stack.init(3000);
    if (hw.IS_ARMV7) usb_eth.startWorkers(&net_stack.eth);

    var v6_buf: [48]u8 = undefined;
    con.printLine(0xFF80_FF90, 1, "Network  : {s}  IP={d}.{d}.{d}.{d}  mDNS=remox.local  SSH-2=:22", .{
        @tagName(net_stack.eth.stage),
        net_stack.ip[0],
        net_stack.ip[1],
        net_stack.ip[2],
        net_stack.ip[3],
    });
    con.printLine(0xFF80_E0FF, 1, "IPv6/HID : {s}  Kbd={s}  Mouse={s}  Pad={s}", .{
        net_stack.v6.formatLinkLocal(&v6_buf),
        if (net_stack.eth.kbd.present) "OK" else "no",
        if (net_stack.eth.mouse.present) "OK" else "no",
        if (net_stack.eth.gamepad.is_dualsense) "DualSense" else if (net_stack.eth.gamepad.present) "OK" else "no",
    });

    _ = app_loader.installedCount();

    // Bare-metal SD Card (Arasan EMMC) + FAT32 Boot Partition + REMOXFS v1 CoW Filesystem!
    if (emmc.init()) {
        const fat_ok = fat32.mount();
        const rfs_ok = remoxfs.mount();
        if (hw.IS_ARMV7 and rfs_ok) {
            display_profiles.hd = profiles.load(display_profiles.hd);
            display_profiles.uhd = profiles.load(display_profiles.uhd);
            if (desktop_uhd) cal = display_profiles.uhd else if (cal.fb_w == uhd.hd.w and cal.fb_h == uhd.hd.h) cal = display_profiles.hd;
        }
        con.printLine(0xFF90_E0FF, 1, "Storage  : EMMC {d}MB | FAT32={s} | REMOXFS={s} (txg={d} files={d})", .{
            (emmc.card.total_sectors * 512) / (1024 * 1024),
            if (fat_ok) "OK" else "no",
            if (rfs_ok) @tagName(remoxfs.fs.backing) else "unformatted",
            remoxfs.currentTxg(),
            remoxfs.fileCount(),
        });
        // Safe QEMU-only automated storage self-test (ONLY runs if QEMUTEST.TXT exists on virtual SD!)
        if (fat_ok and fat32.findFile("QEMUTEST.TXT") != null) {
            runQemuStorageSelfTest();
        }
    } else {
        con.printLine(0xFFFF_9080, 1, "Storage  : EMMC unavailable (stage={s} irpt=0x{X:0>8})", .{
            emmc.card.last_stage, emmc.card.last_irpt,
        });
    }

    if (net_stack.eth.stage != .no_root_dev) net_mod.startSsh();
    // Boot self-test of REMOX-EBT Native Programming Language (.rex -> ARMv7 machine code!)
    if (hw.IS_ARMV7) {
        const cr = rex_lang.compile("fn fib(n){ let a=0; let b=1; let i=0; while(i<n){ let t=a+b; a=b; b=t; i=i+1; } return a; }");
        if (cr.ok) {
            const f20 = cr.entry.?(20, 0, 0, 0, 0);
            con.printLine(0xFF6D_A37E, 1, "REX-EBT  : ARMv7 JIT OK! fib(20)={d} ({d} insns compiled in {d}us)", .{
                f20, cr.insn_count, cr.compile_us,
            });
        }
        // Enable Core 2 Real-Time 44.1kHz Audio DSP!
        sched.core2_audio_pump = core2AudioPump;
        // Wake up Broadcom VideoCore IV 12-QPU 3D GPU silicon (0x3FC0_0000)!
        if (v3d.init()) {
            con.printLine(0xFF6D_A37E, 1, "V3D GPU  : VideoCore IV {d} QPUs ({d} SIMD lanes) @ {d}MHz READY!", .{
                v3d.info.total_qpus, v3d.info.total_qpus * 16, v3d.info.v3d_hz / 1_000_000,
            });
        }
    }

    var stats: net_mod.LiveStats = .{
        .arm_mhz = arm_mhz,
        .fps_x10 = 500,
        .hdmi_status = @tagName(audio_dev.diag.status),
        .hud_on = false, // Clean zero-HUD Nexus 7 by default (toggle with 'H' or remo.py hud on)
        .wide_on = false,
        .stage_label = "REMO Desktop",
    };
    syncCalStats(&stats, &cal);

    g_cal = cal;
    g_stats = stats;
    g_clk_pixel = board.clk_pixel;
    multikernel.beat(0);
    if (hw.IS_ARMV7) {
        if (hyp_ok) {
            if (!hyp_el2.control(.start))
                hw.uartPuts("Foundation control request rejected\n");
        } else {
            // Compatibility path when firmware enters directly in SVC.
            hotload.armWatchdog(@import("foundation_policy.zig").watchdog_seconds);
            @import("foundation.zig").start();
        }
    }

    // Master OS mode loop: boot straight into the Extreme Minimalist REMOX Desktop!
    runOsModeLoop(.desktop);
}
