const std = @import("std");
const engine = @import("engine");
const hw = @import("hw.zig");
const mmu = @import("mmu.zig");
const mailbox = @import("mailbox.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const console_mod = @import("console.zig");

extern const __kernel_start: u8;
extern const __kernel_end: u8;
extern const __dma_start: u8;
extern const __dma_end: u8;

// Static in-place DemoEngine & render buffer (zero heap allocation!)
var demo_engine: engine.DemoEngine = undefined;
const RENDER_W: usize = 320;
const RENDER_H: usize = 240;
var render_buf: [RENDER_W * RENDER_H]u32 align(16) = undefined;
var silent_audio_step_buf: [engine.AUDIO_SAMPLES_PER_VBL * 2]i16 = undefined;
var audio_dev: hdmi_audio.HdmiAudio = .{};

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    hw.uartPuts("\n!!! REMO KERNEL PANIC: ");
    hw.uartPuts(msg);
    hw.uartPuts(" !!!\n");
    while (true) {}
}

fn mixEngineAudio(eng: *engine.DemoEngine, out: []i16) void {
    eng.mixAudio(out);
}

/// Fast 2x integer upscale from 320x240 render_buf into centered 640x480 4:3 viewport
/// inside the 16:9 framebuffer (pure OLED black side pillars on LG CX!).
fn blit2x(
    src: [*]const u32,
    dst: [*]volatile u32,
    pitch_u32: usize,
    dst_w: usize,
    dst_h: usize,
    hud_h: usize,
) void {
    const view_w = @min(RENDER_W * 2, dst_w);
    const x_off = (dst_w - view_w) / 2;
    const start_src_y = hud_h / 2;
    const max_src_y = @min(RENDER_H, dst_h / 2);
    const max_src_x = view_w / 2;

    var sy: usize = start_src_y;
    while (sy < max_src_y) : (sy += 1) {
        const srow = src + sy * RENDER_W;
        const drow0 = dst + (sy * 2) * pitch_u32 + x_off;
        const drow1 = dst + (sy * 2 + 1) * pitch_u32 + x_off;
        var sx: usize = 0;
        while (sx < max_src_x) : (sx += 1) {
            const px = srow[sx];
            const dx = sx * 2;
            drow0[dx] = px;
            drow0[dx + 1] = px;
            drow1[dx] = px;
            drow1[dx + 1] = px;
        }
    }
}

fn drawLiveHud(
    dst: [*]volatile u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    board_short: []const u8,
    fps_x10: u32,
    render_us: u32,
    vbl: u64,
    sw: u16,
    stage_label: []const u8,
) void {
    const hud_h: usize = 24;
    console_mod.fillRect(dst, pitch_u32, fb_w, fb_h, 0, 0, fb_w, hud_h, 0xFF0A_1224);
    console_mod.fillRect(dst, pitch_u32, fb_w, fb_h, 0, hud_h - 1, fb_w, 1, 0xFF30_90E0);

    var line1: [120]u8 = undefined;
    const s1 = std.fmt.bufPrint(&line1, "REMO [{s}] {s} | {s}", .{
        hw.KERNEL_NAME,
        board_short,
        stage_label,
    }) catch line1[0..];
    console_mod.drawString(dst, pitch_u32, fb_w, fb_h, 6, 3, s1, 0xFFFF_E870, 0xFF0A_1224, 1);

    var line2: [120]u8 = undefined;
    const s2 = std.fmt.bufPrint(
        &line2,
        "FPS:{d}.{d} REN:{d}.{d}ms VBL:{d} SYNC:${X:0>2}:{X:0>2} HDMI:{s} CH:{d} CB:{d} MAI:{X:0>4}",
        .{
            fps_x10 / 10,
            fps_x10 % 10,
            render_us / 1000,
            (render_us % 1000) / 100,
            vbl,
            sw >> 8,
            sw & 0xFF,
            @tagName(audio_dev.diag.status),
            audio_dev.diag.chunks_filled,
            audio_dev.diag.dma_cb_cur,
            audio_dev.diag.mai_ctl_after & 0xFFFF,
        },
    ) catch line2[0..];
    console_mod.drawString(dst, pitch_u32, fb_w, fb_h, 6, 13, s2, 0xFF70_F0FF, 0xFF0A_1224, 1);
}

export fn kernelMain(r0: u32, r1: u32, r2: u32, boot_cpsr: u32) callconv(.c) noreturn {
    hw.uartInit();
    hw.uartPuts("\n=== REMO BARE-METAL ZIG OS (NEXUS 7) ===\n");

    const midr = hw.readMidr();
    const board = mailbox.queryBoardInfo();
    // 864x480 (16:9, 16-byte aligned) so 640x480 4:3 Nexus 7 renders unstretched with OLED black pillars!
    const fb = mailbox.initFramebuffer(864, 480, true);
    const mmu_rep = mmu.enable(fb.arm_addr, fb.size);

    var con = console_mod.Console.init(fb);
    con.drawHeaderBar("REMO OS v0.1 - BARE-METAL DEBUG");

    const board_name = mailbox.decodeBoardName(board.board_rev);
    const soc_name = mailbox.decodeSocName(board.board_rev);
    const cpu_name = hw.decodeCpuPart(midr);

    // Section 1: CPU & Board Identity
    con.printLine(0xFF40_C8FF, 1, "-- SYSTEM & CPU ---------------------------------------------------------", .{});
    con.printLine(0xFFFF_FFFF, 1, "Kernel : {s}.img  Arch: {s}  Periph: 0x{X:0>8}", .{
        hw.KERNEL_NAME,
        if (hw.IS_ARMV7) "ARMv7-A (NEON)" else "ARMv6 (VFPv2)",
        hw.PERIPH_BASE,
    });
    con.printLine(0xFFFF_FFFF, 1, "Board  : {s} ({s})  Rev: 0x{X:0>8}", .{
        board_name,
        soc_name,
        board.board_rev,
    });
    con.printLine(0xFFFF_FFFF, 1, "CPU    : {s}  MIDR: 0x{X:0>8}  CPSR: 0x{X:0>8}", .{
        cpu_name,
        midr,
        boot_cpsr,
    });
    con.printLine(0xFFCC_DDFF, 1, "FW Rev : 0x{X:0>8}  Model: {d}  Serial: {X:0>8}{X:0>8}  BootR: {X}/{X}/{X}", .{
        board.firmware_rev,
        board.board_model,
        board.serial_hi,
        board.serial_lo,
        r0,
        r1,
        r2,
    });

    // Section 2: Memory & MMU
    con.printLine(0xFF40_C8FF, 1, "-- MEMORY, MMU & CACHES -------------------------------------------------", .{});
    con.printLine(0xFFFF_FFFF, 1, "ARM RAM: {d} MB (0x{X:0>8})   VC RAM: {d} MB (0x{X:0>8})", .{
        board.arm_mem_size / (1024 * 1024),
        board.arm_mem_base,
        board.vc_mem_size / (1024 * 1024),
        board.vc_mem_base,
    });
    con.printLine(0xFFCC_DDFF, 1, "Kernel : 0x{X:0>8}..0x{X:0>8} ({d} KB)  DMA: 0x{X:0>8}..0x{X:0>8}", .{
        @intFromPtr(&__kernel_start),
        @intFromPtr(&__kernel_end),
        (@intFromPtr(&__kernel_end) - @intFromPtr(&__kernel_start)) / 1024,
        @intFromPtr(&__dma_start),
        @intFromPtr(&__dma_end),
    });
    con.printLine(0xFF80_FF90, 1, "MMU+L1 : SCTLR 0x{X:0>8} -> 0x{X:0>8}  (M={d} C={d} I={d} Z={d})", .{
        mmu_rep.sctlr_before,
        mmu_rep.sctlr_after,
        (mmu_rep.sctlr_after >> 0) & 1,
        (mmu_rep.sctlr_after >> 2) & 1,
        (mmu_rep.sctlr_after >> 12) & 1,
        (mmu_rep.sctlr_after >> 11) & 1,
    });

    // Section 3: Clocks & Display
    con.printLine(0xFF40_C8FF, 1, "-- CLOCKS & VIDEO -------------------------------------------------------", .{});
    con.printLine(0xFFFF_FFFF, 1, "Clocks : ARM={d}MHz  Core={d}MHz  Pixel={d}kHz  PWM={d}kHz", .{
        board.clk_arm / 1_000_000,
        board.clk_core / 1_000_000,
        board.clk_pixel / 1_000,
        board.clk_pwm / 1_000,
    });
    con.printLine(0xFFFF_FFFF, 1, "Display: Native={d}x{d}  FB={d}x{d} (virtH={d}) {d}bpp pitch={d} ord={d}", .{
        board.disp_w,
        board.disp_h,
        fb.width,
        fb.height,
        fb.virt_height,
        fb.depth,
        fb.pitch,
        fb.pixel_order,
    });
    con.printLine(0xFFCC_DDFF, 1, "FB Addr: bus=0x{X:0>8} arm=0x{X:0>8} size={d} KB", .{
        fb.bus_addr,
        fb.arm_addr,
        fb.size / 1024,
    });

    // Section 4: HDMI MAI Audio Probe & Init
    con.printLine(0xFF40_C8FF, 1, "-- HDMI DIRECT AUDIO (MAI + DMA CH5 DREQ17) -----------------------------", .{});
    const audio_ok = audio_dev.init(board.clk_pixel);
    const ad = &audio_dev.diag;
    con.printLine(
        if (audio_ok) 0xFF80_FF90 else 0xFFFF_9060,
        1,
        "Status : {s}   CoreRev=0x{X:0>8}  SchedCtl=0x{X:0>8}",
        .{ @tagName(ad.status), ad.core_rev, ad.sched_ctl },
    );
    con.printLine(0xFFFF_FFFF, 1, "PktRAM : cfg_pre=0x{X:0>8} cfg_post=0x{X:0>8} stat=0x{X:0>8}", .{
        ad.ram_pkt_cfg_before,
        ad.ram_pkt_cfg_after,
        ad.ram_pkt_stat_after,
    });
    con.printLine(0xFFFF_FFFF, 1, "Clocks : HSM={d}Hz (ctl=0x{X:0>4} div=0x{X:0>6})  Pix={d}Hz", .{
        ad.hsm_hz,
        ad.cm_hsmctl & 0xFFFF,
        ad.cm_hsmdiv & 0xFFFFFF,
        ad.pixel_hz,
    });
    con.printLine(0xFFCC_DDFF, 1, "HDMIReg: MAI_SMP=0x{X:0>8} CRP=0x{X:0>8} CTS={d} MAI_CTL=0x{X:0>8}", .{
        ad.mai_smp_reg,
        ad.crp_cfg_reg,
        ad.cts_reg,
        ad.mai_ctl_after,
    });

    // Section 5: Nexus 7 Engine Init + Quick Benchmark
    con.printLine(0xFF40_C8FF, 1, "-- NEXUS 7 ENGINE INIT --------------------------------------------------", .{});
    const t_init0 = hw.nowUs();
    demo_engine.initInPlace();
    const t_init_ms = (hw.nowUs() -% t_init0) / 1000;

    // Benchmark 1 frame of Part 1 render at 320x240
    const t_ren0 = hw.nowUs();
    demo_engine.stepVbl();
    demo_engine.render(&render_buf, RENDER_W, RENDER_H);
    const t_ren_us = hw.nowUs() -% t_ren0;
    // Reset cleanly back to $00:00 before launch
    demo_engine.initInPlace();

    con.printLine(0xFF80_FF90, 1, "Engine : Ready in {d} ms (struct={d} KB)  Part1 320x240={d}.{d} ms/frame", .{
        t_init_ms,
        @sizeOf(engine.DemoEngine) / 1024,
        t_ren_us / 1000,
        (t_ren_us % 1000) / 100,
    });

    // Hold diagnostic screen for 8 seconds so user can easily snap a photo,
    // while streaming a 1s gentle HDMI test tone + showing live DMA progress!
    const hold_us: u64 = 8_000_000;
    const t_hold_start = hw.nowUs();
    const footer_y: usize = @min(con.cursor_y + 8, fb.height - 36);
    var last_ui_us: u64 = 0;

    while (true) {
        const elapsed = hw.nowUs() -% t_hold_start;
        if (elapsed >= hold_us) break;

        // First 1.2s: soft 440Hz HDMI test beep, then silence until demo starts
        if (elapsed < 1_200_000) {
            audio_dev.pumpTestBeep();
        } else {
            // Keep DMA running cleanly with silence
            audio_dev.pumpEngine(&demo_engine, struct {
                fn silence(_: *engine.DemoEngine, out: []i16) void {
                    @memset(out, 0);
                }
            }.silence);
        }

        if (elapsed -% last_ui_us >= 100_000) {
            last_ui_us = elapsed;
            const secs_left: u32 = @intCast((hold_us - elapsed + 999_999) / 1_000_000);
            const pct: u32 = @intCast((elapsed * 100) / hold_us);
            var fbuf: [120]u8 = undefined;
            const ftxt = std.fmt.bufPrint(
                &fbuf,
                "Launching Nexus 7 in {d}s...  DMA_CS=0x{X:0>8}  CB={d}  Chunks={d}  MAI=0x{X:0>4}",
                .{
                    secs_left,
                    audio_dev.diag.dma_cs,
                    audio_dev.diag.dma_cb_cur,
                    audio_dev.diag.chunks_filled,
                    audio_dev.diag.mai_ctl_after & 0xFFFF,
                },
            ) catch fbuf[0..];
            con.drawStatusFooter(footer_y, ftxt, pct);
        }
    }

    hw.uartPuts("=== LAUNCHING NEXUS 7 LIVE DEMO ===\n");

    // --- LIVE NEXUS 7 DEMO LOOP (50 Hz PAL VBL) ---
    const pitch_u32: usize = @as(usize, fb.pitch) / 4;
    const double_buf = (fb.virt_height >= fb.height * 2);
    var cur_page: u32 = 0;

    // Clear both framebuffer pages to pure OLED black (0xFF000000) for clean 4:3 pillars
    if (fb.ok) {
        console_mod.fillRect(fb.backBuffer(0), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
        if (double_buf) {
            console_mod.fillRect(fb.backBuffer(1), pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
        }
        hw.dsb();
    }

    const pal_vbl_us: u64 = 20_000; // 50 Hz PAL
    var next_vbl_us: u64 = hw.nowUs();
    var fps_window_us: u64 = next_vbl_us;
    var fps_frames: u32 = 0;
    var fps_x10: u32 = 500;
    var last_render_us: u32 = @intCast(t_ren_us);
    var serial_tick: u32 = 0;

    while (true) {
        // Pump HDMI audio continuously before & after render
        if (audio_dev.active) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        } else {
            // No HDMI audio hardware (e.g. QEMU/DVI): advance MOD sequencer 1 PAL tick
            demo_engine.mixAudio(&silent_audio_step_buf);
        }

        demo_engine.stepVbl();

        const r0_us = hw.nowUs();
        demo_engine.render(&render_buf, RENDER_W, RENDER_H);
        const r1_us = hw.nowUs();
        last_render_us = @intCast(r1_us -% r0_us);

        if (audio_dev.active) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        if (fb.ok) {
            const draw_page: u32 = if (double_buf) (1 - cur_page) else 0;
            const dst = fb.backBuffer(draw_page);

            blit2x(&render_buf, dst, pitch_u32, fb.width, fb.height, 24);
            drawLiveHud(
                dst,
                pitch_u32,
                fb.width,
                fb.height,
                soc_name,
                fps_x10,
                last_render_us,
                demo_engine.vbl_count,
                demo_engine.syncWord(),
                demo_engine.activePartLabel(),
            );
            hw.dsb();

            if (double_buf) {
                cur_page = draw_page;
                _ = mailbox.setVirtualOffset(0, cur_page * fb.height);
            }
        }

        fps_frames += 1;
        const now = hw.nowUs();
        const win_dt = now -% fps_window_us;
        if (win_dt >= 1_000_000) {
            fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now;

            serial_tick += 1;
            if (serial_tick <= 5 or (serial_tick % 5 == 0)) {
                var sbuf: [128]u8 = undefined;
                const s = std.fmt.bufPrint(&sbuf, "LIVE: fps={d}.{d} ren={d}.{d}ms vbl={d} sync=${X:0>4} stage={s}\n", .{
                    fps_x10 / 10,
                    fps_x10 % 10,
                    last_render_us / 1000,
                    (last_render_us % 1000) / 100,
                    demo_engine.vbl_count,
                    demo_engine.syncWord(),
                    demo_engine.activePartLabel(),
                }) catch sbuf[0..];
                hw.uartPuts(s);
            }
        }

        // Wait until next 50Hz PAL VBL tick while keeping HDMI DMA fed
        next_vbl_us +%= pal_vbl_us;
        const after_us = hw.nowUs();
        if (after_us > next_vbl_us + 100_000) {
            // Avoid spiral of death if a heavy stage ran >50ms
            next_vbl_us = after_us;
        } else {
            while (hw.nowUs() < next_vbl_us) {
                if (audio_dev.active) {
                    audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
                }
            }
        }
    }
}
