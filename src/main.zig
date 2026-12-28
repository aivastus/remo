const std = @import("std");
const engine = @import("engine");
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
const emmc = @import("emmc.zig");
const fat32 = @import("fat32.zig");
const remoxfs = @import("remoxfs.zig");
const multikernel = @import("multikernel.zig");
const hyp_el2 = @import("hyp_el2.zig");
const hls = @import("hls.zig");

const OsMode = enum { desktop, nexus7, js_nexus7, rex_demo, v3d_demo, testcard };

// Static in-place Nexus 7 engine & 4:3 480x360 render buffer (zero heap!)
var demo_engine: engine.DemoEngine = undefined;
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
var desk: desktop_mod.Desktop = .{};

var g_cal: testcard.CalibRect = .{};
var g_stats: net_mod.LiveStats = .{};
var g_board_name: []const u8 = "Raspberry Pi";
var g_cpu_name: []const u8 = "ARM";
var g_core_mhz: u32 = 500;
var g_ram_mb: u32 = 1024;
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
    @atomicStore(u32, &multikernel.core0_reincarnate_req, 0, .release);
    multikernel.beat(0);
    hw.dsb();

    // Re-arm Core 0 timer + IRQs cleanly
    smp.initCoreTimer(0);
    smp.enableIrq();

    // Re-arm quiet HDMI audio so Nexus 7 works again later (stays silent on Desktop!)
    _ = audio_dev.init(g_clk_pixel);
    desk.dragging_win = null;
    desk.win_sys.visible = true;
    desk.openCrashdumpNotepad();

    runOsModeLoop(.desktop);
}

var g_core2_audio_mode: u32 align(32) = 0; // 0 = silence, 1 = Nexus 7 MOD music, 2 = paused (Core 0 mutating engine!)
var g_core2_in_pump: u32 align(32) = 0;

/// Runs on Physical Core 2 (OS-2: REAL-TIME AUDIO DSP) every 4ms -> ZERO audio jamming even at 10 FPS JS!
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
        mode = switch (mode) {
            .desktop => runDesktopLoop(&g_cal, &g_stats, g_board_name, g_cpu_name, g_core_mhz, g_ram_mb),
            .testcard => runTestCardLoop(&g_cal, &g_stats),
            .nexus7 => runNexus7Loop(&g_cal, &g_stats),
            .js_nexus7 => runJsNexus7Loop(&g_cal, &g_stats),
            .rex_demo => runRexDemoLoop(&g_cal, &g_stats),
            .v3d_demo => runV3dDemoLoop(&g_cal, &g_stats),
        };
    }
}

/// Runs on Physical Core 3 (OS-3 Immortal Debugger) after Core 0 crashes or hangs!
/// Seizes LAN9514 Ethernet so SSH (`crashdump`, `log`, `reboot`) & `remo.py` stay 100% online!
fn core3RescueNetLoop() callconv(.c) noreturn {
    hdmi_audio.emergencyMute();
    audio_dev.active = false;
    smp.disableCoreTimer(0);
    var rescue_stats: net_mod.LiveStats = .{
        .arm_mhz = 1000,
        .fps_x10 = 0,
        .hdmi_status = "core3-rescue",
        .stage_label = "OS-3 IMMORTAL DEBUGGER (Core 0 Halted)",
        .fb_base_addr = multikernel.rescue_fb_addr,
        .fb_arm_addr = multikernel.rescue_fb_addr,
        .fb_width = multikernel.rescue_fb_w,
        .fb_height = multikernel.rescue_fb_h,
        .fb_virt_height = multikernel.rescue_fb_h,
        .fb_pitch = multikernel.rescue_fb_pitch,
    };
    while (true) {
        multikernel.beat(3);
        hotload.feedWatchdog(12);
        const act = net_stack.poll(&rescue_stats);
        if (act == .reboot) doReboot();
        hw.delayUs(500);
    }
}

fn mixEngineAudio(eng: *engine.DemoEngine, out: []i16) void {
    eng.mixAudio(out);
}

fn mixSilence(_: *engine.DemoEngine, out: []i16) void {
    @memset(out, 0);
}

fn doHotload(sz: usize) noreturn {
    setCore2AudioMode(2);
    multikernel.disarmCore0Watchdog();
    vchiq.quiesceEncoder();
    hw.delayMs(25);
    audio_dev.stop();
    net_stack.eth.shutdown();
    hotload.execStagedKernel(sz);
}

fn doReboot() noreturn {
    setCore2AudioMode(2);
    multikernel.disarmCore0Watchdog();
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
    const hd: usize = if (fw >= 1600) 2 else 1;
    const fhd: f32 = @floatFromInt(hd);

    const pct: u32 = if (up.total_size > 0) @intCast((@as(u64, up.bytes_written) * 100) / up.total_size) else 0;
    var msg1: [96]u8 = undefined;
    var msg2: [96]u8 = undefined;
    const stats_line = std.fmt.bufPrint(&msg1, "STAGED {d:>5} / {d:>5} KB   |   {d:>3}%   |   CHUNKS {d:>5}   |   WDOG 15s", .{
        up.bytes_written / 1024,
        up.total_size / 1024,
        pct,
        up.chunks_rx,
    }) catch msg1[0..0];
    const sub_line = std.fmt.bufPrint(&msg2, "THE FOUNDATION QUORUM: ARMED   |   CRC32C VERIFY -> CHAINLOAD 0x00008000", .{}) catch msg2[0..0];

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

fn jumpStageByNumber(eng: *engine.DemoEngine, stage_num: u8) void {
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

/// Mode 1: Xerox-inspired REMO Desktop Windowing GUI (960x540, 2x2 integer scale -> 1080p)
noinline fn runDesktopLoop(
    cal: *testcard.CalibRect,
    stats: *net_mod.LiveStats,
    board_name: []const u8,
    cpu_name: []const u8,
    core_mhz: u32,
    ram_mb: u32,
) OsMode {
    multikernel.publishFb(0, 0, 0, 0);
    vchiq.quiesceEncoder();
    if (!desk.enter(cal)) return .nexus7;
    syncFbStats(stats, desk.fb, desk.page);
    setCore2AudioMode(0);
    stats.testcard_on = false;
    stats.stage_label = "REMOX 2.0 Vector Desktop (1920x1080 SVG)";
    log_mod.logFmt("Entered REMO Desktop GUI (1920x1080 SVG Vector)", .{});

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
            if (desk.cursor_dirty and !desk.dirty) {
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
                1 => return .nexus7,
                2 => return .testcard,
                3 => return .js_nexus7,
                4 => return .rex_demo,
                5 => return .v3d_demo,
                6, 7 => if (v3d.has_corridor) {
                    @atomicStore(u32, &v3d.corridor_mode, m, .release);
                    return .v3d_demo;
                },
                else => {},
            },
            .set_testcard => |on| if (on) return .testcard,
            .jump_stage => |st| {
                jumpStageByNumber(&demo_engine, st);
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
        // Refresh SMP 4-Core CPU Bars & Process Table twice per second even when idle
        if (desk.dirty or (now -% last_refresh_us >= 500_000)) {
            last_refresh_us = now;
            const dinfo: desktop_mod.DesktopInfo = .{
                .board_name = board_name,
                .cpu_name = cpu_name,
                .arm_mhz = stats.arm_mhz,
                .core_mhz = core_mhz,
                .ram_mb = ram_mb,
                .hdmi_status = stats.hdmi_status,
                .ip = net_stack.ip,
                .mac = net_stack.eth.mac,
                .rx_pkts = net_stack.eth.rx_packets,
                .tx_pkts = net_stack.eth.tx_packets,
                .kbd_ok = net_stack.eth.kbd.present,
                .mouse_ok = net_stack.eth.mouse.present,
                .cal = cal.*,
            };
            desk.render(&dinfo, stats);
            multikernel.publishFb(stats.fb_arm_addr, stats.fb_width, stats.fb_height, stats.fb_pitch);
        }
    }
}

/// Mode 2: Interactive 1920x1080 Classic Broadcast TV Calibration Test Card
noinline fn runTestCardLoop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    if (!tc_state.enter(cal.*)) return .desktop;
    stats.testcard_on = true;
    stats.stage_label = "TV Calibration Test Card (1920x1080)";
    syncFbStats(stats, tc_state.fb, 0);
    log_mod.logFmt("Entered 1920x1080 TV Test Card (L={d} R={d} T={d} B={d})", .{
        cal.left, cal.right, cal.top, cal.bottom,
    });

    var last_upload_ui_us: u64 = 0;

    while (true) {
        multikernel.beat(0);
        audio_dev.pumpEngine(&demo_engine, mixSilence);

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
            tc_state.render(net_stack.ip, stats.arm_mhz);
            syncFbStats(stats, tc_state.fb, tc_state.page);
        }

        const hid = net_stack.eth.pollHid();
        if (hid.has_event) {
            if (tc_state.handleHid(hid)) {
                cal.* = tc_state.cal;
                syncCalStats(stats, cal);
                stats.testcard_on = false;
                log_mod.logFmt("Calibration saved: L={d} R={d} T={d} B={d} -> {d}x{d}", .{
                    cal.left, cal.right, cal.top, cal.bottom, cal.activeW(), cal.activeH(),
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
    setCore2AudioMode(2); // Native Nexus 7 pumps audio at 50Hz directly on Core 0
    const fb = mailbox.initFramebuffer(FB_W, FB_H, true);
    const pitch_u32: usize = @as(usize, fb.pitch) / 4;
    const double_buf = (fb.virt_height >= fb.height * 2);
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
            audio_dev.pumpEngine(&demo_engine, mixSilence);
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

        if (audio_dev.active) {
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
                    switch (hid.key_pressed) {
                        0x2C => {
                            stats.paused = !stats.paused;
                            demo_engine.paused = stats.paused;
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
                .jump_stage => |st| jumpStageByNumber(&demo_engine, st),
                .set_config => |c| {
                    if (c.hud != 0xFF) stats.hud_on = (c.hud != 0);
                    if (c.paused != 0xFF) {
                        stats.paused = (c.paused != 0);
                        demo_engine.paused = stats.paused;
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
            if (audio_dev.active) {
                audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
            }
        }
        if (net_stack.upload.active) continue;

        var steps: u32 = 0;
        while (vbl_accum_us >= pal_vbl_us and steps < 4) : (steps += 1) {
            vbl_accum_us -= pal_vbl_us;
            if (!audio_dev.active) {
                demo_engine.mixAudio(&silent_audio_step_buf);
            }
            demo_engine.stepVbl();
        }
        if (vbl_accum_us > pal_vbl_us * 4) vbl_accum_us = 0;

        const r0_us = hw.nowUs();
        demo_engine.render(&render_buf, RENDER_W, RENDER_H);
        const r1_us = hw.nowUs();
        stats.ren_us = @intCast(r1_us -% r0_us);

        if (audio_dev.active) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        stats.vbl = demo_engine.vbl_count;
        stats.sync_word = demo_engine.syncWord();
        stats.hdmi_status = @tagName(audio_dev.diag.status);
        stats.hdmi_chunks = audio_dev.diag.chunks_filled;
        stats.stage_label = demo_engine.activePartLabel();

        if (fb.ok) {
            const b0_us = hw.nowUs();
            const draw_page: u32 = if (double_buf) (1 - cur_page) else 0;
            const page_arm_addr = fb.arm_addr + @as(usize, draw_page) * @as(usize, fb.height) * @as(usize, fb.pitch);
            const dst_vol: [*]volatile u32 = @ptrFromInt(page_arm_addr);

            blitFrame(&render_buf, page_arm_addr, pitch_u32, stats.hud_on, cal);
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

    // 442x268 framebuffer -> calibrated active 424x256 1:1 edge-to-edge 16:9 hardware-scaled to 1080p!
    const JS_FB_W: u32 = 442;
    const JS_FB_H: u32 = 268;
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
        const stage_lbl = js_runtime.stepJsNexus7Frame(sw, &lbl_buf);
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

    // Load `nexus_wide.rex` from REMOXFS if user customized it, else use built-in & persist to REMOXFS!
    var src_buf: [8192]u8 = undefined;
    var src: []const u8 = rex_lang.DEMO_SHADER_REX;
    if (remoxfs.readFile("nexus_wide.rex", &src_buf)) |n| {
        if (n > 16) src = src_buf[0..n];
    } else {
        _ = remoxfs.writeFile("nexus_wide.rex", rex_lang.DEMO_SHADER_REX, .rex, "remox-ebt");
    }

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

/// Mode 6: Bare-Metal VideoCore IV 12-QPU Hardware 3D Engine (1920x1080 @ 60 FPS, zero OpenGL!)
noinline fn runV3dDemoLoop(cal: *testcard.CalibRect, stats: *net_mod.LiveStats) OsMode {
    const corridor = @atomicLoad(u32, &v3d.corridor_mode, .acquire) != 0;
    defer @atomicStore(u32, &v3d.corridor_mode, 0, .release);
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

    setCore2AudioMode(2);
    demo_engine.initInPlace();
    setCore2AudioMode(1);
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
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 18, y0, "REMOX 16-CORE 3D", ink, 16.0, 1.5);

            // Col 1: FPS (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 284, y0, "1080p", muted, 15.0, 1.4);
            const fps_s = std.fmt.bufPrint(&hud_buf, "{d:>2}.{d} FPS", .{ stats.fps_x10 / 10, stats.fps_x10 % 10 }) catch hud_buf[0..0];
            vector.drawTextMono(dst, pitch_u32, fb.width, fb.height, x0 + 364, y0, fps_s, ink, 16.0, 1.5);

            // Col 2: Core 1 Geometry time (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 512, y0, "C1-GEOM", muted, 15.0, 1.4);
            const c1_s = std.fmt.bufPrint(&hud_buf, "{d:>4}us", .{v3d.info.last_c1_geom_us}) catch hud_buf[0..0];
            vector.drawTextMono(dst, pitch_u32, fb.width, fb.height, x0 + 622, y0, c1_s, ink, 16.0, 1.5);

            // Col 3: VideoCore IV 12-QPU GPU time (fixed monospace column!)
            vector.drawTextProp(dst, pitch_u32, fb.width, fb.height, x0 + 754, y0, "V3D-12QPU", muted, 15.0, 1.4);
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
    const boot_fb = mailbox.initFramebuffer(boot_w, boot_h, false);
    const vc_base: usize = if (board.vc_mem_size > 0) board.vc_mem_base else boot_fb.arm_addr;
    const vc_size: usize = if (board.vc_mem_size > 0) board.vc_mem_size else boot_fb.size;
    _ = mmu.enable(vc_base, vc_size);

    // MMU + L1/L2 caches are now active — full Normal memory semantics (unaligned/NEON safe!)
    const hyp_ok = hyp_el2.initFromBootCpsr(boot_cpsr);
    const hls_resumed = hls.initFromHandoff();
    log_mod.logFmt("=== REMOX v3.1 - THE FOUNDATION (EL2 HYP={s}, HLS_CONT={s} seq={d}) ===", .{
        if (hyp_ok) "ACTIVE" else "SVC-ONLY",
        if (hls_resumed) "RESUMED" else "FRESH",
        @atomicLoad(u32, &hls.published_seq, .acquire),
    });

    const board_name = mailbox.decodeBoardName(board.board_rev);
    const cpu_name = hw.decodeCpuPart(midr);
    const arm_mhz = board.clk_arm / 1_000_000;
    const core_mhz = board.clk_core / 1_000_000;
    const ram_mb = (board.arm_mem_size + board.vc_mem_size) / (1024 * 1024);

    // Auto-adapt LG CX 4% overscan calibration to native HDMI resolution (ignore hot-reload virtual 960x540!)
    const nat_w: u32 = if (board.disp_w >= 1280) board.disp_w else 1920;
    const nat_h: u32 = if (board.disp_h >= 720) board.disp_h else 1080;
    var cal: testcard.CalibRect = .{
        .fb_w = nat_w,
        .fb_h = nat_h,
        .left = @divTrunc(38 * @as(i32, @intCast(nat_w)), 1920),
        .right = @divTrunc(39 * @as(i32, @intCast(nat_w)), 1920),
        .top = @divTrunc(22 * @as(i32, @intCast(nat_h)), 1080),
        .bottom = @divTrunc(22 * @as(i32, @intCast(nat_h)), 1080),
    };
    var con = console_mod.Console.initCalibrated(
        boot_fb,
        @intCast(@divTrunc(cal.left * @as(i32, @intCast(boot_fb.width)), @as(i32, @intCast(nat_w)))),
        @intCast(@divTrunc(cal.right * @as(i32, @intCast(boot_fb.width)), @as(i32, @intCast(nat_w)))),
        @intCast(@divTrunc(cal.top * @as(i32, @intCast(boot_fb.height)), @as(i32, @intCast(nat_h)))),
        @intCast(@divTrunc(cal.bottom * @as(i32, @intCast(boot_fb.height)), @as(i32, @intCast(nat_h)))),
    );
    con.drawHeaderBar("REMOX v3.2  //  THE FOUNDATION (EL2 HYP + STAGE-2 VTTBR) + MATRIX");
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
    multikernel.rescue_net_loop = core3RescueNetLoop;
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

    _ = audio_dev.init(board.clk_pixel);
    con.printLine(0xFF80_FF90, 1, "HDMI     : {s} (HSM={d}Hz Pix={d}Hz CTS={d})", .{
        @tagName(audio_dev.diag.status), audio_dev.diag.hsm_hz, audio_dev.diag.pixel_hz, audio_dev.diag.cts_reg,
    });

    con.printLine(0xFF40_C8FF, 1, "USB/Net  : Initializing DWC2 + LAN9514 + HID Keyboard/Mouse + DHCP...", .{});
    _ = net_stack.init(3000);

    var v6_buf: [48]u8 = undefined;
    con.printLine(0xFF80_FF90, 1, "Network  : {s}  IP={d}.{d}.{d}.{d}  mDNS=remox.local  SSH-2=:22", .{
        @tagName(net_stack.eth.stage),
        net_stack.ip[0],
        net_stack.ip[1],
        net_stack.ip[2],
        net_stack.ip[3],
    });
    con.printLine(0xFF80_E0FF, 1, "IPv6/HID : {s}  Kbd={s}  Mouse={s}", .{
        net_stack.v6.formatLinkLocal(&v6_buf),
        if (net_stack.eth.kbd.present) "OK" else "no",
        if (net_stack.eth.mouse.present) "OK" else "no",
    });

    demo_engine.initInPlace();
    _ = app_loader.installedCount();

    // Bare-metal SD Card (Arasan EMMC) + FAT32 Boot Partition + REMOXFS v1 CoW Filesystem!
    if (emmc.init()) {
        const fat_ok = fat32.mount();
        const rfs_ok = remoxfs.mount();
        con.printLine(0xFF90_E0FF, 1, "Storage  : EMMC {d}MB | FAT32={s} | REMOXFS={s} (txg={d} files={d})", .{
            (emmc.card.total_sectors * 512) / (1024 * 1024),
            if (fat_ok) "OK" else "no",
            if (rfs_ok) @tagName(remoxfs.fs.backing) else "unformatted",
            remoxfs.fs.sb.txg,
            remoxfs.fs.sb.file_count,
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

    if (js_runtime.init()) {
        var js_out: [160]u8 = undefined;
        const js_res = js_runtime.eval("`ES2023 OK: 2**10=${2**10} sin(pi/2)=${Math.sin(Math.PI/2).toFixed(3)} year=${new Uint16Array([1994])[0]}`", &js_out);
        const trimmed = std.mem.trimEnd(u8, js_res, "\r\n ");
        con.printLine(0xFFFF_D060, 1, "QuickJS  : {s}", .{trimmed});
    }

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

    // Keep Mars-Rover Silicon Watchdog (PM_WDOG = 12s) ALWAYS ARMED on real Pi hardware!
    // Core 3 feeds PM_WDOG every loop; if a silicon/GPU/AXI lockup ever stalls all cores, Pi auto-recovers in 12s!
    if (net_stack.eth.stage == .no_root_dev) {
        hotload.disarmWatchdog(); // QEMU has no real PM watchdog reset loop needed
    } else if (net_stack.ip[0] != 0) {
        hotload.armWatchdog(12);
    }

    // Arm Core 3 Self-Healing Reincarnation Watchdog for Core 0 now that boot is complete!
    g_cal = cal;
    g_stats = stats;
    g_board_name = board_name;
    g_cpu_name = cpu_name;
    g_core_mhz = core_mhz;
    g_ram_mb = ram_mb;
    g_clk_pixel = board.clk_pixel;
    multikernel.armCore0Watchdog();

    // Master OS mode loop: boot straight into the Extreme Minimalist REMOX Desktop!
    runOsModeLoop(.desktop);
}
