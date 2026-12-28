//! REMOX MovieOS Tactical Workstation GUI (960x540 -> 2x2 crisp 1080p on 65" LG CX OLED!).
//! Powered by our original clean-room `REMOX Sans` 8x14 geometric typeface (zero Klingon!)
//! and 100% REAL hardware telemetry: ARMv7 USR/SVC isolation, 16-domain MMU DACR traps,
//! 4-core SMP load meters, REMOXFS v1 CoW vault, and SSH-2 Curve25519/ChaCha20 status.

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

pub const DESK_W: u32 = 960;
pub const DESK_H: u32 = 540;

// Cached ARM RAM shadow framebuffer (~2 MB) -> single atomic burst copy, zero flicker!
pub var desk_canvas: [DESK_W * DESK_H]u32 align(32) = undefined;

// OLED Tactical MovieOS Palette
const COL_BG: u32 = 0xFF06_0A10;
const COL_GRID: u32 = 0xFF10_1C2B;
const COL_PANEL: u32 = 0xFF0B_121E;
const COL_PANEL_HI: u32 = 0xFF10_1B2C;
const COL_BAR: u32 = 0xFF0E_1726;
const COL_BORDER_ACT: u32 = 0xFF22_D3EE; // Electric cyan hairline
const COL_BORDER_DIM: u32 = 0xFF24_364D;
const COL_INK: u32 = 0xFFE8_F2FF;
const COL_MUTED: u32 = 0xFF7B_96B4;
const COL_CYAN: u32 = 0xFF22_D3EE;
const COL_EMERALD: u32 = 0xFF34_D399;
const COL_AMBER: u32 = 0xFFF5_9E0B;
const COL_CRIMSON: u32 = 0xFFFB_4868;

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
    .{ .id = 2, .label = "Sec Mon", .desc = "Focus Tactical Security & 4-Core SMP Monitor", .rel_x = 240, .rel_y = 36 },
    .{ .id = 3, .label = "Exploit", .desc = "Test ARMv7 USR/MMU trap (targets kernel 0x8000)", .rel_x = 348, .rel_y = 36 },
    .{ .id = 4, .label = "Reboot", .desc = "Clean hardware watchdog reboot to SD ROM", .rel_x = 456, .rel_y = 36 },
};

// Sleek high-contrast tactical arrow cursor (12x18)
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

    win_apps: Window = .{ .x = 30, .y = 46, .w = 576, .h = 196, .title = "COMMAND DECK // APPS & SANDBOX", .visible = true },
    win_sys: Window = .{ .x = 30, .y = 252, .w = 880, .h = 256, .title = "SECURITY VAULT & 4-CORE SMP MONITOR", .visible = true },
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

        // Always reset clean geometry & selection on first init (eliminates any stale state!)
        if (!self.initialized) {
            self.initialized = true;
            self.selected_icon = 0;
            self.hover_icon = null;
            self.front_win = 0;
            self.last_click_icon = 255;
            self.cursor_x = ml + @divTrunc(vis_w, 2);
            self.cursor_y = mt + @divTrunc(vis_h, 2);
            const panel_w = @min(vis_w - 24, 886);
            self.win_apps = .{
                .x = ml + 12,
                .y = mt + 34,
                .w = @min(panel_w, 578),
                .h = 194,
                .title = "COMMAND DECK // APPS & USR SANDBOX",
                .visible = true,
            };
            self.win_sys = .{
                .x = ml + 12,
                .y = mt + 238,
                .w = panel_w,
                .h = @min(vis_h - 246, 260),
                .title = "TACTICAL SECURITY VAULT & 4-CORE SMP MONITOR",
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

    /// Sleek geometric OLED icons (48x48)
    fn drawAppIcon(buf: [*]u32, pitch: usize, icon_id: u8, ix: i32, iy: i32) void {
        const sz: i32 = 48;
        fillBox(buf, pitch, ix, iy, sz, sz, 0xFF09_101B);
        strokeBox(buf, pitch, ix, iy, sz, sz, 0xFF1F_344D);

        switch (icon_id) {
            0 => {
                // Nexus 7: Andromeda glowing cyan/violet prism
                var ty: i32 = 0;
                while (ty < 24) : (ty += 1) {
                    const half = @divTrunc(ty * 15, 24);
                    const y = iy + 11 + ty;
                    putPx(buf, pitch, ix + 24 - half, y, COL_CYAN);
                    putPx(buf, pitch, ix + 24 - half + 1, y, 0xFF81_8CF8);
                    putPx(buf, pitch, ix + 24 + half, y, COL_CYAN);
                    putPx(buf, pitch, ix + 24 + half - 1, y, 0xFF81_8CF8);
                }
                fillBox(buf, pitch, ix + 9, iy + 35, 31, 2, COL_CYAN);
            },
            1 => {
                // TV Calib: 1px red/green precision frame + color bars
                strokeBox(buf, pitch, ix + 4, iy + 4, sz - 8, sz - 8, 0xFFFF_0000);
                strokeBox(buf, pitch, ix + 5, iy + 5, sz - 10, sz - 10, 0xFF00_FF00);
                const bars = [_]u32{ 0xFFE2_E8F0, 0xFFFACC15, 0xFF22_D3EE, 0xFF34_D399, 0xFFE8_79F9, 0xFFFB_4868, 0xFF3B_82F6 };
                var bx: i32 = 0;
                while (bx < 34) : (bx += 1) {
                    const col = bars[@min(@as(usize, @intCast(@divTrunc(bx * 7, 34))), 6)];
                    fillBox(buf, pitch, ix + 7 + bx, iy + 12, 1, 24, col);
                }
            },
            2 => {
                // Sec Mon: emerald tactical shield + 4-core telemetry bars
                fillBox(buf, pitch, ix + 9, iy + 26, 6, 12, COL_CYAN);
                fillBox(buf, pitch, ix + 18, iy + 18, 6, 20, COL_EMERALD);
                fillBox(buf, pitch, ix + 27, iy + 12, 6, 26, COL_EMERALD);
                fillBox(buf, pitch, ix + 36, iy + 22, 5, 16, COL_AMBER);
                fillBox(buf, pitch, ix + 7, iy + 39, 34, 1, COL_MUTED);
            },
            3 => {
                // Exploit Test: crimson tactical target reticle (tests real hardware MMU trap!)
                strokeBox(buf, pitch, ix + 10, iy + 10, 28, 28, COL_CRIMSON);
                strokeBox(buf, pitch, ix + 16, iy + 16, 16, 16, COL_AMBER);
                fillBox(buf, pitch, ix + 23, iy + 6, 2, 36, COL_CRIMSON);
                fillBox(buf, pitch, ix + 6, iy + 23, 36, 2, COL_CRIMSON);
                fillBox(buf, pitch, ix + 21, iy + 21, 6, 6, 0xFFFF_FFFF);
            },
            else => {
                // Reboot: sleek amber power arc
                strokeBox(buf, pitch, ix + 13, iy + 13, 22, 22, COL_AMBER);
                strokeBox(buf, pitch, ix + 14, iy + 14, 20, 20, COL_AMBER);
                fillBox(buf, pitch, ix + 20, iy + 10, 8, 8, 0xFF09_101B);
                fillBox(buf, pitch, ix + 23, iy + 8, 2, 14, COL_INK);
            },
        }
    }

    fn drawWindowChrome(buf: [*]u32, pitch: usize, win: *const Window, active: bool) void {
        // Dark translucent-feel OLED panel body
        fillBox(buf, pitch, win.x, win.y, win.w, win.h, COL_PANEL);
        const bcol = if (active) COL_BORDER_ACT else COL_BORDER_DIM;
        strokeBox(buf, pitch, win.x, win.y, win.w, win.h, bcol);

        // MovieOS tactical corner brackets (6px bright L-accents on all 4 corners!)
        const ccol = if (active) COL_CYAN else 0xFF3E_5878;
        fillBox(buf, pitch, win.x, win.y, 8, 2, ccol);
        fillBox(buf, pitch, win.x, win.y, 2, 8, ccol);
        fillBox(buf, pitch, win.x + win.w - 8, win.y, 8, 2, ccol);
        fillBox(buf, pitch, win.x + win.w - 2, win.y, 2, 8, ccol);
        fillBox(buf, pitch, win.x, win.y + win.h - 2, 8, 2, ccol);
        fillBox(buf, pitch, win.x, win.y + win.h - 8, 2, 8, ccol);
        fillBox(buf, pitch, win.x + win.w - 8, win.y + win.h - 2, 8, 2, ccol);
        fillBox(buf, pitch, win.x + win.w - 2, win.y + win.h - 8, 2, 8, ccol);

        // Header strip (24px)
        fillBox(buf, pitch, win.x + 1, win.y + 1, win.w - 2, 23, if (active) COL_PANEL_HI else 0xFF0D_1522);
        fillBox(buf, pitch, win.x + 1, win.y + 24, win.w - 2, 1, bcol);
        // Active status indicator dot
        fillBox(buf, pitch, win.x + 10, win.y + 9, 6, 6, if (active) COL_EMERALD else COL_MUTED);
        drawText(buf, pitch, win.x + 22, win.y + 6, win.title, if (active) COL_INK else COL_MUTED);

        // Close button [X]
        const cx = win.x + win.w - 22;
        const cy = win.y + 5;
        fillBox(buf, pitch, cx, cy, 16, 15, 0xFF16_2234);
        strokeBox(buf, pitch, cx, cy, 16, 15, bcol);
        drawText(buf, pitch, cx + 4, cy + 1, "x", COL_INK);
    }

    fn drawAppsWindow(self: *const Desktop, buf: [*]u32, pitch: usize, active: bool) void {
        const w = &self.win_apps;
        if (!w.visible) return;
        drawWindowChrome(buf, pitch, w, active);

        const sel_idx: usize = @min(@as(usize, self.selected_icon), ICONS.len - 1);

        // 5 sleek geometric icons
        for (ICONS) |ic| {
            const bx = w.x + ic.rel_x;
            const by = w.y + ic.rel_y;
            const is_sel = (sel_idx == ic.id);
            const is_hov = (self.hover_icon != null and self.hover_icon.? == ic.id);

            if (is_sel) {
                fillBox(buf, pitch, bx - 8, by - 6, 86, 76, 0xFF13_2840);
                strokeBox(buf, pitch, bx - 8, by - 6, 86, 76, COL_CYAN);
            } else if (is_hov) {
                fillBox(buf, pitch, bx - 8, by - 6, 86, 76, 0xFF0F_1D30);
                strokeBox(buf, pitch, bx - 8, by - 6, 86, 76, 0xFF34_5478);
            }

            drawAppIcon(buf, pitch, ic.id, bx + 11, by);
            const lbl_w: i32 = @intCast(ic.label.len * 8);
            const lx = bx + 35 - @divTrunc(lbl_w, 2);
            drawText(buf, pitch, lx, by + 53, ic.label, if (is_sel) COL_CYAN else COL_INK);
        }

        // Sandbox `.rapp` chips row
        fillBox(buf, pitch, w.x + 10, w.y + w.h - 68, w.w - 20, 1, 0xFF1A_2C42);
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
            fillBox(buf, pitch, chip_x, rapp_y, cw, 20, 0xFF0C_2A22);
            strokeBox(buf, pitch, chip_x, rapp_y, cw, 20, COL_EMERALD);
            drawText(buf, pitch, chip_x + 7, rapp_y + 3, ctxt, COL_EMERALD);
            chip_x += cw + 8;
        }
        if (!any_rapp) {
            drawText(buf, pitch, w.x + 14, rapp_y + 3, "USR Sandbox: ready (ssh remox@remox.local -> fs-run / exploit)", COL_MUTED);
        }

        // Bottom context bar + crisp Launch button (guaranteed non-overlapping!)
        const sel = ICONS[sel_idx];
        const btn_w: i32 = 86;
        const btn_x = w.x + w.w - btn_w - 14;
        const btn_y = w.y + w.h - 32;
        fillBox(buf, pitch, btn_x, btn_y, btn_w, 24, 0xFF0E_3A52);
        strokeBox(buf, pitch, btn_x, btn_y, btn_w, 24, COL_CYAN);
        drawText(buf, pitch, btn_x + 19, btn_y + 5, "LAUNCH", COL_INK);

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

        // === TOP ROW: Live 4-Core SMP Telemetry Bars ===
        const smp_hdr = std.fmt.bufPrint(&b, "SMP CORES: {d}/4 ONLINE  |  QUANTUM: {d}ms  |  SYSCALLS: {d}  |  REMOXFS txg=#{d} ({d} files)", .{
            smp.online_core_count, smp.quantum_ms, sched.syscall_count, remoxfs.fs.sb.txg, remoxfs.fs.sb.file_count,
        }) catch b[0..0];
        drawText(buf, pitch, lx, ly, smp_hdr, COL_CYAN);
        ly += 20;

        var c: usize = 0;
        while (c < 4) : (c += 1) {
            const bx: i32 = lx + @as(i32, @intCast(c * 212));
            const online = smp.isCoreOnline(c);
            const pct = sched.core_stats[c].load_pct;
            const bar_w: i32 = 132;
            const clbl = std.fmt.bufPrint(&b, "C{d} {d: >3}%", .{ c, pct }) catch "C?";
            drawText(buf, pitch, bx, ly, clbl, if (online) COL_INK else COL_MUTED);
            fillBox(buf, pitch, bx + 62, ly + 2, bar_w, 10, 0xFF0E_1928);
            strokeBox(buf, pitch, bx + 62, ly + 2, bar_w, 10, 0xFF22_3852);
            if (online) {
                const fill_w: i32 = @divTrunc(@as(i32, pct) * (bar_w - 2), 100);
                const col: u32 = if (pct > 75) COL_CRIMSON else if (pct > 30) COL_CYAN else COL_EMERALD;
                if (fill_w > 0) fillBox(buf, pitch, bx + 63, ly + 3, fill_w, 8, col);
            }
        }
        ly += 20;

        fillBox(buf, pitch, w.x + 12, ly, w.w - 24, 1, 0xFF1A_2C42);
        ly += 8;

        // === SPLIT VIEW: Left = Security Vault, Right = Live Process Table ===
        const split_x = w.x + 414;
        fillBox(buf, pitch, split_x, ly, 1, w.y + w.h - ly - 10, 0xFF1A_2C42);

        // Left: Hardware Security Vault
        var sy = ly;
        drawText(buf, pitch, lx, sy, "HARDWARE SECURITY VAULT", COL_EMERALD);
        sy += 18;
        drawText(buf, pitch, lx, sy, "ISOLATION : ARMv7 USR/SVC + 16 MMU DOMAINS", COL_INK);
        sy += 16;
        drawText(buf, pitch, lx, sy, "SSH-2     : CURVE25519 + ED25519 + CHACHA20", COL_INK);
        sy += 16;
        const net_s = std.fmt.bufPrint(&b, "NETWORK   : remox.local ({d}.{d}.{d}.{d} / IPv6)", .{
            info.ip[0], info.ip[1], info.ip[2], info.ip[3],
        }) catch b[0..0];
        drawText(buf, pitch, lx, sy, net_s, COL_MUTED);
        sy += 16;
        const disp_s = std.fmt.bufPrint(&b, "DISPLAY   : {d}x{d} OLED  AUDIO:{s}  {d}MHz", .{
            info.cal.activeW(), info.cal.activeH(), info.hdmi_status, info.arm_mhz,
        }) catch b[0..0];
        drawText(buf, pitch, lx, sy, disp_s, COL_MUTED);
        sy += 20;

        // Live Intrusion Trap Box (turns crimson when Cortex-A7 silicon kills a rogue process!)
        const box_w: i32 = split_x - lx - 14;
        if (sched.sec_faults_blocked == 0) {
            fillBox(buf, pitch, lx, sy, box_w, 42, 0xFF0A_241C);
            strokeBox(buf, pitch, lx, sy, box_w, 42, COL_EMERALD);
            drawText(buf, pitch, lx + 10, sy + 5, "PERIMETER STATUS: CLEAN (0 TRAPS)", COL_EMERALD);
            drawText(buf, pitch, lx + 10, sy + 22, "Click [Exploit] icon to test MMU fault trap", COL_MUTED);
        } else {
            fillBox(buf, pitch, lx, sy, box_w, 42, 0xFF2B_0D18);
            strokeBox(buf, pitch, lx, sy, box_w, 42, COL_CRIMSON);
            const kstr = sched.sec_last_kind[0..sched.sec_last_kind_len];
            const pstr = sched.sec_last_proc[0..sched.sec_last_proc_len];
            const t1 = std.fmt.bufPrint(&b, "TRAP x{d}: {s} KILLED PID {d} ({s})", .{
                sched.sec_faults_blocked, kstr, sched.sec_last_pid, pstr,
            }) catch b[0..0];
            drawText(buf, pitch, lx + 10, sy + 5, t1, COL_CRIMSON);
            const t2 = std.fmt.bufPrint(&b, "USR/D{d} -> DFAR=0x{X:0>8} FSR=0x{X:0>4} BLOCKED!", .{
                sched.sec_last_domain, sched.sec_last_addr, sched.sec_last_fsr & 0xFFFF,
            }) catch b[0..0];
            drawText(buf, pitch, lx + 10, sy + 22, t2, COL_AMBER);
        }

        // Right: Live Process Table with Ring/Domain Badges!
        const rx = split_x + 14;
        var py = ly;
        drawText(buf, pitch, rx, py, "PID  ST   RING    CPU  C  PROCESS", COL_CYAN);
        py += 18;
        var shown: usize = 0;
        for (&sched.procs) |*p| {
            if (p.state == .unused or p.pid == 0) continue;
            if (shown >= 7) break;
            const core_ch: u8 = if (p.running_core < 4) ('0' + p.running_core) else '-';
            var rbuf: [8]u8 = undefined;
            const ring = if (p.is_kernel) "KRN/D0" else (std.fmt.bufPrint(&rbuf, "USR/D{d}", .{p.domain_id}) catch "USR   ");
            const pl = std.fmt.bufPrint(&b, "{d: >3}  {s} {s:<6} {d: >3}%  {c}  {s}", .{
                p.pid, p.state.shortName(), ring, p.cpu_pct, core_ch, p.nameSlice(),
            }) catch b[0..0];
            const pcol: u32 = if (p.state == .zombie) COL_CRIMSON else if (!p.is_kernel) COL_EMERALD else if (p.state == .running) COL_INK else COL_MUTED;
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
                const col: u32 = if (v == 1) 0xFF00_0000 else COL_CYAN;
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

        // 1. Deep Obsidian OLED Canvas with subtle 24px tactical precision grid
        var y: i32 = 0;
        while (y < DESK_H) : (y += 1) {
            const row = buf[@as(usize, @intCast(y)) * pitch ..][0..DESK_W];
            if (y < vis_y0 or y >= vis_y1) {
                @memset(row, 0xFF00_0000);
                continue;
            }
            if (vis_x0 > 0) @memset(row[0..@intCast(vis_x0)], 0xFF00_0000);
            if (vis_x1 < DESK_W) @memset(row[@intCast(vis_x1)..DESK_W], 0xFF00_0000);
            const grid_y = (@rem(y - vis_y0, 24) == 0);
            var x = vis_x0;
            while (x < vis_x1) : (x += 1) {
                row[@intCast(x)] = if (grid_y and @rem(x - vis_x0, 24) == 0) COL_GRID else COL_BG;
            }
        }

        // 2. Top Tactical Command Bar (26px tall, REMOX Sans 8x14!)
        const bar_h: i32 = 26;
        fillBox(buf, pitch, vis_x0, vis_y0, vis_x1 - vis_x0, bar_h, COL_BAR);
        fillBox(buf, pitch, vis_x0, vis_y0 + bar_h - 1, vis_x1 - vis_x0, 1, COL_CYAN);

        var b: [140]u8 = undefined;
        drawText(buf, pitch, vis_x0 + 10, vis_y0 + 6, "REMOX v1.6  |  [Deck]  [Monitor]  [Calib]  [Nexus 7]", COL_INK);

        const right_bar = std.fmt.bufPrint(&b, "remox.local  |  SSH-2  |  MMU:LOCKED  |  {d}s", .{
            now / 1_000_000,
        }) catch b[0..0];
        const rx = @max(vis_x1 - @as(i32, @intCast(right_bar.len * 8)) - 12, vis_x0 + 440);
        drawText(buf, pitch, rx, vis_y0 + 6, right_bar, COL_EMERALD);

        // 3. Draw windows in Z-order
        if (self.front_win == 0) {
            self.drawSysWindow(buf, pitch, false, info);
            self.drawAppsWindow(buf, pitch, true);
        } else {
            self.drawAppsWindow(buf, pitch, false);
            self.drawSysWindow(buf, pitch, true, info);
        }

        // 4. Crisp Cyan Pointer on top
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
                // Live hardware security test: launch USR-mode exploit -> instant silicon MMU trap!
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
            0x21 => return self.activateIcon(3), // '4' -> Live Exploit MMU Trap Test!
            0x22 => return self.activateIcon(4), // '5' -> Reboot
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

            // Top Command Bar quick actions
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
