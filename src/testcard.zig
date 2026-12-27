//! Classic Broadcast TV Calibration Test Card (Philips PM5544 / SMPTE tribute)
//! Runs at native 1920x1080 with 1-pixel GREEN inner border & 1-pixel RED outer border.
//! Drag edges/corners with USB Mouse or 1px fine-tune with Keyboard until all 4 GREEN
//! 1px borders are visible and all 4 RED 1px borders disappear just off-screen!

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
        const max_x: i32 = @intCast(self.fb_w / 3);
        const max_y: i32 = @intCast(self.fb_h / 3);
        self.left = std.math.clamp(self.left, 0, max_x);
        self.right = std.math.clamp(self.right, 0, max_x);
        self.top = std.math.clamp(self.top, 0, max_y);
        self.bottom = std.math.clamp(self.bottom, 0, max_y);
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

pub const DragMode = enum { none, left_edge, right_edge, top_edge, bottom_edge, top_left, bottom_right };

pub const TestCardState = struct {
    fb: mailbox.Framebuffer = undefined,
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

    pub fn enter(self: *TestCardState, initial_cal: CalibRect) bool {
        self.fb = mailbox.initFramebuffer(1920, 1080, false);
        if (!self.fb.ok) {
            // Fallback to native or 1280x720 if QEMU/display cannot allocate 1080p
            self.fb = mailbox.initFramebuffer(640, 360, false);
            if (!self.fb.ok) return false;
        }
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

    fn eraseCursor(self: *TestCardState) void {
        if (!self.cursor_drawn or !self.fb.ok) return;
        const buf: [*]u32 = @ptrFromInt(self.fb.arm_addr);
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

    fn drawCursor(self: *TestCardState) void {
        if (!self.fb.ok) return;
        const buf: [*]u32 = @ptrFromInt(self.fb.arm_addr);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);

        // Save pixels under crosshair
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

        // Draw crisp high-contrast yellow/magenta crosshair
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
        self.cursor_drawn = false;

        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const pitch_u32: usize = @as(usize, self.fb.pitch) / 4;
        const buf: [*]u32 = @ptrFromInt(self.fb.arm_addr);
        const buf_vol: [*]volatile u32 = @ptrFromInt(self.fb.arm_addr);

        const x0: i32 = self.cal.left;
        const y0: i32 = self.cal.top;
        const x1: i32 = w - 1 - self.cal.right;
        const y1: i32 = h - 1 - self.cal.bottom;
        const aw: i32 = x1 - x0 + 1;
        const ah: i32 = y1 - y0 + 1;
        const cx: i32 = x0 + @divTrunc(aw, 2);
        const cy: i32 = y0 + @divTrunc(ah, 2);

        // 1. Fill entire screen with pure OLED black (outside calibrated region stays black)
        var y: i32 = 0;
        while (y < h) : (y += 1) {
            const row = buf[@as(usize, @intCast(y)) * pitch_u32 ..][0..@intCast(w)];
            @memset(row, 0xFF00_0000);
        }

        // 2. Classic PM5544 neutral gray background + 48px broadcast geometry grid inside active box
        const grid_step: i32 = @max(@divTrunc(ah, 18), 24);
        y = y0 + 1;
        while (y < y1) : (y += 1) {
            const dy_c = @abs(y - cy);
            const is_grid_y = (@rem(dy_c, @as(u32, @intCast(grid_step))) == 0);
            const row = buf[@as(usize, @intCast(y)) * pitch_u32 ..];
            if (is_grid_y) {
                var x = x0 + 1;
                while (x < x1) : (x += 1) {
                    row[@intCast(x)] = 0xFF90_9090;
                }
            } else {
                var x = x0 + 1;
                while (x < x1) : (x += 1) {
                    const dx_c = @abs(x - cx);
                    row[@intCast(x)] = if (@rem(dx_c, @as(u32, @intCast(grid_step))) == 0) 0xFF90_9090 else 0xFF28_2C34;
                }
            }
        }

        // 3. Central Philips PM5544 Circular Test Card (1:1 aspect ratio circle!)
        const radius: i32 = @divTrunc(ah * 42, 100);
        const r2: i64 = @as(i64, radius) * radius;
        const r_inner2: i64 = @as(i64, radius - 3) * (radius - 3);

        // Classic 75% EBU / SMPTE color bars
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
        const info_bot = cy + @divTrunc(radius * 44, 100);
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
                    row[@intCast(x)] = 0xFFFF_FFFF; // Crisp 3px white ring
                } else if (y < bar_top) {
                    // Top cap: 1px sharpness checkerboard
                    row[@intCast(x)] = if (((x ^ y) & 1) == 0) 0xFFE0_E0E0 else 0xFF10_1010;
                } else if (y < bar_bot) {
                    // Classic 7-color SMPTE/EBU bars
                    const bx = x - (cx - radius);
                    const bi: usize = @min(@as(usize, @intCast(@divTrunc(@max(bx, 0) * 7, @max(radius * 2, 1)))), 6);
                    row[@intCast(x)] = color_bars[bi];
                } else if (y < info_bot) {
                    // Dark telemetry card center band
                    row[@intCast(x)] = 0xFF0A_1428;
                } else if (y < gray_bot) {
                    // 8-step OLED grayscale ramp (0% true black -> 100% pure white)
                    const gx = x - (cx - radius);
                    const gi: u32 = @min(@as(u32, @intCast(@divTrunc(@max(gx, 0) * 8, @max(radius * 2, 1)))), 7);
                    const lv: u32 = (gi * 255) / 7;
                    row[@intCast(x)] = 0xFF00_0000 | (lv << 16) | (lv << 8) | lv;
                } else {
                    // Bottom cap: pure OLED black with white center tick
                    row[@intCast(x)] = if (@abs(x - cx) <= 2) 0xFFFF_FFFF else 0xFF00_0000;
                }
            }
        }

        // 4. Center reticle lines across the info panel edges
        drawHLine(buf, pitch_u32, w, h, x0 + 1, x1 - 1, cy, 0xFF40_4858);
        drawVLine(buf, pitch_u32, w, h, cx, y0 + 1, bar_top, 0xFFFF_FFFF);

        // 5. EXACT 1-PIXEL RED OUTER BORDER (outside green) + 1-PIXEL GREEN INNER BORDER!
        // Goal: drag edges until ALL 4 GREEN 1px borders are visible & ALL 4 RED 1px borders vanish off-screen!
        const RED: u32 = 0xFFFF_0000;
        const GREEN: u32 = 0xFF00_FF00;

        // Outer 1px RED border (at x0-1, x1+1, y0-1, y1+1)
        drawHLine(buf, pitch_u32, w, h, x0 - 1, x1 + 1, y0 - 1, RED);
        drawHLine(buf, pitch_u32, w, h, x0 - 1, x1 + 1, y1 + 1, RED);
        drawVLine(buf, pitch_u32, w, h, x0 - 1, y0 - 1, y1 + 1, RED);
        drawVLine(buf, pitch_u32, w, h, x1 + 1, y0 - 1, y1 + 1, RED);

        // Inner 1px GREEN border (at x0, x1, y0, y1)
        drawHLine(buf, pitch_u32, w, h, x0, x1, y0, GREEN);
        drawHLine(buf, pitch_u32, w, h, x0, x1, y1, GREEN);
        drawVLine(buf, pitch_u32, w, h, x0, y0, y1, GREEN);
        drawVLine(buf, pitch_u32, w, h, x1, y0, y1, GREEN);

        // 6. Telemetry & Calibration Readout inside center card
        const scale: usize = if (w >= 1280) 2 else 1;
        const line_h: usize = 8 * scale + 6;
        const tx: usize = @intCast(@max(cx - @divTrunc(radius * 72, 100), x0 + 24));
        var ty: usize = @intCast(@max(info_top + 12, y0 + 20));

        var b: [128]u8 = undefined;
        const t0 = std.fmt.bufPrint(&b, "REMO TV TEST CARD  ({d}MHz  IP:{d}.{d}.{d}.{d})", .{
            arm_mhz, ip[0], ip[1], ip[2], ip[3],
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t0, 0xFFFF_F080, 0xFF0A_1428, scale, scale);
        ty += line_h + 4;

        const ar_x1000: u32 = @intCast((@as(u64, @intCast(aw)) * 1000) / @as(u64, @intCast(@max(ah, 1))));
        const t1 = std.fmt.bufPrint(&b, "VISIBLE : {d} x {d} px   AR={d}.{d:0>3}", .{
            aw, ah, ar_x1000 / 1000, ar_x1000 % 1000,
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t1, 0xFF80_FF90, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t2 = std.fmt.bufPrint(&b, "MARGINS : L={d}  R={d}  T={d}  B={d}  (1px GREEN in / RED out)", .{
            self.cal.left, self.cal.right, self.cal.top, self.cal.bottom,
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t2, 0xFF70_F0FF, 0xFF0A_1428, scale, scale);
        ty += line_h;

        // Recommend highest 50Hz-clean resolutions for this calibrated box
        const half_w = (@as(u32, @intCast(aw)) / 2) & ~@as(u32, 7);
        const half_h = (@as(u32, @intCast(ah)) / 2) & ~@as(u32, 1);
        const third_w = (@as(u32, @intCast(aw)) / 3) & ~@as(u32, 7);
        const third_h = (@as(u32, @intCast(ah)) / 3) & ~@as(u32, 1);
        const t3 = std.fmt.bufPrint(&b, "MAX 50Hz: 1:1={d}x{d}  1/2={d}x{d}  1/3={d}x{d}", .{
            aw, ah, half_w, half_h, third_w, third_h,
        }) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t3, 0xFFFF_FFFF, 0xFF0A_1428, scale, scale);
        ty += line_h + 4;

        const t4 = "MOUSE: Drag near edge (or L-Drag=TL, R-Drag=BR)";
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t4, 0xFFCC_DDFF, 0xFF0A_1428, scale, scale);
        ty += line_h;

        const t5 = "KEYS : Arrows=TL  IJKL=BR  R=Reset  SPACE/C=Apply";
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), tx, ty, t5, 0xFFCC_DDFF, 0xFF0A_1428, scale, scale);

        // Edge labels right inside each border
        const lbl_l = std.fmt.bufPrint(&b, "L={d}", .{self.cal.left}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(x0 + 8), @intCast(cy - 8), lbl_l, GREEN, 0xFF00_0000, scale, scale);
        const lbl_r = std.fmt.bufPrint(&b, "R={d}", .{self.cal.right}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(@max(x1 - 76, x0 + 16)), @intCast(cy - 8), lbl_r, GREEN, 0xFF00_0000, scale, scale);
        const lbl_t = std.fmt.bufPrint(&b, "T={d}", .{self.cal.top}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(cx - 24), @intCast(y0 + 8), lbl_t, GREEN, 0xFF00_0000, scale, scale);
        const lbl_b = std.fmt.bufPrint(&b, "B={d}", .{self.cal.bottom}) catch b[0..];
        console_mod.drawStringXY(buf_vol, pitch_u32, @intCast(w), @intCast(h), @intCast(cx - 24), @intCast(@max(y1 - 24, y0 + 16)), lbl_b, GREEN, 0xFF00_0000, scale, scale);

        self.dirty = false;
        self.drawCursor();
    }

    /// Process USB Keyboard & Mouse input in Test Card mode.
    /// Returns true if user requested exit (SPACE / ENTER / T).
    pub fn handleHid(self: *TestCardState, ev: usb_eth.HidEvent) bool {
        const w: i32 = @intCast(self.fb.width);
        const h: i32 = @intCast(self.fb.height);
        const old_cal = self.cal;
        var moved = false;

        // Keyboard fine-tuning (1px steps!)
        switch (ev.key_pressed) {
            0 => {},
            0x2C, 0x28, 0x29, 0x06, 0x2B, 0x3A => return true, // SPACE, ENTER, ESC, C, TAB, F1 -> apply & exit!
            0x15 => { // 'R' -> reset to 0,0,0,0
                self.cal.left = 0;
                self.cal.right = 0;
                self.cal.top = 0;
                self.cal.bottom = 0;
            },
            // Arrow keys adjust Top-Left (left, top) by 1px
            0x4F => self.cal.left += 1, // Right arrow -> move left edge inward
            0x50 => self.cal.left -= 1, // Left arrow  -> move left edge outward
            0x51 => self.cal.top += 1, // Down arrow  -> move top edge inward
            0x52 => self.cal.top -= 1, // Up arrow    -> move top edge outward
            // I/J/K/L adjust Bottom-Right (right, bottom) by 1px
            0x0D => self.cal.right += 1, // 'J' -> move right edge inward
            0x0F => self.cal.right -= 1, // 'L' -> move right edge outward
            0x0C => self.cal.bottom += 1, // 'I' -> move bottom edge inward
            0x0E => self.cal.bottom -= 1, // 'K' -> move bottom edge outward
            else => {},
        }

        // Mouse movement & drag
        if (ev.mouse_dx != 0 or ev.mouse_dy != 0) {
            self.eraseCursor();
            self.cursor_x = std.math.clamp(self.cursor_x + @as(i32, ev.mouse_dx) * 2, 0, w - 1);
            self.cursor_y = std.math.clamp(self.cursor_y + @as(i32, ev.mouse_dy) * 2, 0, h - 1);
            moved = true;
        }

        const l_down = (ev.mouse_buttons & 1) != 0;
        const r_down = (ev.mouse_buttons & 2) != 0;

        if (ev.mouse_click_left) {
            // Smart edge pick if clicked within 120px of any active border, else top-left drag
            const x0 = self.cal.left;
            const x1 = w - 1 - self.cal.right;
            const y0 = self.cal.top;
            const y1 = h - 1 - self.cal.bottom;
            const d_l = @abs(self.cursor_x - x0);
            const d_r = @abs(self.cursor_x - x1);
            const d_t = @abs(self.cursor_y - y0);
            const d_b = @abs(self.cursor_y - y1);
            const min_d = @min(@min(d_l, d_r), @min(d_t, d_b));
            if (min_d < 120) {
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
                self.drag = .top_left;
            }
        } else if (ev.mouse_click_right) {
            self.drag = .bottom_right;
        } else if (!l_down and !r_down) {
            self.drag = .none;
        }

        if (self.drag != .none and (ev.mouse_dx != 0 or ev.mouse_dy != 0)) {
            switch (self.drag) {
                .left_edge => self.cal.left += ev.mouse_dx,
                .right_edge => self.cal.right -= ev.mouse_dx,
                .top_edge => self.cal.top += ev.mouse_dy,
                .bottom_edge => self.cal.bottom -= ev.mouse_dy,
                .top_left => {
                    self.cal.left += ev.mouse_dx;
                    self.cal.top += ev.mouse_dy;
                },
                .bottom_right => {
                    self.cal.right -= ev.mouse_dx;
                    self.cal.bottom -= ev.mouse_dy;
                },
                .none => {},
            }
        }

        self.cal.clamp();
        if (self.cal.left != old_cal.left or self.cal.right != old_cal.right or
            self.cal.top != old_cal.top or self.cal.bottom != old_cal.bottom)
        {
            self.dirty = true;
        } else if (moved) {
            self.drawCursor();
        }
        return false;
    }
};
