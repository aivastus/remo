const std = @import("std");
const engine = @import("engine");
const hw = @import("hw.zig");
const mmu = @import("mmu.zig");
const mailbox = @import("mailbox.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const console_mod = @import("console.zig");
const net_mod = @import("net.zig");
const hotload = @import("hotload.zig");

extern const __kernel_start: u8;
extern const __kernel_end: u8;

// Square-pixel 16:9 640x360 framebuffer (exact 3x3 integer scale to 1080p, 6x6 to 4K OLED!).
// Core Nexus 7 renders at exact 4:3 480x360 centered at x=80..560, with live-toggleable
// 16:9 palette-matched ambient side wings (0..80, 560..640) or pure OLED black pillars.
var demo_engine: engine.DemoEngine = undefined;
const FB_W: u32 = 640;
const FB_H: u32 = 360;
const RENDER_W: usize = 480;
const RENDER_H: usize = 360;
const WING_W: usize = (FB_W - RENDER_W) / 2; // 80px left & right wings
const HUD_H: usize = 12;

var render_buf: [RENDER_W * RENDER_H]u32 align(32) = undefined;
var silent_audio_step_buf: [engine.AUDIO_SAMPLES_PER_VBL * 2]i16 = undefined;
var audio_dev: hdmi_audio.HdmiAudio = .{};
var net_stack: net_mod.NetStack = .{};

// Smooth vignette LUT (0..80 -> 72..255) for seamless 16:9 side-wing expansion
const WING_VIGNETTE: [WING_W]u32 = blk: {
    var lut: [WING_W]u32 = undefined;
    for (0..WING_W) |i| {
        // i=0 is outer screen edge, i=79 touches the 4:3 core
        const t: u32 = @intCast(i);
        // Quadratic ease-in from 64 at edge to 248 right next to core
        lut[i] = 64 + ((t * t * 184) / ((WING_W - 1) * (WING_W - 1)));
    }
    break :blk lut;
};

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    hw.uartPuts("\n!!! REMO KERNEL PANIC: ");
    hw.uartPuts(msg);
    hw.uartPuts(" !!!\n");
    while (true) {}
}

fn mixEngineAudio(eng: *engine.DemoEngine, out: []i16) void {
    eng.mixAudio(out);
}

inline fn scalePixelRgb(px: u32, factor_256: u32) u32 {
    const rb = ((px & 0x00FF_00FF) * factor_256) >> 8;
    const g = ((px & 0x0000_FF00) * factor_256) >> 8;
    return 0xFF00_0000 | (rb & 0x00FF_00FF) | (g & 0x0000_FF00);
}

/// Fast burst blit of 480x360 core into 640x360 16:9 framebuffer, with either
/// seamless mirrored/vignetted 16:9 ambient wings or pure OLED black 4:3 pillars.
fn blitFrame(
    src: [*]const u32,
    dst_arm_addr: usize,
    pitch_u32: usize,
    start_y: usize,
    wide_wings: bool,
) void {
    const dst: [*]u32 = @ptrFromInt(dst_arm_addr);

    var y: usize = start_y;
    while (y < RENDER_H) : (y += 1) {
        const srow = src[y * RENDER_W ..][0..RENDER_W];
        const drow = dst[y * pitch_u32 ..][0..FB_W];

        // 1. Copy 480px 4:3 core directly via burst @memcpy
        @memcpy(drow[WING_W .. WING_W + RENDER_W], srow);

        // 2. Side wings (80px left, 80px right)
        if (wide_wings) {
            // Smooth 2x horizontally stretched mirrored ambient wing + edge vignette
            // (zero seam at WING_W boundary, very fast: 40 samples per wing = 80px)
            var i: usize = 0;
            while (i < WING_W) : (i += 2) {
                const dist = (WING_W - 1 - i) >> 1; // 39..0
                const lp = scalePixelRgb(srow[dist], WING_VIGNETTE[i]);
                drow[i] = lp;
                drow[i + 1] = lp;

                const r_dist = i >> 1; // 0..39
                const rp = scalePixelRgb(srow[RENDER_W - 1 - r_dist], WING_VIGNETTE[WING_W - 1 - i]);
                drow[WING_W + RENDER_W + i] = rp;
                drow[WING_W + RENDER_W + i + 1] = rp;
            }
        } else {
            @memset(drow[0..WING_W], 0xFF00_0000);
            @memset(drow[WING_W + RENDER_W .. FB_W], 0xFF00_0000);
        }
    }
}

fn drawCompactHud(
    dst: [*]volatile u32,
    pitch_u32: usize,
    stats: *const net_mod.LiveStats,
) void {
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, 0, 0, FB_W, HUD_H, 0xFF08_1020);
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, 0, HUD_H - 1, FB_W, 1, 0xFF30_90E0);

    var line: [96]u8 = undefined;
    const text = if (net_stack.hasIp())
        std.fmt.bufPrint(
            &line,
            "{d}.{d}.{d}.{d} | {d}.{d}fps R:{d}.{d} B:{d}.{d} | ${X:0>2}:{X:0>2} {s} | {s}",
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
                if (stats.wide_on) "16:9" else "4:3 ",
                stats.stage_label,
            },
        ) catch line[0..]
    else
        std.fmt.bufPrint(
            &line,
            "REMO {d}MHz | {d}.{d}fps R:{d}.{d} B:{d}.{d} | ${X:0>2}:{X:0>2} {s} | {s}",
            .{
                stats.arm_mhz,
                stats.fps_x10 / 10,
                stats.fps_x10 % 10,
                stats.ren_us / 1000,
                (stats.ren_us % 1000) / 100,
                stats.blt_us / 1000,
                (stats.blt_us % 1000) / 100,
                stats.sync_word >> 8,
                stats.sync_word & 0xFF,
                if (stats.wide_on) "16:9" else "4:3 ",
                stats.stage_label,
            },
        ) catch line[0..];

    console_mod.drawStringXY(dst, pitch_u32, FB_W, FB_H, 20, 2, text, 0xFF80_F4FF, 0xFF08_1020, 1, 1);
}

fn drawUploadOverlay(fb: mailbox.Framebuffer, page: u32, up: *const net_mod.UploadState) void {
    if (!fb.ok) return;
    const dst = fb.backBuffer(page);
    const pitch_u32: usize = @as(usize, fb.pitch) / 4;

    const bx: usize = 70;
    const by: usize = 136;
    const bw: usize = 500;
    const bh: usize = 88;
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, bx, by, bw, bh, 0xFF0D_1C3A);
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, bx, by, bw, 2, 0xFF40_C8FF);
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, bx, by + bh - 2, bw, 2, 0xFF40_C8FF);

    console_mod.drawStringXY(dst, pitch_u32, FB_W, FB_H, bx + 18, by + 12, "REMO-NET LIVE OS HOT-RELOAD", 0xFFFF_F080, null, 2, 2);

    const pct: u32 = if (up.total_size > 0) @intCast((@as(u64, up.bytes_written) * 100) / up.total_size) else 0;
    var msg: [80]u8 = undefined;
    const txt = std.fmt.bufPrint(&msg, "Receiving kernel.img: {d} / {d} KB ({d}%)  pkts={d}", .{
        up.bytes_written / 1024,
        up.total_size / 1024,
        pct,
        up.chunks_rx,
    }) catch msg[0..];
    console_mod.drawStringXY(dst, pitch_u32, FB_W, FB_H, bx + 18, by + 38, txt, 0xFF80_FF90, 0xFF0D_1C3A, 1, 1);

    const bar_x = bx + 18;
    const bar_y = by + 56;
    const bar_w = bw - 36;
    console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, bar_x, bar_y, bar_w, 16, 0xFF1A_2A4A);
    const fill_w = (bar_w * @min(pct, 100)) / 100;
    if (fill_w > 0) {
        console_mod.fillRect(dst, pitch_u32, FB_W, FB_H, bar_x, bar_y, fill_w, 16, 0xFF40_C8FF);
    }
    hw.dsb();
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

fn handleHidInput(
    ev: @import("usb_eth.zig").HidEvent,
    eng: *engine.DemoEngine,
    stats: *net_mod.LiveStats,
) void {
    // Mouse clicks: Left = pause/resume, Right = 16:9/4:3, Middle = HUD
    if (ev.mouse_click_left) {
        stats.paused = !stats.paused;
        eng.paused = stats.paused;
    }
    if (ev.mouse_click_right) {
        stats.wide_on = !stats.wide_on;
    }
    if (ev.mouse_click_mid) {
        stats.hud_on = !stats.hud_on;
    }

    // USB HID Boot Keyboard usage codes (matches ../nexus7 keymap!)
    switch (ev.key_pressed) {
        0 => {},
        0x2C => { // Space: Pause / Resume
            stats.paused = !stats.paused;
            eng.paused = stats.paused;
        },
        0x04 => stats.wide_on = !stats.wide_on, // 'A': Aspect 16:9 <-> 4:3
        0x0B => stats.hud_on = !stats.hud_on, // 'H': HUD on/off
        0x50 => eng.seekSongPosDelta(-1), // Left arrow
        0x4F => eng.seekSongPosDelta(1), // Right arrow
        // '1'..'9','0' -> stages 1..10
        0x1E => jumpStageByNumber(eng, 1),
        0x1F => jumpStageByNumber(eng, 2),
        0x20 => jumpStageByNumber(eng, 3),
        0x21 => jumpStageByNumber(eng, 4),
        0x22 => jumpStageByNumber(eng, 5),
        0x23 => jumpStageByNumber(eng, 6),
        0x24 => jumpStageByNumber(eng, 7),
        0x25 => jumpStageByNumber(eng, 8),
        0x26 => jumpStageByNumber(eng, 9),
        0x27 => jumpStageByNumber(eng, 10),
        // 'Q','W','E','R','T','Y','U','I' -> stages 11..18
        0x14 => jumpStageByNumber(eng, 11),
        0x1A => jumpStageByNumber(eng, 12),
        0x08 => jumpStageByNumber(eng, 13),
        0x15 => jumpStageByNumber(eng, 14),
        0x17 => jumpStageByNumber(eng, 15),
        0x1C => jumpStageByNumber(eng, 16),
        0x18 => jumpStageByNumber(eng, 17),
        0x0C => jumpStageByNumber(eng, 18),
        else => {},
    }
}

export fn kernelMain(r0: u32, r1: u32, r2: u32, boot_cpsr: u32) callconv(.c) noreturn {
    _ = r0;
    _ = r1;
    _ = r2;
    hw.uartInit();
    hw.uartPuts("\n=== REMO v0.3 BARE-METAL OS (640x360 16:9 + ETHERNET HOT-RELOAD) ===\n");

    // 1. Engage bare-metal Turbo Clock Governor (1000 MHz ARM / 500 MHz Core)
    mailbox.boostTurboClocks();

    const midr = hw.readMidr();
    const board = mailbox.queryBoardInfo();
    const fb = mailbox.initFramebuffer(FB_W, FB_H, true);
    const mmu_rep = mmu.enable(fb.arm_addr, fb.size);

    var con = console_mod.Console.init(fb);
    con.drawHeaderBar("REMO OS v0.6 - USB HID + REMO-NET");

    const board_name = mailbox.decodeBoardName(board.board_rev);
    const soc_name = mailbox.decodeSocName(board.board_rev);
    const cpu_name = hw.decodeCpuPart(midr);
    const arm_mhz = board.clk_arm / 1_000_000;

    con.printLine(0xFFFF_FFFF, 1, "Board  : {s} ({s}) Rev=0x{X:0>8}  {s}.img", .{
        board_name,
        soc_name,
        board.board_rev,
        hw.KERNEL_NAME,
    });
    con.printLine(0xFFFF_FFFF, 1, "CPU    : {s}  MIDR=0x{X:0>8}  CPSR=0x{X:0>8}", .{
        cpu_name,
        midr,
        boot_cpsr,
    });
    con.printLine(0xFF80_FF90, 1, "Turbo  : ARM={d}MHz Core={d}MHz  RAM={d}+{d}MB  MMU={d} C={d} I={d} Z={d}", .{
        arm_mhz,
        board.clk_core / 1_000_000,
        board.arm_mem_size / (1024 * 1024),
        board.vc_mem_size / (1024 * 1024),
        (mmu_rep.sctlr_after >> 0) & 1,
        (mmu_rep.sctlr_after >> 2) & 1,
        (mmu_rep.sctlr_after >> 12) & 1,
        (mmu_rep.sctlr_after >> 11) & 1,
    });
    con.printLine(0xFFFF_FFFF, 1, "Video  : Native={d}x{d}  FB={d}x{d} (16:9 3x3->1080p)  Kernel={d}KB", .{
        board.disp_w,
        board.disp_h,
        fb.width,
        fb.height,
        (@intFromPtr(&__kernel_end) - @intFromPtr(&__kernel_start)) / 1024,
    });

    // 2. HDMI Direct MAI Audio init
    const audio_ok = audio_dev.init(board.clk_pixel);
    const ad = &audio_dev.diag;
    con.printLine(
        if (audio_ok) 0xFF80_FF90 else 0xFFFF_9060,
        1,
        "HDMI   : {s}  HSM={d}Hz Pix={d}Hz CTS={d} MAI=0x{X:0>4}",
        .{ @tagName(ad.status), ad.hsm_hz, ad.pixel_hz, ad.cts_reg, ad.mai_ctl_after & 0xFFFF },
    );

    // 3. Bare-metal DWC2 USB 2.0 + LAN9514 Ethernet + HID Keyboard/Mouse + DHCP
    con.printLine(0xFF40_C8FF, 1, "USB    : Probing DWC2 + LAN9514 Eth + HID Kbd/Mouse + DHCP...", .{});
    _ = net_stack.init(3000);
    if (net_stack.isReady()) {
        con.printLine(
            if (net_stack.hasIp()) 0xFF80_FF90 else 0xFFFF_F080,
            1,
            "Eth    : UP  IP={d}.{d}.{d}.{d} ({s})  MAC={X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}",
            .{
                net_stack.ip[0],            net_stack.ip[1],            net_stack.ip[2],            net_stack.ip[3],
                @tagName(net_stack.dhcp_state),
                net_stack.eth.mac[0],       net_stack.eth.mac[1],       net_stack.eth.mac[2],       net_stack.eth.mac[3],
                net_stack.eth.mac[4],       net_stack.eth.mac[5],
            },
        );
        con.printLine(0xFFCC_DDFF, 1, "USB    : DWC2={X:0>8} Hub={X:0>8} Eth={X:0>8} SMSC={X:0>8} BMSR={X:0>4}", .{
            net_stack.eth.dwc2_id,
            net_stack.eth.hub_vid_pid,
            net_stack.eth.eth_vid_pid,
            net_stack.eth.smsc_id_rev,
            net_stack.eth.phy_bmsr,
        });
    } else {
        con.printLine(0xFFFF_9060, 1, "Eth    : {s} DWC2={X:0>8} HPRT={X:0>8} Hub={X:0>8} Eth={X:0>8}", .{
            @tagName(net_stack.eth.stage),
            net_stack.eth.dwc2_id,
            net_stack.eth.hprt0,
            net_stack.eth.hub_vid_pid,
            net_stack.eth.eth_vid_pid,
        });
    }

    // Print discovered USB HID Keyboard & Mouse
    const kbd = &net_stack.eth.kbd;
    const mse = &net_stack.eth.mouse;
    con.printLine(
        if (kbd.present or mse.present) 0xFF80_FF90 else 0xFFCC_DDFF,
        1,
        "HID    : Kbd={s} (P{d} {X:0>8} {s})  Mouse={s} (P{d} {X:0>8} {s})",
        .{
            if (kbd.present) "OK" else "no",
            kbd.hub_port,
            kbd.vid_pid,
            @tagName(kbd.speed),
            if (mse.present) "OK" else "no",
            mse.hub_port,
            mse.vid_pid,
            @tagName(mse.speed),
        },
    );

    // 4. Initialize Nexus 7 engine & benchmark 480x360
    const t_init0 = hw.nowUs();
    demo_engine.initInPlace();
    const t_init_ms = (hw.nowUs() -% t_init0) / 1000;

    const t_p1_0 = hw.nowUs();
    demo_engine.stepVbl();
    demo_engine.render(&render_buf, RENDER_W, RENDER_H);
    const t_p1_us = hw.nowUs() -% t_p1_0;
    demo_engine.initInPlace();

    con.printLine(0xFFFF_F080, 1, "Nexus7 : Init={d}ms  480x360={d}.{d}ms  [SPACE=Pause A=16:9 H=HUD 1-0/Q-I]", .{
        t_init_ms,
        t_p1_us / 1000,
        (t_p1_us % 1000) / 100,
    });

    // 8-second diagnostic hold: press SPACE (or left-click) to pause boot indefinitely!
    // Press SPACE again (or ENTER) to launch Nexus 7.
    const hold_us: u64 = 8_000_000;
    var elapsed_hold_us: u64 = 0;
    var last_hold_us = hw.nowUs();
    const footer_y: usize = @min(con.cursor_y + 10, fb.height - 34);
    var last_ui_us: u64 = 0;
    var boot_paused = false;
    var last_key_code: u8 = 0;
    var mouse_x: i32 = 0;
    var mouse_y: i32 = 0;
    var stats: net_mod.LiveStats = .{
        .arm_mhz = arm_mhz,
        .fps_x10 = 500,
        .ren_us = @intCast(t_p1_us),
        .hdmi_status = @tagName(ad.status),
        .hud_on = true,
        .wide_on = true,
        .stage_label = "Boot Diag",
    };

    while (true) {
        const now = hw.nowUs();
        const dt = now -% last_hold_us;
        last_hold_us = now;
        if (!boot_paused and !net_stack.upload.active) {
            elapsed_hold_us +%= dt;
        }
        if (elapsed_hold_us >= hold_us and !boot_paused and !net_stack.upload.active) break;

        if (elapsed_hold_us < 400_000 and !boot_paused and !net_stack.upload.active) {
            audio_dev.pumpTestBeep();
        } else {
            audio_dev.pumpEngine(&demo_engine, struct {
                fn silence(_: *engine.DemoEngine, out: []i16) void {
                    @memset(out, 0);
                }
            }.silence);
        }

        // Poll USB Keyboard & Mouse during boot!
        const hid = net_stack.eth.pollHid();
        if (hid.key_pressed != 0) {
            last_key_code = hid.key_pressed;
            if (hid.key_pressed == 0x2C) {
                // SPACE toggles boot pause; if already paused, pressing SPACE resumes & launches!
                if (boot_paused) break;
                boot_paused = true;
            } else if (hid.key_pressed == 0x28) {
                // ENTER launches immediately
                break;
            }
        }
        if (hid.mouse_click_left) {
            if (boot_paused) break;
            boot_paused = true;
        }
        mouse_x += hid.mouse_dx;
        mouse_y += hid.mouse_dy;

        const act = net_stack.poll(&stats);
        if (act == .exec_hotload) {
            hw.delayMs(25);
            audio_dev.stop();
            net_stack.eth.shutdown();
            hotload.execStagedKernel(act.exec_hotload);
        }

        if (now -% last_ui_us >= 100_000) {
            last_ui_us = now;
            if (net_stack.upload.active) {
                drawUploadOverlay(fb, 0, &net_stack.upload);
            } else {
                const secs_left: u32 = @intCast((hold_us - @min(elapsed_hold_us, hold_us) + 999_999) / 1_000_000);
                const pct: u32 = @intCast((@min(elapsed_hold_us, hold_us) * 100) / hold_us);
                var fbuf: [120]u8 = undefined;
                const ftxt = if (boot_paused)
                    std.fmt.bufPrint(&fbuf, "PAUSED (SPACE=Go) IP={d}.{d}.{d}.{d} RX={d} TX={d} ERR={d} HC={X:0>4} K={X:0>2} M={d},{d}", .{
                        net_stack.ip[0],
                        net_stack.ip[1],
                        net_stack.ip[2],
                        net_stack.ip[3],
                        net_stack.eth.rx_packets,
                        net_stack.eth.tx_packets,
                        net_stack.eth.rx_errors,
                        net_stack.eth.last_hcint & 0xFFFF,
                        last_key_code,
                        mouse_x,
                        mouse_y,
                    }) catch fbuf[0..]
                else
                    std.fmt.bufPrint(&fbuf, "Launch in {d}s (SPACE=Pause) IP={d}.{d}.{d}.{d} RX={d} TX={d} ERR={d} HC={X:0>4}", .{
                        secs_left,
                        net_stack.ip[0],
                        net_stack.ip[1],
                        net_stack.ip[2],
                        net_stack.ip[3],
                        net_stack.eth.rx_packets,
                        net_stack.eth.tx_packets,
                        net_stack.eth.rx_errors,
                        net_stack.eth.last_hcint & 0xFFFF,
                    }) catch fbuf[0..];
                con.drawStatusFooter(footer_y, ftxt, pct);
            }
        }
    }

    hw.uartPuts("=== LAUNCHING NEXUS 7 LIVE DEMO (640x360 16:9) ===\n");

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

    // --- LIVE 50 Hz PAL DEMO LOOP + ZERO-STALL REMO-NET CONTROL & HOT-RELOAD ---
    const pal_vbl_us: u64 = 20_000;
    var last_tick_us: u64 = hw.nowUs();
    var vbl_accum_us: u64 = pal_vbl_us;
    var fps_window_us: u64 = last_tick_us;
    var fps_frames: u32 = 0;
    var serial_tick: u32 = 0;
    var last_upload_ui_us: u64 = 0;

    while (true) {
        // High-speed loop during live OS hot-reload upload (~0.5s for 2.3 MB!)
        if (net_stack.upload.active) {
            audio_dev.pumpEngine(&demo_engine, struct {
                fn silence(_: *engine.DemoEngine, out: []i16) void {
                    @memset(out, 0);
                }
            }.silence);

            const act = net_stack.poll(&stats);
            if (act == .exec_hotload) {
                drawUploadOverlay(fb, cur_page, &net_stack.upload);
                hw.delayMs(25); // Let final UDP ACK transmit
                audio_dev.stop();
                net_stack.eth.shutdown();
                hotload.execStagedKernel(act.exec_hotload);
            }

            const now_u = hw.nowUs();
            if (now_u -% last_upload_ui_us >= 80_000) {
                last_upload_ui_us = now_u;
                drawUploadOverlay(fb, cur_page, &net_stack.upload);
            }
            last_tick_us = now_u;
            continue;
        }

        if (audio_dev.active) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        // Wait until at least 1 PAL VBL (20ms) has elapsed while polling network, HID & audio
        while (true) {
            const hid = net_stack.eth.pollHid();
            if (hid.key_pressed != 0 or hid.mouse_click_left or hid.mouse_click_right or hid.mouse_click_mid) {
                handleHidInput(hid, &demo_engine, &stats);
            }
            const act = net_stack.poll(&stats);
            switch (act) {
                .none => {},
                .jump_stage => |st| jumpStageByNumber(&demo_engine, st),
                .set_config => |c| {
                    if (c.hud != 0xFF) stats.hud_on = (c.hud != 0);
                    if (c.wide != 0xFF) stats.wide_on = (c.wide != 0);
                    if (c.paused != 0xFF) {
                        stats.paused = (c.paused != 0);
                        demo_engine.paused = stats.paused;
                    }
                },
                .exec_hotload => |sz| {
                    hw.delayMs(25);
                    audio_dev.stop();
                    net_stack.eth.shutdown();
                    hotload.execStagedKernel(sz);
                },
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

        // Step exact elapsed 50 Hz PAL VBLs (catch up up to 4 VBLs)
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

            const start_y: usize = if (stats.hud_on) HUD_H else 0;
            blitFrame(&render_buf, page_arm_addr, pitch_u32, start_y, stats.wide_on);
            if (stats.hud_on) {
                drawCompactHud(dst_vol, pitch_u32, &stats);
            }
            hw.dsb();

            if (double_buf) {
                cur_page = draw_page;
                _ = mailbox.setVirtualOffset(0, cur_page * fb.height);
            }
            stats.blt_us = @intCast(hw.nowUs() -% b0_us);
        }

        fps_frames += 1;
        const now_fps = hw.nowUs();
        const win_dt = now_fps -% fps_window_us;
        if (win_dt >= 1_000_000) {
            stats.fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now_fps;

            serial_tick += 1;
            if (serial_tick <= 5 or (serial_tick % 5 == 0)) {
                var sbuf: [140]u8 = undefined;
                const s = std.fmt.bufPrint(&sbuf, "LIVE: fps={d}.{d} ren={d}.{d}ms blt={d}.{d}ms vbl={d} sync=${X:0>4} {s}\n", .{
                    stats.fps_x10 / 10,
                    stats.fps_x10 % 10,
                    stats.ren_us / 1000,
                    (stats.ren_us % 1000) / 100,
                    stats.blt_us / 1000,
                    (stats.blt_us % 1000) / 100,
                    stats.vbl,
                    stats.sync_word,
                    stats.stage_label,
                }) catch sbuf[0..];
                hw.uartPuts(s);
            }
        }
    }
}
