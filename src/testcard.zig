//! Classic Broadcast TV Calibration Test Card (Philips PM5544 / SMPTE tribute)
//! Native 1920x1080 double-buffered with 1px GREEN inner border & FULL RED outer fill.
//! Direct-manipulation HCI design (Xerox PARC / Fitts's Law):
//!   - Generous 110px edge & corner hit zones with instant YELLOW hover glow
//!   - Bold 2x cursor that morphs into <->, ^v, diagonal corner arrows, or 4-way Move
//!   - 4 Corner Brackets (TL/TR/BL/BR) + 4 Edge Grab Pills (never clipped by bezel)
//!   - Keyboard:
//!       TAB           : Cycle focus (ALL -> TOP -> RIGHT -> BOTTOM -> LEFT)
//!       ARROWS        : Move picture (or move highlighted edge when single-edge focused)
//!       SHIFT+ARROWS  : Resize width/height (Right/Left = W, Down/Up = H)
//!       + / -         : Grow / Shrink all 4 edges equally
//!       CTRL          : 10px fast step
//!       R / SPACE/ESC : Reset 0px Full / Save & Exit

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const console_mod = @import("console.zig");
const usb_eth = @import("usb_eth.zig");

pub const CalibRect = struct {
    fb_w: u32 = 1920,
    fb_h: u32 = 1080,
    left: i32 = 38,
    right: i32 = 39,
    top: i32 = 22,
    bottom: i32 = 22,

    pub fn clamp(self: *CalibRect) void {
        const w: i32 = @intCast(self.fb_w);
        const h: i32 = @intCast(self.fb_h);
        const min_w: i32 = 320;
        const min_h: i32 = 200;
        self.left = std.math.clamp(self.left, 0, w - min_w);
        self.right = std.math.clamp(self.right, 0, w - min_w - self.left);
        self.top = std.math.clamp(self.top, 0, h - min_h);
        self.bottom = std.math.clamp(self.bottom, 0, h - min_h - self.top);
    }

    pub fn activeW(self: *const CalibRect) u32 {
        const w = @as(i32, @intCast(self.fb_w)) - self.left - self.right;
        return @intCast(@max(w, 64));
    }

    pub fn activeH(self: *const CalibRect) u32 {
        const h = @as(i32, @intCast(self.fb_h)) - self.top - self.bottom;
        return @intCast(@max(h, 64));
    }
};

pub const HitZone = enum {
    none,
    move_picture,
    left_edge,
    right_edge,
    top_edge,
    bottom_edge,
    corner_tl,
    corner_tr,
    corner_bl,
    corner_br,
    btn_reset,
    btn_save,
};

pub const KeyFocus = enum(u8) {
    all = 0,
    top = 1,
    right = 2,
    bottom = 3,
    left = 4,

    pub fn next(self: KeyFocus) KeyFocus {
        return @enumFromInt((@intFromEnum(self) + 1) % 5);
    }

    pub fn label(self: KeyFocus) []const u8 {
        return switch (self) {
            .all => "ALL (Arrows=Move, Shift=Size)",
            .top => "TOP EDGE (Up/Down Arrows)    ",
            .right => "RIGHT EDGE (Left/Right)      ",
            .bottom => "BOTTOM EDGE (Up/Down Arrows) ",
            .left => "LEFT EDGE (Left/Right)       ",
        };
    }
};

const BtnRect = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

fn ptInBtn(px: i32, py: i32, r: BtnRect) bool {
    return px >= r.x and px < r.x + r.w and py >= r.y and py < r.y + r.h;
}

const CUR_SIZE: usize = 32;

pub const TestCardState = struct {
    fb: mailbox.Framebuffer = undefined,
    double_buf: bool = false,
    page: u32 = 0,
    cal: CalibRect = .{},
    cursor_x: i32 = 960,
    cursor_y: i32 = 540,
    hover: HitZone = .none,
    drag: HitZone = .none,
    key_focus: KeyFocus = .all,
    dirty: bool = true,
    cursor_drawn: bool = false,
    drawn_cx: i32 = 960,
    drawn_cy: i32 = 540,
    saved_under: [CUR_SIZE * CUR_SIZE]u32 = undefined,
    btn_reset: BtnRect = .{},
    btn_save: BtnRect = .{},

    pub fn enter(self: *TestCardState, initial_cal: CalibRect) bool {
        const tw: u32 = if (initial_cal.fb_w >= 640) initial_cal.fb_w else 1920;
        const th: u32 = if (initial_cal.fb_h >= 360) initial_cal.fb_h else 1080;
        self.fb = mailbox.initFramebuffer(tw, th, true);
        if (!self.fb.ok) self.fb = mailbox.initFramebuffer(tw, th, false);
        if (!self.fb.ok) {
            self.fb = mailbox.initFramebuffer(640, 360, false);
            if (!self.fb.ok) return false;
        }
        self.double_buf = (self.fb.virt_height >= self.fb.height * 2);
        self.page = 0;
        self.cal = initial_cal;
        self.cal.fb_w = self.fb.width;
        self.cal.fb_h = self.fb.height;
        self.cal.clamp();
        self.cursor_x = @intCast(self.fb.width / 2);
        self.cursor_y = @intCast(self.fb.height / 2);
        self.hover = .none;
        self.drag = .none;
        self.key_focus = .all;
        self.dirty = true;
        self.cursor_drawn = false;
        return true;
    }

    inline fn pageBuf(self: *const TestCardState, pg: u32) [*]u32 {
        return @ptrFromInt(self.fb.arm_addr + @as(usize, pg) * @as(usize, self.fb.height) * @as(usize, self.fb.pitch));
    }

    inline fn putPx(buf: [*]u32, pitch_u32: usize, w: i32, h: i32, x: i32, y: i32, col: u32) void {
        if (x < 0 or y < 0 or x >= w or y >= h) return;
        buf[@as(usize, @intCast(y)) * pitch_u32 + @as(usize, @intCast(x))] = col;
    }

    fn drawHLine(buf: [*]u32, pitch_u32: usize, w: i32, h: i32, x0: i32, x1: i32, y: i32, col: u32) void {
        if (y < 0 or y >= h) return;
        const a = @max(x0, 0);
        const b = @min(x1, w - 1);
        if (a > b) return;
        const row = buf[@as(usize, @intCast(y)) * pitch_u32 ..];
        var x = a;
        while (x <= b) : (x += 1) row[@intCast(x)] = col;
    }

    fn drawVLine(buf: [*]u32, pitch_u32: usize, w: i32, h: i32, x: i32, y0: i32, y1: i32, col: u32) void {
        if (x < 0 or x >= w) return;
        const a = @max(y0, 0);
        const b = @min(y1, h - 1);
        if (a > b) return;
        var y = a;
        while (y <= b) : (y += 1) buf[@as(usize, @intCast(y)) * pitch_u32 + @as(usize, @intCast(x))] = col;
    }

    fn fillBox(buf: [*]u32, pitch_u32: usize, w: i32, h: i32, x0: i32, y0: i32, bw: i32, bh: i32, col: u32) void {
        const ax = @max(x0, 0);
        const ay = @max(y0, 0);
        const bx = @min(x0 + bw, w);
        const by = @min(y0 + bh, h);
        var y = ay;
        while (y < by) : (y += 1) {
            const row = buf[@as(usize, @intCast(y)) * pitch_u32 ..];
            var x = ax;
            while (x < bx) : (x += 1) row[@intCast(x)] = col;
        }
    }

    fn drawOutlineBox(buf: [*]u32, pitch_u32: usize, w: i32, h: i32, x0: i32, y0: i32, bw: i32, bh: i32, col: u32) void {
        drawHLine(buf, pitch_u32, w, h, x0, x0 + bw - 1, y0, col);
        drawHLine(buf, pitch_u32, w, h, x0, x0 + bw - 1, y0 + bh - 1, col);
        drawVLine(buf, pitch_u32, w, h, x0, y0, y0 + bh - 1, col);
        drawVLine(buf, pitch_u32, w, h, x0 + bw - 1, y0, y0 + bh - 1, col);
    }

    /// Determine which handle/edge/corner/button is under (px, py) with generous 110px Fitts's Law hit zones!
    fn hitTest(self: *const TestCardState, px: i32, py: i32) HitZone {
        if (ptInBtn(px, py, self.btn_reset)) return .btn_reset;
        if (ptInBtn(px, py, self.btn_save)) return .btn_save;

        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const x0 = self.cal.left;
        const x1 = w - 1 - self.cal.right;
        const y0 = self.cal.top;
        const y1 = h - 1 - self.cal.bottom;

        // Generous hit margin (110px inside OR anywhere outside in the red overscan area!)
        const near_l = (px <= x0 + 110);
        const near_r = (px >= x1 - 110);
        const near_t = (py <= y0 + 110);
        const near_b = (py >= y1 - 110);

        // Corners take priority (adjust 2 borders in one drag!)
        if (near_l and near_t) return .corner_tl;
        if (near_r and near_t) return .corner_tr;
        if (near_l and near_b) return .corner_bl;
        if (near_r and near_b) return .corner_br;

        // Single edges
        if (near_l) return .left_edge;
        if (near_r) return .right_edge;
        if (near_t) return .top_edge;
        if (near_b) return .bottom_edge;

        return .move_picture;
    }

    fn activeZone(self: *const TestCardState) HitZone {
        return if (self.drag != .none) self.drag else self.hover;
    }

    fn edgeHighlighted(self: *const TestCardState, edge: enum { l, r, t, b }) bool {
        const z = self.activeZone();
        return switch (edge) {
            .l => z == .left_edge or z == .corner_tl or z == .corner_bl or self.key_focus == .left,
            .r => z == .right_edge or z == .corner_tr or z == .corner_br or self.key_focus == .right,
            .t => z == .top_edge or z == .corner_tl or z == .corner_tr or self.key_focus == .top,
            .b => z == .bottom_edge or z == .corner_bl or z == .corner_br or self.key_focus == .bottom,
        };
    }

    fn eraseCursor(self: *TestCardState) void {
        if (!self.cursor_drawn or !self.fb.ok) return;
        const buf = self.pageBuf(self.page);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const ox = self.drawn_cx - 16;
        const oy = self.drawn_cy - 16;
        var dy: usize = 0;
        while (dy < CUR_SIZE) : (dy += 1) {
            var dx: usize = 0;
            while (dx < CUR_SIZE) : (dx += 1) {
                putPx(buf, pitch_u32, w, h, ox + @as(i32, @intCast(dx)), oy + @as(i32, @intCast(dy)), self.saved_under[dy * CUR_SIZE + dx]);
            }
        }
        self.cursor_drawn = false;
    }

    /// Draw a bold 2x context-sensitive cursor (arrow, <->, ^v, diagonal corner, or 4-way move)!
    fn drawCursorOn(self: *TestCardState, pg: u32) void {
        if (!self.fb.ok) return;
        const buf = self.pageBuf(pg);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);

        const ox = self.cursor_x - 16;
        const oy = self.cursor_y - 16;

        // 1. Save 32x32 pixels underneath
        var dy: usize = 0;
        while (dy < CUR_SIZE) : (dy += 1) {
            const sy = oy + @as(i32, @intCast(dy));
            var dx: usize = 0;
            while (dx < CUR_SIZE) : (dx += 1) {
                const sx = ox + @as(i32, @intCast(dx));
                self.saved_under[dy * CUR_SIZE + dx] = if (sx >= 0 and sx < w and sy >= 0 and sy < h)
                    buf[@as(usize, @intCast(sy)) * pitch_u32 + @as(usize, @intCast(sx))]
                else
                    0xFF00_0000;
            }
        }

        // 2. Choose 16x16 bitmap (rendered 2x -> 32x32 bold, unmistakable on 65" 1080p!)
        const z = self.activeZone();
        const bmp_arrow = [16][]const u8{
            "1...............",
            "11..............",
            "121.............",
            "1221............",
            "12221...........",
            "122221..........",
            "1222221.........",
            "12222221........",
            "122222221.......",
            "1222211111......",
            "121221..........",
            "11.1221.........",
            "....1221........",
            ".....1221.......",
            "......11........",
            "................",
        };
        const bmp_horiz = [16][]const u8{
            "................",
            "................",
            "................",
            "....1......1....",
            "...11......11...",
            "..121......121..",
            ".12211111111221.",
            "1222222222222221",
            "1222222222222221",
            ".12211111111221.",
            "..121......121..",
            "...11......11...",
            "....1......1....",
            "................",
            "................",
            "................",
        };
        const bmp_vert = [16][]const u8{
            ".......11.......",
            "......1221......",
            ".....122221.....",
            "....12222221....",
            "...1111221111...",
            "......1221......",
            "......1221......",
            "......1221......",
            "......1221......",
            "......1221......",
            "......1221......",
            "...1111221111...",
            "....12222221....",
            ".....122221.....",
            "......1221......",
            ".......11.......",
        };
        const bmp_diag1 = [16][]const u8{
            "1111111.........",
            "1222221.........",
            "122221..........",
            "12221...........",
            "122221..........",
            "1211221.........",
            "11..1221........",
            ".....1221.......",
            "......1221......",
            ".......1221..11.",
            "........1221121.",
            ".........122221.",
            "..........12221.",
            ".........122221.",
            "........1222221.",
            "........1111111.",
        };
        const bmp_diag2 = [16][]const u8{
            ".........1111111",
            ".........1222221",
            "..........122221",
            "...........12221",
            "..........122221",
            ".........1221121",
            "........1221..11",
            ".......1221.....",
            "......1221......",
            ".11..1221.......",
            ".1211221........",
            ".122221.........",
            ".12221..........",
            ".122221.........",
            ".1222221........",
            ".1111111........",
        };
        const bmp_move = [16][]const u8{
            ".......11.......",
            "......1221......",
            ".....122221.....",
            "....11122111....",
            "...1..1221..1...",
            "..121.1221.121..",
            ".12211122111221.",
            "1222222222222221",
            "1222222222222221",
            ".12211122111221.",
            "..121.1221.121..",
            "...1..1221..1...",
            "....11122111....",
            ".....122221.....",
            "......1221......",
            ".......11.......",
        };

        const bmp: *const [16][]const u8 = switch (z) {
            .left_edge, .right_edge => &bmp_horiz,
            .top_edge, .bottom_edge => &bmp_vert,
            .corner_tl, .corner_br => &bmp_diag1,
            .corner_tr, .corner_bl => &bmp_diag2,
            .move_picture => &bmp_move,
            else => &bmp_arrow,
        };

        // Bright electric cyan/white fill when hovering/dragging a resize handle, crisp white otherwise
        const fill_col: u32 = if (self.drag != .none)
            0xFFFF_40FF
        else if (z != .none and z != .move_picture)
            0xFF40_D0FF
        else
            0xFFFF_FFFF;

        for (0..16) |ry| {
            for (0..16) |rx| {
                const ch = bmp[ry][rx];
                if (ch == '.') continue;
                const col: u32 = if (ch == '1') 0xFF00_0000 else fill_col;
                const px0 = ox + @as(i32, @intCast(rx * 2));
                const py0 = oy + @as(i32, @intCast(ry * 2));
                putPx(buf, pitch_u32, w, h, px0, py0, col);
                putPx(buf, pitch_u32, w, h, px0 + 1, py0, col);
                putPx(buf, pitch_u32, w, h, px0, py0 + 1, col);
                putPx(buf, pitch_u32, w, h, px0 + 1, py0 + 1, col);
            }
        }

        self.drawn_cx = self.cursor_x;
        self.drawn_cy = self.cursor_y;
        self.cursor_drawn = true;
        hw.dsb();
    }

    pub fn render(self: *TestCardState, ip: [4]u8, arm_mhz: u32) void {
        if (!self.fb.ok) return;

        const target_page: u32 = if (self.double_buf) (self.page ^ 1) else 0;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const buf = self.pageBuf(target_page);
        const buf_vol: [*]volatile u32 = @ptrCast(buf);

        const x0: i32 = self.cal.left;
        const y0: i32 = self.cal.top;
        const x1: i32 = w - 1 - self.cal.right;
        const y1: i32 = h - 1 - self.cal.bottom;
        const aw: i32 = x1 - x0 + 1;
        const ah: i32 = y1 - y0 + 1;
        const cx: i32 = x0 + @divTrunc(aw, 2);
        const cy: i32 = y0 + @divTrunc(ah, 2);

        const RED: u32 = 0xFFFF_0000;
        const GREEN: u32 = 0xFF00_FF00;
        const ACCENT: u32 = 0xFF38_B8FF; // High-contrast electric cyan/blue (zero bleed with 1px GREEN!)
        const WHITE: u32 = 0xFFFF_FFFF;

        // 1. Out-of-picture top/bottom FULL BRIGHT RED fill
        var y: i32 = 0;
        while (y < y0) : (y += 1) @memset(buf[@as(usize, @intCast(y)) * pitch_u32 ..][0..@intCast(w)], RED);
        y = y1 + 1;
        while (y < h) : (y += 1) @memset(buf[@as(usize, @intCast(y)) * pitch_u32 ..][0..@intCast(w)], RED);

        // 2. Left/right FULL RED fill + broadcast geometry grid inside picture
        const grid_step: i32 = @max(@divTrunc(ah, 18), 24);
        y = y0;
        while (y <= y1) : (y += 1) {
            const row = buf[@as(usize, @intCast(y)) * pitch_u32 ..];
            if (x0 > 0) @memset(row[0..@intCast(x0)], RED);
            if (x1 + 1 < w) @memset(row[@intCast(x1 + 1)..@intCast(w)], RED);
            if (y > y0 and y < y1) {
                const dy_c = @abs(y - cy);
                const is_grid_y = (@rem(dy_c, @as(u32, @intCast(grid_step))) == 0);
                if (is_grid_y) {
                    var x = x0 + 1;
                    while (x < x1) : (x += 1) row[@intCast(x)] = 0xFF68_7080;
                } else {
                    var x = x0 + 1;
                    while (x < x1) : (x += 1) {
                        const dx_c = @abs(x - cx);
                        row[@intCast(x)] = if (@rem(dx_c, @as(u32, @intCast(grid_step))) == 0) 0xFF68_7080 else 0xFF20_242C;
                    }
                }
            }
        }

        // 3. Central Philips PM5544 Circular Test Card (1:1 aspect ratio)
        const radius: i32 = @min(@divTrunc(ah * 40, 100), @divTrunc(aw * 40, 100));
        const r2: i64 = @as(i64, radius) * radius;
        const r_inner2: i64 = @as(i64, @max(radius - 3, 1)) * @max(radius - 3, 1);

        const color_bars = [_]u32{
            0xFFC0_C0C0, 0xFFC0_C000, 0xFF00_C0C0, 0xFF00_C000,
            0xFFC0_00C0, 0xFFC0_0000, 0xFF00_00C0,
        };
        const bar_top = cy - @divTrunc(radius * 56, 100);
        const bar_bot = cy - @divTrunc(radius * 18, 100);
        const info_top = bar_bot;
        const info_bot = cy + @divTrunc(radius * 46, 100);
        const gray_bot = cy + @divTrunc(radius * 72, 100);

        const c_y0 = @max(y0 + 1, cy - radius);
        const c_y1 = @min(y1 - 1, cy + radius);
        y = c_y0;
        while (y <= c_y1) : (y += 1) {
            const dy = @as(i64, y - cy);
            const dy2 = dy * dy;
            const span: i32 = @intCast(std.math.sqrt(@as(u64, @intCast(@max(r2 - dy2, 0)))));
            const lx = @max(x0 + 1, cx - span);
            const rx = @min(x1 - 1, cx + span);
            const row = buf[@as(usize, @intCast(y)) * pitch_u32 ..];

            var x = lx;
            while (x <= rx) : (x += 1) {
                const dx = @as(i64, x - cx);
                const d2 = dx * dx + dy2;
                if (d2 >= r_inner2) {
                    row[@intCast(x)] = 0xFFFF_FFFF;
                } else if (y < bar_top) {
                    row[@intCast(x)] = if (((x ^ y) & 1) == 0) 0xFFE0_E0E0 else 0xFF10_1010;
                } else if (y < bar_bot) {
                    const bx = x - (cx - radius);
                    const bi: usize = @min(@as(usize, @intCast(@divTrunc(@max(bx, 0) * 7, @max(radius * 2, 1)))), 6);
                    row[@intCast(x)] = color_bars[bi];
                } else if (y < info_bot) {
                    row[@intCast(x)] = 0xFF0A_1428;
                } else if (y < gray_bot) {
                    const gx = x - (cx - radius);
                    const gi: u32 = @min(@as(u32, @intCast(@divTrunc(@max(gx, 0) * 8, @max(radius * 2, 1)))), 7);
                    const lv: u32 = (gi * 255) / 7;
                    row[@intCast(x)] = 0xFF00_0000 | (lv << 16) | (lv << 8) | lv;
                } else {
                    row[@intCast(x)] = if (@abs(x - cx) <= 2) 0xFFFF_FFFF else 0xFF00_0000;
                }
            }
        }

        // 4. Center telemetry card (framed cleanly so text NEVER overflows!)
        const scale: usize = if (w >= 1280 and aw >= 900) 2 else 1;
        const line_h: usize = 8 * scale + 5;
        const max_card_w: i32 = if (scale == 2) 780 else 420;
        const card_w: i32 = @min(aw - 180, max_card_w);
        const card_h: i32 = @intCast(line_h * 6 + 38);
        const card_x: i32 = cx - @divTrunc(card_w, 2);
        const card_y: i32 = @max(info_top + 4, cy - @divTrunc(card_h, 2) + 20);

        fillBox(buf, pitch_u32, w, h, card_x, card_y, card_w, card_h, 0xFF0A_1428);
        drawOutlineBox(buf, pitch_u32, w, h, card_x, card_y, card_w, card_h, 0xFF40_70A0);

        const tx: usize = @intCast(@max(card_x + 16, x0 + 20));
        var ty: usize = @intCast(@max(card_y + 10, y0 + 20));
        var b: [128]u8 = undefined;

        const t0 = std.fmt.bufPrint(&b, "REMO TV CALIB  {d}x{d}  (IP {d}.{d}.{d}.{d} {d}MHz)", .{
            aw, ah, ip[0], ip[1], ip[2], ip[3], arm_mhz,
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t0, 0xFFFF_F080, 0xFF0A_1428, scale, scale);
        ty += line_h + 2;

        const t1 = std.fmt.bufPrint(&b, "MARGINS: L={d}  R={d}  T={d}  B={d}  (1px GREEN / RED out)", .{
            self.cal.left, self.cal.right, self.cal.top, self.cal.bottom,
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t1, 0xFF80_FF90, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t2 = std.fmt.bufPrint(&b, "KEY [TAB]: {s}", .{self.key_focus.label()}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t2, ACCENT, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t3 = "MOUSE: Drag any WHITE/BLUE Corner or Edge (or Center)";
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t3, 0xFFE0_F0FF, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t4 = "KEYS : Arrows/Shift+Arrows | +/- Zoom | Ctrl=10px";
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t4, 0xFFCC_DDFF, 0xFF0A_1428, scale, scale);
        ty += line_h + 6;

        // Clickable [ 0px FULL (R) ] and [ SAVE & EXIT (ESC) ] buttons
        const btn_h: i32 = @intCast(line_h + 10);
        const btn_w1: i32 = if (scale == 2) 236 else 124;
        const btn_w2: i32 = if (scale == 2) 292 else 154;
        self.btn_reset = .{ .x = @intCast(tx), .y = @intCast(ty), .w = btn_w1, .h = btn_h };
        self.btn_save = .{ .x = @as(i32, @intCast(tx)) + btn_w1 + 18, .y = @intCast(ty), .w = btn_w2, .h = btn_h };

        const r_bg: u32 = if (self.hover == .btn_reset) 0xFF34_5C90 else 0xFF20_3858;
        const s_bg: u32 = if (self.hover == .btn_save) 0xFF28_7840 else 0xFF18_4828;
        fillBox(buf, pitch_u32, w, h, self.btn_reset.x, self.btn_reset.y, self.btn_reset.w, self.btn_reset.h, r_bg);
        drawOutlineBox(buf, pitch_u32, w, h, self.btn_reset.x, self.btn_reset.y, self.btn_reset.w, self.btn_reset.h, 0xFF70_D0FF);
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(self.btn_reset.x + 14), @intCast(self.btn_reset.y + 7), "0px FULL (R)", 0xFFFF_FFFF, r_bg, scale, scale);

        fillBox(buf, pitch_u32, w, h, self.btn_save.x, self.btn_save.y, self.btn_save.w, self.btn_save.h, s_bg);
        drawOutlineBox(buf, pitch_u32, w, h, self.btn_save.x, self.btn_save.y, self.btn_save.w, self.btn_save.h, GREEN);
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(self.btn_save.x + 14), @intCast(self.btn_save.y + 7), "SAVE & EXIT (ESC)", 0xFF90_FF90, s_bg, scale, scale);

        // 5. 3px PURE OLED BLACK ISOLATION MOAT right inside the 1px GREEN border so GREEN reads razor-sharp!
        //    Hover/focus glow sits cleanly INSIDE the black moat in high-contrast ELECTRIC BLUE + WHITE (never yellow!).
        drawOutlineBox(buf, pitch_u32, w, h, x0 + 1, y0 + 1, aw - 2, ah - 2, 0xFF00_0000);
        drawOutlineBox(buf, pitch_u32, w, h, x0 + 2, y0 + 2, aw - 4, ah - 4, 0xFF00_0000);
        drawOutlineBox(buf, pitch_u32, w, h, x0 + 3, y0 + 3, aw - 6, ah - 6, 0xFF00_0000);

        const hi_l = self.edgeHighlighted(.l);
        const hi_r = self.edgeHighlighted(.r);
        const hi_t = self.edgeHighlighted(.t);
        const hi_b = self.edgeHighlighted(.b);

        if (hi_l) fillBox(buf, pitch_u32, w, h, x0 + 4, y0 + 4, 5, ah - 8, ACCENT);
        if (hi_r) fillBox(buf, pitch_u32, w, h, x1 - 8, y0 + 4, 5, ah - 8, ACCENT);
        if (hi_t) fillBox(buf, pitch_u32, w, h, x0 + 4, y0 + 4, aw - 8, 5, ACCENT);
        if (hi_b) fillBox(buf, pitch_u32, w, h, x0 + 4, y1 - 8, aw - 8, 5, ACCENT);

        // 6. BIG UNMISTAKABLE CORNER L-BRACKETS (52px arms, 6px thick, cleanly inside the 3px black moat!)
        const z = self.activeZone();
        const clen: i32 = 54;
        const cthk: i32 = 6;
        const col_tl: u32 = if (z == .corner_tl) WHITE else 0xFF60_90C0;
        const col_tr: u32 = if (z == .corner_tr) WHITE else 0xFF60_90C0;
        const col_bl: u32 = if (z == .corner_bl) WHITE else 0xFF60_90C0;
        const col_br: u32 = if (z == .corner_br) WHITE else 0xFF60_90C0;

        // Top-Left bracket
        fillBox(buf, pitch_u32, w, h, x0 + 4, y0 + 4, clen, cthk, col_tl);
        fillBox(buf, pitch_u32, w, h, x0 + 4, y0 + 4, cthk, clen, col_tl);
        // Top-Right bracket
        fillBox(buf, pitch_u32, w, h, x1 - 3 - clen, y0 + 4, clen, cthk, col_tr);
        fillBox(buf, pitch_u32, w, h, x1 - 3 - cthk, y0 + 4, cthk, clen, col_tr);
        // Bottom-Left bracket
        fillBox(buf, pitch_u32, w, h, x0 + 4, y1 - 3 - cthk, clen, cthk, col_bl);
        fillBox(buf, pitch_u32, w, h, x0 + 4, y1 - 3 - clen, cthk, clen, col_bl);
        // Bottom-Right bracket
        fillBox(buf, pitch_u32, w, h, x1 - 3 - clen, y1 - 3 - cthk, clen, cthk, col_br);
        fillBox(buf, pitch_u32, w, h, x1 - 3 - cthk, y1 - 3 - clen, cthk, clen, col_br);

        // 7. BIG CLEAR EDGE GRAB PILLS (inset 20px, high-contrast blue/white — zero green/yellow clash!)
        const pill_w: i32 = 132;
        const pill_h: i32 = 30;
        const drawPill = struct {
            fn f(
                bf: [*]u32,
                bfv: [*]volatile u32,
                p32: usize,
                fw: i32,
                fh: i32,
                px: i32,
                py: i32,
                pw: i32,
                ph: i32,
                hi: bool,
                txt: []const u8,
            ) void {
                const bg: u32 = if (hi) 0xFF10_3868 else 0xFF10_1824;
                const bd: u32 = if (hi) 0xFFFF_FFFF else 0xFF50_80B0;
                const fg: u32 = if (hi) 0xFFFF_FFFF else 0xFFD0_E4FF;
                fillBox(bf, p32, fw, fh, px, py, pw, ph, bg);
                drawOutlineBox(bf, p32, fw, fh, px, py, pw, ph, bd);
                const tx_i: usize = @intCast(@max(px + 10, 0));
                const ty_i: usize = @intCast(@max(py + 7, 0));
                console_mod.drawStringXY(bfv, p32, @intCast(fw), @intCast(fh), tx_i, ty_i, txt, fg, bg, 2, 2);
            }
        }.f;

        const lbl_l = std.fmt.bufPrint(&b, "< L={d} >", .{self.cal.left}) catch b[0..];
        drawPill(buf, buf_vol, pitch_u32, w, h, x0 + 18, cy - 15, pill_w, pill_h, hi_l, lbl_l);

        const lbl_r = std.fmt.bufPrint(&b, "< R={d} >", .{self.cal.right}) catch b[0..];
        drawPill(buf, buf_vol, pitch_u32, w, h, x1 - 18 - pill_w, cy - 15, pill_w, pill_h, hi_r, lbl_r);

        const lbl_t = std.fmt.bufPrint(&b, "^ T={d} v", .{self.cal.top}) catch b[0..];
        drawPill(buf, buf_vol, pitch_u32, w, h, cx - @divTrunc(pill_w, 2), y0 + 18, pill_w, pill_h, hi_t, lbl_t);

        const lbl_b = std.fmt.bufPrint(&b, "^ B={d} v", .{self.cal.bottom}) catch b[0..];
        drawPill(buf, buf_vol, pitch_u32, w, h, cx - @divTrunc(pill_w, 2), y1 - 18 - pill_h, pill_w, pill_h, hi_b, lbl_b);

        // 8. EXACT 1-PIXEL GREEN OUTERMOST BORDER (drawn LAST so nothing ever paints over it!)
        drawHLine(buf, pitch_u32, w, h, x0, x1, y0, GREEN);
        drawHLine(buf, pitch_u32, w, h, x0, x1, y1, GREEN);
        drawVLine(buf, pitch_u32, w, h, x0, y0, y1, GREEN);
        drawVLine(buf, pitch_u32, w, h, x1, y0, y1, GREEN);

        // 9. LIVE 8x CORNER / EDGE ZOOM LOUPE (blows up 25x25 real pixels -> 200x200 so you can see 1px GREEN vs RED from across the room!)
        self.drawZoomLoupe(buf, buf_vol, pitch_u32, w, h, x0, y0, x1, y1);

        self.drawCursorOn(target_page);
        if (self.double_buf) {
            _ = mailbox.setVirtualOffset(0, target_page * self.fb.height);
            self.page = target_page;
        }
        self.dirty = false;
    }

    fn drawZoomLoupe(
        self: *const TestCardState,
        buf: [*]u32,
        buf_vol: [*]volatile u32,
        pitch_u32: usize,
        w: i32,
        h: i32,
        x0: i32,
        y0: i32,
        x1: i32,
        y1: i32,
    ) void {
        const z = self.activeZone();
        const cx_mid = x0 + @divTrunc(x1 - x0, 2);
        const cy_mid = y0 + @divTrunc(y1 - y0, 2);

        // Determine sample center & loupe placement (stay well inside the visible screen!)
        var sx: i32 = 0;
        var sy: i32 = 0;
        var lx: i32 = 0;
        var ly: i32 = 0;
        var title_buf: [40]u8 = undefined;
        var title: []const u8 = "";

        const LOUPE_N: i32 = 25; // 25x25 source pixels
        const ZOOM: i32 = 8; // 8x magnification -> 200x200 px loupe!
        const LOUPE_W: i32 = LOUPE_N * ZOOM; // 200
        const LOUPE_H: i32 = LOUPE_N * ZOOM; // 200
        const HDR_H: i32 = 24;

        switch (z) {
            .corner_tl => {
                sx = x0;
                sy = y0;
                lx = x0 + 96;
                ly = y0 + 96;
                title = std.fmt.bufPrint(&title_buf, "8x TL  L={d} T={d}", .{ self.cal.left, self.cal.top }) catch "8x TL";
            },
            .corner_tr => {
                sx = x1;
                sy = y0;
                lx = x1 - 96 - LOUPE_W;
                ly = y0 + 96;
                title = std.fmt.bufPrint(&title_buf, "8x TR  R={d} T={d}", .{ self.cal.right, self.cal.top }) catch "8x TR";
            },
            .corner_bl => {
                sx = x0;
                sy = y1;
                lx = x0 + 96;
                ly = y1 - 96 - LOUPE_H - HDR_H;
                title = std.fmt.bufPrint(&title_buf, "8x BL  L={d} B={d}", .{ self.cal.left, self.cal.bottom }) catch "8x BL";
            },
            .corner_br => {
                sx = x1;
                sy = y1;
                lx = x1 - 96 - LOUPE_W;
                ly = y1 - 96 - LOUPE_H - HDR_H;
                title = std.fmt.bufPrint(&title_buf, "8x BR  R={d} B={d}", .{ self.cal.right, self.cal.bottom }) catch "8x BR";
            },
            .left_edge => {
                sx = x0;
                sy = self.cursor_y;
                lx = x0 + 166;
                ly = std.math.clamp(self.cursor_y - @divTrunc(LOUPE_H, 2), y0 + 70, y1 - LOUPE_H - HDR_H - 70);
                title = std.fmt.bufPrint(&title_buf, "8x LEFT  L={d}", .{self.cal.left}) catch "8x LEFT";
            },
            .right_edge => {
                sx = x1;
                sy = self.cursor_y;
                lx = x1 - 166 - LOUPE_W;
                ly = std.math.clamp(self.cursor_y - @divTrunc(LOUPE_H, 2), y0 + 70, y1 - LOUPE_H - HDR_H - 70);
                title = std.fmt.bufPrint(&title_buf, "8x RIGHT R={d}", .{self.cal.right}) catch "8x RIGHT";
            },
            .top_edge => {
                sx = self.cursor_x;
                sy = y0;
                lx = std.math.clamp(self.cursor_x - @divTrunc(LOUPE_W, 2), x0 + 70, x1 - LOUPE_W - 70);
                ly = y0 + 76;
                title = std.fmt.bufPrint(&title_buf, "8x TOP   T={d}", .{self.cal.top}) catch "8x TOP";
            },
            .bottom_edge => {
                sx = self.cursor_x;
                sy = y1;
                lx = std.math.clamp(self.cursor_x - @divTrunc(LOUPE_W, 2), x0 + 70, x1 - LOUPE_W - 70);
                ly = y1 - 76 - LOUPE_H - HDR_H;
                title = std.fmt.bufPrint(&title_buf, "8x BOT   B={d}", .{self.cal.bottom}) catch "8x BOT";
            },
            else => {
                // Also show 8x loupe when TAB single-edge keyboard focus is active!
                switch (self.key_focus) {
                    .top => {
                        sx = cx_mid;
                        sy = y0;
                        lx = cx_mid - @divTrunc(LOUPE_W, 2);
                        ly = y0 + 76;
                        title = std.fmt.bufPrint(&title_buf, "8x TOP   T={d}", .{self.cal.top}) catch "8x TOP";
                    },
                    .bottom => {
                        sx = cx_mid;
                        sy = y1;
                        lx = cx_mid - @divTrunc(LOUPE_W, 2);
                        ly = y1 - 76 - LOUPE_H - HDR_H;
                        title = std.fmt.bufPrint(&title_buf, "8x BOT   B={d}", .{self.cal.bottom}) catch "8x BOT";
                    },
                    .left => {
                        sx = x0;
                        sy = cy_mid;
                        lx = x0 + 166;
                        ly = cy_mid - @divTrunc(LOUPE_H, 2);
                        title = std.fmt.bufPrint(&title_buf, "8x LEFT  L={d}", .{self.cal.left}) catch "8x LEFT";
                    },
                    .right => {
                        sx = x1;
                        sy = cy_mid;
                        lx = x1 - 166 - LOUPE_W;
                        ly = cy_mid - @divTrunc(LOUPE_H, 2);
                        title = std.fmt.bufPrint(&title_buf, "8x RIGHT R={d}", .{self.cal.right}) catch "8x RIGHT";
                    },
                    .all => return,
                }
            },
        }

        // Clamp loupe window safely inside active picture
        lx = std.math.clamp(lx, x0 + 16, @max(x0 + 16, x1 - LOUPE_W - 16));
        ly = std.math.clamp(ly, y0 + 16, @max(y0 + 16, y1 - LOUPE_H - HDR_H - 16));

        // 1. Snapshot 25x25 real framebuffer pixels around (sx, sy)
        var patch: [25 * 25]u32 = undefined;
        const half: i32 = @divTrunc(LOUPE_N, 2);
        var py: i32 = 0;
        while (py < LOUPE_N) : (py += 1) {
            const ry = sy - half + py;
            var px: i32 = 0;
            while (px < LOUPE_N) : (px += 1) {
                const rx = sx - half + px;
                const col: u32 = if (rx >= 0 and rx < w and ry >= 0 and ry < h)
                    buf[@as(usize, @intCast(ry)) * pitch_u32 + @as(usize, @intCast(rx))]
                else
                    0xFF00_0000; // Beyond physical 1920x1080 edge -> pure black!
                patch[@as(usize, @intCast(py)) * 25 + @as(usize, @intCast(px))] = col;
            }
        }

        // 2. Draw crisp frame + header bar (electric cyan/white — high contrast!)
        fillBox(buf, pitch_u32, w, h, lx - 3, ly - 3, LOUPE_W + 6, LOUPE_H + HDR_H + 6, 0xFF0A_1020);
        drawOutlineBox(buf, pitch_u32, w, h, lx - 3, ly - 3, LOUPE_W + 6, LOUPE_H + HDR_H + 6, 0xFF38_B8FF);
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(lx + 6), @intCast(ly + 6), title, 0xFFFF_FFFF, 0xFF0A_1020, 1, 1);

        // 3. Draw 8x magnified pixels with subtle pixel grid + white box around exact target center pixel!
        const img_y = ly + HDR_H;
        py = 0;
        while (py < LOUPE_N) : (py += 1) {
            var px: i32 = 0;
            while (px < LOUPE_N) : (px += 1) {
                const col = patch[@as(usize, @intCast(py)) * 25 + @as(usize, @intCast(px))];
                const dx = lx + px * ZOOM;
                const dy = img_y + py * ZOOM;
                fillBox(buf, pitch_u32, w, h, dx, dy, ZOOM - 1, ZOOM - 1, col);
            }
        }
        // Highlight exact center pixel (half, half) with a crisp white outline
        drawOutlineBox(buf, pitch_u32, w, h, lx + half * ZOOM - 1, img_y + half * ZOOM - 1, ZOOM + 1, ZOOM + 1, 0xFFFF_FFFF);
    }

    fn movePicture(self: *TestCardState, dx: i32, dy: i32) void {
        if (dx < 0) {
            const d = @min(-dx, self.cal.left);
            self.cal.left -= d;
            self.cal.right += d;
        } else if (dx > 0) {
            const d = @min(dx, self.cal.right);
            self.cal.right -= d;
            self.cal.left += d;
        }
        if (dy < 0) {
            const d = @min(-dy, self.cal.top);
            self.cal.top -= d;
            self.cal.bottom += d;
        } else if (dy > 0) {
            const d = @min(dy, self.cal.bottom);
            self.cal.bottom -= d;
            self.cal.top += d;
        }
    }

    fn resizePicture(self: *TestCardState, dw: i32, dh: i32) void {
        // Symmetric resize around center so BOTH left & right (or top & bottom) visibly respond!
        // dw > 0 -> Wider (shrink margins); dw < 0 -> Narrower (grow margins)
        if (dw > 0) {
            self.cal.left -= dw;
            self.cal.right -= dw;
        } else if (dw < 0) {
            self.cal.left += -dw;
            self.cal.right += -dw;
        }
        // dh > 0 -> Taller (shrink margins); dh < 0 -> Shorter (grow margins)
        if (dh > 0) {
            self.cal.top -= dh;
            self.cal.bottom -= dh;
        } else if (dh < 0) {
            self.cal.top += -dh;
            self.cal.bottom += -dh;
        }
    }

    fn zoomUniform(self: *TestCardState, delta: i32) void {
        // delta > 0 grows picture outward (smaller margins); delta < 0 shrinks inward
        self.cal.left -= delta;
        self.cal.right -= delta;
        self.cal.top -= delta;
        self.cal.bottom -= delta;
    }

    /// Process USB Keyboard & Mouse input in Test Card mode.
    /// Returns true if user requested exit (SPACE / ENTER / ESC / Save button).
    pub fn handleHid(self: *TestCardState, ev: usb_eth.HidEvent) bool {
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const old_cal = self.cal;
        const old_drag = self.drag;
        const old_hover = self.hover;
        const old_focus = self.key_focus;
        var moved = false;

        const shift = (ev.modifiers & 0x22) != 0;
        const ctrl = (ev.modifiers & 0x11) != 0;
        const step: i32 = if (ctrl) 12 else if (ev.key_repeat) 2 else 1;

        switch (ev.key_pressed) {
            0 => {},
            0x2C, 0x28, 0x29, 0x06, 0x3A => {
                if (!ev.key_repeat) return true; // SPACE, ENTER, ESC, C, F1 -> save & exit!
            },
            0x2B => { // TAB -> cycle active edge highlight (ALL -> TOP -> RIGHT -> BOTTOM -> LEFT)
                if (!ev.key_repeat) self.key_focus = self.key_focus.next();
            },
            0x15 => { // 'R' -> reset to 0,0,0,0 (full 1920x1080)
                self.cal.left = 0;
                self.cal.right = 0;
                self.cal.top = 0;
                self.cal.bottom = 0;
            },
            0x2E, 0x57 => self.zoomUniform(step), // '=' / '+' / Numpad '+' -> grow all 4 sides
            0x2D, 0x56 => self.zoomUniform(-step), // '-' / Numpad '-' -> shrink all 4 sides
            0x50 => if (shift) self.resizePicture(-step, 0) else switch (self.key_focus) { // Left Arrow
                .left => self.cal.left -= step,
                .right => self.cal.right += step,
                else => self.movePicture(-step, 0),
            },
            0x4F => if (shift) self.resizePicture(step, 0) else switch (self.key_focus) { // Right Arrow
                .left => self.cal.left += step,
                .right => self.cal.right -= step,
                else => self.movePicture(step, 0),
            },
            0x52 => if (shift) self.resizePicture(0, -step) else switch (self.key_focus) { // Up Arrow
                .top => self.cal.top -= step,
                .bottom => self.cal.bottom += step,
                else => self.movePicture(0, -step),
            },
            0x51 => if (shift) self.resizePicture(0, step) else switch (self.key_focus) { // Down Arrow
                .top => self.cal.top += step,
                .bottom => self.cal.bottom -= step,
                else => self.movePicture(0, step),
            },
            else => {},
        }

        // Mouse movement (2x speed when cruising across 65" TV, exact 1:1 while dragging!)
        const mdx: i32 = @as(i32, ev.mouse_dx);
        const mdy: i32 = @as(i32, ev.mouse_dy);
        if (mdx != 0 or mdy != 0) {
            self.eraseCursor();
            const mult: i32 = if (self.drag != .none) 1 else 2;
            self.cursor_x = std.math.clamp(self.cursor_x + mdx * mult, 0, w - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + mdy * mult, 0, h - 1);
            moved = true;
        }

        self.hover = self.hitTest(self.cursor_x, self.cursor_y);

        const l_down = (ev.mouse_buttons & 1) != 0;
        const r_down = (ev.mouse_buttons & 2) != 0;

        if (ev.mouse_click_left) {
            if (self.hover == .btn_reset) {
                self.cal.left = 0;
                self.cal.right = 0;
                self.cal.top = 0;
                self.cal.bottom = 0;
                self.drag = .none;
            } else if (self.hover == .btn_save) {
                return true;
            } else {
                self.drag = self.hover;
            }
        } else if (!l_down) {
            self.drag = .none;
        }

        // Right-button drag anywhere = intuitive uniform zoom (up/right = bigger, down/left = smaller)
        if (r_down and (mdx != 0 or mdy != 0)) {
            self.zoomUniform(mdx - mdy);
        } else if (self.drag != .none and (mdx != 0 or mdy != 0)) {
            switch (self.drag) {
                .move_picture => self.movePicture(mdx, mdy),
                .left_edge => self.cal.left += mdx,
                .right_edge => self.cal.right -= mdx,
                .top_edge => self.cal.top += mdy,
                .bottom_edge => self.cal.bottom -= mdy,
                .corner_tl => {
                    self.cal.left += mdx;
                    self.cal.top += mdy;
                },
                .corner_tr => {
                    self.cal.right -= mdx;
                    self.cal.top += mdy;
                },
                .corner_bl => {
                    self.cal.left += mdx;
                    self.cal.bottom -= mdy;
                },
                .corner_br => {
                    self.cal.right -= mdx;
                    self.cal.bottom -= mdy;
                },
                else => {},
            }
        }

        self.cal.clamp();
        if (self.cal.left != old_cal.left or self.cal.right != old_cal.right or
            self.cal.top != old_cal.top or self.cal.bottom != old_cal.bottom or
            self.drag != old_drag or self.hover != old_hover or self.key_focus != old_focus)
        {
            self.dirty = true;
        } else if (moved) {
            self.drawCursorOn(self.page);
        }
        return false;
    }
};
