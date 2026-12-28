//! Physical-pixel TV calibration. Use a high-visibility two-pixel frame in the calibration panel.
//! Each click or tap adjusts one pixel on one or all sides.
const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const vector = @import("vector.zig");
const uhd = @import("uhd.zig");
const pointer = @import("pointer.zig");
const usb_eth = @import("usb_eth.zig");

pub const CalibRect = extern struct {
    fb_w: u32 = 1920,
    fb_h: u32 = 1080,
    left: i32 = 38,
    right: i32 = 39,
    top: i32 = 22,
    bottom: i32 = 22,

    pub fn resized(r: CalibRect, width: u32, height: u32) CalibRect {
        var next = r;
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        const old_w: i32 = @intCast(@max(1, r.fb_w));
        const old_h: i32 = @intCast(@max(1, r.fb_h));
        next.left = @divTrunc(r.left * w, old_w);
        next.right = @divTrunc(r.right * w, old_w);
        next.top = @divTrunc(r.top * h, old_h);
        next.bottom = @divTrunc(r.bottom * h, old_h);
        next.fb_w = width;
        next.fb_h = height;
        next.clamp();
        return next;
    }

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

pub const HitZone = enum(u8) {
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
};

const BtnRect = extern struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

fn ptInBtn(px: i32, py: i32, r: BtnRect) bool {
    return px >= r.x and px < r.x + r.w and py >= r.y and py < r.y + r.h;
}

const CUR_SIZE: usize = 32;

pub const TestCardState = extern struct {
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

    pub fn enter(self: *TestCardState, initial_cal: CalibRect, native: bool) bool {
        const tw: u32 = @min(1920, @max(initial_cal.fb_w, 640));
        const th: u32 = @min(1080, @max(initial_cal.fb_h, 360));
        if (native) {
            self.fb = mailbox.nativeFramebuffer();
        } else {
            self.fb = mailbox.initFramebuffer(tw, th, true);
            if (!self.fb.ok) self.fb = mailbox.initFramebuffer(tw, th, false);
            if (!self.fb.ok) {
                self.fb = mailbox.initFramebuffer(640, 360, false);
                if (!self.fb.ok) return false;
            }
        }
        self.double_buf = (self.fb.virt_height >= self.fb.height * 2);
        self.page = 0;
        self.cal = initial_cal.resized(self.fb.width, self.fb.height);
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

        // Generous hit margin (110px inside OR anywhere outside the measured frame)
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

        return .none;
    }

    fn activeZone(self: *const TestCardState) HitZone {
        return if (self.drag != .none) self.drag else self.hover;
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

    const edges = [_]KeyFocus{ .all, .left, .right, .top, .bottom };
    const Panel = struct {
        x: i32,
        y: i32,
        unit: i32,

        fn init(w: i32, h: i32) Panel {
            const unit = @max(1, @min(@divTrunc(w, 640), @divTrunc(h, 360)));
            return .{ .x = @divTrunc(w - 328 * unit, 2), .y = @divTrunc(h - 254 * unit, 2), .unit = unit };
        }
        fn rect(p: Panel, x: i32, y: i32, w: i32, h: i32) BtnRect {
            return .{ .x = p.x + x * p.unit, .y = p.y + y * p.unit, .w = w * p.unit, .h = h * p.unit };
        }
        fn button(p: Panel, row: i32, inward: bool) BtnRect {
            return p.rect(if (inward) 240 else 146, 56 + row * 28, 88, 23);
        }
    };
    fn adjust(self: *TestCardState, edge: KeyFocus, delta: i32) void {
        const c = &self.cal;
        const max_x: i32 = @intCast(c.fb_w / 4);
        const max_y: i32 = @intCast(c.fb_h / 4);
        if (edge == .left or edge == .all) c.left = std.math.clamp(c.left + delta, 0, max_x);
        if (edge == .right or edge == .all) c.right = std.math.clamp(c.right + delta, 0, max_x);
        if (edge == .top or edge == .all) c.top = std.math.clamp(c.top + delta, 0, max_y);
        if (edge == .bottom or edge == .all) c.bottom = std.math.clamp(c.bottom + delta, 0, max_y);
        self.key_focus = edge;
        self.dirty = true;
    }

    const Surface = struct {
        buf: [*]u32,
        pitch: usize,
        w: i32,
        h: i32,
        unit: i32,
        fn text(s: Surface, r: BtnRect, txt: []const u8, color: u32, points: f32, centered: bool) void {
            const size = points * @as(f32, @floatFromInt(s.unit));
            const offset = if (centered) @divTrunc(r.w - vector.measureTextMono(txt, size), 2) else 0;
            const y = r.y + @divTrunc(r.h - @as(i32, @intFromFloat(size)), 2);
            vector.drawTextMono(s.buf, s.pitch, @intCast(s.w), @intCast(s.h), r.x + offset, y, txt, color, size, size * 0.095);
        }
        fn button(s: Surface, r: BtnRect, txt: []const u8, selected: bool) void {
            fillBox(s.buf, s.pitch, s.w, s.h, r.x, r.y, r.w, r.h, if (selected) 0xffb3f6e1 else 0xff17212c);
            s.text(r, txt, if (selected) 0xff071715 else 0xfff1f5ff, 8, true);
        }
    };

    fn drawPanel(self: *TestCardState, buf: [*]u32, pitch: usize, w: i32, h: i32) void {
        const panel = Panel.init(w, h);
        const s: Surface = .{ .buf = buf, .pitch = pitch, .w = w, .h = h, .unit = panel.unit };
        var line: [96]u8 = undefined;
        s.text(panel.rect(0, 0, 328, 18), if (w == uhd.width) "4K TV CALIBRATION" else "TV CALIBRATION", 0xfff1f5ff, 13, false);
        const mode = std.fmt.bufPrint(&line, "{d} x {d}     VISIBLE  {d} x {d}", .{ w, h, self.cal.activeW(), self.cal.activeH() }) catch "";
        s.text(panel.rect(0, 20, 328, 16), mode, 0xff99b2ca, 8, false);
        s.text(panel.rect(0, 35, 328, 14), "MOVE OUT UNTIL THE LINE DISAPPEARS. THEN IN 2.", 0xffafead5, 7.5, false);
        for (edges, 0..) |edge, i| {
            const row: i32 = @intCast(i);
            const names = [_][]const u8{ "ALL EDGES", "LEFT", "RIGHT", "TOP", "BOTTOM" };
            const active = self.key_focus == edge;
            const y = 56 + row * 28;
            s.text(panel.rect(0, y, 85, 23), names[i], if (active) 0xff8affd5 else 0xffaebfd1, 9, false);
            if (edge != .all) {
                const values = [_]i32{ 0, self.cal.left, self.cal.right, self.cal.top, self.cal.bottom };
                const n = std.fmt.bufPrint(&line, "{d} PX", .{values[i]}) catch "";
                s.text(panel.rect(76, y, 66, 23), n, 0xffffffff, 10, true);
            }
            s.button(panel.button(row, false), "OUT 1", false);
            s.button(panel.button(row, true), "IN 1", false);
        }
        s.text(panel.rect(0, 198, 328, 14), "TAB SELECTS EDGE    - OUT    + IN    ESC SAVE", 0xff9db7cf, 7.5, false);
        self.btn_reset = panel.rect(0, 222, 146, 26);
        self.btn_save = panel.rect(158, 222, 170, 26);
        s.button(self.btn_reset, "RESET TO ZERO", false);
        s.button(self.btn_save, "SAVE AND EXIT", true);
    }

    pub fn render(self: *TestCardState, _: [4]u8, _: u32) void {
        if (!self.fb.ok) return;
        const native = self.fb.arm_addr == uhd.base;
        const page = if (self.double_buf) self.page ^ 1 else 0;
        const pitch = self.fb.pitch / 4;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const buf: [*]u32 = if (native) @ptrFromInt(uhd.canvas) else self.pageBuf(page);
        @memset(buf[0 .. pitch * self.fb.height], 0xff000000);
        self.drawPanel(buf, pitch, w, h);
        for (0..uhd.frame_px) |offset| {
            const d: i32 = @intCast(offset);
            drawOutlineBox(buf, pitch, w, h, self.cal.left + d, self.cal.top + d, @as(i32, @intCast(self.cal.activeW())) - 2 * d, @as(i32, @intCast(self.cal.activeH())) - 2 * d, uhd.border_color);
        }
        if (!native) self.drawCursorOn(page);
        self.page = page;
        self.dirty = false;
    }

    pub fn present(self: *TestCardState) void {
        if (self.fb.arm_addr == uhd.base) {
            pointer.present(self.pageBuf(0), @ptrFromInt(uhd.canvas));
        } else if (self.double_buf) {
            _ = mailbox.setVirtualOffset(0, self.page * self.fb.height);
        }
    }

    fn clickPanel(self: *TestCardState, p: Panel) bool {
        for (edges, 0..) |edge, i| {
            const row: i32 = @intCast(i);
            for ([_]bool{ false, true }) |inward| {
                if (ptInBtn(self.cursor_x, self.cursor_y, p.button(row, inward))) {
                    self.adjust(edge, if (inward) 1 else -1);
                    return true;
                }
            }
            if (ptInBtn(self.cursor_x, self.cursor_y, p.rect(0, 56 + row * 28, 142, 23))) {
                self.key_focus = edge;
                self.dirty = true;
                return true;
            }
        }
        return false;
    }

    pub fn handleHid(self: *TestCardState, ev: usb_eth.HidEvent) bool {
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        // Never auto-repeat a measurement. A tap is exactly one pixel.
        if (!ev.key_repeat) switch (ev.key_pressed) {
            0x2C, 0x28, 0x29, 0x06, 0x3A => return true,
            0x2B => {
                for (edges, 0..) |edge, i| {
                    if (edge != self.key_focus) continue;
                    self.key_focus = edges[(i + 1) % edges.len];
                    self.dirty = true;
                    break;
                }
            },
            0x15 => self.adjust(.all, -w),
            0x2E, 0x57 => self.adjust(self.key_focus, 1),
            0x2D, 0x56 => self.adjust(self.key_focus, -1),
            else => {},
        };
        const dx: i32 = ev.mouse_dx;
        const dy: i32 = ev.mouse_dy;
        const moved = dx != 0 or dy != 0;
        if (moved) {
            self.eraseCursor();
            const speed: i32 = if (ev.mouse_buttons & 1 != 0) 1 else if (self.fb.arm_addr == uhd.base) 4 else 2;
            self.cursor_x = std.math.clamp(self.cursor_x + dx * speed, 0, w - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + dy * speed, 0, h - 1);
        }
        self.hover = self.hitTest(self.cursor_x, self.cursor_y);
        if (ev.mouse_click_left) {
            self.drag = .none;
            if (self.clickPanel(Panel.init(w, h))) return false;
            switch (self.hover) {
                .btn_save => return true,
                .btn_reset => self.adjust(.all, -w),
                else => self.drag = self.hover,
            }
        } else if (ev.mouse_buttons & 1 == 0) {
            self.drag = .none;
        }
        if (moved and !ev.mouse_click_left) {
            switch (self.drag) {
                .left_edge, .corner_tl, .corner_bl => self.adjust(.left, dx),
                .right_edge, .corner_tr, .corner_br => self.adjust(.right, -dx),
                else => {},
            }
            switch (self.drag) {
                .top_edge, .corner_tl, .corner_tr => self.adjust(.top, dy),
                .bottom_edge, .corner_bl, .corner_br => self.adjust(.bottom, -dy),
                else => {},
            }
        }
        if (moved and !self.dirty and self.fb.arm_addr != uhd.base) self.drawCursorOn(self.page);
        return false;
    }
};

test "one click adjusts just the labelled side and out stops at zero" {
    const t = std.testing;
    var state: TestCardState = .{};
    const p = TestCardState.Panel.init(3840, 2160);
    state.cal = .{ .fb_w = 3840, .fb_h = 2160, .left = 38, .right = 38, .top = 24, .bottom = 23 };
    for (TestCardState.edges, 0..) |edge, i| {
        const before = state.cal;
        const out = p.button(@intCast(i), false);
        state.cursor_x = out.x + 1;
        state.cursor_y = out.y + 1;
        try t.expect(state.clickPanel(p));
        try t.expectEqual(edge, state.key_focus);
        for ([_]i32{ state.cal.left, state.cal.right, state.cal.top, state.cal.bottom }, [_]i32{ 38, 38, 24, 23 }, 1..) |now, prev, j| {
            try t.expectEqual(prev - @as(i32, @intFromBool(i == 0 or i == j)), now);
        }
        state.cursor_x = p.button(@intCast(i), true).x + 1;
        try t.expect(state.clickPanel(p));
        try t.expectEqualDeep(before, state.cal);
    }
    state.adjust(.all, -3840);
    state.adjust(.all, -1);
    try t.expectEqual(3840, state.cal.activeW());
    try t.expectEqual(2160, state.cal.activeH());
}
