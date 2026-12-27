//! Classic Broadcast TV Calibration Test Card (Philips PM5544 / SMPTE tribute)
//! Runs at native 1920x1080 (double-buffered) with 1px GREEN inner border & FULL RED outer fill.
//! Controls:
//!   - Arrows          : Move the whole picture (1px; hold for smooth repeat; Ctrl = 10px)
//!   - Shift + Arrows  : Resize the picture (Right/Left = Wider/Narrower, Down/Up = Taller/Shorter)
//!   - Mouse Left-Drag : Drag inside to Move 1:1; drag near any edge/corner to Resize 1:1
//!   - R / [0px FULL]  : Reset to full 1920x1080 (0,0,0,0)
//!   - SPACE/ENTER/ESC : Save & return to REMO Desktop

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const console_mod = @import("console.zig");
const usb_eth = @import("usb_eth.zig");

pub const CalibRect = struct {
    fb_w: u32 = 1920,
    fb_h: u32 = 1080,
    left: i32 = 16,
    right: i32 = 16,
    top: i32 = 10,
    bottom: i32 = 10,

    pub fn clamp(self: *CalibRect) void {
        const w: i32 = @intCast(self.fb_w);
        const h: i32 = @intCast(self.fb_h);
        const min_w: i32 = 240;
        const min_h: i32 = 160;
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

pub const DragMode = enum { none, move_picture, left_edge, right_edge, top_edge, bottom_edge };

const BtnRect = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

fn ptInBtn(px: i32, py: i32, r: BtnRect) bool {
    return px >= r.x and px < r.x + r.w and py >= r.y and py < r.y + r.h;
}

pub const TestCardState = struct {
    fb: mailbox.Framebuffer = undefined,
    double_buf: bool = false,
    page: u32 = 0,
    cal: CalibRect = .{},
    cursor_x: i32 = 960,
    cursor_y: i32 = 540,
    drag: DragMode = .none,
    dirty: bool = true,
    cursor_drawn: bool = false,
    drawn_cx: i32 = 960,
    drawn_cy: i32 = 540,
    saved_under_h: [33]u32 = undefined,
    saved_under_v: [33]u32 = undefined,
    btn_reset: BtnRect = .{},
    btn_save: BtnRect = .{},

    pub fn enter(self: *TestCardState, initial_cal: CalibRect) bool {
        // Double-buffered 1920x1080 (16.6 MB inside 64 MB VC RAM) for zero-flicker moves/resizes
        self.fb = mailbox.initFramebuffer(1920, 1080, true);
        if (!self.fb.ok) {
            self.fb = mailbox.initFramebuffer(1920, 1080, false);
        }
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
        self.drag = .none;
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
        while (x <= b) : (x += 1) {
            row[@intCast(x)] = col;
        }
    }

    fn drawVLine(buf: [*]u32, pitch_u32: usize, w: i32, h: i32, x: i32, y0: i32, y1: i32, col: u32) void {
        if (x < 0 or x >= w) return;
        const a = @max(y0, 0);
        const b = @min(y1, h - 1);
        if (a > b) return;
        var y = a;
        while (y <= b) : (y += 1) {
            buf[@as(usize, @intCast(y)) * pitch_u32 + @as(usize, @intCast(x))] = col;
        }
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
            while (x < bx) : (x += 1) {
                row[@intCast(x)] = col;
            }
        }
    }

    fn eraseCursor(self: *TestCardState) void {
        if (!self.cursor_drawn or !self.fb.ok) return;
        const buf = self.pageBuf(self.page);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        var i: i32 = -16;
        while (i <= 16) : (i += 1) {
            const idx: usize = @intCast(i + 16);
            putPx(buf, pitch_u32, w, h, self.drawn_cx + i, self.drawn_cy, self.saved_under_h[idx]);
            putPx(buf, pitch_u32, w, h, self.drawn_cx, self.drawn_cy + i, self.saved_under_v[idx]);
        }
        self.cursor_drawn = false;
    }

    fn drawCursorOn(self: *TestCardState, pg: u32) void {
        if (!self.fb.ok) return;
        const buf = self.pageBuf(pg);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);

        var i: i32 = -16;
        while (i <= 16) : (i += 1) {
            const idx: usize = @intCast(i + 16);
            const hx = self.cursor_x + i;
            const hy = self.cursor_y;
            self.saved_under_h[idx] = if (hx >= 0 and hx < w and hy >= 0 and hy < h)
                buf[@as(usize, @intCast(hy)) * pitch_u32 + @as(usize, @intCast(hx))]
            else
                0xFF00_0000;

            const vx = self.cursor_x;
            const vy = self.cursor_y + i;
            self.saved_under_v[idx] = if (vx >= 0 and vx < w and vy >= 0 and vy < h)
                buf[@as(usize, @intCast(vy)) * pitch_u32 + @as(usize, @intCast(vx))]
            else
                0xFF00_0000;
        }

        const col: u32 = if (self.drag != .none) 0xFFFF_40FF else 0xFFFF_FF00;
        i = -16;
        while (i <= 16) : (i += 1) {
            if (i >= -2 and i <= 2) continue;
            putPx(buf, pitch_u32, w, h, self.cursor_x + i, self.cursor_y, col);
            putPx(buf, pitch_u32, w, h, self.cursor_x, self.cursor_y + i, col);
        }
        putPx(buf, pitch_u32, w, h, self.cursor_x, self.cursor_y, 0xFFFF_FFFF);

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

        // 1. Fill ONLY the out-of-picture outer margins with FULL BRIGHT RED (0xFFFF0000)
        //    (avoids writing inside pixels twice -> much faster & smoother!)
        var y: i32 = 0;
        while (y < y0) : (y += 1) {
            @memset(buf[@as(usize, @intCast(y)) * pitch_u32 ..][0..@intCast(w)], RED);
        }
        y = y1 + 1;
        while (y < h) : (y += 1) {
            @memset(buf[@as(usize, @intCast(y)) * pitch_u32 ..][0..@intCast(w)], RED);
        }

        // 2. Active broadcast geometry grid inside the picture + left/right red strips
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
                    while (x < x1) : (x += 1) row[@intCast(x)] = 0xFF90_9090;
                } else {
                    var x = x0 + 1;
                    while (x < x1) : (x += 1) {
                        const dx_c = @abs(x - cx);
                        row[@intCast(x)] = if (@rem(dx_c, @as(u32, @intCast(grid_step))) == 0) 0xFF90_9090 else 0xFF28_2C34;
                    }
                }
            }
        }

        // 3. Central Philips PM5544 Circular Test Card (1:1 aspect ratio circle)
        const radius: i32 = @min(@divTrunc(ah * 42, 100), @divTrunc(aw * 42, 100));
        const r2: i64 = @as(i64, radius) * radius;
        const r_inner2: i64 = @as(i64, @max(radius - 3, 1)) * @max(radius - 3, 1);

        const color_bars = [_]u32{
            0xFFC0_C0C0, // White
            0xFFC0_C000, // Yellow
            0xFF00_C0C0, // Cyan
            0xFF00_C000, // Green
            0xFFC0_00C0, // Magenta
            0xFFC0_0000, // Red
            0xFF00_00C0, // Blue
        };
        const bar_top = cy - @divTrunc(radius * 55, 100);
        const bar_bot = cy - @divTrunc(radius * 8, 100);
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

        // 4. Center reticle lines
        drawHLine(buf, pitch_u32, w, h, x0 + 1, x1 - 1, cy, 0xFF40_4858);
        drawVLine(buf, pitch_u32, w, h, cx, y0 + 1, bar_top, 0xFFFF_FFFF);

        // 5. EXACT 1-PIXEL GREEN BORDER (with bright outer RED fill right outside it!)
        drawHLine(buf, pitch_u32, w, h, x0, x1, y0, GREEN);
        drawHLine(buf, pitch_u32, w, h, x0, x1, y1, GREEN);
        drawVLine(buf, pitch_u32, w, h, x0, y0, y1, GREEN);
        drawVLine(buf, pitch_u32, w, h, x1, y0, y1, GREEN);

        // Subtle inside edge grab indicators (2px inset so the 1px green outer edge stays pure!)
        const h_col_l: u32 = if (self.drag == .left_edge) 0xFFFF_FF00 else 0xFF00_A040;
        const h_col_r: u32 = if (self.drag == .right_edge) 0xFFFF_FF00 else 0xFF00_A040;
        const h_col_t: u32 = if (self.drag == .top_edge) 0xFFFF_FF00 else 0xFF00_A040;
        const h_col_b: u32 = if (self.drag == .bottom_edge) 0xFFFF_FF00 else 0xFF00_A040;
        fillBox(buf, pitch_u32, w, h, x0 + 2, cy - 32, 4, 64, h_col_l);
        fillBox(buf, pitch_u32, w, h, x1 - 5, cy - 32, 4, 64, h_col_r);
        fillBox(buf, pitch_u32, w, h, cx - 32, y0 + 2, 64, 4, h_col_t);
        fillBox(buf, pitch_u32, w, h, cx - 32, y1 - 5, 64, 4, h_col_b);

        // 6. Telemetry, Controls & Clickable Buttons inside center card
        const scale: usize = if (w >= 1280) 2 else 1;
        const line_h: usize = 8 * scale + 5;
        const tx: usize = @intCast(@max(cx - @divTrunc(radius * 72, 100), x0 + 20));
        var ty: usize = @intCast(@max(info_top + 10, y0 + 20));

        var b: [128]u8 = undefined;
        const t0 = std.fmt.bufPrint(&b, "REMO TV CALIB  ({d}MHz  IP:{d}.{d}.{d}.{d})", .{
            arm_mhz, ip[0], ip[1], ip[2], ip[3],
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t0, 0xFFFF_F080, 0xFF0A_1428, scale, scale);
        ty += line_h + 2;

        const ar_x1000: u32 = @intCast((@as(u64, @intCast(aw)) * 1000) / @as(u64, @intCast(@max(ah, 1))));
        const t1 = std.fmt.bufPrint(&b, "SIZE: {d}x{d} (AR {d}.{d:0>3})  L={d} R={d} T={d} B={d}", .{
            aw, ah, ar_x1000 / 1000, ar_x1000 % 1000,
            self.cal.left, self.cal.right, self.cal.top, self.cal.bottom,
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t1, 0xFF80_FF90, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t2 = "ARROWS = Move Picture  |  SHIFT+ARROWS = Resize";
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t2, 0xFF70_F0FF, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t3 = "CTRL = 10px Fast Step  |  MOUSE = Drag Body/Edge";
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t3, 0xFFCC_DDFF, 0xFF0A_1428, scale, scale);
        ty += line_h + 6;

        // Clickable [ 0px FULL (R) ] and [ SAVE & EXIT (ESC) ] buttons
        const btn_h: i32 = @intCast(line_h + 8);
        const btn_w1: i32 = if (scale == 2) 236 else 124;
        const btn_w2: i32 = if (scale == 2) 276 else 144;
        self.btn_reset = .{ .x = @intCast(tx), .y = @intCast(ty), .w = btn_w1, .h = btn_h };
        self.btn_save = .{ .x = @as(i32, @intCast(tx)) + btn_w1 + 16, .y = @intCast(ty), .w = btn_w2, .h = btn_h };

        fillBox(buf, pitch_u32, w, h, self.btn_reset.x, self.btn_reset.y, self.btn_reset.w, self.btn_reset.h, 0xFF20_3858);
        drawHLine(buf, pitch_u32, w, h, self.btn_reset.x, self.btn_reset.x + self.btn_reset.w - 1, self.btn_reset.y, 0xFF60_C0FF);
        drawHLine(buf, pitch_u32, w, h, self.btn_reset.x, self.btn_reset.x + self.btn_reset.w - 1, self.btn_reset.y + self.btn_reset.h - 1, 0xFF60_C0FF);
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(self.btn_reset.x + 12), @intCast(self.btn_reset.y + 6), "0px FULL (R)", 0xFFFF_FFFF, 0xFF20_3858, scale, scale);

        fillBox(buf, pitch_u32, w, h, self.btn_save.x, self.btn_save.y, self.btn_save.w, self.btn_save.h, 0xFF18_4828);
        drawHLine(buf, pitch_u32, w, h, self.btn_save.x, self.btn_save.x + self.btn_save.w - 1, self.btn_save.y, GREEN);
        drawHLine(buf, pitch_u32, w, h, self.btn_save.x, self.btn_save.x + self.btn_save.w - 1, self.btn_save.y + self.btn_save.h - 1, GREEN);
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(self.btn_save.x + 12), @intCast(self.btn_save.y + 6), "SAVE & EXIT (ESC)", 0xFF90_FF90, 0xFF18_4828, scale, scale);

        // Edge labels right inside each green border
        const lbl_l = std.fmt.bufPrint(&b, "L={d}", .{self.cal.left}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(x0 + 10), @intCast(cy - 8), lbl_l, GREEN, 0xFF00_0000, scale, scale);
        const lbl_r = std.fmt.bufPrint(&b, "R={d}", .{self.cal.right}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(@max(x1 - 80, x0 + 16)), @intCast(cy - 8), lbl_r, GREEN, 0xFF00_0000, scale, scale);
        const lbl_t = std.fmt.bufPrint(&b, "T={d}", .{self.cal.top}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(cx - 28), @intCast(y0 + 10), lbl_t, GREEN, 0xFF00_0000, scale, scale);
        const lbl_b = std.fmt.bufPrint(&b, "B={d}", .{self.cal.bottom}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(cx - 28), @intCast(@max(y1 - 28, y0 + 16)), lbl_b, GREEN, 0xFF00_0000, scale, scale);

        self.drawCursorOn(target_page);
        if (self.double_buf) {
            _ = mailbox.setVirtualOffset(0, target_page * self.fb.height);
            self.page = target_page;
        }
        self.dirty = false;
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
        // Wider (+dw): expand right first, then left if right is already at 0
        if (dw > 0) {
            const dr = @min(dw, self.cal.right);
            self.cal.right -= dr;
            const rem = dw - dr;
            if (rem > 0) self.cal.left -= @min(rem, self.cal.left);
        } else if (dw < 0) {
            self.cal.right += -dw;
        }
        // Taller (+dh): expand bottom first, then top if bottom is already at 0
        if (dh > 0) {
            const db = @min(dh, self.cal.bottom);
            self.cal.bottom -= db;
            const rem = dh - db;
            if (rem > 0) self.cal.top -= @min(rem, self.cal.top);
        } else if (dh < 0) {
            self.cal.bottom += -dh;
        }
    }

    /// Process USB Keyboard & Mouse input in Test Card mode.
    /// Returns true if user requested exit (SPACE / ENTER / ESC / Save button).
    pub fn handleHid(self: *TestCardState, ev: usb_eth.HidEvent) bool {
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const old_cal = self.cal;
        const old_drag = self.drag;
        var moved = false;

        const shift = (ev.modifiers & 0x22) != 0; // Left or Right Shift
        const ctrl = (ev.modifiers & 0x11) != 0; // Left or Right Ctrl
        const step: i32 = if (ctrl) 10 else 1;

        // Keyboard: Arrows = Move Picture, Shift+Arrows = Resize Picture!
        switch (ev.key_pressed) {
            0 => {},
            0x2C, 0x28, 0x29, 0x06, 0x2B, 0x3A => {
                if (!ev.key_repeat) return true; // SPACE, ENTER, ESC, C, TAB, F1 -> save & exit!
            },
            0x15 => { // 'R' -> full 1920x1080 (0,0,0,0)
                self.cal.left = 0;
                self.cal.right = 0;
                self.cal.top = 0;
                self.cal.bottom = 0;
            },
            0x50 => if (shift) self.resizePicture(-step, 0) else self.movePicture(-step, 0), // Left
            0x4F => if (shift) self.resizePicture(step, 0) else self.movePicture(step, 0), // Right
            0x52 => if (shift) self.resizePicture(0, -step) else self.movePicture(0, -step), // Up
            0x51 => if (shift) self.resizePicture(0, step) else self.movePicture(0, step), // Down
            else => {},
        }

        // Mouse movement (1:1 pixel ratio while dragging so borders stay glued to cursor!)
        const mdx: i32 = @as(i32, ev.mouse_dx);
        const mdy: i32 = @as(i32, ev.mouse_dy);
        if (mdx != 0 or mdy != 0) {
            self.eraseCursor();
            const mult: i32 = if (self.drag != .none) 1 else 2;
            self.cursor_x = std.math.clamp(self.cursor_x + mdx * mult, 0, w - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + mdy * mult, 0, h - 1);
            moved = true;
        }

        const l_down = (ev.mouse_buttons & 1) != 0;

        if (ev.mouse_click_left) {
            // 1. Check clickable center buttons first
            if (ptInBtn(self.cursor_x, self.cursor_y, self.btn_reset)) {
                self.cal.left = 0;
                self.cal.right = 0;
                self.cal.top = 0;
                self.cal.bottom = 0;
                self.drag = .none;
            } else if (ptInBtn(self.cursor_x, self.cursor_y, self.btn_save)) {
                return true;
            } else {
                // 2. Near any border (within 48px) -> resize that exact edge 1:1!
                //    Otherwise inside the picture -> drag/move the whole picture 1:1!
                const x0 = self.cal.left;
                const x1 = w - 1 - self.cal.right;
                const y0 = self.cal.top;
                const y1 = h - 1 - self.cal.bottom;
                const d_l: i32 = @intCast(@abs(self.cursor_x - x0));
                const d_r: i32 = @intCast(@abs(self.cursor_x - x1));
                const d_t: i32 = @intCast(@abs(self.cursor_y - y0));
                const d_b: i32 = @intCast(@abs(self.cursor_y - y1));
                const min_d = @min(@min(d_l, d_r), @min(d_t, d_b));
                if (min_d <= 48) {
                    if (min_d == d_l) {
                        self.drag = .left_edge;
                    } else if (min_d == d_r) {
                        self.drag = .right_edge;
                    } else if (min_d == d_t) {
                        self.drag = .top_edge;
                    } else {
                        self.drag = .bottom_edge;
                    }
                } else {
                    self.drag = .move_picture;
                }
            }
        } else if (!l_down) {
            self.drag = .none;
        }

        if (self.drag != .none and (mdx != 0 or mdy != 0)) {
            switch (self.drag) {
                .move_picture => self.movePicture(mdx, mdy),
                .left_edge => self.cal.left += mdx,
                .right_edge => self.cal.right -= mdx,
                .top_edge => self.cal.top += mdy,
                .bottom_edge => self.cal.bottom -= mdy,
                .none => {},
            }
        }

        self.cal.clamp();
        if (self.cal.left != old_cal.left or self.cal.right != old_cal.right or
            self.cal.top != old_cal.top or self.cal.bottom != old_cal.bottom or
            self.drag != old_drag)
        {
            self.dirty = true;
        } else if (moved) {
            self.drawCursorOn(self.page);
        }
        return false;
    }
};
