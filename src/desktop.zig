//! REMOX Swiss Modernist Paper Workstation GUI (960x540 -> 2x2 crisp 1080p on 65" LG CX OLED).
//! Inspired by Bauhaus / Josef Muller-Brockmann Swiss Grid / Xerox Alto:
//!   - Warm Archival Gallery Paper (#F4F0E8), Matte Stone Canvas (#DDD7CC), Deep Ink Black (#141413)
//!   - Disciplined 3-ink accents: Swiss International Red (#D62828), Blueprint Cobalt (#1B4D7A), Pine (#1D6A4A)
//!   - Original clean-room `REMOX Sans` 8x14 typeface — zero dark-mode neon clichés!

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const console_mod = @import("console.zig");
const usb_eth = @import("usb_eth.zig");
const testcard = @import("testcard.zig");
const net_mod = @import("net.zig");
const smp = @import("smp.zig");
const sched = @import("sched.zig");
const app_loader = @import("app_loader.zig");
const remoxfs = @import("remoxfs.zig");
const multikernel = @import("multikernel.zig");

pub const DESK_W: u32 = 960;
pub const DESK_H: u32 = 540;

// Cached ARM RAM shadow framebuffer (~2 MB) -> single atomic burst copy, zero flicker!
pub var desk_canvas: [DESK_W * DESK_H]u32 align(32) = undefined;

// Braun / Dieter Rams Matte Graphite Palette (zero neon vibe-code, 3 AM OLED-friendly!)
const COL_STONE: u32 = 0xFF15_1412; // Matte warm charcoal desk (zero glare on 65" OLED!)
const COL_TICK: u32 = 0xFF28_2622; // Subtle architectural drafting ticks
const COL_PAPER: u32 = 0xFF20_1F1C; // Anodized matte warm graphite sheet
const COL_PAPER_ALT: u32 = 0xFF18_1715; // Recessed instrument tray
const COL_SHADOW: u32 = 0xFF0A_0A09; // Hard matte ink shadow
const COL_INK: u32 = 0xFFE6_E1D7; // Warm bone-paper primary ink
const COL_MUTED: u32 = 0xFF94_8E82; // Warm stone secondary ink
const COL_RULE: u32 = 0xFF3A_3732; // Crisp machined hairline divider
const COL_FRAME: u32 = 0xFF47_433C; // Anodized aluminum window border
const COL_HDR_ACT: u32 = 0xFF12_1110; // Deep matte header band
const COL_HDR_DIM: u32 = 0xFF2A_2824; // Inactive graphite header
const COL_RED: u32 = 0xFFE0_4828; // Braun Signal Vermilion / Swiss Red
const COL_RED_TINT: u32 = 0xFF2E_1814; // Matte vermilion alert plate
const COL_COBALT: u32 = 0xFF7A_9EB8; // Muted blueprint steel
const COL_COBALT_TINT: u32 = 0xFF26_2E34; // Subtle steel selection plate
const COL_PINE: u32 = 0xFF6D_A37E; // Muted Nordic sage/pine (USR sandbox / OK)
const COL_PINE_TINT: u32 = 0xFF1A_2820; // Matte pine tray
const COL_OCHRE: u32 = 0xFFD4_9A38; // Warm Bauhaus ochre

pub const AppChoice = enum {
    none,
    launch_nexus7,
    launch_testcard,
    reboot_rover,
};

const Window = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    title: []const u8,
    visible: bool = true,
};

const IconDef = struct {
    id: u8,
    label: []const u8,
    desc: []const u8,
    rel_x: i32,
    rel_y: i32,
};

const ICONS = [_]IconDef{
    .{ .id = 0, .label = "Nexus 7", .desc = "Andromeda 1994 Amiga demo (5x ESC or 5x L+R exit)", .rel_x = 24, .rel_y = 36 },
    .{ .id = 1, .label = "TV Calib", .desc = "1080p broadcast test card (1px green/red border)", .rel_x = 132, .rel_y = 36 },
    .{ .id = 2, .label = "Monitor", .desc = "Focus 4-Core Multikernel & Security Vault", .rel_x = 240, .rel_y = 36 },
    .{ .id = 3, .label = "Exploit", .desc = "Test ARMv7 USR/MMU trap (targets kernel 0x8000)", .rel_x = 348, .rel_y = 36 },
    .{ .id = 4, .label = "Reboot", .desc = "Clean hardware watchdog reboot to SD ROM", .rel_x = 456, .rel_y = 36 },
};

// Crisp Swiss Black-Ink / White-Core Arrow Cursor (12x18)
const CURSOR_W: usize = 12;
const CURSOR_H: usize = 18;
const CURSOR_BMP = [CURSOR_H][CURSOR_W]u8{
    .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 2, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 2, 2, 2, 2, 1, 0, 0, 0, 0, 0, 0 },
    .{ 1, 2, 2, 2, 2, 2, 1, 0, 0, 0, 0, 0 },
    .{ 1, 2, 2, 2, 2, 2, 2, 1, 0, 0, 0, 0 },
    .{ 1, 2, 2, 2, 2, 2, 2, 2, 1, 0, 0, 0 },
    .{ 1, 2, 2, 2, 2, 2, 2, 2, 2, 1, 0, 0 },
    .{ 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 0 },
    .{ 1, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1 },
    .{ 1, 2, 2, 1, 2, 2, 1, 0, 0, 0, 0, 0 },
    .{ 1, 2, 1, 0, 1, 2, 2, 1, 0, 0, 0, 0 },
    .{ 1, 1, 0, 0, 1, 2, 2, 1, 0, 0, 0, 0 },
    .{ 1, 0, 0, 0, 0, 1, 2, 2, 1, 0, 0, 0 },
    .{ 0, 0, 0, 0, 0, 1, 2, 2, 1, 0, 0, 0 },
    .{ 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0 },
};

pub const DesktopInfo = struct {
    board_name: []const u8,
    cpu_name: []const u8,
    arm_mhz: u32,
    core_mhz: u32,
    ram_mb: u32,
    hdmi_status: []const u8,
    ip: [4]u8,
    mac: [6]u8,
    rx_pkts: u32,
    tx_pkts: u32,
    kbd_ok: bool,
    mouse_ok: bool,
    cal: testcard.CalibRect,
};

pub const Desktop = struct {
    initialized: bool = false,
    fb: mailbox.Framebuffer = undefined,
    page: u32 = 0,
    double_buf: bool = false,
    cursor_x: i32 = 240,
    cursor_y: i32 = 160,
    selected_icon: u8 = 0,
    hover_icon: ?u8 = null,
    last_click_us: u64 = 0,
    last_click_icon: u8 = 255,

    win_apps: Window = .{ .x = 30, .y = 46, .w = 576, .h = 196, .title = "01 / APPLICATIONS & SANDBOX", .visible = true },
    win_sys: Window = .{ .x = 30, .y = 252, .w = 880, .h = 256, .title = "02 / 4-CORE MULTIKERNEL & SECURITY VAULT", .visible = true },
    front_win: u8 = 0,
    dragging_win: ?u8 = null,
    drag_off_x: i32 = 0,
    drag_off_y: i32 = 0,
    last_flip_us: u64 = 0,
    last_spawn_pid: u32 = 0,
    dirty: bool = true,

    pub fn enter(self: *Desktop, cal: *const testcard.CalibRect) bool {
        self.fb = mailbox.initFramebufferPages(DESK_W, DESK_H, 3);
        if (!self.fb.ok) self.fb = mailbox.initFramebufferPages(DESK_W, DESK_H, 2);
        if (!self.fb.ok) return false;
        self.double_buf = (self.fb.virt_height >= self.fb.height * 2);
        self.page = 0;
        self.dragging_win = null;
        self.dirty = true;

        const fw: i32 = @intCast(@max(cal.fb_w, 1));
        const fh: i32 = @intCast(@max(cal.fb_h, 1));
        const ml: i32 = @divTrunc(cal.left * @as(i32, DESK_W), fw);
        const mr: i32 = @divTrunc(cal.right * @as(i32, DESK_W), fw);
        const mt: i32 = @divTrunc(cal.top * @as(i32, DESK_H), fh);
        const mb: i32 = @divTrunc(cal.bottom * @as(i32, DESK_H), fh);
        const vis_w: i32 = @as(i32, DESK_W) - ml - mr;
        const vis_h: i32 = @as(i32, DESK_H) - mt - mb;

        if (!self.initialized) {
            self.initialized = true;
            self.selected_icon = 0;
            self.hover_icon = null;
            self.front_win = 0;
            self.last_click_icon = 255;
            self.cursor_x = ml + @divTrunc(vis_w, 2);
            self.cursor_y = mt + @divTrunc(vis_h, 2);
            const panel_w = @min(vis_w - 28, 886);
            self.win_apps = .{
                .x = ml + 14,
                .y = mt + 36,
                .w = @min(panel_w, 578),
                .h = 194,
                .title = "01 / APPLICATIONS & USR SANDBOX",
                .visible = true,
            };
            self.win_sys = .{
                .x = ml + 14,
                .y = mt + 242,
                .w = panel_w,
                .h = @min(vis_h - 252, 260),
                .title = "02 / 4-CORE MULTIKERNEL & SECURITY VAULT",
                .visible = true,
            };
        }
        return true;
    }

    inline fn putPx(buf: [*]u32, pitch: usize, x: i32, y: i32, col: u32) void {
        if (x < 0 or y < 0 or x >= DESK_W or y >= DESK_H) return;
        buf[@as(usize, @intCast(y)) * pitch + @as(usize, @intCast(x))] = col;
    }

    fn fillBox(buf: [*]u32, pitch: usize, x: i32, y: i32, w: i32, h: i32, col: u32) void {
        const x0 = @max(x, 0);
        const y0 = @max(y, 0);
        const x1 = @min(x + w, @as(i32, DESK_W));
        const y1 = @min(y + h, @as(i32, DESK_H));
        if (x0 >= x1 or y0 >= y1) return;
        var py = y0;
        while (py < y1) : (py += 1) {
            const row = buf[@as(usize, @intCast(py)) * pitch ..];
            @memset(row[@intCast(x0)..@intCast(x1)], col);
        }
    }

    fn strokeBox(buf: [*]u32, pitch: usize, x: i32, y: i32, w: i32, h: i32, col: u32) void {
        fillBox(buf, pitch, x, y, w, 1, col);
        fillBox(buf, pitch, x, y + h - 1, w, 1, col);
        fillBox(buf, pitch, x, y, 1, h, col);
        fillBox(buf, pitch, x + w - 1, y, 1, h, col);
    }

    fn drawText(buf: [*]u32, pitch: usize, x: i32, y: i32, txt: []const u8, col: u32) void {
        console_mod.drawStringSans(buf, pitch, DESK_W, DESK_H, x, y, txt, col, 1);
    }

    /// Bauhaus / Braun Geometric Instrument Icons (48x48)
    fn drawAppIcon(buf: [*]u32, pitch: usize, icon_id: u8, ix: i32, iy: i32) void {
        const sz: i32 = 48;
        fillBox(buf, pitch, ix, iy, sz, sz, COL_PAPER_ALT);
        strokeBox(buf, pitch, ix, iy, sz, sz, COL_FRAME);

        switch (icon_id) {
            0 => {
                // Nexus 7: Warm Bone & Blueprint Steel prism on matte ink
                var ty: i32 = 0;
                while (ty < 24) : (ty += 1) {
                    const half = @divTrunc(ty * 15, 24);
                    const y = iy + 11 + ty;
                    putPx(buf, pitch, ix + 24 - half, y, COL_INK);
                    putPx(buf, pitch, ix + 24 - half + 1, y, COL_COBALT);
                    putPx(buf, pitch, ix + 24 + half, y, COL_INK);
                    putPx(buf, pitch, ix + 24 + half - 1, y, COL_COBALT);
                }
                fillBox(buf, pitch, ix + 9, iy + 35, 31, 2, COL_RED);
            },
            1 => {
                // TV Calib: Crisp Red outer / Pine inner frame + Braun studio stripes
                strokeBox(buf, pitch, ix + 4, iy + 4, sz - 8, sz - 8, COL_RED);
                strokeBox(buf, pitch, ix + 5, iy + 5, sz - 10, sz - 10, COL_PINE);
                const bars = [_]u32{ COL_INK, COL_OCHRE, COL_COBALT, COL_PINE, COL_RED, COL_MUTED };
                var bx: i32 = 0;
                while (bx < 34) : (bx += 1) {
                    const col = bars[@min(@as(usize, @intCast(@divTrunc(bx * 6, 34))), 5)];
                    fillBox(buf, pitch, ix + 7 + bx, iy + 12, 1, 24, col);
                }
            },
            2 => {
                // Monitor: 4-Core Multikernel instrument bars (Core 3 in Braun Vermilion!)
                fillBox(buf, pitch, ix + 8, iy + 24, 6, 15, COL_INK);
                fillBox(buf, pitch, ix + 17, iy + 16, 6, 23, COL_COBALT);
                fillBox(buf, pitch, ix + 26, iy + 20, 6, 19, COL_PINE);
                fillBox(buf, pitch, ix + 35, iy + 10, 6, 29, COL_RED);
                fillBox(buf, pitch, ix + 6, iy + 40, 36, 2, COL_MUTED);
            },
            3 => {
                // Exploit Test: Braun Vermilion precision target reticle
                strokeBox(buf, pitch, ix + 10, iy + 10, 28, 28, COL_RED);
                strokeBox(buf, pitch, ix + 11, iy + 11, 26, 26, COL_RED);
                fillBox(buf, pitch, ix + 23, iy + 6, 2, 36, COL_INK);
                fillBox(buf, pitch, ix + 6, iy + 23, 36, 2, COL_INK);
                fillBox(buf, pitch, ix + 20, iy + 20, 8, 8, COL_RED);
            },
            else => {
                // Reboot: Braun minimal geometric power switch
                strokeBox(buf, pitch, ix + 12, iy + 12, 24, 24, COL_INK);
                strokeBox(buf, pitch, ix + 13, iy + 13, 22, 22, COL_INK);
                fillBox(buf, pitch, ix + 19, iy + 9, 10, 8, COL_PAPER_ALT);
                fillBox(buf, pitch, ix + 23, iy + 7, 2, 16, COL_OCHRE);
            },
        }
    }

    fn drawWindowChrome(buf: [*]u32, pitch: usize, win: *const Window, active: bool) void {
        // Hard 4px matte drop-shadow
        fillBox(buf, pitch, win.x + 4, win.y + 4, win.w, win.h, COL_SHADOW);
        // Anodized matte warm graphite body
        fillBox(buf, pitch, win.x, win.y, win.w, win.h, COL_PAPER);
        // Crisp machined aluminum border
        const bcol: u32 = if (active) COL_MUTED else COL_FRAME;
        strokeBox(buf, pitch, win.x, win.y, win.w, win.h, bcol);
        strokeBox(buf, pitch, win.x + 1, win.y + 1, win.w - 2, win.h - 2, COL_HDR_ACT);

        // Matte title band (24px)
        const tb_col: u32 = if (active) COL_HDR_ACT else COL_HDR_DIM;
        fillBox(buf, pitch, win.x + 2, win.y + 2, win.w - 4, 23, tb_col);
        fillBox(buf, pitch, win.x + 2, win.y + 25, win.w - 4, 1, COL_RULE);
        // Single Braun Signal Vermilion active square indicator
        if (active) fillBox(buf, pitch, win.x + 9, win.y + 9, 8, 8, COL_RED);
        drawText(buf, pitch, win.x + 24, win.y + 6, win.title, if (active) COL_INK else COL_MUTED);

        // Close button [x]
        const cx = win.x + win.w - 22;
        const cy = win.y + 5;
        fillBox(buf, pitch, cx, cy, 16, 15, COL_PAPER_ALT);
        strokeBox(buf, pitch, cx, cy, 16, 15, COL_FRAME);
        drawText(buf, pitch, cx + 4, cy + 1, "x", COL_INK);
    }

    fn drawAppsWindow(self: *const Desktop, buf: [*]u32, pitch: usize, active: bool) void {
        const w = &self.win_apps;
        if (!w.visible) return;
        drawWindowChrome(buf, pitch, w, active);

        const sel_idx: usize = @min(@as(usize, self.selected_icon), ICONS.len - 1);

        for (ICONS) |ic| {
            const bx = w.x + ic.rel_x;
            const by = w.y + ic.rel_y;
            const is_sel = (sel_idx == ic.id);
            const is_hov = (self.hover_icon != null and self.hover_icon.? == ic.id);

            if (is_sel) {
                fillBox(buf, pitch, bx - 8, by - 6, 86, 76, COL_COBALT_TINT);
                strokeBox(buf, pitch, bx - 8, by - 6, 86, 76, COL_COBALT);
                fillBox(buf, pitch, bx - 8, by - 6, 86, 3, COL_RED);
            } else if (is_hov) {
                fillBox(buf, pitch, bx - 8, by - 6, 86, 76, COL_PAPER_ALT);
                strokeBox(buf, pitch, bx - 8, by - 6, 86, 76, COL_MUTED);
            }

            drawAppIcon(buf, pitch, ic.id, bx + 11, by);
            const lbl_w: i32 = @intCast(ic.label.len * 8);
            const lx = bx + 35 - @divTrunc(lbl_w, 2);
            drawText(buf, pitch, lx, by + 53, ic.label, if (is_sel) COL_COBALT else COL_INK);
        }

        // Sandbox `.rapp` strip
        fillBox(buf, pitch, w.x + 12, w.y + w.h - 68, w.w - 24, 1, COL_RULE);
        const rapp_y = w.y + w.h - 62;
        var chip_x = w.x + 14;
        var any_rapp = false;
        for (&app_loader.apps) |*a| {
            if (!a.used) continue;
            any_rapp = true;
            var cb: [36]u8 = undefined;
            const ctxt = std.fmt.bufPrint(&cb, "> {s} v{d}", .{ a.nameSlice(), a.version }) catch a.nameSlice();
            const cw: i32 = @intCast(ctxt.len * 8 + 14);
            if (chip_x + cw > w.x + w.w - 14) break;
            fillBox(buf, pitch, chip_x, rapp_y, cw, 20, COL_PINE_TINT);
            strokeBox(buf, pitch, chip_x, rapp_y, cw, 20, COL_PINE);
            drawText(buf, pitch, chip_x + 7, rapp_y + 3, ctxt, COL_PINE);
            chip_x += cw + 8;
        }
        if (!any_rapp) {
            drawText(buf, pitch, w.x + 14, rapp_y + 3, "USR Sandbox ready  |  ssh remox@remox.local -> fs-run / exploit", COL_MUTED);
        }

        // Contextual footer + Braun matte LAUNCH switch
        const sel = ICONS[sel_idx];
        const btn_w: i32 = 86;
        const btn_x = w.x + w.w - btn_w - 14;
        const btn_y = w.y + w.h - 32;
        fillBox(buf, pitch, btn_x, btn_y, btn_w, 24, COL_HDR_ACT);
        strokeBox(buf, pitch, btn_x, btn_y, btn_w, 24, COL_FRAME);
        fillBox(buf, pitch, btn_x, btn_y, 5, 24, COL_RED);
        drawText(buf, pitch, btn_x + 21, btn_y + 5, "LAUNCH", COL_INK);

        const max_chars = @min(sel.desc.len, 54);
        drawText(buf, pitch, w.x + 14, w.y + w.h - 27, sel.desc[0..max_chars], COL_INK);
    }

    fn drawSysWindow(self: *const Desktop, buf: [*]u32, pitch: usize, active: bool, info: *const DesktopInfo) void {
        const w = &self.win_sys;
        if (!w.visible) return;
        drawWindowChrome(buf, pitch, w, active);

        const lx = w.x + 14;
        var ly = w.y + 34;
        var b: [128]u8 = undefined;

        // === TOP BAND: 4-Core Barrelfish Multikernel Telemetry ===
        const mk_hdr = std.fmt.bufPrint(&b, "MULTIKERNEL 4-OS  |  QUANTUM {d}ms  |  SYSCALLS {d}  |  REMOXFS txg=#{d} ({d} files)", .{
            smp.quantum_ms, sched.syscall_count, remoxfs.fs.sb.txg, remoxfs.fs.sb.file_count,
        }) catch b[0..0];
        drawText(buf, pitch, lx, ly, mk_hdr, COL_INK);
        ly += 20;

        const tags = [_][]const u8{ "C0:UI ", "C1:USR", "C2:VLT", "C3:DBG" };
        var c: usize = 0;
        while (c < 4) : (c += 1) {
            const bx: i32 = lx + @as(i32, @intCast(c * 212));
            const online = smp.isCoreOnline(c);
            const pct = sched.core_stats[c].load_pct;
            const bar_w: i32 = 104;
            const clbl = std.fmt.bufPrint(&b, "{s} {d: >3}%", .{ tags[c], pct }) catch "C?";
            const tcol: u32 = if (c == 3) COL_RED else if (online) COL_INK else COL_MUTED;
            drawText(buf, pitch, bx, ly, clbl, tcol);
            fillBox(buf, pitch, bx + 90, ly + 2, bar_w, 10, COL_PAPER_ALT);
            strokeBox(buf, pitch, bx + 90, ly + 2, bar_w, 10, COL_FRAME);
            if (online) {
                const fill_w: i32 = if (c == 3) (bar_w - 2) else @divTrunc(@as(i32, pct) * (bar_w - 2), 100);
                const col: u32 = if (c == 3) COL_RED else if (pct > 75) COL_RED else if (pct > 25) COL_COBALT else COL_PINE;
                if (fill_w > 0) fillBox(buf, pitch, bx + 91, ly + 3, fill_w, 8, col);
            }
        }
        ly += 20;

        fillBox(buf, pitch, w.x + 12, ly, w.w - 24, 1, COL_RULE);
        ly += 8;

        // === SPLIT GRID: Left = Hardware Security Vault, Right = Process Table ===
        const split_x = w.x + 414;
        fillBox(buf, pitch, split_x, ly, 1, w.y + w.h - ly - 10, COL_RULE);

        var sy = ly;
        drawText(buf, pitch, lx, sy, "SECURITY VAULT & CORE 3 WATCHDOG", COL_COBALT);
        sy += 18;
        drawText(buf, pitch, lx, sy, "ISOLATION : ARMv7 USR/SVC + 16 MMU DOMAINS", COL_INK);
        sy += 16;
        drawText(buf, pitch, lx, sy, "SSH-2     : CURVE25519 + ED25519 + CHACHA20", COL_INK);
        sy += 16;
        const dbg_hb = @atomicLoad(u32, &multikernel.core_ticks[3], .acquire);
        const net_s = std.fmt.bufPrint(&b, "CORE 3 OS : IMMORTAL DEBUGGER ARMED (hb={d})", .{dbg_hb}) catch b[0..0];
        drawText(buf, pitch, lx, sy, net_s, COL_RED);
        sy += 16;
        const disp_s = std.fmt.bufPrint(&b, "NET/DISP  : remox.local ({d}.{d}.{d}.{d}) {d}x{d}", .{
            info.ip[0], info.ip[1], info.ip[2], info.ip[3], info.cal.activeW(), info.cal.activeH(),
        }) catch b[0..0];
        drawText(buf, pitch, lx, sy, disp_s, COL_MUTED);
        sy += 20;

        // Live Perimeter / Hardware MMU Trap Card
        const box_w: i32 = split_x - lx - 14;
        if (sched.sec_faults_blocked == 0) {
            fillBox(buf, pitch, lx, sy, box_w, 42, COL_PINE_TINT);
            strokeBox(buf, pitch, lx, sy, box_w, 42, COL_PINE);
            fillBox(buf, pitch, lx, sy, 5, 42, COL_PINE);
            drawText(buf, pitch, lx + 12, sy + 5, "PERIMETER CLEAN  (0 HARDWARE TRAPS)", COL_PINE);
            drawText(buf, pitch, lx + 12, sy + 22, "Click [Exploit] or run ssh -> crash0 / exploit", COL_MUTED);
        } else {
            fillBox(buf, pitch, lx, sy, box_w, 42, COL_RED_TINT);
            strokeBox(buf, pitch, lx, sy, box_w, 42, COL_RED);
            fillBox(buf, pitch, lx, sy, 6, 42, COL_RED);
            const kstr = sched.sec_last_kind[0..sched.sec_last_kind_len];
            const pstr = sched.sec_last_proc[0..sched.sec_last_proc_len];
            const t1 = std.fmt.bufPrint(&b, "TRAP x{d}: {s} KILLED PID {d} ({s})", .{
                sched.sec_faults_blocked, kstr, sched.sec_last_pid, pstr,
            }) catch b[0..0];
            drawText(buf, pitch, lx + 14, sy + 5, t1, COL_RED);
            const t2 = std.fmt.bufPrint(&b, "USR/D{d} -> DFAR=0x{X:0>8} FSR=0x{X:0>4} BLOCKED", .{
                sched.sec_last_domain, sched.sec_last_addr, sched.sec_last_fsr & 0xFFFF,
            }) catch b[0..0];
            drawText(buf, pitch, lx + 14, sy + 22, t2, COL_INK);
        }

        // Right Column: Live Process Table
        const rx = split_x + 14;
        var py = ly;
        drawText(buf, pitch, rx, py, "PID  ST   RING    CPU  C  PROCESS", COL_COBALT);
        py += 18;
        var shown: usize = 0;
        for (&sched.procs) |*p| {
            if (p.state == .unused or p.pid == 0) continue;
            if (shown >= 7) break;
            const core_ch: u8 = if (p.running_core < 4) ('0' + p.running_core) else '-';
            var rbuf: [8]u8 = undefined;
            const ring = if (p.core_affinity == 3)
                "OS3/DB"
            else if (p.is_kernel)
                "KRN/D0"
            else
                (std.fmt.bufPrint(&rbuf, "USR/D{d}", .{p.domain_id}) catch "USR   ");
            const pl = std.fmt.bufPrint(&b, "{d: >3}  {s} {s:<6} {d: >3}%  {c}  {s}", .{
                p.pid, p.state.shortName(), ring, p.cpu_pct, core_ch, p.nameSlice(),
            }) catch b[0..0];
            const pcol: u32 = if (p.state == .zombie) COL_RED else if (p.core_affinity == 3) COL_RED else if (!p.is_kernel) COL_PINE else COL_INK;
            drawText(buf, pitch, rx, py, pl, pcol);
            py += 16;
            shown += 1;
        }
    }

    fn drawCursor(self: *const Desktop, buf: [*]u32, pitch: usize) void {
        var cy: usize = 0;
        while (cy < CURSOR_H) : (cy += 1) {
            var cx: usize = 0;
            while (cx < CURSOR_W) : (cx += 1) {
                const v = CURSOR_BMP[cy][cx];
                if (v == 0) continue;
                const col: u32 = if (v == 1) 0xFF0A_0A09 else COL_INK;
                putPx(buf, pitch, self.cursor_x + @as(i32, @intCast(cx)), self.cursor_y + @as(i32, @intCast(cy)), col);
            }
        }
    }

    pub fn render(self: *Desktop, info: *const DesktopInfo, stats: *net_mod.LiveStats) void {
        if (!self.fb.ok) return;

        const now = hw.nowUs();
        if (self.last_flip_us != 0 and (now -% self.last_flip_us) < 8_000) return;

        const buf: [*]u32 = &desk_canvas;
        const pitch: usize = DESK_W;

        const fw: i32 = @intCast(@max(info.cal.fb_w, 1));
        const fh: i32 = @intCast(@max(info.cal.fb_h, 1));
        const ml: i32 = @divTrunc(info.cal.left * @as(i32, DESK_W), fw);
        const mr: i32 = @divTrunc(info.cal.right * @as(i32, DESK_W), fw);
        const mt: i32 = @divTrunc(info.cal.top * @as(i32, DESK_H), fh);
        const mb: i32 = @divTrunc(info.cal.bottom * @as(i32, DESK_H), fh);
        const vis_x0 = ml;
        const vis_y0 = mt;
        const vis_x1 = @as(i32, DESK_W) - mr;
        const vis_y1 = @as(i32, DESK_H) - mb;

        // 1. Warm Matte Stone Architectural Desk (pure OLED black outside calibrated margins)
        var y: i32 = 0;
        while (y < DESK_H) : (y += 1) {
            const row = buf[@as(usize, @intCast(y)) * pitch ..][0..DESK_W];
            if (y < vis_y0 or y >= vis_y1) {
                @memset(row, 0xFF00_0000);
                continue;
            }
            if (vis_x0 > 0) @memset(row[0..@intCast(vis_x0)], 0xFF00_0000);
            if (vis_x1 < DESK_W) @memset(row[@intCast(vis_x1)..DESK_W], 0xFF00_0000);
            const tick_y = (@rem(y - vis_y0, 32) == 0);
            var x = vis_x0;
            while (x < vis_x1) : (x += 1) {
                row[@intCast(x)] = if (tick_y and @rem(x - vis_x0, 32) == 0) COL_TICK else COL_STONE;
            }
        }

        // 2. Matte Charcoal Instrument Top Bar (26px tall, single Braun Vermilion bar!)
        const bar_h: i32 = 26;
        fillBox(buf, pitch, vis_x0, vis_y0, vis_x1 - vis_x0, bar_h, COL_HDR_ACT);
        fillBox(buf, pitch, vis_x0, vis_y0, 8, bar_h, COL_RED);
        fillBox(buf, pitch, vis_x0, vis_y0 + bar_h - 1, vis_x1 - vis_x0, 1, COL_RULE);

        var b: [140]u8 = undefined;
        drawText(buf, pitch, vis_x0 + 16, vis_y0 + 6, "REMOX 1.7  |  [Deck]  [Monitor]  [Calib]  [Nexus 7]", COL_INK);

        const right_bar = std.fmt.bufPrint(&b, "remox.local  |  4-OS  |  SSH-2  |  {d}s", .{
            now / 1_000_000,
        }) catch b[0..0];
        const rx = @max(vis_x1 - @as(i32, @intCast(right_bar.len * 8)) - 14, vis_x0 + 440);
        drawText(buf, pitch, rx, vis_y0 + 6, right_bar, COL_MUTED);

        // 3. Draw Swiss Paper sheets in Z-order
        if (self.front_win == 0) {
            self.drawSysWindow(buf, pitch, false, info);
            self.drawAppsWindow(buf, pitch, true);
        } else {
            self.drawAppsWindow(buf, pitch, false);
            self.drawSysWindow(buf, pitch, true, info);
        }

        // 4. Crisp Ink-Black Pointer
        self.drawCursor(buf, pitch);

        // 5. Atomic Triple-Buffer copy + flip!
        const num_pages: u32 = if (self.fb.virt_height >= self.fb.height * 3) 3 else if (self.double_buf) 2 else 1;
        const draw_page: u32 = (self.page + 1) % num_pages;
        const page_addr = self.fb.arm_addr + @as(usize, draw_page) * @as(usize, self.fb.height) * @as(usize, self.fb.pitch);
        const fb_dst: [*]u32 = @ptrFromInt(page_addr);
        const fb_pitch_u32: usize = @as(usize, self.fb.pitch) / 4;

        if (fb_pitch_u32 == DESK_W) {
            @memcpy(fb_dst[0 .. DESK_W * DESK_H], &desk_canvas);
        } else {
            var ry: usize = 0;
            while (ry < DESK_H) : (ry += 1) {
                @memcpy(fb_dst[ry * fb_pitch_u32 ..][0..DESK_W], desk_canvas[ry * DESK_W ..][0..DESK_W]);
            }
        }
        hw.dsb();

        if (self.double_buf) {
            self.page = draw_page;
            _ = mailbox.setVirtualOffset(0, self.page * self.fb.height);
        }
        self.last_flip_us = hw.nowUs();
        stats.fb_base_addr = self.fb.arm_addr;
        stats.fb_arm_addr = page_addr;
        stats.fb_width = self.fb.width;
        stats.fb_height = self.fb.height;
        stats.fb_virt_height = self.fb.virt_height;
        stats.fb_pitch = self.fb.pitch;
        self.dirty = false;
    }

    fn hitRect(px: i32, py: i32, x: i32, y: i32, w: i32, h: i32) bool {
        return px >= x and px < x + w and py >= y and py < y + h;
    }

    fn activateIcon(self: *Desktop, icon_id: u8) AppChoice {
        return switch (icon_id) {
            0 => .launch_nexus7,
            1 => .launch_testcard,
            2 => {
                self.win_sys.visible = true;
                self.front_win = 1;
                self.dirty = true;
                return .none;
            },
            3 => {
                self.last_spawn_pid = app_loader.launchRogueExploitTest();
                self.win_sys.visible = true;
                self.dirty = true;
                return .none;
            },
            4 => .reboot_rover,
            else => .none,
        };
    }

    pub fn handleHid(self: *Desktop, ev: usb_eth.HidEvent, cal: *const testcard.CalibRect) AppChoice {
        const fw: i32 = @intCast(@max(cal.fb_w, 1));
        const fh: i32 = @intCast(@max(cal.fb_h, 1));
        const ml: i32 = @divTrunc(cal.left * @as(i32, DESK_W), fw);
        const mr: i32 = @divTrunc(cal.right * @as(i32, DESK_W), fw);
        const mt: i32 = @divTrunc(cal.top * @as(i32, DESK_H), fh);
        const mb: i32 = @divTrunc(cal.bottom * @as(i32, DESK_H), fh);

        switch (ev.key_pressed) {
            0 => {},
            0x4F, 0x2B => {
                self.selected_icon = (self.selected_icon + 1) % @as(u8, ICONS.len);
                self.win_apps.visible = true;
                self.front_win = 0;
                self.dirty = true;
            },
            0x50 => {
                self.selected_icon = if (self.selected_icon == 0) @as(u8, ICONS.len - 1) else self.selected_icon - 1;
                self.win_apps.visible = true;
                self.front_win = 0;
                self.dirty = true;
            },
            0x28, 0x2C => return self.activateIcon(self.selected_icon),
            0x1E => return self.activateIcon(0),
            0x1F, 0x06, 0x3A => return self.activateIcon(1),
            0x20 => return self.activateIcon(2),
            0x21 => return self.activateIcon(3),
            0x22 => return self.activateIcon(4),
            else => {},
        }

        if (ev.mouse_dx != 0 or ev.mouse_dy != 0) {
            self.cursor_x = std.math.clamp(self.cursor_x + ev.mouse_dx, ml, @as(i32, DESK_W) - mr - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + ev.mouse_dy, mt, @as(i32, DESK_H) - mb - 1);
            self.dirty = true;

            if (self.dragging_win) |dw| {
                const win: *Window = if (dw == 0) &self.win_apps else &self.win_sys;
                win.x = std.math.clamp(self.cursor_x - self.drag_off_x, ml, @as(i32, DESK_W) - mr - 60);
                win.y = std.math.clamp(self.cursor_y - self.drag_off_y, mt + 26, @as(i32, DESK_H) - mb - 30);
            }
        }

        var new_hover: ?u8 = null;
        if (self.win_apps.visible) {
            for (ICONS) |ic| {
                const bx = self.win_apps.x + ic.rel_x - 8;
                const by = self.win_apps.y + ic.rel_y - 6;
                if (hitRect(self.cursor_x, self.cursor_y, bx, by, 86, 76)) {
                    new_hover = ic.id;
                    break;
                }
            }
        }
        if (new_hover != self.hover_icon) {
            self.hover_icon = new_hover;
            self.dirty = true;
        }

        if ((ev.mouse_buttons & 1) == 0) {
            self.dragging_win = null;
        }

        if (ev.mouse_click_left) {
            const mx = self.cursor_x;
            const my = self.cursor_y;

            if (my >= mt and my < mt + 26) {
                if (mx >= ml + 125 and mx < ml + 190) {
                    self.win_apps.visible = true;
                    self.front_win = 0;
                    self.dirty = true;
                } else if (mx >= ml + 190 and mx < ml + 280) {
                    self.win_sys.visible = true;
                    self.front_win = 1;
                    self.dirty = true;
                } else if (mx >= ml + 280 and mx < ml + 355) {
                    return .launch_testcard;
                } else if (mx >= ml + 355 and mx < ml + 445) {
                    return .launch_nexus7;
                }
                return .none;
            }

            const order = if (self.front_win == 0) [2]u8{ 0, 1 } else [2]u8{ 1, 0 };
            for (order) |wid| {
                const win: *Window = if (wid == 0) &self.win_apps else &self.win_sys;
                if (!win.visible) continue;
                if (!hitRect(mx, my, win.x, win.y, win.w, win.h)) continue;

                self.front_win = wid;
                self.dirty = true;

                if (hitRect(mx, my, win.x + win.w - 22, win.y + 5, 16, 15)) {
                    win.visible = false;
                    return .none;
                }
                if (my < win.y + 25) {
                    self.dragging_win = wid;
                    self.drag_off_x = mx - win.x;
                    self.drag_off_y = my - win.y;
                    return .none;
                }

                if (wid == 0) {
                    const rapp_y = win.y + win.h - 62;
                    if (my >= rapp_y and my < rapp_y + 20) {
                        var chip_x = win.x + 14;
                        for (&app_loader.apps, 0..) |*a, sidx| {
                            if (!a.used) continue;
                            var cb: [36]u8 = undefined;
                            const ctxt = std.fmt.bufPrint(&cb, "> {s} v{d}", .{ a.nameSlice(), a.version }) catch a.nameSlice();
                            const cw: i32 = @intCast(ctxt.len * 8 + 14);
                            if (mx >= chip_x and mx < chip_x + cw) {
                                self.last_spawn_pid = app_loader.launchSlot(sidx);
                                self.dirty = true;
                                return .none;
                            }
                            chip_x += cw + 8;
                        }
                    }
                    const btn_x = win.x + win.w - 100;
                    const btn_y = win.y + win.h - 32;
                    if (hitRect(mx, my, btn_x, btn_y, 86, 24)) {
                        return self.activateIcon(self.selected_icon);
                    }
                    for (ICONS) |ic| {
                        const bx = win.x + ic.rel_x - 8;
                        const by = win.y + ic.rel_y - 6;
                        if (hitRect(mx, my, bx, by, 86, 76)) {
                            const now = hw.nowUs();
                            if (self.last_click_icon == ic.id and (now -% self.last_click_us) < 480_000) {
                                self.last_click_icon = 255;
                                return self.activateIcon(ic.id);
                            }
                            self.selected_icon = ic.id;
                            self.last_click_icon = ic.id;
                            self.last_click_us = now;
                            return .none;
                        }
                    }
                }
                return .none;
            }
        }
        return .none;
    }
};
