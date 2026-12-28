//! REMOX vector desktop. Layout is expressed in 1920x1080 logical units.
//! Pure true-OLED black (#000000) canvas + razor-sharp TRUE 1-pixel #777777 Full HD window frames.
//! Powered by our bare-metal Anti-Aliased SVG Path & Scalable Minimal Sans-Serif Vector Engine (`vector.zig`):
//!   - Zero intentional pixelation, zero serifs ("no Sheriffs!"), zero Windows 95 [X] buttons!
//!   - Minimal 13x13 hollow 1px geometric dismiss square in top-right (fills vermilion on hover).
//!   - Proportional vector sans-serif for GUI; strict fixed-width vector monospace ONLY for tables.

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const vector = @import("vector.zig");
const usb_eth = @import("usb_eth.zig");
const testcard = @import("testcard.zig");
const abi = @import("desktop_api.zig");
const disk = @hasDecl(@import("root"), "disk_desktop");
pub var host: *const abi.Host = if (disk) undefined else &@import("desktop_host.zig").api;
var view: abi.Snapshot = undefined;

const uhd = @import("uhd.zig");
const pointer = @import("pointer.zig");
pub var DESK_W: u32 = if (hw.IS_ARMV7) 1920 else 960;
pub var DESK_H: u32 = if (hw.IS_ARMV7) 1080 else 540;
var HD_SCALE: i32 = if (hw.IS_ARMV7) 2 else 1;

// On ARMv7 (Pi 2B, 960MB RAM), place the 8.3 MB 1920x1080 cached WBWA shadow canvas at 64 MB
// (0x0400_0000..0x0480_0000) — zero .bss bloat, clear of 32MB hotload stage & 96MB USR sandboxes!
const ARMV7_CANVAS_ADDR: usize = 0x0400_0000;
var v6_canvas_storage: [if (hw.IS_ARMV7) 1 else (960 * 540)]u32 align(32) = undefined;

pub inline fn canvasPtr() [*]u32 {
    if (hw.IS_ARMV7) return @ptrFromInt(if (DESK_W == uhd.width) uhd.canvas else ARMV7_CANVAS_ADDR);
    return &v6_canvas_storage;
}

// Extreme Minimalist OLED Palette — True Black + 1px #777777 + Architectural Ink
const COL_BLACK: u32 = 0xFF00_0000; // True OLED pixel-off black!
const COL_BORDER: u32 = 0xFF77_7777; // Exact 1px #777777 architectural frame
const COL_BORDER_DIM: u32 = 0xFF44_4444; // Quiet hairline for unfocused/internal dividers
const COL_RULE: u32 = 0xFF2E_2E2E; // Hairline inner separator
const COL_INK: u32 = 0xFFEB_EBEB; // Crisp neutral white vector typography
const COL_MUTED: u32 = 0xFF82_8282; // Neutral secondary ink
const COL_SIGNAL: u32 = 0xFFE0_4828; // Single surgical vermilion accent (active / Core 3 / trap)
const COL_SAGE: u32 = 0xFF6D_A37E; // Quiet sage for isolated USR sandbox & live heals

pub const AppChoice = enum(u8) {
    none,
    launch_nexus7,
    launch_js_nexus7,
    launch_rex_demo,
    launch_v3d_demo,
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
    .{ .id = 0, .label = "Nexus 7", .desc = "Andromeda 1994 Amiga demo - Native Zig (5x ESC / L+R exit)", .rel_x = 30, .rel_y = 74 },
    .{ .id = 1, .label = "JS Nexus7", .desc = "ES2023 QuickJS 16:9 Widescreen Nexus 7 + HDMI audio (5x ESC)", .rel_x = 200, .rel_y = 74 },
    .{ .id = 2, .label = "TV Calib", .desc = "TV calibration   2px green frame on black", .rel_x = 370, .rel_y = 74 },
    .{ .id = 3, .label = "Monitor", .desc = "Focus 4-Core Multikernel & Security Vault", .rel_x = 540, .rel_y = 74 },
    .{ .id = 4, .label = "Exploit", .desc = "Test ARMv7 USR/MMU trap (targets kernel 0x8000)", .rel_x = 710, .rel_y = 74 },
    .{ .id = 5, .label = "Reboot", .desc = "Clean hardware watchdog reboot to SD ROM", .rel_x = 880, .rel_y = 74 },
};

pub const DesktopInfo = struct { ip: [4]u8, cal: testcard.CalibRect };

pub fn setMode(native: bool) void {
    HD_SCALE = if (native) 4 else if (hw.IS_ARMV7) 2 else 1;
    DESK_W = @intCast(Desktop.sc(1920));
    DESK_H = @intCast(Desktop.sc(1080));
}

pub fn allocate(native: bool) mailbox.Framebuffer {
    setMode(native);
    if (native) return mailbox.nativeFramebuffer();
    const fb = mailbox.initFramebufferPages(DESK_W, DESK_H, 2);
    return if (fb.ok) fb else mailbox.initFramebufferPages(DESK_W, DESK_H, 1);
}

pub const Desktop = struct {
    initialized: bool = false,
    fb: mailbox.Framebuffer = undefined,
    page: u32 = 0,
    double_buf: bool = false,
    cursor_x: i32 = 960,
    cursor_y: i32 = 540,
    selected_icon: u8 = 0,
    hover_icon: ?u8 = null,
    last_click_us: u64 = 0,
    last_click_icon: u8 = 255,

    win_apps: Window = .{ .x = 66, .y = 92, .w = 1090, .h = 386, .title = "01  APPLICATIONS & USR SANDBOX", .visible = true },
    win_sys: Window = .{ .x = 66, .y = 498, .w = 1760, .h = 512, .title = "02  4-CORE MULTIKERNEL & SECURITY VAULT", .visible = true },
    win_note: Window = .{ .x = 1178, .y = 92, .w = 648, .h = 386, .title = "03  NOTEPAD // CRASHDUMP", .visible = true },
    z_order: [3]u8 = .{ 1, 2, 0 }, // back -> front (z_order[2] is active frontmost window!)
    dragging_win: ?u8 = null,
    drag_off_x: i32 = 0,
    drag_off_y: i32 = 0,
    show_frame: bool = false,
    show_rulers: bool = false,
    last_cal: testcard.CalibRect = .{},
    preview: @import("edge_preview.zig").Preview = .{},
    last_flip_us: u64 = 0,
    last_spawn_pid: u32 = 0,
    dirty: bool = true,
    cursor_dirty: bool = false,
    drawn_cx: i32 = -100,
    drawn_cy: i32 = -100,
    hover_dismiss: ?u8 = null,
    note_buf: [2048]u8 = @splat(0),
    note_len: usize = 0,
    note_status: []const u8 = "READY",

    inline fn sc(v: i32) i32 {
        return @divTrunc(v * HD_SCALE, 2);
    }

    inline fn fs(v: f32) f32 {
        return v * 0.5 * @as(f32, @floatFromInt(HD_SCALE));
    }

    pub fn enter(self: *Desktop, cal: *const testcard.CalibRect, native: bool) bool {
        const scale: i32 = if (native) 4 else if (hw.IS_ARMV7) 2 else 1;
        if (HD_SCALE != scale) self.initialized = false;
        if (disk) setMode(native) else self.fb = allocate(native);
        if (!self.fb.ok or self.fb.width != DESK_W or self.fb.height != DESK_H or self.fb.pitch < DESK_W * 4 or self.fb.size < self.fb.pitch * DESK_H) return false;
        self.double_buf = (self.fb.virt_height >= self.fb.height * 2);
        self.page = 0;
        self.dragging_win = null;
        self.show_frame = false;
        self.show_rulers = false;
        self.last_cal = cal.*;
        self.preview = .{ .top = cal.top, .bottom = cal.bottom };
        self.dirty = true;
        self.cursor_dirty = false;
        self.drawn_cx = -100;
        self.drawn_cy = -100;
        self.hover_dismiss = null;
        self.last_flip_us = 0;

        const fw: i32 = @intCast(@max(cal.fb_w, 1));
        const fh: i32 = @intCast(@max(cal.fb_h, 1));
        const ml: i32 = @divTrunc(cal.left * @as(i32, @intCast(DESK_W)), fw);
        const mr: i32 = @divTrunc(cal.right * @as(i32, @intCast(DESK_W)), fw);
        const mt: i32 = @divTrunc(cal.top * @as(i32, @intCast(DESK_H)), fh);
        const mb: i32 = @divTrunc(cal.bottom * @as(i32, @intCast(DESK_H)), fh);
        const vis_w: i32 = @as(i32, @intCast(DESK_W)) - ml - mr;
        const vis_h: i32 = @as(i32, @intCast(DESK_H)) - mt - mb;

        if (!self.initialized) {
            self.initialized = true;
            self.selected_icon = 0;
            self.hover_icon = null;
            self.z_order = .{ 1, 2, 0 };
            self.last_click_icon = 255;
            self.cursor_x = ml + @divTrunc(vis_w, 2);
            self.cursor_y = mt + @divTrunc(vis_h, 2);
            const panel_w = @min(vis_w - sc(56), sc(1772));
            const apps_w = @min(panel_w, sc(1090));
            const gap = sc(22);
            const note_w = @max(panel_w - apps_w - gap, sc(480));
            self.win_apps = .{
                .x = ml + sc(28),
                .y = mt + sc(72),
                .w = apps_w,
                .h = sc(386),
                .title = "01  APPLICATIONS & USR SANDBOX",
                .visible = true,
            };
            self.win_note = .{
                .x = ml + sc(28) + apps_w + gap,
                .y = mt + sc(72),
                .w = note_w,
                .h = sc(386),
                .title = "03  NOTEPAD // CRASHDUMP",
                .visible = true,
            };
            self.win_sys = .{
                .x = ml + sc(28),
                .y = mt + sc(482),
                .w = panel_w,
                .h = @min(vis_h - sc(502), sc(520)),
                .title = "02  4-CORE MULTIKERNEL & SECURITY VAULT",
                .visible = true,
            };
            self.populateCrashdumpNotepad();
        }
        if (!disk and native) pointer.start(self.cursor_x, self.cursor_y, .{ ml, @as(i32, @intCast(DESK_W)) - mr - 1, mt, @as(i32, @intCast(DESK_H)) - mb - 1 }, false, drawCursorAt);
        return true;
    }

    fn getWin(self: *Desktop, wid: u8) *Window {
        return switch (wid) {
            0 => &self.win_apps,
            1 => &self.win_sys,
            else => &self.win_note,
        };
    }

    fn getWinConst(self: *const Desktop, wid: u8) *const Window {
        return switch (wid) {
            0 => &self.win_apps,
            1 => &self.win_sys,
            else => &self.win_note,
        };
    }

    fn bringToFront(self: *Desktop, wid: u8) void {
        if (self.z_order[2] == wid) return;
        if (self.z_order[1] == wid) {
            self.z_order[1] = self.z_order[2];
            self.z_order[2] = wid;
        } else {
            self.z_order[0] = self.z_order[1];
            self.z_order[1] = self.z_order[2];
            self.z_order[2] = wid;
        }
    }

    /// Populate Notepad with live OS-3 crashdump registers + newest kernel log lines!
    pub fn populateCrashdumpNotepad(self: *Desktop) void {
        var pos: usize = 0;
        host.snapshot(&view);
        const heals = view.heals;
        if (heals > 0 or view.reason[0] != 0 or view.crash) {
            const rsn = std.mem.sliceTo(&view.reason, 0);
            const hdr = std.fmt.bufPrint(
                self.note_buf[pos..],
                "=== OS-3 CRASHDUMP (LIVE HEALS: {d}) ===\n" ++
                    "REASON: {s}\n" ++
                    "PC=0x{X:0>8}  LR=0x{X:0>8}  SP=0x{X:0>8}\n" ++
                    "CPSR=0x{X:0>8}  DFSR=0x{X:0>8}  DFAR=0x{X:0>8}\n" ++
                    "--- RECENT KERNEL LOG ---\n",
                .{
                    heals,
                    rsn,
                    view.pc,
                    view.lr,
                    view.sp,
                    view.cpsr,
                    view.dfsr,
                    view.dfar,
                },
            ) catch self.note_buf[pos..pos];
            pos += hdr.len;
            self.note_status = "CRASHDUMP LOADED";
        } else {
            const hdr = std.fmt.bufPrint(
                self.note_buf[pos..],
                "=== REMOX NOTEPAD & CRASHDUMP ===\n" ++
                    "STATUS: 0 CRASHES (OS-3 SELF-HEAL ARMED)\n" ++
                    "TYPE HERE OR CLICK [DUMP] / [SAVE]\n" ++
                    "--- RECENT KERNEL LOG ---\n",
                .{},
            ) catch self.note_buf[pos..pos];
            pos += hdr.len;
            self.note_status = "LIVE LOG";
        }

        var tail_raw: [700]u8 = undefined;
        const tlen = host.tail(&tail_raw, tail_raw.len);
        // Skip first partial line if buffer was full
        var start: usize = 0;
        if (tlen == tail_raw.len) {
            while (start < tlen and tail_raw[start] != '\n') : (start += 1) {}
            if (start < tlen) start += 1;
        }
        const avail = self.note_buf.len - pos;
        const copy_n = @min(tlen - start, avail);
        if (copy_n > 0) {
            @memcpy(self.note_buf[pos .. pos + copy_n], tail_raw[start .. start + copy_n]);
            pos += copy_n;
        }
        self.note_len = pos;
        self.dirty = true;
    }

    /// Auto-open & focus Notepad with fresh crashdump right after OS-3 resurrects OS-0!
    pub fn openCrashdumpNotepad(self: *Desktop) void {
        self.populateCrashdumpNotepad();
        self.win_note.visible = true;
        self.bringToFront(2);
        self.dirty = true;
    }

    fn fillBox(buf: [*]u32, pitch: usize, x: i32, y: i32, w: i32, h: i32, col: u32) void {
        const x0 = @max(x, 0);
        const y0 = @max(y, 0);
        const x1 = @min(x + w, @as(i32, @intCast(DESK_W)));
        const y1 = @min(y + h, @as(i32, @intCast(DESK_H)));
        if (x0 >= x1 or y0 >= y1) return;
        var py = y0;
        while (py < y1) : (py += 1) {
            const row = buf[@as(usize, @intCast(py)) * pitch ..];
            @memset(row[@intCast(x0)..@intCast(x1)], col);
        }
    }

    /// Razor-sharp TRUE 1-pixel architectural border at native Full HD!
    fn strokeBox(buf: [*]u32, pitch: usize, x: i32, y: i32, w: i32, h: i32, col: u32) void {
        fillBox(buf, pitch, x, y, w, 1, col);
        fillBox(buf, pitch, x, y + h - 1, w, 1, col);
        fillBox(buf, pitch, x, y, 1, h, col);
        fillBox(buf, pitch, x + w - 1, y, 1, h, col);
    }

    fn drawProp(buf: [*]u32, pitch: usize, x: i32, y: i32, txt: []const u8, col: u32, h_px: f32, stroke_px: f32) void {
        vector.drawTextProp(buf, pitch, DESK_W, DESK_H, x, y, txt, col, fs(h_px), fs(stroke_px));
    }

    fn measureProp(txt: []const u8, h_px: f32) i32 {
        return vector.measureTextProp(txt, fs(h_px));
    }

    fn drawMono(buf: [*]u32, pitch: usize, x: i32, y: i32, txt: []const u8, col: u32, h_px: f32, stroke_px: f32) void {
        vector.drawTextMono(buf, pitch, DESK_W, DESK_H, x, y, txt, col, fs(h_px), fs(stroke_px));
    }

    // Each number identifies the distance of one white stroke from the
    // physical edge. Neutral colors keep chroma errors out of the crop test.
    fn drawRulers(buf: [*]u32, pitch: usize) void {
        const offsets = [_]i32{ 0, 1, 2, 3, 4, 5, 6, 8, 12, 16, 20, 24, 32, 40, 48 };
        @memset(buf[0 .. uhd.width * uhd.height], COL_BLACK);
        const cx = uhd.width / 2;
        const cy = uhd.height / 2;
        for (offsets, 0..) |d, i| {
            const index = @as(i32, @intCast(i)) - offsets.len / 2;
            const x = cx + 220 * index;
            const y = cy + 112 * index;
            var num: [4]u8 = undefined;
            const str = std.fmt.bufPrint(&num, "{d}", .{d}) catch unreachable;
            const half = @divTrunc(vector.measureTextMono(str, fs(18)), 2);
            for ([_]bool{ false, true }) |far| {
                fillBox(buf, pitch, x - 94, if (far) uhd.height - 1 - d else d, 188, 1, 0xffffffff);
                fillBox(buf, pitch, if (far) uhd.width - 1 - d else d, y - 45, 1, 90, 0xffffffff);
                drawMono(buf, pitch, x - half, if (far) uhd.height - 134 else 98, str, COL_INK, 18, 1.65);
                drawMono(buf, pitch, (if (far) @as(i32, uhd.width - 128) else 128) - half, y - 18, str, COL_INK, 18, 1.65);
            }
        }
        const lines = [_][]const u8{ "4K    3840 x 2160    EDGE TEST", "FIND THE FIRST VISIBLE WHITE DASH ON EACH SIDE", "0 IS THE OUTERMOST PIXEL       F9 TO CLOSE" };
        for (lines, 0..) |line, i| {
            const half = @divTrunc(vector.measureTextMono(line, fs(18)), 2);
            drawMono(buf, pitch, cx - half, cy - 138 + @as(i32, @intCast(i)) * 86, line, if (i == 0) 0xffffffff else 0xffc0c0c0, 18, 1.7);
        }
    }

    const TopItem = struct {
        label: []const u8,
        x0: i32,
        x1: i32,
    };

    fn computeTopBar(vis_x0: i32) [9]TopItem {
        const labels = [9][]const u8{ "REMOX 2.0", "Deck", "Monitor", "Notepad", "Calib", "Nexus 7", "JS N7", "RPL", "V3D 3D" };
        var out: [9]TopItem = undefined;
        var cx: i32 = vis_x0 + sc(38);
        for (labels, 0..) |lbl, i| {
            const w = measureProp(lbl, 18.0);
            out[i] = .{ .label = lbl, .x0 = cx, .x1 = cx + w };
            cx += w + sc(26);
        }
        return out;
    }

    /// Crisp Anti-Aliased SVG Vector Icons (92x92 Full HD inside exact 1px architectural frame!)
    fn drawAppIcon(buf: [*]u32, pitch: usize, icon_id: u8, ix: i32, iy: i32, active: bool) void {
        const sz: i32 = sc(92);
        strokeBox(buf, pitch, ix, iy, sz, sz, if (active) COL_INK else COL_BORDER_DIM);

        const ox: f32 = @floatFromInt(ix);
        const oy: f32 = @floatFromInt(iy);
        const s: f32 = @as(f32, @floatFromInt(sz)) / 100.0; // SVG viewBox 0 0 100 100!
        const sw: f32 = fs(1.85);

        switch (icon_id) {
            0 => {
                // Nexus 7: Pure anti-aliased SVG geometric prism + vermilion horizon
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, sw, COL_INK, "M50 18 L82 74 H18 Z");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.4), COL_BORDER, "M50 18 V74");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(2.1), COL_SIGNAL, "M16 74 H84");
            },
            1 => {
                // JS Nexus7: Crisp 16:9 widescreen vector frame + bold geometric "JS" badge!
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.5), COL_SAGE, "M12 24 H88 V76 H12 Z");
                vector.drawTextProp(buf, pitch, DESK_W, DESK_H, ix + sc(23), iy + sc(36), "JS", COL_INK, fs(22.0), fs(2.2));
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.8), COL_SIGNAL, "M18 68 H82");
            },
            2 => {
                // TV Calib: SVG nested 1px outer vermilion / inner sage testcard + vector circle & crosshair
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.6), COL_SIGNAL, "M15 21 H85 V79 H15 Z");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.6), COL_SAGE, "M20 26 H80 V74 H20 Z");
                vector.drawCircleAA(buf, pitch, DESK_W, DESK_H, ox + 50 * s, oy + 50 * s, 17 * s, fs(1.5), COL_INK);
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.3), COL_BORDER, "M50 30 V70 M30 50 H70");
            },
            3 => {
                // Monitor: 4 clean vector core bars (Core 3 in surgical vermilion)
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(6.0), COL_INK, "M25 76 V48");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(6.0), COL_BORDER, "M42 76 V36");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(6.0), COL_SAGE, "M59 76 V42");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(6.0), COL_SIGNAL, "M76 76 V22");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(1.4), COL_BORDER_DIM, "M15 80 H85");
            },
            4 => {
                // Exploit Test: Anti-aliased SVG precision reticle + vermilion target dot
                vector.drawCircleAA(buf, pitch, DESK_W, DESK_H, ox + 50 * s, oy + 50 * s, 26 * s, sw, COL_BORDER);
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, sw, COL_INK, "M50 14 V38 M50 62 V86 M14 50 H38 M62 50 H86");
                vector.fillCircleAA(buf, pitch, DESK_W, DESK_H, ox + 50 * s, oy + 50 * s, 5.5 * s, COL_SIGNAL);
            },
            else => {
                // Reboot: Pure SVG open power ring (Bezier curves!) + vermilion vertical stem
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, sw, COL_INK, "M36 28 Q20 38 22 57 Q24 78 50 78 Q76 78 78 57 Q80 38 64 28");
                vector.drawSvgPath(buf, pitch, DESK_W, DESK_H, ox, oy, s, fs(2.2), COL_SIGNAL, "M50 18 V48");
            },
        }
    }

    /// Extreme Minimalist Full HD Window: Pure #000000 black + EXACT 1-pixel #777777 border!
    /// No Windows 95 [X] button: minimal 13x13 hollow 1px dismiss square in top-right (fills vermilion on hover).
    fn drawWindowChrome(self: *const Desktop, buf: [*]u32, pitch: usize, win: *const Window, active: bool) void {
        fillBox(buf, pitch, win.x, win.y, win.w, win.h, COL_BLACK);
        strokeBox(buf, pitch, win.x, win.y, win.w, win.h, COL_BORDER);

        const hdr_h = sc(46);
        if (active) {
            fillBox(buf, pitch, win.x + sc(18), win.y + sc(19), sc(7), sc(7), COL_SIGNAL);
        }
        drawProp(buf, pitch, win.x + sc(40), win.y + sc(14), win.title, if (active) COL_INK else COL_MUTED, 18.0, 1.75);
        fillBox(buf, pitch, win.x + 1, win.y + hdr_h, win.w - 2, 1, COL_RULE);

        // Minimal non-Win95 Dismiss Control: hollow 1px square (fills vermilion on hover!)
        const dsz = sc(13);
        const dx = win.x + win.w - sc(32);
        const dy = win.y + sc(17);
        const hover_dismiss = hitRect(self.cursor_x, self.cursor_y, dx - sc(10), dy - sc(10), dsz + sc(20), dsz + sc(20));
        if (hover_dismiss) {
            fillBox(buf, pitch, dx, dy, dsz, dsz, COL_SIGNAL);
        } else {
            strokeBox(buf, pitch, dx, dy, dsz, dsz, COL_BORDER);
        }
    }

    fn drawAppsWindow(self: *const Desktop, buf: [*]u32, pitch: usize, active: bool) void {
        const w = &self.win_apps;
        if (!w.visible) return;
        self.drawWindowChrome(buf, pitch, w, active);

        const sel_idx: usize = @min(@as(usize, self.selected_icon), ICONS.len - 1);

        for (ICONS) |ic| {
            const bx = w.x + sc(ic.rel_x);
            const by = w.y + sc(ic.rel_y);
            const is_sel = (sel_idx == ic.id);
            const is_hov = (self.hover_icon != null and self.hover_icon.? == ic.id);

            // Minimalist 1px top accent bar over selected icon
            if (is_sel) {
                fillBox(buf, pitch, bx + sc(20), by - sc(8), sc(92), 2, COL_SIGNAL);
            } else if (is_hov) {
                fillBox(buf, pitch, bx + sc(20), by - sc(8), sc(92), 1, COL_BORDER);
            }

            drawAppIcon(buf, pitch, ic.id, bx + sc(20), by, is_sel or is_hov);
            const lbl_w: i32 = measureProp(ic.label, 16.0);
            const lx = bx + sc(66) - @divTrunc(lbl_w, 2);
            drawProp(buf, pitch, lx, by + sc(106), ic.label, if (is_sel) COL_INK else COL_MUTED, 16.0, 1.55);
        }

        // Sandbox `.rapp` strip
        fillBox(buf, pitch, w.x + sc(24), w.y + w.h - sc(132), w.w - sc(48), 1, COL_RULE);
        const rapp_y = w.y + w.h - sc(118);
        var chip_x = w.x + sc(28);
        var any_rapp = false;
        for (&view.apps) |*a| {
            if (!a.used) continue;
            any_rapp = true;
            var cb: [36]u8 = undefined;
            const ctxt = std.fmt.bufPrint(&cb, "> {s} v{d}", .{ a.nameSlice(), a.version }) catch a.nameSlice();
            const cw: i32 = measureProp(ctxt, 16.0) + sc(28);
            if (chip_x + cw > w.x + w.w - sc(28)) break;
            strokeBox(buf, pitch, chip_x, rapp_y, cw, sc(38), COL_SAGE);
            drawProp(buf, pitch, chip_x + sc(14), rapp_y + sc(11), ctxt, COL_SAGE, 16.0, 1.55);
            chip_x += cw + sc(16);
        }
        if (!any_rapp) {
            drawProp(buf, pitch, w.x + sc(28), rapp_y + sc(10), "USR Sandbox ready  |  ssh remox@remox.local -> fs-run / exploit", COL_MUTED, 16.0, 1.45);
        }

        // Minimal 1px framed LAUNCH action + clean description
        const sel = ICONS[sel_idx];
        const btn_lbl = "LAUNCH";
        const btn_w: i32 = measureProp(btn_lbl, 16.0) + sc(56);
        const btn_x = w.x + w.w - btn_w - sc(28);
        const btn_y = w.y + w.h - sc(64);
        strokeBox(buf, pitch, btn_x, btn_y, btn_w, sc(42), COL_BORDER);
        fillBox(buf, pitch, btn_x + 1, btn_y + 1, sc(5), sc(40), COL_SIGNAL);
        drawProp(buf, pitch, btn_x + sc(30), btn_y + sc(13), btn_lbl, COL_INK, 16.0, 1.65);

        drawProp(buf, pitch, w.x + sc(28), w.y + w.h - sc(50), if (sel.id == 2 and DESK_W == uhd.width) "4K TV calibration   3840 x 2160   2px green frame on black" else sel.desc, COL_INK, 16.0, 1.5);
    }

    fn drawSysWindow(self: *const Desktop, buf: [*]u32, pitch: usize, active: bool, info: *const DesktopInfo) void {
        const w = &self.win_sys;
        if (!w.visible) return;
        self.drawWindowChrome(buf, pitch, w, active);

        const lx = w.x + sc(28);
        var ly = w.y + sc(66);
        var b: [144]u8 = undefined;

        const mk_hdr = std.fmt.bufPrint(&b, "MULTIKERNEL 4-OS   |   QUANTUM {d}ms   |   SYSCALLS {d}   |   REMOXFS txg=#{d} ({d} files)", .{
            view.quantum_ms, view.syscall_count, view.txg, view.files,
        }) catch b[0..0];
        drawProp(buf, pitch, lx, ly, mk_hdr, COL_INK, 16.5, 1.55);
        ly += sc(40);

        // 4 minimalist 1px-bordered core telemetry bars (proportional tag + fixed-width numeric %)
        const tags = [_][]const u8{ "C0:UI", "C1:USR", "C2:VLT", "C3:DBG" };
        var c: usize = 0;
        while (c < 4) : (c += 1) {
            const bx: i32 = lx + @as(i32, @intCast(c)) * sc(424);
            const online = view.online[c];
            const pct = view.load[c];
            const bar_w: i32 = sc(178);
            const tcol: u32 = if (c == 3) COL_SIGNAL else if (online) COL_INK else COL_MUTED;
            drawProp(buf, pitch, bx, ly, tags[c], tcol, 16.0, 1.55);
            const pct_s = std.fmt.bufPrint(&b, "{d: >3}%", .{pct}) catch "  0%";
            drawMono(buf, pitch, bx + sc(116), ly, pct_s, tcol, 16.0, 1.55);
            strokeBox(buf, pitch, bx + sc(214), ly + sc(3), bar_w, sc(12), COL_BORDER_DIM);
            if (online) {
                const fill_w: i32 = if (c == 3) (bar_w - 2) else @divTrunc(@as(i32, pct) * (bar_w - 2), 100);
                const col: u32 = if (c == 3) COL_SIGNAL else if (pct > 75) COL_SIGNAL else if (pct > 25) COL_INK else COL_SAGE;
                if (fill_w > 0) fillBox(buf, pitch, bx + sc(214) + 1, ly + sc(3) + 1, fill_w, sc(12) - 2, col);
            }
        }
        ly += sc(40);

        fillBox(buf, pitch, w.x + sc(24), ly, w.w - sc(48), 1, COL_RULE);
        ly += sc(22);

        const split_x = w.x + sc(836);
        fillBox(buf, pitch, split_x, ly, 1, w.y + w.h - ly - sc(22), COL_RULE);

        var sy = ly;
        const val_x = lx + sc(174);
        drawProp(buf, pitch, lx, sy, "THE FOUNDATION + MATRIX + SIN CITY", COL_MUTED, 15.0, 1.45);
        sy += sc(36);
        const qv = view.verdict;
        const sins = view.sins;
        const qcol: u32 = if (qv == .unanimous_4_of_4) COL_SAGE else COL_SIGNAL;
        const fq_s = std.fmt.bufPrint(&b, ":  {s}  |  SIN CITY: {d}", .{ qv.label(), sins }) catch b[0..0];
        drawProp(buf, pitch, lx, sy, "QUORUM", qcol, 16.0, 1.55);
        drawProp(buf, pitch, val_x, sy, fq_s, qcol, 16.0, 1.55);
        sy += sc(32);
        drawProp(buf, pitch, lx, sy, "ISOLATION", COL_MUTED, 16.0, 1.5);
        drawProp(
            buf,
            pitch,
            val_x,
            sy,
            if (view.stage2)
                ":  EL2 HYP + STAGE-2 VTTBR SEALED (4/4) + DACR"
            else if (view.hyp)
                ":  EL2 HYP (0x1A) + CNTHP FIQ + 16 MMU DOMAINS"
            else
                ":  ARMv7 USR/SVC + 16 MMU DOMAINS + CNTP WCET",
            if (view.hyp) COL_SAGE else COL_INK,
            16.0,
            1.55,
        );
        sy += sc(32);
        const dbg_hb = view.heartbeat;
        const heals = view.heals;
        const net_s = std.fmt.bufPrint(&b, ":  SWMR 4x64B ARMED (heals={d}  hb={d})", .{ heals, dbg_hb }) catch b[0..0];
        drawProp(buf, pitch, lx, sy, "CORE 3 OS", COL_SIGNAL, 16.0, 1.55);
        drawProp(buf, pitch, val_x, sy, net_s, COL_SIGNAL, 16.0, 1.55);
        sy += sc(32);
        const disp_s = std.fmt.bufPrint(&b, ":  remox.local ({d}.{d}.{d}.{d})  {d}x{d} VECTOR", .{
            info.ip[0], info.ip[1], info.ip[2], info.ip[3], DESK_W, DESK_H,
        }) catch b[0..0];
        drawProp(buf, pitch, lx, sy, "NET/DISP", COL_MUTED, 16.0, 1.5);
        drawProp(buf, pitch, val_x, sy, disp_s, COL_MUTED, 16.0, 1.5);
        sy += sc(40);

        // 1px framed Perimeter / MMU Trap / OS-3 Live Heal Box (pure black interior!)
        const box_w: i32 = split_x - lx - sc(28);
        const box_h: i32 = sc(84);
        if (view.sec_faults_blocked > 0) {
            strokeBox(buf, pitch, lx, sy, box_w, box_h, COL_SIGNAL);
            fillBox(buf, pitch, lx + 1, sy + 1, sc(5), box_h - 2, COL_SIGNAL);
            const kstr = std.mem.sliceTo(&view.sec_last_kind, 0);
            const pstr = std.mem.sliceTo(&view.sec_last_proc, 0);
            const t1 = std.fmt.bufPrint(&b, "TRAP x{d}: {s} KILLED PID {d} ({s})", .{
                view.sec_faults_blocked, kstr, view.sec_last_pid, pstr,
            }) catch b[0..0];
            drawProp(buf, pitch, lx + sc(22), sy + sc(16), t1, COL_SIGNAL, 16.0, 1.55);
            const t2 = std.fmt.bufPrint(&b, "USR/D{d} -> DFAR=0x{X:0>8}  FSR=0x{X:0>4}  BLOCKED", .{
                view.sec_last_domain, view.sec_last_addr, view.sec_last_fsr & 0xFFFF,
            }) catch b[0..0];
            drawMono(buf, pitch, lx + sc(22), sy + sc(48), t2, COL_INK, 15.0, 1.45);
        } else if (heals > 0) {
            strokeBox(buf, pitch, lx, sy, box_w, box_h, COL_SAGE);
            fillBox(buf, pitch, lx + 1, sy + 1, sc(5), box_h - 2, COL_SAGE);
            const h1 = std.fmt.bufPrint(&b, "OS-3 HEALED OS-0 LIVE x{d}  (ZERO REBOOT!)", .{heals}) catch b[0..0];
            drawProp(buf, pitch, lx + sc(22), sy + sc(16), h1, COL_SAGE, 16.0, 1.55);
            const rsn = std.mem.sliceTo(view.reason[0..52], 0);
            drawProp(buf, pitch, lx + sc(22), sy + sc(48), rsn, COL_INK, 15.0, 1.45);
        } else {
            strokeBox(buf, pitch, lx, sy, box_w, box_h, COL_SAGE);
            drawProp(buf, pitch, lx + sc(20), sy + sc(16), "PERIMETER CLEAN   (0 HARDWARE TRAPS)", COL_SAGE, 16.0, 1.55);
            drawProp(buf, pitch, lx + sc(20), sy + sc(48), "Click [Exploit] or ssh -> crash0 / exploit", COL_MUTED, 15.0, 1.45);
        }

        // Right Column: Live Process Table (STRICT FIXED-WIDTH VECTOR MONOSPACE FOR TABULAR COLUMNS!)
        const rx = split_x + sc(28);
        var py = ly;
        drawMono(buf, pitch, rx, py, "PID  ST   RING    CPU  C  PROCESS", COL_MUTED, 15.5, 1.45);
        py += sc(36);
        var shown: usize = 0;
        for (&view.procs) |*p| {
            if (p.pid == 0) continue;
            if (shown >= 7) break;
            const core_ch: u8 = if (p.running_core < 4) ('0' + p.running_core) else '-';
            var rbuf: [8]u8 = undefined;
            const ring = if (p.core_affinity == 3)
                "OS3/DB"
            else if (p.is_kernel)
                "KRN/D0"
            else
                (std.fmt.bufPrint(&rbuf, "USR/D{d}", .{p.domain_id}) catch "USR   ");
            const pl = std.fmt.bufPrint(&b, "{d: >3}  {s:<3}  {s:<6} {d: >3}%  {c}  {s}", .{
                p.pid, std.mem.sliceTo(&p.status, 0), ring, p.cpu_pct, core_ch, p.nameSlice(),
            }) catch b[0..0];
            const pcol: u32 = if (p.zombie) COL_SIGNAL else if (p.core_affinity == 3) COL_SIGNAL else if (!p.is_kernel) COL_SAGE else COL_INK;
            drawMono(buf, pitch, rx, py, pl, pcol, 15.5, 1.5);
            py += sc(32);
            shown += 1;
        }
    }

    /// Window 03: Interactive Notepad & Live OS-3 Crashdump Viewer (editable via USB KBD + save to REMOXFS!)
    fn drawNoteWindow(self: *const Desktop, buf: [*]u32, pitch: usize, active: bool) void {
        const w = &self.win_note;
        if (!w.visible) return;
        self.drawWindowChrome(buf, pitch, w, active);

        const lx = w.x + sc(22);
        const text_top = w.y + sc(62);
        const foot_y = w.y + w.h - sc(56);
        const line_h = sc(25);
        const max_lines: usize = @intCast(@max(@divTrunc(foot_y - text_top - sc(8), line_h), 1));
        const char_w: i32 = @max(@as(i32, @intFromFloat(@ceil(7.4 * fs(13.5) * 0.1))), 5);
        const max_cols: usize = @intCast(@max(@divTrunc(w.w - sc(44), char_w), 12));

        // Collect wrapped/split lines and show the newest `max_lines` so tail & typing stay visible!
        const LineSlice = struct { s: usize, e: usize };
        var lines: [64]LineSlice = undefined;
        var lcnt: usize = 0;
        var i: usize = 0;
        const txt = self.note_buf[0..self.note_len];
        while (i <= txt.len and lcnt < lines.len) {
            const start = i;
            var col: usize = 0;
            while (i < txt.len and txt[i] != '\n' and col < max_cols) : ({
                i += 1;
                col += 1;
            }) {}
            lines[lcnt] = .{ .s = start, .e = i };
            lcnt += 1;
            if (i < txt.len and txt[i] == '\n') {
                i += 1;
            } else if (i >= txt.len) {
                break;
            }
        }

        const first_line: usize = if (lcnt > max_lines) lcnt - max_lines else 0;
        var ly = text_top;
        var li = first_line;
        while (li < lcnt) : (li += 1) {
            const sl = txt[lines[li].s..lines[li].e];
            const is_hdr = std.mem.startsWith(u8, sl, "===") or std.mem.startsWith(u8, sl, "REASON:");
            const is_reg = std.mem.startsWith(u8, sl, "PC=") or std.mem.startsWith(u8, sl, "CPSR=");
            const col: u32 = if (is_hdr) COL_SIGNAL else if (is_reg) COL_SAGE else if (std.mem.startsWith(u8, sl, "---")) COL_MUTED else COL_INK;
            if (sl.len > 0) {
                drawMono(buf, pitch, lx, ly, sl, col, 13.5, 1.35);
            }
            if (active and li + 1 == lcnt) {
                const cur_x = lx + vector.measureTextMono(sl, fs(13.5)) + sc(2);
                if (cur_x < w.x + w.w - sc(18)) {
                    fillBox(buf, pitch, cur_x, ly - sc(1), sc(2), sc(16), COL_SIGNAL);
                }
            }
            ly += line_h;
        }

        // Minimal 1px footer toolbar: [DUMP]  [SAVE]  [CLR]  + status
        fillBox(buf, pitch, w.x + sc(16), foot_y, w.w - sc(32), 1, COL_RULE);
        const by = foot_y + sc(11);
        const bh = sc(34);
        const btns = [_][]const u8{ "DUMP", "SAVE", "CLR" };
        var bx = lx;
        for (btns) |bl| {
            const bw = measureProp(bl, 14.0) + sc(28);
            strokeBox(buf, pitch, bx, by, bw, bh, COL_BORDER_DIM);
            drawProp(buf, pitch, bx + sc(14), by + sc(10), bl, COL_INK, 14.0, 1.4);
            bx += bw + sc(14);
        }
        drawProp(buf, pitch, bx + sc(10), by + sc(10), self.note_status, COL_MUTED, 14.0, 1.35);
    }

    // Tiny cached dirty-rect cursor compositor (0.04 ms per move -> silky 120Hz+ cursor tracking!)
    const CUR_PAD: i32 = 8;
    const CUR_W: i32 = 68;
    const CUR_H: i32 = 88;
    var cursor_patch: [96 * 96]u32 align(16) = undefined;

    /// Razor-sharp Anti-Aliased SVG Vector Pointer Cursor drawn into any surface at (ox, oy)
    pub fn drawCursorAt(buf: [*]u32, pitch: usize, bw: usize, bh: usize, ox: i32, oy: i32) void {
        const cx: f32 = @floatFromInt(ox);
        const cy: f32 = @floatFromInt(oy);
        const s: f32 = if (HD_SCALE == 1) 0.9 else fs(1.55);
        const path = "M0 0 L0 19 L5.2 14.2 L9.2 22 L12.0 20.6 L8.0 13.0 L14.5 12.6 Z";
        vector.drawSvgPath(buf, pitch, bw, bh, cx, cy, s, fs(3.6), COL_BLACK, path);
        vector.drawSvgPath(buf, pitch, bw, bh, cx, cy, s, fs(1.8), COL_INK, path);
    }

    fn blitBgRect(src_bg: [*]const u32, fb_dst: [*]u32, fb_pitch: usize, rx: i32, ry: i32, rw: i32, rh: i32) void {
        const x0 = @max(rx, 0);
        const y0 = @max(ry, 0);
        const x1 = @min(rx + rw, @as(i32, @intCast(DESK_W)));
        const y1 = @min(ry + rh, @as(i32, @intCast(DESK_H)));
        if (x0 >= x1 or y0 >= y1) return;
        const count: usize = @intCast(x1 - x0);
        const ux0: usize = @intCast(x0);
        var py = y0;
        while (py < y1) : (py += 1) {
            const uy: usize = @intCast(py);
            @memcpy(fb_dst[uy * fb_pitch + ux0 ..][0..count], src_bg[uy * DESK_W + ux0 ..][0..count]);
        }
    }

    fn blitCursorPatch(src_bg: [*]const u32, fb_dst: [*]u32, fb_pitch: usize, rx: i32, ry: i32, rw: i32, rh: i32, cur_x: i32, cur_y: i32) void {
        const x0 = @max(rx, 0);
        const y0 = @max(ry, 0);
        const x1 = @min(rx + rw, @as(i32, @intCast(DESK_W)));
        const y1 = @min(ry + rh, @as(i32, @intCast(DESK_H)));
        if (x0 >= x1 or y0 >= y1) return;
        const pw: usize = @intCast(x1 - x0);
        const ph: usize = @intCast(y1 - y0);
        if (pw > 96 or ph > 96) return;
        const ux0: usize = @intCast(x0);
        // 1. Copy clean background patch from cached ARM RAM shadow canvas
        var r: usize = 0;
        while (r < ph) : (r += 1) {
            const sy = @as(usize, @intCast(y0)) + r;
            @memcpy(cursor_patch[r * pw ..][0..pw], src_bg[sy * DESK_W + ux0 ..][0..pw]);
        }
        // 2. Render anti-aliased vector cursor cleanly into cached RAM patch
        drawCursorAt(&cursor_patch, pw, pw, ph, cur_x - x0, cur_y - y0);
        // 3. Single atomic pass straight to visible framebuffer (zero flicker!)
        r = 0;
        while (r < ph) : (r += 1) {
            const dy = @as(usize, @intCast(y0)) + r;
            @memcpy(fb_dst[dy * fb_pitch + ux0 ..][0..pw], cursor_patch[r * pw ..][0..pw]);
        }
    }

    /// Ultra-fast hardware-speed cursor update (~0.04 ms vs ~30 ms full redraw -> silky 120Hz+ feel!).
    /// Never re-renders desktop text or copies 8.3 MB: updates ONLY the tiny dirty patch around the pointer!
    pub fn fastUpdateCursor(self: *Desktop) void {
        if (!self.fb.ok or self.dirty or !self.cursor_dirty) return;
        if (hw.IS_ARMV7 and DESK_W == uhd.width) {
            self.cursor_dirty = false;
            return;
        }
        const src_bg: [*]const u32 = canvasPtr();
        const page_addr = self.fb.arm_addr + @as(usize, self.page) * @as(usize, self.fb.height) * @as(usize, self.fb.pitch);
        const fb_dst: [*]u32 = @ptrFromInt(page_addr);
        const fb_pitch: usize = @as(usize, self.fb.pitch) / 4;

        const ox = self.drawn_cx - CUR_PAD;
        const oy = self.drawn_cy - CUR_PAD;
        const nx = self.cursor_x - CUR_PAD;
        const ny = self.cursor_y - CUR_PAD;

        if (self.drawn_cx >= -CUR_W) {
            const ux0 = @min(ox, nx);
            const uy0 = @min(oy, ny);
            const ux1 = @max(ox + CUR_W, nx + CUR_W);
            const uy1 = @max(oy + CUR_H, ny + CUR_H);
            if ((ux1 - ux0) <= 96 and (uy1 - uy0) <= 96) {
                // Single flicker-free atomic union patch!
                blitCursorPatch(src_bg, fb_dst, fb_pitch, ux0, uy0, ux1 - ux0, uy1 - uy0, self.cursor_x, self.cursor_y);
            } else {
                // Wide flick: restore old 34x44 patch then stamp new 34x44 patch!
                blitBgRect(src_bg, fb_dst, fb_pitch, ox, oy, CUR_W, CUR_H);
                blitCursorPatch(src_bg, fb_dst, fb_pitch, nx, ny, CUR_W, CUR_H, self.cursor_x, self.cursor_y);
            }
        } else {
            blitCursorPatch(src_bg, fb_dst, fb_pitch, nx, ny, CUR_W, CUR_H, self.cursor_x, self.cursor_y);
        }
        hw.dsb();
        self.drawn_cx = self.cursor_x;
        self.drawn_cy = self.cursor_y;
        self.cursor_dirty = false;
    }

    pub fn render(self: *Desktop, info: *const DesktopInfo, stats: anytype) void {
        if (!self.fb.ok) return;

        const now = hw.nowUs();
        if (self.last_flip_us != 0 and (now -% self.last_flip_us) < 12_000) return;

        host.snapshot(&view);
        const buf: [*]u32 = canvasPtr();
        const pitch: usize = DESK_W;

        const fw: i32 = @intCast(@max(info.cal.fb_w, 1));
        const fh: i32 = @intCast(@max(info.cal.fb_h, 1));
        const ml: i32 = @divTrunc(info.cal.left * @as(i32, @intCast(DESK_W)), fw);
        const mr: i32 = @divTrunc(info.cal.right * @as(i32, @intCast(DESK_W)), fw);
        const mt: i32 = @divTrunc(info.cal.top * @as(i32, @intCast(DESK_H)), fh);
        const vis_x0 = ml;
        const vis_y0 = mt;
        const vis_x1 = @as(i32, @intCast(DESK_W)) - mr;

        // 1. Pure True-OLED Black (#000000) Infinite Canvas — ZERO clutter, ZERO pixelation!
        @memset(buf[0 .. DESK_W * DESK_H], COL_BLACK);

        // 2. Minimalist Top Strip — pure black + exact 1px #777777 hairline rule
        const bar_h: i32 = sc(48);
        fillBox(buf, pitch, vis_x0, vis_y0 + bar_h - 1, vis_x1 - vis_x0, 1, COL_BORDER_DIM);

        var b: [140]u8 = undefined;
        fillBox(buf, pitch, vis_x0 + sc(16), vis_y0 + sc(20), sc(7), sc(7), COL_SIGNAL);
        const top_items = computeTopBar(vis_x0);
        for (top_items) |item| {
            drawProp(buf, pitch, item.x0, vis_y0 + sc(15), item.label, COL_INK, 18.0, 1.75);
        }

        // Fixed architectural | | right-side columns — ZERO horizontal jitter as uptime ticks!
        const col_up_w: i32 = sc(126);
        const col_el_w: i32 = sc(114);
        const col_ssh_w: i32 = sc(96);
        const col_host_w: i32 = sc(148);
        const x_up: i32 = vis_x1 - sc(16) - col_up_w;
        const x_el: i32 = x_up - col_el_w;
        const x_ssh: i32 = x_el - col_ssh_w;
        const x_host: i32 = x_ssh - col_host_w;
        const div_y: i32 = vis_y0 + sc(13);
        const div_h: i32 = sc(22);

        if (DESK_W == uhd.width) drawMono(buf, pitch, x_host - sc(250), vis_y0 + sc(16), "4K  3840x2160  30HZ", COL_SAGE, 16.0, 1.55);
        fillBox(buf, pitch, x_host, div_y, 1, div_h, COL_RULE);
        drawProp(buf, pitch, x_host + sc(14), vis_y0 + sc(16), "remox.local", COL_MUTED, 16.5, 1.5);

        fillBox(buf, pitch, x_ssh, div_y, 1, div_h, COL_RULE);
        drawProp(buf, pitch, x_ssh + sc(14), vis_y0 + sc(16), "SSH-2", COL_MUTED, 16.5, 1.5);

        fillBox(buf, pitch, x_el, div_y, 1, div_h, COL_RULE);
        const el_lbl = if (view.stage2) "EL2+S2" else if (view.hyp) "EL2 HYP" else "4-OS";
        drawProp(buf, pitch, x_el + sc(14), vis_y0 + sc(16), el_lbl, if (view.stage2) COL_SAGE else COL_MUTED, 16.5, 1.55);

        fillBox(buf, pitch, x_up, div_y, 1, div_h, COL_RULE);
        const up_s = std.fmt.bufPrint(&b, "{d: >6}s", .{now / 1_000_000}) catch "     0s";
        drawMono(buf, pitch, x_up + sc(14), vis_y0 + sc(16), up_s, COL_INK, 16.5, 1.55);
        fillBox(buf, pitch, vis_x1 - sc(16), div_y, 1, div_h, COL_RULE);

        // 3. Draw 1px #777777 Full HD windows in Z-order (back -> front!)
        for (self.z_order, 0..) |wid, zi| {
            const is_front = (zi == 2);
            switch (wid) {
                0 => self.drawAppsWindow(buf, pitch, is_front),
                1 => self.drawSysWindow(buf, pitch, is_front, info),
                else => self.drawNoteWindow(buf, pitch, is_front),
            }
        }

        // Show the actual physical edges during a live margin adjustment.
        // An ordinary desktop launch uses the saved layout without a frame.
        if (DESK_W == uhd.width) {
            if (!std.meta.eql(self.last_cal, info.cal)) {
                self.show_rulers = info.cal.left == 0 and info.cal.right == 0 and info.cal.top == 0 and info.cal.bottom == 0;
                self.show_frame = !self.show_rulers;
                self.preview = .{ .top = info.cal.top, .bottom = info.cal.bottom };
            }
            self.last_cal = info.cal;
            if (self.show_rulers) {
                drawRulers(buf, pitch);
            } else if (self.show_frame) {
                const readout = std.fmt.bufPrint(&b, "TOP {d} PX    BOTTOM {d} PX    UP/DOWN  BOTTOM    SHIFT+UP/DOWN  TOP    F8  HIDE", .{
                    self.preview.top, self.preview.bottom,
                }) catch "";
                const tw = vector.measureTextMono(readout, fs(17));
                const x = @divTrunc(@as(i32, @intCast(DESK_W)) - tw, 2);
                const y: i32 = @intCast(DESK_H / 2);
                fillBox(buf, pitch, x - sc(18), y - sc(20), tw + sc(36), sc(40), COL_BLACK);
                drawMono(buf, pitch, x, y - sc(9), readout, COL_INK, 17, 1.65);
                uhd.edgeFrame(buf[0 .. DESK_W * DESK_H], DESK_W, DESK_H, .{
                    @intCast(ml), @intCast(mr), @intCast(self.preview.top), @intCast(self.preview.bottom),
                }, 1);
            }
        }

        // Present through the live cursor compositor or flip an HD page.
        const num_pages: u32 = if (self.double_buf) 2 else 1;
        const draw_page: u32 = (self.page + 1) % num_pages;
        const page_addr = self.fb.arm_addr + @as(usize, draw_page) * @as(usize, self.fb.height) * @as(usize, self.fb.pitch);
        const fb_dst: [*]u32 = @ptrFromInt(page_addr);
        const fb_pitch_u32: usize = @as(usize, self.fb.pitch) / 4;

        const completed = hw.nowUs();
        stats.ren_us = @truncate(completed -% now);
        const rt_pointer = hw.IS_ARMV7 and DESK_W == uhd.width;
        if (rt_pointer) {
            host.present();
        } else if (fb_pitch_u32 == DESK_W) {
            const n = DESK_W * DESK_H;
            if (hw.IS_ARMV7) uhd.copy(fb_dst[0..n], buf[0..n]) else @memcpy(fb_dst[0..n], buf[0..n]);
        } else {
            var ry: usize = 0;
            while (ry < DESK_H) : (ry += 1) {
                @memcpy(fb_dst[ry * fb_pitch_u32 ..][0..DESK_W], buf[ry * DESK_W ..][0..DESK_W]);
            }
        }
        // Stamp anti-aliased vector cursor cleanly onto off-screen target page (keeps `desk_canvas` cursor-free!)
        if (!rt_pointer) blitCursorPatch(buf, fb_dst, fb_pitch_u32, self.cursor_x - CUR_PAD, self.cursor_y - CUR_PAD, CUR_W, CUR_H, self.cursor_x, self.cursor_y);
        hw.dsb();

        if (self.double_buf) {
            self.page = draw_page;
            host.flip(self.page * self.fb.height);
        }
        self.drawn_cx = self.cursor_x;
        self.drawn_cy = self.cursor_y;
        self.last_flip_us = hw.nowUs();
        stats.blt_us = @truncate(self.last_flip_us -% completed);
        if (!disk) {
            stats.fb_base_addr = self.fb.arm_addr;
            stats.fb_arm_addr = page_addr;
            stats.fb_width = self.fb.width;
            stats.fb_height = self.fb.height;
            stats.fb_virt_height = self.fb.virt_height;
            stats.fb_pitch = self.fb.pitch;
        }
        self.dirty = false;
        self.cursor_dirty = false;
    }

    fn hitRect(px: i32, py: i32, x: i32, y: i32, w: i32, h: i32) bool {
        return px >= x and px < x + w and py >= y and py < y + h;
    }

    fn activateIcon(self: *Desktop, icon_id: u8) AppChoice {
        return switch (icon_id) {
            0 => .launch_nexus7,
            1 => .launch_js_nexus7,
            2 => .launch_testcard,
            3 => {
                self.win_sys.visible = true;
                self.bringToFront(1);
                self.dirty = true;
                return .none;
            },
            4 => {
                self.last_spawn_pid = host.probe();
                self.win_sys.visible = true;
                self.dirty = true;
                return .none;
            },
            5 => .reboot_rover,
            else => .none,
        };
    }

    /// Translate USB HID Boot Keyboard usage code + Shift modifier into printable ASCII for Notepad!
    fn hidKeyToAscii(code: u8, mods: u8) ?u8 {
        const shift = (mods & 0x22) != 0;
        if (code >= 0x04 and code <= 0x1D) {
            const base: u8 = if (shift) 'A' else 'a';
            return base + (code - 0x04);
        }
        if (code >= 0x1E and code <= 0x27) {
            const normal = "1234567890";
            const shifted = "!@#$%^&*()";
            const idx = code - 0x1E;
            return if (shift) shifted[idx] else normal[idx];
        }
        return switch (code) {
            0x28 => '\n',
            0x2C => ' ',
            0x2D => if (shift) '_' else '-',
            0x2E => if (shift) '+' else '=',
            0x2F => if (shift) '{' else '[',
            0x30 => if (shift) '}' else ']',
            0x31 => if (shift) '|' else '\\',
            0x33 => if (shift) ':' else ';',
            0x34 => if (shift) '"' else '\'',
            0x36 => if (shift) '<' else ',',
            0x37 => if (shift) '>' else '.',
            0x38 => if (shift) '?' else '/',
            else => null,
        };
    }

    pub fn handleHid(self: *Desktop, ev: usb_eth.HidEvent, cal: *const testcard.CalibRect) AppChoice {
        const fw: i32 = @intCast(@max(cal.fb_w, 1));
        const fh: i32 = @intCast(@max(cal.fb_h, 1));
        const ml: i32 = @divTrunc(cal.left * @as(i32, @intCast(DESK_W)), fw);
        const mr: i32 = @divTrunc(cal.right * @as(i32, @intCast(DESK_W)), fw);
        const mt: i32 = @divTrunc(cal.top * @as(i32, @intCast(DESK_H)), fh);
        const mb: i32 = @divTrunc(cal.bottom * @as(i32, @intCast(DESK_H)), fh);

        if (DESK_W == uhd.width and ev.key_pressed == 0x42 and !ev.key_repeat and self.dragging_win == null) { // USB F9
            self.show_rulers = !self.show_rulers;
            self.show_frame = false;
            self.dirty = true;
        }
        if (DESK_W == uhd.width and ev.key_pressed == 0x41 and !ev.key_repeat) { // USB F8
            self.show_rulers = false;
            self.show_frame = !self.show_frame;
            self.dirty = true;
        }
        if (self.show_rulers) {
            if (ev.key_pressed == 0x29) {
                self.show_rulers = false;
                self.dirty = true;
            }
            self.cursor_x = std.math.clamp(self.cursor_x + ev.mouse_dx * HD_SCALE, ml, @as(i32, @intCast(DESK_W)) - mr - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + ev.mouse_dy * HD_SCALE, mt, @as(i32, @intCast(DESK_H)) - mb - 1);
            return .none;
        }
        if (self.show_frame and !ev.key_repeat and self.preview.nudge(ev.key_pressed, ev.modifiers, DESK_H)) {
            self.dirty = true;
        }
        if (hw.IS_ARMV7 and DESK_W == uhd.width and self.dragging_win != null) {
            self.cursor_x = std.math.clamp(self.cursor_x + ev.mouse_dx * HD_SCALE, ml, @as(i32, @intCast(DESK_W)) - mr - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + ev.mouse_dy * HD_SCALE, mt, @as(i32, @intCast(DESK_H)) - mb - 1);
            const win = self.getWin(self.dragging_win.?);
            const x = std.math.clamp(self.cursor_x - self.drag_off_x, ml, @as(i32, @intCast(DESK_W)) - mr - sc(120));
            const y = std.math.clamp(self.cursor_y - self.drag_off_y, mt + sc(50), @as(i32, @intCast(DESK_H)) - mb - sc(60));
            if (ev.key_pressed == 0x29 or ev.mouse_buttons & 1 == 0) {
                host.outline(null);
                if (ev.key_pressed != 0x29) {
                    win.x = x;
                    win.y = y;
                }
                self.dragging_win = null;
                self.dirty = true;
            } else {
                host.outline(&.{ .x = x, .y = y, .w = win.w, .h = win.h });
            }
            return .none;
        }

        // If Notepad window (wid=2) is active & visible, route typing keys directly into Notepad!
        if (ev.key_pressed != 0 and self.z_order[2] == 2 and self.win_note.visible) {
            if (ev.key_pressed == 0x2A) { // Backspace
                if (self.note_len > 0) {
                    self.note_len -= 1;
                    self.note_status = "EDITED";
                    self.dirty = true;
                }
            } else if (ev.key_pressed == 0x29) { // ESC -> focus Deck
                self.bringToFront(0);
                self.dirty = true;
            } else if (hidKeyToAscii(ev.key_pressed, ev.modifiers)) |ch| {
                if (self.note_len < self.note_buf.len) {
                    self.note_buf[self.note_len] = ch;
                    self.note_len += 1;
                    self.note_status = "EDITED";
                    self.dirty = true;
                }
            }
        } else switch (ev.key_pressed) {
            0 => {},
            0x4F, 0x2B => {
                self.selected_icon = (self.selected_icon + 1) % @as(u8, ICONS.len);
                self.win_apps.visible = true;
                self.bringToFront(0);
                self.dirty = true;
            },
            0x50 => {
                self.selected_icon = if (self.selected_icon == 0) @as(u8, ICONS.len - 1) else self.selected_icon - 1;
                self.win_apps.visible = true;
                self.bringToFront(0);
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
            self.cursor_x = std.math.clamp(self.cursor_x + ev.mouse_dx * HD_SCALE, ml, @as(i32, @intCast(DESK_W)) - mr - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + ev.mouse_dy * HD_SCALE, mt, @as(i32, @intCast(DESK_H)) - mb - 1);
            self.cursor_dirty = true;

            if (self.dragging_win) |dw| {
                const win: *Window = self.getWin(dw);
                win.x = std.math.clamp(self.cursor_x - self.drag_off_x, ml, @as(i32, @intCast(DESK_W)) - mr - sc(120));
                win.y = std.math.clamp(self.cursor_y - self.drag_off_y, mt + sc(50), @as(i32, @intCast(DESK_H)) - mb - sc(60));
                self.dirty = true;
            }
        }

        // Only trigger full window re-render if hover state on an icon OR dismiss square actually changed!
        var new_hover: ?u8 = null;
        if (self.win_apps.visible) {
            for (ICONS) |ic| {
                const bx = self.win_apps.x + sc(ic.rel_x) - sc(16);
                const by = self.win_apps.y + sc(ic.rel_y) - sc(12);
                if (hitRect(self.cursor_x, self.cursor_y, bx, by, sc(164), sc(146))) {
                    new_hover = ic.id;
                    break;
                }
            }
        }
        if (new_hover != self.hover_icon) {
            self.hover_icon = new_hover;
            self.dirty = true;
        }

        var new_hover_dismiss: ?u8 = null;
        const dsz = sc(13);
        var zi: usize = 3;
        while (zi > 0) {
            zi -= 1;
            const wid = self.z_order[zi];
            const win: *const Window = self.getWinConst(wid);
            if (!win.visible) continue;
            const dx = win.x + win.w - sc(32);
            const dy = win.y + sc(17);
            if (hitRect(self.cursor_x, self.cursor_y, dx - sc(10), dy - sc(10), dsz + sc(20), dsz + sc(20))) {
                new_hover_dismiss = wid;
                break;
            }
        }
        if (new_hover_dismiss != self.hover_dismiss) {
            self.hover_dismiss = new_hover_dismiss;
            self.dirty = true;
        }

        if ((ev.mouse_buttons & 1) == 0) {
            self.dragging_win = null;
        }

        // Minimal gesture: right-click anywhere on a window's header collapses/dismisses it!
        if (ev.mouse_click_right) {
            const mx = self.cursor_x;
            const my = self.cursor_y;
            var rzi: usize = 3;
            while (rzi > 0) {
                rzi -= 1;
                const wid = self.z_order[rzi];
                const win: *Window = self.getWin(wid);
                if (!win.visible) continue;
                if (hitRect(mx, my, win.x, win.y, win.w, sc(48))) {
                    win.visible = false;
                    self.dirty = true;
                    return .none;
                }
            }
        }

        if (ev.mouse_click_left) {
            const mx = self.cursor_x;
            const my = self.cursor_y;

            if (my >= mt and my < mt + sc(48)) {
                const top_items = computeTopBar(ml);
                if (mx >= top_items[1].x0 - sc(16) and mx < top_items[1].x1 + sc(16)) {
                    self.win_apps.visible = true;
                    self.bringToFront(0);
                    self.dirty = true;
                } else if (mx >= top_items[2].x0 - sc(16) and mx < top_items[2].x1 + sc(16)) {
                    self.win_sys.visible = true;
                    self.bringToFront(1);
                    self.dirty = true;
                } else if (mx >= top_items[3].x0 - sc(16) and mx < top_items[3].x1 + sc(16)) {
                    self.win_note.visible = true;
                    self.bringToFront(2);
                    self.dirty = true;
                } else if (mx >= top_items[4].x0 - sc(16) and mx < top_items[4].x1 + sc(16)) {
                    return .launch_testcard;
                } else if (mx >= top_items[5].x0 - sc(16) and mx < top_items[5].x1 + sc(16)) {
                    return .launch_nexus7;
                } else if (mx >= top_items[6].x0 - sc(16) and mx < top_items[6].x1 + sc(16)) {
                    return .launch_js_nexus7;
                } else if (mx >= top_items[7].x0 - sc(16) and mx < top_items[7].x1 + sc(16)) {
                    return .launch_rex_demo;
                } else if (mx >= top_items[8].x0 - sc(16) and mx < top_items[8].x1 + sc(16)) {
                    return .launch_v3d_demo;
                }
                return .none;
            }

            var lzi: usize = 3;
            while (lzi > 0) {
                lzi -= 1;
                const wid = self.z_order[lzi];
                const win: *Window = self.getWin(wid);
                if (!win.visible) continue;
                if (!hitRect(mx, my, win.x, win.y, win.w, win.h)) continue;

                self.bringToFront(wid);
                self.dirty = true;

                // Minimal 13x13 hollow square dismiss target in top-right (no Win95 [X]!)
                if (hitRect(mx, my, win.x + win.w - sc(44), win.y + sc(6), sc(36), sc(36))) {
                    win.visible = false;
                    return .none;
                }
                if (my < win.y + sc(48)) {
                    self.dragging_win = wid;
                    self.drag_off_x = mx - win.x;
                    self.drag_off_y = my - win.y;
                    if (hw.IS_ARMV7 and DESK_W == uhd.width) {
                        host.outline(&.{ .x = win.x, .y = win.y, .w = win.w, .h = win.h });
                    }
                    return .none;
                }

                if (wid == 2) {
                    // Notepad footer buttons: [DUMP]  [SAVE]  [CLR]
                    const foot_y = win.y + win.h - sc(56);
                    const by = foot_y + sc(11);
                    const bh = sc(34);
                    if (my >= by and my < by + bh) {
                        const btns = [_][]const u8{ "DUMP", "SAVE", "CLR" };
                        var bx = win.x + sc(22);
                        for (btns, 0..) |bl, bi| {
                            const bw = measureProp(bl, 14.0) + sc(28);
                            if (mx >= bx and mx < bx + bw) {
                                switch (bi) {
                                    0 => self.populateCrashdumpNotepad(),
                                    1 => {
                                        const ok = host.save(&self.note_buf, self.note_len);
                                        self.note_status = if (ok) "SAVED REMOXFS" else "SAVE FAILED";
                                    },
                                    else => {
                                        self.note_len = 0;
                                        self.note_status = "CLEARED";
                                    },
                                }
                                self.dirty = true;
                                return .none;
                            }
                            bx += bw + sc(14);
                        }
                    }
                    return .none;
                }

                if (wid == 0) {
                    const rapp_y = win.y + win.h - sc(118);
                    if (my >= rapp_y and my < rapp_y + sc(38)) {
                        var chip_x = win.x + sc(28);
                        for (&view.apps, 0..) |*a, sidx| {
                            if (!a.used) continue;
                            var cb: [36]u8 = undefined;
                            const ctxt = std.fmt.bufPrint(&cb, "> {s} v{d}", .{ a.nameSlice(), a.version }) catch a.nameSlice();
                            const cw: i32 = measureProp(ctxt, 16.0) + sc(28);
                            if (mx >= chip_x and mx < chip_x + cw) {
                                self.last_spawn_pid = host.launch(sidx);
                                self.dirty = true;
                                return .none;
                            }
                            chip_x += cw + sc(16);
                        }
                    }
                    const btn_w: i32 = measureProp("LAUNCH", 16.0) + sc(56);
                    const btn_x = win.x + win.w - btn_w - sc(28);
                    const btn_y = win.y + win.h - sc(64);
                    if (hitRect(mx, my, btn_x, btn_y, btn_w, sc(42))) {
                        return self.activateIcon(self.selected_icon);
                    }
                    for (ICONS) |ic| {
                        const bx = win.x + sc(ic.rel_x) - sc(16);
                        const by = win.y + sc(ic.rel_y) - sc(12);
                        if (hitRect(mx, my, bx, by, sc(164), sc(146))) {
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
