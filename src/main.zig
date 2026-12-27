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

// Static in-place DemoEngine & Amiga AGA HIRES 640x256 render buffer (zero heap!)
// Centered inside an 864x256 16:9 framebuffer -> VideoCore HVS hardware-scales to 1080p50
// with exact 4:3 aspect ratio and pure OLED black side pillars on LG CX.
var demo_engine: engine.DemoEngine = undefined;
const FB_W: u32 = 864;
const FB_H: u32 = 256;
const RENDER_W: usize = 640;
const RENDER_H: usize = 256;
const HUD_H: usize = 10;

var render_buf: [RENDER_W * RENDER_H]u32 align(32) = undefined;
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

/// Fast burst copy of 640x256 rendered frame into centered 4:3 window of 864x256 framebuffer.
/// Uses non-volatile @memcpy so LLVM emits 32-byte LDMIA/STMIA bursts into write-combining FB.
fn blitCentered(
    src: [*]const u32,
    dst_arm_addr: usize,
    pitch_u32: usize,
    dst_w: usize,
    dst_h: usize,
    hud_h: usize,
) void {
    const view_w = @min(RENDER_W, dst_w);
    const x_off = (dst_w - view_w) / 2;
    const max_y = @min(RENDER_H, dst_h);
    const dst: [*]u32 = @ptrFromInt(dst_arm_addr);

    var y: usize = hud_h;
    while (y < max_y) : (y += 1) {
        const srow = src[y * RENDER_W ..][0..view_w];
        const drow = dst[y * pitch_u32 + x_off ..][0..view_w];
        @memcpy(drow, srow);
    }
}

fn drawCompactHud(
    dst: [*]volatile u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    arm_mhz: u32,
    fps_x10: u32,
    render_us: u32,
    blit_us: u32,
    vbl: u64,
    sw: u16,
    stage_label: []const u8,
) void {
    console_mod.fillRect(dst, pitch_u32, fb_w, fb_h, 0, 0, fb_w, HUD_H, 0xFF0A_1224);
    console_mod.fillRect(dst, pitch_u32, fb_w, fb_h, 0, HUD_H - 1, fb_w, 1, 0xFF30_90E0);

    var line: [120]u8 = undefined;
    const text = std.fmt.bufPrint(
        &line,
        "REMO {d}MHz | FPS:{d}.{d} REN:{d}.{d}ms BLT:{d}.{d}ms | VBL:{d} ${X:0>2}:{X:0>2} | HDMI:{s} CH:{d} | {s}",
        .{
            arm_mhz,
            fps_x10 / 10,
            fps_x10 % 10,
            render_us / 1000,
            (render_us % 1000) / 100,
            blit_us / 1000,
            (blit_us % 1000) / 100,
            vbl,
            sw >> 8,
            sw & 0xFF,
            @tagName(audio_dev.diag.status),
            audio_dev.diag.chunks_filled,
            stage_label,
        },
    ) catch line[0..];
    console_mod.drawStringXY(dst, pitch_u32, fb_w, fb_h, 8, 1, text, 0xFF80_F4FF, 0xFF0A_1224, 1, 1);
}

export fn kernelMain(r0: u32, r1: u32, r2: u32, boot_cpsr: u32) callconv(.c) noreturn {
    _ = r0;
    _ = r1;
    _ = r2;
    hw.uartInit();
    hw.uartPuts("\n=== REMO v0.2 BARE-METAL ZIG OS (TURBO + HIRES 640x256) ===\n");

    // Engage bare-metal Turbo Clock Governor (raises ARM/Core to config.txt max)
    mailbox.boostTurboClocks();

    const midr = hw.readMidr();
    const board = mailbox.queryBoardInfo();
    const fb = mailbox.initFramebuffer(FB_W, FB_H, true);
    const mmu_rep = mmu.enable(fb.arm_addr, fb.size);

    var con = console_mod.Console.init(fb);
    con.drawHeaderBar("REMO OS v0.2 - TURBO HIRES 640x256");

    const board_name = mailbox.decodeBoardName(board.board_rev);
    const soc_name = mailbox.decodeSocName(board.board_rev);
    const cpu_name = hw.decodeCpuPart(midr);
    const arm_mhz = board.clk_arm / 1_000_000;

    con.printLine(0xFFFF_FFFF, 1, "Board  : {s} ({s}) Rev=0x{X:0>8}  Kernel={s}.img", .{
        board_name,
        soc_name,
        board.board_rev,
        hw.KERNEL_NAME,
    });
    con.printLine(0xFFFF_FFFF, 1, "CPU    : {s}  MIDR=0x{X:0>8}  CPSR=0x{X:0>8}  Opt=ReleaseFast", .{
        cpu_name,
        midr,
        boot_cpsr,
    });
    con.printLine(0xFF80_FF90, 1, "Turbo  : ARM={d}MHz  Core={d}MHz  ARM_RAM={d}MB  VC_RAM={d}MB", .{
        arm_mhz,
        board.clk_core / 1_000_000,
        board.arm_mem_size / (1024 * 1024),
        board.vc_mem_size / (1024 * 1024),
    });
    con.printLine(0xFF80_FF90, 1, "MMU+L1 : SCTLR 0x{X:0>8} -> 0x{X:0>8} (M={d} C={d} I={d} Z={d})  Kernel={d}KB", .{
        mmu_rep.sctlr_before,
        mmu_rep.sctlr_after,
        (mmu_rep.sctlr_after >> 0) & 1,
        (mmu_rep.sctlr_after >> 2) & 1,
        (mmu_rep.sctlr_after >> 12) & 1,
        (mmu_rep.sctlr_after >> 11) & 1,
        (@intFromPtr(&__kernel_end) - @intFromPtr(&__kernel_start)) / 1024,
    });
    con.printLine(0xFFFF_FFFF, 1, "Video  : Native={d}x{d}  FB={d}x{d} (virtH={d}) 32bpp pitch={d} bus=0x{X:0>8}", .{
        board.disp_w,
        board.disp_h,
        fb.width,
        fb.height,
        fb.virt_height,
        fb.pitch,
        fb.bus_addr,
    });

    // HDMI MAI Audio init
    const audio_ok = audio_dev.init(board.clk_pixel);
    const ad = &audio_dev.diag;
    con.printLine(
        if (audio_ok) 0xFF80_FF90 else 0xFFFF_9060,
        1,
        "HDMI   : {s}  HSM={d}Hz  Pix={d}Hz  CTS={d}  PktStat=0x{X:0>4}  MAI=0x{X:0>4}",
        .{
            @tagName(ad.status),
            ad.hsm_hz,
            ad.pixel_hz,
            ad.cts_reg,
            ad.ram_pkt_stat_after & 0xFFFF,
            ad.mai_ctl_after & 0xFFFF,
        },
    );

    // Initialize Nexus 7 engine and benchmark Part 1 & Part 2 Voxel at 640x256
    const t_init0 = hw.nowUs();
    demo_engine.initInPlace();
    const t_init_ms = (hw.nowUs() -% t_init0) / 1000;

    const t_p1_0 = hw.nowUs();
    demo_engine.stepVbl();
    demo_engine.render(&render_buf, RENDER_W, RENDER_H);
    const t_p1_us = hw.nowUs() -% t_p1_0;

    demo_engine.jumpToStage(.part2_voxel);
    const t_p2_0 = hw.nowUs();
    demo_engine.stepVbl();
    demo_engine.render(&render_buf, RENDER_W, RENDER_H);
    const t_p2_us = hw.nowUs() -% t_p2_0;

    // Reset back to $00:00 before live launch
    demo_engine.initInPlace();

    con.printLine(0xFFFF_F080, 1, "Nexus7 : Init={d}ms  Part1={d}.{d}ms  Voxel={d}.{d}ms  (640x256 HIRES PAL)", .{
        t_init_ms,
        t_p1_us / 1000,
        (t_p1_us % 1000) / 100,
        t_p2_us / 1000,
        (t_p2_us % 1000) / 100,
    });

    // Brief 5-second diagnostic screen so user can snap a photo if desired
    const hold_us: u64 = 5_000_000;
    const t_hold_start = hw.nowUs();
    const footer_y: usize = @min(con.cursor_y + 10, fb.height - 26);
    var last_ui_us: u64 = 0;

    while (true) {
        const elapsed = hw.nowUs() -% t_hold_start;
        if (elapsed >= hold_us) break;

        if (elapsed < 600_000) {
            audio_dev.pumpTestBeep();
        } else {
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

    hw.uartPuts("=== LAUNCHING NEXUS 7 LIVE DEMO (640x256 HIRES) ===\n");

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

    // --- LIVE 50 Hz PAL DEMO LOOP WITH REAL-TIME VBL CATCH-UP SYNC ---
    const pal_vbl_us: u64 = 20_000;
    var last_tick_us: u64 = hw.nowUs();
    var vbl_accum_us: u64 = pal_vbl_us; // Step first frame immediately
    var fps_window_us: u64 = last_tick_us;
    var fps_frames: u32 = 0;
    var fps_x10: u32 = 500;
    var last_render_us: u32 = @intCast(t_p1_us);
    var last_blit_us: u32 = 0;
    var serial_tick: u32 = 0;

    while (true) {
        // Keep HDMI audio DMA continuously topped up
        if (audio_dev.active) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        // Wait until at least 1 PAL VBL (20ms) has elapsed since last step
        while (true) {
            const now = hw.nowUs();
            vbl_accum_us +%= now -% last_tick_us;
            last_tick_us = now;
            if (vbl_accum_us >= pal_vbl_us) break;
            if (audio_dev.active) {
                audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
            }
        }

        // Step exact elapsed VBLs (catch up up to 4 VBLs if a complex stage >20ms)
        var steps: u32 = 0;
        while (vbl_accum_us >= pal_vbl_us and steps < 4) : (steps += 1) {
            vbl_accum_us -= pal_vbl_us;
            if (!audio_dev.active) {
                // No HDMI audio (QEMU/DVI): step MOD sequencer in lockstep with PAL VBL
                demo_engine.mixAudio(&silent_audio_step_buf);
            }
            demo_engine.stepVbl();
        }
        // Clamp excess lag after a huge spike so we don't spiral
        if (vbl_accum_us > pal_vbl_us * 4) {
            vbl_accum_us = 0;
        }

        const r0_us = hw.nowUs();
        demo_engine.render(&render_buf, RENDER_W, RENDER_H);
        const r1_us = hw.nowUs();
        last_render_us = @intCast(r1_us -% r0_us);

        if (audio_dev.active) {
            audio_dev.pumpEngine(&demo_engine, mixEngineAudio);
        }

        if (fb.ok) {
            const b0_us = hw.nowUs();
            const draw_page: u32 = if (double_buf) (1 - cur_page) else 0;
            const page_arm_addr = fb.arm_addr + @as(usize, draw_page) * @as(usize, fb.height) * @as(usize, fb.pitch);
            const dst_vol: [*]volatile u32 = @ptrFromInt(page_arm_addr);

            blitCentered(&render_buf, page_arm_addr, pitch_u32, fb.width, fb.height, HUD_H);
            drawCompactHud(
                dst_vol,
                pitch_u32,
                fb.width,
                fb.height,
                arm_mhz,
                fps_x10,
                last_render_us,
                last_blit_us,
                demo_engine.vbl_count,
                demo_engine.syncWord(),
                demo_engine.activePartLabel(),
            );
            hw.dsb();

            if (double_buf) {
                cur_page = draw_page;
                _ = mailbox.setVirtualOffset(0, cur_page * fb.height);
            }
            last_blit_us = @intCast(hw.nowUs() -% b0_us);
        }

        fps_frames += 1;
        const now_fps = hw.nowUs();
        const win_dt = now_fps -% fps_window_us;
        if (win_dt >= 1_000_000) {
            fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / win_dt);
            fps_frames = 0;
            fps_window_us = now_fps;

            serial_tick += 1;
            if (serial_tick <= 5 or (serial_tick % 5 == 0)) {
                var sbuf: [140]u8 = undefined;
                const s = std.fmt.bufPrint(&sbuf, "LIVE: fps={d}.{d} ren={d}.{d}ms blt={d}.{d}ms vbl={d} sync=${X:0>4} {s}\n", .{
                    fps_x10 / 10,
                    fps_x10 % 10,
                    last_render_us / 1000,
                    (last_render_us % 1000) / 100,
                    last_blit_us / 1000,
                    (last_blit_us % 1000) / 100,
                    demo_engine.vbl_count,
                    demo_engine.syncWord(),
                    demo_engine.activePartLabel(),
                }) catch sbuf[0..];
                hw.uartPuts(s);
            }
        }
    }
}
