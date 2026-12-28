//! REMO Desktop — Original Xerox PARC / HCI-inspired bare-metal windowing GUI.
//! Design principles:
//!   - Fitts's Law infinite-edge top system bar anchored to calibrated visible edge
//!   - Direct manipulation: draggable paper-white windows (Xerox Star heritage)
//!   - Spatial memory: 32x32 procedural pixel-art application icons with hover/select/double-click
//!   - Visibility of system status: live System Inspector window + bottom context hint bar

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

pub const DESK_W: u32 = 960;
pub const DESK_H: u32 = 540;

// Cached ARM RAM shadow framebuffer (~2 MB) so all multi-pass drawing happens at full L1/L2
// speed (<1ms) and is blitted cleanly in a single burst with zero flicker or tearing!
pub var desk_canvas: [DESK_W * DESK_H]u32 align(32) = undefined;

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
    .{ .id = 0, .label = "Nexus 7", .desc = "Andromeda 1994 Amiga AGA demo (5x ESC or 5x L+R exit)", .rel_x = 40, .rel_y = 44 },
    .{ .id = 1, .label = "TV Calib", .desc = "1920x1080 broadcast test card (1px green/red border)", .rel_x = 176, .rel_y = 44 },
    .{ .id = 2, .label = "Sys Info", .desc = "Focus the live Mars Rover Hardware & Network Inspector", .rel_x = 312, .rel_y = 44 },
    .{ .id = 3, .label = "Reboot", .desc = "Clean hardware watchdog reboot back to Golden SD ROM", .rel_x = 448, .rel_y = 44 },
};

// Crisp 12x18 Xerox-inspired pointed arrow cursor (0=transparent, 1=black outline, 2=white fill)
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
    fb: mailbox.Framebuffer = undefined,
    page: u32 = 0,
    double_buf: bool = false,
    cursor_x: i32 = 240,
    cursor_y: i32 = 200,
    selected_icon: u8 = 0,
    hover_icon: ?u8 = null,
    last_click_us: u64 = 0,
    last_click_icon: u8 = 255,

    // Draggable windows (0 = Applications, 1 = System Inspector & SMP Monitor)
    win_apps: Window = .{ .x = 46, .y = 48, .w = 576, .h = 202, .title = "Applications & Live .RAPP Registry", .visible = true },
    win_sys: Window = .{ .x = 326, .y = 264, .w = 590, .h = 248, .title = "REMOX SMP Monitor & System Inspector", .visible = true },
    front_win: u8 = 0, // 0 = apps on top, 1 = sys on top
    dragging_win: ?u8 = null,
    drag_off_x: i32 = 0,
    drag_off_y: i32 = 0,
    last_flip_us: u64 = 0,
    last_spawn_pid: u32 = 0,
    dirty: bool = true,

    pub fn enter(self: *Desktop, cal: *const testcard.CalibRect) bool {
        // Triple-buffered 960x540 (6.2 MB inside 64 MB VC RAM) for zero-tear hardware VSync flips!
        self.fb = mailbox.initFramebufferPages(DESK_W, DESK_H, 3);
        if (!self.fb.ok) self.fb = mailbox.initFramebufferPages(DESK_W, DESK_H, 2);
        if (!self.fb.ok) return false;
        self.double_buf = (self.fb.virt_height >= self.fb.height * 2);
        self.page = 0;
        self.dragging_win = null;
        self.dirty = true;

        // Place windows nicely inside calibrated visible bounds on first entry
        const ml: i32 = @divTrunc(cal.left, 2);
        const mt: i32 = @divTrunc(cal.top, 2);
        if (self.win_apps.x < ml + 16) self.win_apps.x = ml + 28;
        if (self.win_apps.y < mt + 36) self.win_apps.y = mt + 44;
        if (self.win_sys.x < ml + 16) self.win_sys.x = ml + 28;
        if (self.win_sys.y < self.win_apps.y + self.win_apps.h + 14) {
            self.win_sys.y = self.win_apps.y + self.win_apps.h + 18;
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

    /// Procedural 32x32 crisp pixel-art icons (48x48 rendered tile with 1.5x/2x details)
    fn drawAppIcon(buf: [*]u32, pitch: usize, icon_id: u8, ix: i32, iy: i32) void {
        // 48x48 crisp icon badge frame
        const sz: i32 = 48;
        fillBox(buf, pitch, ix, iy, sz, sz, 0xFF10_1828);
        strokeBox(buf, pitch, ix, iy, sz, sz, 0xFF28_3850);

        switch (icon_id) {
            0 => {
                // Nexus 7: Deep space vortex + glowing Andromeda triangle!
                var dy: i32 = 4;
                while (dy < sz - 4) : (dy += 1) {
                    var dx: i32 = 4;
                    while (dx < sz - 4) : (dx += 1) {
                        const rx = dx - 24;
                        const ry = (dy - 26) * 2;
                        const r2 = rx * rx + ry * ry;
                        if (r2 < 360 and ((rx * rx + ry * ry) & 32) != 0) {
                            putPx(buf, pitch, ix + dx, iy + dy, if (r2 < 80) 0xFFA0_D8FF else 0xFF24_48B8);
                        }
                    }
                }
                // Classic Andromeda triangle prism
                var ty: i32 = 0;
                while (ty < 22) : (ty += 1) {
                    const half = @divTrunc(ty * 15, 22);
                    const y = iy + 11 + ty;
                    putPx(buf, pitch, ix + 24 - half, y, 0xFF60_F0FF);
                    putPx(buf, pitch, ix + 24 - half + 1, y, 0xFFB0_70FF);
                    putPx(buf, pitch, ix + 24 + half, y, 0xFF60_F0FF);
                    putPx(buf, pitch, ix + 24 + half - 1, y, 0xFFB0_70FF);
                }
                fillBox(buf, pitch, ix + 9, iy + 32, 31, 2, 0xFF60_F0FF);
            },
            1 => {
                // TV Calib: PM5544 color bars + circle + 1px RED outer / GREEN inner border!
                strokeBox(buf, pitch, ix + 3, iy + 3, sz - 6, sz - 6, 0xFFFF_0000);
                strokeBox(buf, pitch, ix + 4, iy + 4, sz - 8, sz - 8, 0xFF00_FF00);
                const bars = [_]u32{ 0xFFE0_E0E0, 0xFFE0_E000, 0xFF00_E0E0, 0xFF00_E000, 0xFFE0_00E0, 0xFFE0_0000, 0xFF00_00E0 };
                var bx: i32 = 0;
                while (bx < 36) : (bx += 1) {
                    const col = bars[@min(@as(usize, @intCast(@divTrunc(bx * 7, 36))), 6)];
                    fillBox(buf, pitch, ix + 6 + bx, iy + 12, 1, 18, col);
                }
                fillBox(buf, pitch, ix + 6, iy + 30, 36, 10, 0xFF18_2030);
                // White center circle outline
                var dy: i32 = -15;
                while (dy <= 15) : (dy += 1) {
                    var dx: i32 = -15;
                    while (dx <= 15) : (dx += 1) {
                        const d2 = dx * dx + dy * dy;
                        if (d2 >= 180 and d2 <= 225) {
                            putPx(buf, pitch, ix + 24 + dx, iy + 24 + dy, 0xFFFF_FFFF);
                        }
                    }
                }
            },
            2 => {
                // Sys Info: Silicon chip + live green oscilloscope wave!
                fillBox(buf, pitch, ix + 6, iy + 6, 36, 36, 0xFF0C_2018);
                strokeBox(buf, pitch, ix + 6, iy + 6, 36, 36, 0xFF20_9060);
                // Grid
                fillBox(buf, pitch, ix + 7, iy + 24, 34, 1, 0xFF18_4834);
                fillBox(buf, pitch, ix + 24, iy + 7, 1, 34, 0xFF18_4834);
                // Pulse trace
                const wave = [_]i32{ 0, 0, -2, -8, -12, -4, 6, 10, 4, 0, 0, -5, -10, 0, 8, 2, 0 };
                for (wave, 0..) |wy, wi| {
                    const px = ix + 8 + @as(i32, @intCast(wi * 2));
                    fillBox(buf, pitch, px, iy + 24 + wy, 2, 2, 0xFF40_FF90);
                }
            },
            else => {
                // Reboot: Bold amber circular arrow
                fillBox(buf, pitch, ix + 4, iy + 4, 40, 40, 0xFF28_1810);
                var dy: i32 = -14;
                while (dy <= 14) : (dy += 1) {
                    var dx: i32 = -14;
                    while (dx <= 14) : (dx += 1) {
                        const d2 = dx * dx + dy * dy;
                        if (d2 >= 110 and d2 <= 196 and !(dx > 2 and dy < -2)) {
                            putPx(buf, pitch, ix + 24 + dx, iy + 24 + dy, 0xFFFF_B030);
                        }
                    }
                }
                // Arrowhead at top-right
                fillBox(buf, pitch, ix + 24, iy + 7, 9, 3, 0xFFFF_E060);
                fillBox(buf, pitch, ix + 30, iy + 7, 3, 9, 0xFFFF_E060);
            },
        }
    }

    fn drawWindowChrome(buf: [*]u32, buf_vol: [*]volatile u32, pitch: usize, win: *const Window, active: bool) void {
        // Offset drop shadow (spatial depth cue)
        fillBox(buf, pitch, win.x + 5, win.y + 5, win.w, win.h, 0xFF0A_0E16);
        // Xerox Star paper-white sheet body
        fillBox(buf, pitch, win.x, win.y, win.w, win.h, 0xFFF0_F3F8);
        // Crisp 2px outer frame
        const border_col: u32 = if (active) 0xFF0E_1624 else 0xFF5A_6478;
        strokeBox(buf, pitch, win.x, win.y, win.w, win.h, border_col);
        strokeBox(buf, pitch, win.x + 1, win.y + 1, win.w - 2, win.h - 2, border_col);

        // Inverted title bar (22px tall)
        const tb_col: u32 = if (active) 0xFF18_2B48 else 0xFF56_647A;
        fillBox(buf, pitch, win.x + 2, win.y + 2, win.w - 4, 22, tb_col);
        if (active) {
            fillBox(buf, pitch, win.x + 2, win.y + 23, win.w - 4, 1, 0xFF38_B6FF);
        }
        console_mod.drawStringXY(
            buf_vol,
            pitch,
            DESK_W,
            DESK_H,
            @intCast(@max(win.x + 10, 0)),
            @intCast(@max(win.y + 9, 0)),
            win.title,
            0xFFFF_FFFF,
            null,
            1,
            1,
        );

        // Close button [X] in top-right (Fitts's corner affordance)
        const cx = win.x + win.w - 20;
        const cy = win.y + 5;
        fillBox(buf, pitch, cx, cy, 14, 14, 0xFFE0_E6F0);
        strokeBox(buf, pitch, cx, cy, 14, 14, 0xFF10_1828);
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(@max(cx + 3, 0)), @intCast(@max(cy + 3, 0)), "X", 0xFF10_1828, null, 1, 1);
    }

    fn drawAppsWindow(self: *const Desktop, buf: [*]u32, buf_vol: [*]volatile u32, pitch: usize, active: bool) void {
        const w = &self.win_apps;
        if (!w.visible) return;
        drawWindowChrome(buf, buf_vol, pitch, w, active);

        // Icon grid inside Applications window
        for (ICONS) |ic| {
            const bx = w.x + ic.rel_x;
            const by = w.y + ic.rel_y;
            const is_sel = (self.selected_icon == ic.id);
            const is_hov = (self.hover_icon != null and self.hover_icon.? == ic.id);

            // Selection / hover plate
            if (is_sel) {
                fillBox(buf, pitch, bx - 10, by - 8, 92, 82, 0xFFD4_E8FF);
                strokeBox(buf, pitch, bx - 10, by - 8, 92, 82, 0xFF18_78D8);
            } else if (is_hov) {
                fillBox(buf, pitch, bx - 10, by - 8, 92, 82, 0xFFE4_ECF8);
                strokeBox(buf, pitch, bx - 10, by - 8, 92, 82, 0xFF90_A8C8);
            }

            drawAppIcon(buf, pitch, ic.id, bx + 12, by);

            // Centered 8px label under 48x48 icon
            const lbl_w: i32 = @intCast(ic.label.len * 8);
            const lx = bx + 36 - @divTrunc(lbl_w, 2);
            console_mod.drawStringXY(
                buf_vol,
                pitch,
                DESK_W,
                DESK_H,
                @intCast(@max(lx, 0)),
                @intCast(@max(by + 56, 0)),
                ic.label,
                if (is_sel) 0xFF0A_2858 else 0xFF14_1C28,
                null,
                1,
                1,
            );
        }

        // Bottom row: Installed live `.rapp` app chips (click any chip to spawn on Cores 1..3!)
        fillBox(buf, pitch, w.x + 8, w.y + w.h - 68, w.w - 16, 1, 0xFFC8_D0DC);
        const rapp_y = w.y + w.h - 62;
        var chip_x = w.x + 14;
        var any_rapp = false;
        for (&app_loader.apps) |*a| {
            if (!a.used) continue;
            any_rapp = true;
            var cb: [36]u8 = undefined;
            const ctxt = std.fmt.bufPrint(&cb, "[> {s} v{d}]", .{ a.nameSlice(), a.version }) catch a.nameSlice();
            const cw: i32 = @intCast(ctxt.len * 8 + 10);
            if (chip_x + cw > w.x + w.w - 102) break;
            fillBox(buf, pitch, chip_x, rapp_y, cw, 20, 0xFF18_4A32);
            strokeBox(buf, pitch, chip_x, rapp_y, cw, 20, 0xFF28_9860);
            console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(chip_x + 5), @intCast(rapp_y + 6), ctxt, 0xFF90_FFB8, null, 1, 1);
            chip_x += cw + 8;
        }
        if (!any_rapp) {
            console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(@max(w.x + 14, 0)), @intCast(@max(rapp_y + 6, 0)), "Live .RAPP Apps: none yet (run: ./tools/remo.py install <app.rapp>)", 0xFF58_6880, null, 1, 1);
        }

        // Launch button + contextual description
        const sel = ICONS[self.selected_icon];
        const btn_x = w.x + w.w - 92;
        const btn_y = w.y + w.h - 34;
        fillBox(buf, pitch, btn_x, btn_y, 78, 24, 0xFF18_68C8);
        strokeBox(buf, pitch, btn_x, btn_y, 78, 24, 0xFF0A_2C58);
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(@max(btn_x + 14, 0)), @intCast(@max(btn_y + 8, 0)), "Launch", 0xFFFF_FFFF, null, 1, 1);

        const max_chars = @min(sel.desc.len, 56);
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(@max(w.x + 14, 0)), @intCast(@max(w.y + w.h - 34, 0)), sel.desc[0..max_chars], 0xFF28_3448, null, 1, 1);
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(@max(w.x + 14, 0)), @intCast(@max(w.y + w.h - 20, 0)), "Double-click icon / ENTER | Click green .RAPP chip to spawn on SMP", 0xFF60_7088, null, 1, 1);
    }

    fn drawSysWindow(self: *const Desktop, buf: [*]u32, buf_vol: [*]volatile u32, pitch: usize, active: bool, info: *const DesktopInfo) void {
        const w = &self.win_sys;
        if (!w.visible) return;
        drawWindowChrome(buf, buf_vol, pitch, w, active);

        const lx: usize = @intCast(@max(w.x + 14, 0));
        var ly: usize = @intCast(@max(w.y + 32, 0));
        var b: [110]u8 = undefined;

        const s0 = std.fmt.bufPrint(&b, "Hardware : {s} | {d}MHz | {d} MB RAM", .{
            info.board_name, info.arm_mhz, info.ram_mb,
        }) catch b[0..0];
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, lx, ly, s0, 0xFF10_1828, null, 1, 1);
        ly += 14;

        const s2 = std.fmt.bufPrint(&b, "Network  : IP {d}.{d}.{d}.{d}  RX={d} TX={d}  Kbd={s} Mouse={s}", .{
            info.ip[0], info.ip[1], info.ip[2], info.ip[3], info.rx_pkts, info.tx_pkts,
            if (info.kbd_ok) "OK" else "-", if (info.mouse_ok) "OK" else "-",
        }) catch b[0..0];
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, lx, ly, s2, 0xFF0A_5028, null, 1, 1);
        ly += 14;

        const s5 = std.fmt.bufPrint(&b, "Display  : {d}x{d} HDMI  Cal={d}x{d} (L={d} R={d} T={d} B={d}) Audio={s}", .{
            info.cal.fb_w, info.cal.fb_h, info.cal.activeW(), info.cal.activeH(),
            info.cal.left, info.cal.right, info.cal.top, info.cal.bottom, info.hdmi_status,
        }) catch b[0..0];
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, lx, ly, s5, 0xFF18_4888, null, 1, 1);
        ly += 16;

        // Live 4-Core SMP Load Bars (C0..C3)!
        fillBox(buf, pitch, w.x + 12, @intCast(ly - 2), w.w - 24, 1, 0xFFC8_D0DC);
        ly += 4;
        const smp_hdr = std.fmt.bufPrint(&b, "REMOX SMP ({d}/4 Cores, 100Hz Preemptive)  Syscalls={d}  Jiffies={d}", .{
            smp.online_core_count, sched.syscall_count, sched.total_jiffies,
        }) catch b[0..0];
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, lx, ly, smp_hdr, 0xFF10_2858, null, 1, 1);
        ly += 14;

        // Draw 4 side-by-side CPU load bars!
        var c: usize = 0;
        while (c < 4) : (c += 1) {
            const bx: i32 = w.x + 14 + @as(i32, @intCast(c * 140));
            const by: i32 = @intCast(ly);
            const online = smp.isCoreOnline(c);
            const pct = sched.core_stats[c].load_pct;
            const bar_w: i32 = 82;
            const clbl = std.fmt.bufPrint(&b, "C{d}:{d: >2}%", .{ c, pct }) catch "C?";
            console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(bx), @intCast(by + 2), clbl, if (online) 0xFF10_1828 else 0xFF88_90A0, null, 1, 1);
            fillBox(buf, pitch, bx + 50, by, bar_w, 12, 0xFFD4_DCE8);
            strokeBox(buf, pitch, bx + 50, by, bar_w, 12, 0xFF60_7088);
            if (online) {
                const fill_w: i32 = @divTrunc(@as(i32, pct) * (bar_w - 2), 100);
                const col: u32 = if (pct > 75) 0xFFE0_4030 else if (pct > 30) 0xFF20_90E0 else 0xFF20_A850;
                if (fill_w > 0) fillBox(buf, pitch, bx + 51, by + 1, fill_w, 10, col);
            }
        }
        ly += 20;

        // Live Dinosaur-Book Process Table (top 6 non-idle PCBs)
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, lx, ly, "PID  ST   PRI CPU CORE  TICKS   PROCESS", 0xFF48_5870, null, 1, 1);
        ly += 12;
        var shown: usize = 0;
        for (&sched.procs) |*p| {
            if (p.state == .unused or p.pid == 0) continue;
            if (shown >= 6) break;
            const core_ch: u8 = if (p.running_core < 4) ('0' + p.running_core) else '-';
            const pl = std.fmt.bufPrint(&b, "{d: >3}  {s}  {d}  {d: >3}%   {c}  {d: >6}  {s}", .{
                p.pid, p.state.shortName(), p.priority, p.cpu_pct, core_ch, p.ticks_total, p.nameSlice(),
            }) catch b[0..0];
            const pcol: u32 = if (p.state == .running) 0xFF0A_5820 else if (p.state == .zombie) 0xFF90_3030 else 0xFF20_2C40;
            console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, lx, ly, pl, pcol, null, 1, 1);
            ly += 12;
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
                const col: u32 = if (v == 1) 0xFF00_0000 else 0xFFFF_FFFF;
                putPx(buf, pitch, self.cursor_x + @as(i32, @intCast(cx)), self.cursor_y + @as(i32, @intCast(cy)), col);
            }
        }
    }

    pub fn render(self: *Desktop, info: *const DesktopInfo, stats: *net_mod.LiveStats) void {
        if (!self.fb.ok) return;

        // Pace flips to <= 120 Hz (8.3ms) so cursor glides silky-smooth on 120Hz LG CX OLED!
        const now = hw.nowUs();
        if (self.last_flip_us != 0 and (now -% self.last_flip_us) < 8_000) {
            return;
        }

        // 1. Compose entire desktop into fast cached ARM RAM (desk_canvas) -> zero flicker!
        const buf: [*]u32 = &desk_canvas;
        const buf_vol: [*]volatile u32 = @ptrCast(&desk_canvas);
        const pitch: usize = DESK_W;

        // Calibrated safe area scaled dynamically from native display size -> 960x540!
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

        // Calm architectural Xerox blueprint-dot desktop canvas (pure OLED black outside calibrated area)
        var y: i32 = 0;
        while (y < DESK_H) : (y += 1) {
            const row = buf[@as(usize, @intCast(y)) * pitch ..][0..DESK_W];
            if (y < vis_y0 or y >= vis_y1) {
                @memset(row, 0xFF00_0000);
                continue;
            }
            if (vis_x0 > 0) @memset(row[0..@intCast(vis_x0)], 0xFF00_0000);
            if (vis_x1 < DESK_W) @memset(row[@intCast(vis_x1)..DESK_W], 0xFF00_0000);
            const dot_row = (@rem(y, 8) == 0);
            var x = vis_x0;
            while (x < vis_x1) : (x += 1) {
                row[@intCast(x)] = if (dot_row and @rem(x, 8) == 0) 0xFF34_4054 else 0xFF1C_2330;
            }
        }

        // 2. Fitts's Law Infinite-Edge Top System Bar (22px tall)
        const bar_h: i32 = 22;
        fillBox(buf, pitch, vis_x0, vis_y0, vis_x1 - vis_x0, bar_h, 0xFFE6_ECF4);
        fillBox(buf, pitch, vis_x0, vis_y0 + bar_h - 1, vis_x1 - vis_x0, 1, 0xFF10_1828);

        var b: [140]u8 = undefined;
        const left_bar = "REMOX v1.0  |  [Apps]  [SysInfo]  [Calib]  [Nexus 7]";
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(@max(vis_x0 + 10, 0)), @intCast(@max(vis_y0 + 7, 0)), left_bar, 0xFF10_1828, null, 1, 1);

        const right_bar = std.fmt.bufPrint(&b, "IP {d}.{d}.{d}.{d}  |  {d}MHz  |  {d}x{d}", .{
            info.ip[0], info.ip[1], info.ip[2], info.ip[3], info.arm_mhz, info.cal.activeW(), info.cal.activeH(),
        }) catch b[0..0];
        const rx = @max(vis_x1 - @as(i32, @intCast(right_bar.len * 8)) - 12, vis_x0 + 460);
        console_mod.drawStringXY(buf_vol, pitch, DESK_W, DESK_H, @intCast(rx), @intCast(@max(vis_y0 + 7, 0)), right_bar, 0xFF14_4880, null, 1, 1);

        // 3. Draw windows in Z-order (back window first, active front window on top!)
        if (self.front_win == 0) {
            self.drawSysWindow(buf, buf_vol, pitch, false, info);
            self.drawAppsWindow(buf, buf_vol, pitch, true);
        } else {
            self.drawAppsWindow(buf, buf_vol, pitch, false);
            self.drawSysWindow(buf, buf_vol, pitch, true, info);
        }

        // 4. Crisp Arrow Pointer on top
        self.drawCursor(buf, pitch);

        // 5. Single atomic burst copy from cached RAM -> next Triple-Buffer page + flip!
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
            3 => .reboot_rover,
            else => .none,
        };
    }

    pub fn handleHid(self: *Desktop, ev: usb_eth.HidEvent, cal: *const testcard.CalibRect) AppChoice {
        const ml: i32 = @divTrunc(cal.left, 2);
        const mr: i32 = @divTrunc(cal.right, 2);
        const mt: i32 = @divTrunc(cal.top, 2);
        const mb: i32 = @divTrunc(cal.bottom, 2);

        // Keyboard navigation & quick launch
        switch (ev.key_pressed) {
            0 => {},
            0x4F, 0x2B => { // Right arrow / Tab
                self.selected_icon = (self.selected_icon + 1) % @as(u8, ICONS.len);
                self.win_apps.visible = true;
                self.front_win = 0;
                self.dirty = true;
            },
            0x50 => { // Left arrow
                self.selected_icon = if (self.selected_icon == 0) @as(u8, ICONS.len - 1) else self.selected_icon - 1;
                self.win_apps.visible = true;
                self.front_win = 0;
                self.dirty = true;
            },
            0x28, 0x2C => return self.activateIcon(self.selected_icon), // ENTER / SPACE
            0x1E => return self.activateIcon(0), // '1' -> Nexus 7
            0x1F, 0x06, 0x3A => return self.activateIcon(1), // '2' / 'C' / F1 -> TV Calib
            0x20 => return self.activateIcon(2), // '3' -> Sys Info
            0x21 => return self.activateIcon(3), // '4' -> Reboot
            else => {},
        }

        // Mouse movement
        if (ev.mouse_dx != 0 or ev.mouse_dy != 0) {
            self.cursor_x = std.math.clamp(self.cursor_x + ev.mouse_dx, ml, @as(i32, DESK_W) - mr - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + ev.mouse_dy, mt, @as(i32, DESK_H) - mb - 1);
            self.dirty = true;

            // Drag active window smoothly
            if (self.dragging_win) |dw| {
                const win: *Window = if (dw == 0) &self.win_apps else &self.win_sys;
                win.x = std.math.clamp(self.cursor_x - self.drag_off_x, ml, @as(i32, DESK_W) - mr - 60);
                win.y = std.math.clamp(self.cursor_y - self.drag_off_y, mt + 22, @as(i32, DESK_H) - mb - 30);
            }
        }

        // Hover check over Applications icons
        var new_hover: ?u8 = null;
        if (self.win_apps.visible) {
            for (ICONS) |ic| {
                const bx = self.win_apps.x + ic.rel_x - 10;
                const by = self.win_apps.y + ic.rel_y - 8;
                if (hitRect(self.cursor_x, self.cursor_y, bx, by, 92, 82)) {
                    new_hover = ic.id;
                    break;
                }
            }
        }
        if (new_hover != self.hover_icon) {
            self.hover_icon = new_hover;
            self.dirty = true;
        }

        // Release drag when left button released
        if ((ev.mouse_buttons & 1) == 0) {
            self.dragging_win = null;
        }

        // Left-click handling
        if (ev.mouse_click_left) {
            const mx = self.cursor_x;
            const my = self.cursor_y;

            // 1. Top Fitts's Law System Bar quick actions
            if (my >= mt and my < mt + 22) {
                if (mx >= ml + 140 and mx < ml + 205) {
                    self.win_apps.visible = true;
                    self.front_win = 0;
                    self.dirty = true;
                } else if (mx >= ml + 205 and mx < ml + 290) {
                    self.win_sys.visible = true;
                    self.front_win = 1;
                    self.dirty = true;
                } else if (mx >= ml + 290 and mx < ml + 365) {
                    return .launch_testcard;
                } else if (mx >= ml + 365 and mx < ml + 455) {
                    return .launch_nexus7;
                }
                return .none;
            }

            // 2. Check windows in Z-order (front first)
            const order = if (self.front_win == 0) [2]u8{ 0, 1 } else [2]u8{ 1, 0 };
            for (order) |wid| {
                const win: *Window = if (wid == 0) &self.win_apps else &self.win_sys;
                if (!win.visible) continue;
                if (!hitRect(mx, my, win.x, win.y, win.w, win.h)) continue;

                // Focus clicked window
                self.front_win = wid;
                self.dirty = true;

                // Close box [X]
                if (hitRect(mx, my, win.x + win.w - 20, win.y + 5, 14, 14)) {
                    win.visible = false;
                    return .none;
                }
                // Title bar drag
                if (my < win.y + 24) {
                    self.dragging_win = wid;
                    self.drag_off_x = mx - win.x;
                    self.drag_off_y = my - win.y;
                    return .none;
                }

                // Applications window body clicks
                if (wid == 0) {
                    // Installed live `.rapp` chip click -> spawn immediately on SMP Cores 1..3!
                    const rapp_y = win.y + win.h - 62;
                    if (my >= rapp_y and my < rapp_y + 20) {
                        var chip_x = win.x + 14;
                        for (&app_loader.apps, 0..) |*a, sidx| {
                            if (!a.used) continue;
                            var cb: [36]u8 = undefined;
                            const ctxt = std.fmt.bufPrint(&cb, "[> {s} v{d}]", .{ a.nameSlice(), a.version }) catch a.nameSlice();
                            const cw: i32 = @intCast(ctxt.len * 8 + 10);
                            if (mx >= chip_x and mx < chip_x + cw) {
                                self.last_spawn_pid = app_loader.launchSlot(sidx);
                                self.dirty = true;
                                return .none;
                            }
                            chip_x += cw + 8;
                        }
                    }
                    // Launch button
                    if (hitRect(mx, my, win.x + win.w - 92, win.y + win.h - 34, 78, 24)) {
                        return self.activateIcon(self.selected_icon);
                    }
                    // Icon single-click / double-click
                    for (ICONS) |ic| {
                        const bx = win.x + ic.rel_x - 10;
                        const by = win.y + ic.rel_y - 8;
                        if (hitRect(mx, my, bx, by, 92, 82)) {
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
