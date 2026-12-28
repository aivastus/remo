const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const log_mod = @import("log.zig");
const font = @import("font.zig");
const font_raw = @import("font_raw.zig");
const vector = @import("vector.zig");

// Clean 8x8 monochrome bitmap font for printable ASCII 32..126 (95 glyphs)
// Bit 7 is leftmost pixel, bit 0 is rightmost pixel.
const FONT8X8: [95][8]u8 = .{
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, // ' ' (32)
    .{ 0x18, 0x3C, 0x3C, 0x18, 0x18, 0x00, 0x18, 0x00 }, // '!'
    .{ 0x6C, 0x6C, 0x48, 0x00, 0x00, 0x00, 0x00, 0x00 }, // '"'
    .{ 0x6C, 0x6C, 0xFE, 0x6C, 0xFE, 0x6C, 0x6C, 0x00 }, // '#'
    .{ 0x18, 0x7E, 0xC0, 0x7C, 0x06, 0xFC, 0x18, 0x00 }, // '$'
    .{ 0x00, 0xC6, 0xCC, 0x18, 0x30, 0x66, 0xC6, 0x00 }, // '%'
    .{ 0x38, 0x6C, 0x38, 0x76, 0xDC, 0xCC, 0x76, 0x00 }, // '&'
    .{ 0x18, 0x18, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00 }, // '''
    .{ 0x0C, 0x18, 0x30, 0x30, 0x30, 0x18, 0x0C, 0x00 }, // '('
    .{ 0x30, 0x18, 0x0C, 0x0C, 0x0C, 0x18, 0x30, 0x00 }, // ')'
    .{ 0x00, 0x66, 0x3C, 0xFF, 0x3C, 0x66, 0x00, 0x00 }, // '*'
    .{ 0x00, 0x18, 0x18, 0x7E, 0x18, 0x18, 0x00, 0x00 }, // '+'
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x30 }, // ','
    .{ 0x00, 0x00, 0x00, 0x7E, 0x00, 0x00, 0x00, 0x00 }, // '-'
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00 }, // '.'
    .{ 0x06, 0x0C, 0x18, 0x30, 0x60, 0xC0, 0x80, 0x00 }, // '/'
    .{ 0x7C, 0xC6, 0xCE, 0xDE, 0xF6, 0xE6, 0x7C, 0x00 }, // '0'
    .{ 0x18, 0x38, 0x78, 0x18, 0x18, 0x18, 0x7E, 0x00 }, // '1'
    .{ 0x7C, 0xC6, 0x06, 0x1C, 0x30, 0x60, 0xFE, 0x00 }, // '2'
    .{ 0x7C, 0xC6, 0x06, 0x3C, 0x06, 0xC6, 0x7C, 0x00 }, // '3'
    .{ 0x0C, 0x1C, 0x3C, 0x6C, 0xFE, 0x0C, 0x0C, 0x00 }, // '4'
    .{ 0xFE, 0xC0, 0xFC, 0x06, 0x06, 0xC6, 0x7C, 0x00 }, // '5'
    .{ 0x38, 0x60, 0xC0, 0xFC, 0xC6, 0xC6, 0x7C, 0x00 }, // '6'
    .{ 0xFE, 0xC6, 0x0C, 0x18, 0x30, 0x30, 0x30, 0x00 }, // '7'
    .{ 0x7C, 0xC6, 0xC6, 0x7C, 0xC6, 0xC6, 0x7C, 0x00 }, // '8'
    .{ 0x7C, 0xC6, 0xC6, 0x7E, 0x06, 0x0C, 0x78, 0x00 }, // '9'
    .{ 0x00, 0x18, 0x18, 0x00, 0x00, 0x18, 0x18, 0x00 }, // ':'
    .{ 0x00, 0x18, 0x18, 0x00, 0x00, 0x18, 0x18, 0x30 }, // ';'
    .{ 0x0C, 0x18, 0x30, 0x60, 0x30, 0x18, 0x0C, 0x00 }, // '<'
    .{ 0x00, 0x00, 0x7E, 0x00, 0x7E, 0x00, 0x00, 0x00 }, // '='
    .{ 0x60, 0x30, 0x18, 0x0C, 0x18, 0x30, 0x60, 0x00 }, // '>'
    .{ 0x7C, 0xC6, 0x0C, 0x18, 0x18, 0x00, 0x18, 0x00 }, // '?'
    .{ 0x7C, 0xC6, 0xDE, 0xDE, 0xDE, 0xC0, 0x78, 0x00 }, // '@'
    .{ 0x38, 0x6C, 0xC6, 0xFE, 0xC6, 0xC6, 0xC6, 0x00 }, // 'A'
    .{ 0xFC, 0x66, 0x66, 0x7C, 0x66, 0x66, 0xFC, 0x00 }, // 'B'
    .{ 0x3C, 0x66, 0xC0, 0xC0, 0xC0, 0x66, 0x3C, 0x00 }, // 'C'
    .{ 0xF8, 0x6C, 0x66, 0x66, 0x66, 0x6C, 0xF8, 0x00 }, // 'D'
    .{ 0xFE, 0x62, 0x68, 0x78, 0x68, 0x62, 0xFE, 0x00 }, // 'E'
    .{ 0xFE, 0x62, 0x68, 0x78, 0x68, 0x60, 0xF0, 0x00 }, // 'F'
    .{ 0x3C, 0x66, 0xC0, 0xC0, 0xCE, 0x66, 0x3E, 0x00 }, // 'G'
    .{ 0xC6, 0xC6, 0xC6, 0xFE, 0xC6, 0xC6, 0xC6, 0x00 }, // 'H'
    .{ 0x3C, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00 }, // 'I'
    .{ 0x1E, 0x0C, 0x0C, 0x0C, 0xCC, 0xCC, 0x78, 0x00 }, // 'J'
    .{ 0xE6, 0x66, 0x6C, 0x78, 0x6C, 0x66, 0xE6, 0x00 }, // 'K'
    .{ 0xF0, 0x60, 0x60, 0x60, 0x62, 0x66, 0xFE, 0x00 }, // 'L'
    .{ 0xC6, 0xEE, 0xFE, 0xD6, 0xC6, 0xC6, 0xC6, 0x00 }, // 'M'
    .{ 0xC6, 0xE6, 0xF6, 0xDE, 0xCE, 0xC6, 0xC6, 0x00 }, // 'N'
    .{ 0x7C, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00 }, // 'O'
    .{ 0xFC, 0x66, 0x66, 0x7C, 0x60, 0x60, 0xF0, 0x00 }, // 'P'
    .{ 0x7C, 0xC6, 0xC6, 0xC6, 0xD6, 0xCC, 0x76, 0x00 }, // 'Q'
    .{ 0xFC, 0x66, 0x66, 0x7C, 0x6C, 0x66, 0xE6, 0x00 }, // 'R'
    .{ 0x7C, 0xC6, 0x60, 0x38, 0x0C, 0xC6, 0x7C, 0x00 }, // 'S'
    .{ 0x7E, 0x5A, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00 }, // 'T'
    .{ 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00 }, // 'U'
    .{ 0xC6, 0xC6, 0xC6, 0xC6, 0x6C, 0x38, 0x10, 0x00 }, // 'V'
    .{ 0xC6, 0xC6, 0xC6, 0xD6, 0xFE, 0xEE, 0xC6, 0x00 }, // 'W'
    .{ 0xC6, 0x6C, 0x38, 0x38, 0x6C, 0xC6, 0xC6, 0x00 }, // 'X'
    .{ 0x66, 0x66, 0x66, 0x3C, 0x18, 0x18, 0x3C, 0x00 }, // 'Y'
    .{ 0xFE, 0xC6, 0x8C, 0x18, 0x32, 0x66, 0xFE, 0x00 }, // 'Z'
    .{ 0x3C, 0x30, 0x30, 0x30, 0x30, 0x30, 0x3C, 0x00 }, // '['
    .{ 0xC0, 0x60, 0x30, 0x18, 0x0C, 0x06, 0x02, 0x00 }, // '\'
    .{ 0x3C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x3C, 0x00 }, // ']'
    .{ 0x10, 0x38, 0x6C, 0xC6, 0x00, 0x00, 0x00, 0x00 }, // '^'
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF }, // '_'
    .{ 0x30, 0x18, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00 }, // '`'
    .{ 0x00, 0x00, 0x78, 0x0C, 0x7C, 0xCC, 0x76, 0x00 }, // 'a'
    .{ 0xE0, 0x60, 0x7C, 0x66, 0x66, 0x66, 0xDC, 0x00 }, // 'b'
    .{ 0x00, 0x00, 0x7C, 0xC6, 0xC0, 0xC6, 0x7C, 0x00 }, // 'c'
    .{ 0x1C, 0x0C, 0x7C, 0xCC, 0xCC, 0xCC, 0x76, 0x00 }, // 'd'
    .{ 0x00, 0x00, 0x7C, 0xC6, 0xFE, 0xC0, 0x7C, 0x00 }, // 'e'
    .{ 0x38, 0x6C, 0x60, 0xF8, 0x60, 0x60, 0xF0, 0x00 }, // 'f'
    .{ 0x00, 0x00, 0x76, 0xCC, 0xCC, 0x7C, 0x0C, 0xF8 }, // 'g'
    .{ 0xE0, 0x60, 0x6C, 0x76, 0x66, 0x66, 0xE6, 0x00 }, // 'h'
    .{ 0x18, 0x00, 0x38, 0x18, 0x18, 0x18, 0x3C, 0x00 }, // 'i'
    .{ 0x0C, 0x00, 0x1C, 0x0C, 0x0C, 0xCC, 0xCC, 0x78 }, // 'j'
    .{ 0xE0, 0x60, 0x66, 0x6C, 0x78, 0x6C, 0xE6, 0x00 }, // 'k'
    .{ 0x38, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00 }, // 'l'
    .{ 0x00, 0x00, 0xCC, 0xFE, 0xD6, 0xC6, 0xC6, 0x00 }, // 'm'
    .{ 0x00, 0x00, 0xDC, 0x66, 0x66, 0x66, 0x66, 0x00 }, // 'n'
    .{ 0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0x7C, 0x00 }, // 'o'
    .{ 0x00, 0x00, 0xDC, 0x66, 0x66, 0x7C, 0x60, 0xF0 }, // 'p'
    .{ 0x00, 0x00, 0x76, 0xCC, 0xCC, 0x7C, 0x0C, 0x1E }, // 'q'
    .{ 0x00, 0x00, 0xDC, 0x76, 0x60, 0x60, 0xF0, 0x00 }, // 'r'
    .{ 0x00, 0x00, 0x7E, 0xC0, 0x7C, 0x06, 0xFC, 0x00 }, // 's'
    .{ 0x30, 0x30, 0xFC, 0x30, 0x30, 0x36, 0x1C, 0x00 }, // 't'
    .{ 0x00, 0x00, 0xCC, 0xCC, 0xCC, 0xCC, 0x76, 0x00 }, // 'u'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0xC6, 0x6C, 0x38, 0x00 }, // 'v'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0xD6, 0xFE, 0x6C, 0x00 }, // 'w'
    .{ 0x00, 0x00, 0xC6, 0x6C, 0x38, 0x6C, 0xC6, 0x00 }, // 'x'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0xC6, 0x7E, 0x0C, 0xF8 }, // 'y'
    .{ 0x00, 0x00, 0xFE, 0x8C, 0x18, 0x32, 0xFE, 0x00 }, // 'z'
    .{ 0x0E, 0x18, 0x18, 0x70, 0x18, 0x18, 0x0E, 0x00 }, // '{'
    .{ 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x00 }, // '|'
    .{ 0x70, 0x18, 0x18, 0x0E, 0x18, 0x18, 0x70, 0x00 }, // '}'
    .{ 0x76, 0xDC, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, // '~' (126)
};

pub fn fillRect(
    buf: [*]volatile u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    color: u32,
) void {
    const x_end = @min(x + w, fb_w);
    const y_end = @min(y + h, fb_h);
    var py = y;
    while (py < y_end) : (py += 1) {
        const row = buf + py * pitch_u32;
        var px = x;
        while (px < x_end) : (px += 1) {
            row[px] = color;
        }
    }
}

pub fn drawCharScaledXY(
    buf: [*]volatile u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: usize,
    y: usize,
    ch: u8,
    fg: u32,
    bg: ?u32,
    scale_x: usize,
    scale_y: usize,
) void {
    const idx: usize = if (ch >= 32 and ch <= 126) ch - 32 else '?' - 32;
    const glyph = FONT8X8[idx];
    var gy: usize = 0;
    while (gy < 8) : (gy += 1) {
        const bits = glyph[gy];
        var gx: usize = 0;
        while (gx < 8) : (gx += 1) {
            const on = (bits & (@as(u8, 0x80) >> @intCast(gx))) != 0;
            const col: ?u32 = if (on) fg else bg;
            if (col) |c| {
                const bx = x + gx * scale_x;
                const by = y + gy * scale_y;
                var sy: usize = 0;
                while (sy < scale_y) : (sy += 1) {
                    if (by + sy >= fb_h) break;
                    const row = buf + (by + sy) * pitch_u32;
                    var sx: usize = 0;
                    while (sx < scale_x) : (sx += 1) {
                        if (bx + sx >= fb_w) break;
                        row[bx + sx] = c;
                    }
                }
            }
        }
    }
}

pub fn drawStringXY(
    buf: [*]volatile u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: usize,
    y: usize,
    text: []const u8,
    fg: u32,
    bg: ?u32,
    scale_x: usize,
    scale_y: usize,
) void {
    var cx = x;
    for (text) |ch| {
        if (cx + 8 * scale_x > fb_w) break;
        drawCharScaledXY(buf, pitch_u32, fb_w, fb_h, cx, y, ch, fg, bg, scale_x, scale_y);
        cx += 8 * scale_x;
    }
}

pub fn drawString(
    buf: [*]volatile u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: usize,
    y: usize,
    text: []const u8,
    fg: u32,
    bg: ?u32,
    scale: usize,
) void {
    drawStringXY(buf, pitch_u32, fb_w, fb_h, x, y, text, fg, bg, scale, scale);
}

/// Measure pixel width of a string rendered in our Raw Minimal Proportional 5px-cap font!
pub fn measureStringProp(text: []const u8, scale: usize) i32 {
    if (text.len == 0 or scale == 0) return 0;
    var total: usize = 0;
    for (text, 0..) |raw_ch, idx| {
        const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
        const gl = font_raw.RAW_PROP[ch - 32];
        total += @as(usize, gl.w) * scale;
        if (idx + 1 < text.len) total += scale; // 1px proportional gap!
    }
    return @intCast(total);
}

/// Render our Raw Minimal Proportional 5px-cap font (zero design, pure 1px geometric strokes!).
pub fn drawStringProp(
    buf: [*]u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    text: []const u8,
    fg: u32,
    scale: usize,
) void {
    if (scale == 0) return;
    var cx: i32 = x;
    for (text) |raw_ch| {
        const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
        const gl = font_raw.RAW_PROP[ch - 32];
        const adv: i32 = @intCast((@as(usize, gl.w) + 1) * scale);
        if (cx + @as(i32, @intCast(@as(usize, gl.w) * scale)) > @as(i32, @intCast(fb_w))) break;
        if (cx >= 0) {
            var gy: usize = 0;
            while (gy < 6) : (gy += 1) {
                const bits = gl.rows[gy];
                if (bits == 0) continue;
                var sy: usize = 0;
                while (sy < scale) : (sy += 1) {
                    const py = y + @as(i32, @intCast(gy * scale + sy));
                    if (py < 0 or py >= @as(i32, @intCast(fb_h))) continue;
                    const row = buf + @as(usize, @intCast(py)) * pitch_u32;
                    var gx: usize = 0;
                    while (gx < gl.w) : (gx += 1) {
                        if ((bits & (@as(u8, 0x10) >> @intCast(gx))) != 0) {
                            const bx: usize = @intCast(cx + @as(i32, @intCast(gx * scale)));
                            var sx: usize = 0;
                            while (sx < scale) : (sx += 1) {
                                if (bx + sx < fb_w) row[bx + sx] = fg;
                            }
                        }
                    }
                }
            }
        }
        cx += adv;
    }
}

/// Render our Raw Minimal 5px-cap font on a strict fixed-width 6-unit monospace grid
/// (5px cell + 1px gap -> 12px/char at scale=2). Use strictly where tabular alignment is needed!
pub fn drawStringRawFixed(
    buf: [*]u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    text: []const u8,
    fg: u32,
    scale: usize,
) void {
    if (scale == 0) return;
    var cx: i32 = x;
    const step: i32 = @intCast(6 * scale);
    for (text) |raw_ch| {
        if (cx + @as(i32, @intCast(5 * scale)) > @as(i32, @intCast(fb_w))) break;
        const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
        const gl = font_raw.RAW_PROP[ch - 32];
        // Center narrow glyphs (1..3 px wide) inside the 5px fixed cell; left-align 4..5 px glyphs
        const x_off: i32 = if (gl.w <= 3) @intCast(((5 - @as(usize, gl.w)) / 2) * scale) else 0;
        if (cx + x_off >= 0) {
            var gy: usize = 0;
            while (gy < 6) : (gy += 1) {
                const bits = gl.rows[gy];
                if (bits == 0) continue;
                var sy: usize = 0;
                while (sy < scale) : (sy += 1) {
                    const py = y + @as(i32, @intCast(gy * scale + sy));
                    if (py < 0 or py >= @as(i32, @intCast(fb_h))) continue;
                    const row = buf + @as(usize, @intCast(py)) * pitch_u32;
                    var gx: usize = 0;
                    while (gx < gl.w) : (gx += 1) {
                        if ((bits & (@as(u8, 0x10) >> @intCast(gx))) != 0) {
                            const bx: usize = @intCast(cx + x_off + @as(i32, @intCast(gx * scale)));
                            var sx: usize = 0;
                            while (sx < scale) : (sx += 1) {
                                if (bx + sx < fb_w) row[bx + sx] = fg;
                            }
                        }
                    }
                }
            }
        }
        cx += step;
    }
}

/// Render crisp original REMOX Sans 8x14 geometric font directly to any 32-bit surface.
pub fn drawStringSans(
    buf: [*]u32,
    pitch_u32: usize,
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    text: []const u8,
    fg: u32,
    scale: usize,
) void {
    if (scale == 0) return;
    var cx: i32 = x;
    const step: i32 = @intCast(font.GLYPH_W * scale);
    for (text) |raw_ch| {
        if (cx + step > @as(i32, @intCast(fb_w))) break;
        if (cx >= 0) {
            const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
            const glyph = font.REMOX_SANS_8X14[ch - 32];
            var gy: usize = 0;
            while (gy < font.GLYPH_H) : (gy += 1) {
                const bits = glyph[gy];
                if (bits == 0) continue;
                var sy: usize = 0;
                while (sy < scale) : (sy += 1) {
                    const py = y + @as(i32, @intCast(gy * scale + sy));
                    if (py < 0 or py >= @as(i32, @intCast(fb_h))) continue;
                    const row = buf + @as(usize, @intCast(py)) * pitch_u32;
                    var gx: usize = 0;
                    while (gx < font.GLYPH_W) : (gx += 1) {
                        if ((bits & (@as(u8, 0x80) >> @intCast(gx))) != 0) {
                            const bx: usize = @intCast(cx + @as(i32, @intCast(gx * scale)));
                            var sx: usize = 0;
                            while (sx < scale) : (sx += 1) {
                                if (bx + sx < fb_w) row[bx + sx] = fg;
                            }
                        }
                    }
                }
            }
        }
        cx += step;
    }
}

pub const Console = struct {
    fb: mailbox.Framebuffer,
    buf: [*]volatile u32,
    pitch_u32: usize,
    cursor_y: usize = 12,
    margin_x: usize = 16,
    margin_r: usize = 16,
    margin_y: usize = 0,
    margin_b: usize = 0,
    bg_color: u32 = 0xFF00_0000,
    is_hd_vector: bool = false,

    pub fn initCalibrated(fb: mailbox.Framebuffer, ml: usize, mr: usize, mt: usize, mb: usize) Console {
        const buf = fb.backBuffer(0);
        const pitch_u32 = @as(usize, fb.pitch) / 4;
        const hd = (fb.width >= 1280);
        const scale: usize = if (fb.width >= 3840) 2 else 1;
        const f: f32 = @floatFromInt(scale);
        // Pure OLED black across entire framebuffer!
        fillRect(buf, pitch_u32, fb.width, fb.height, 0, 0, fb.width, fb.height, 0xFF00_0000);
        const vw = if (fb.width > ml + mr) fb.width - ml - mr else fb.width;
        const vh = if (fb.height > mt + mb) fb.height - mt - mb else fb.height;
        if (hd) {
            // Crisp 1px #777777 extreme-minimalist Full HD frame around calibrated safe area
            fillRect(buf, pitch_u32, fb.width, fb.height, ml, mt, vw, 1, 0xFF77_7777);
            fillRect(buf, pitch_u32, fb.width, fb.height, ml, mt + vh - 1, vw, 1, 0xFF77_7777);
            fillRect(buf, pitch_u32, fb.width, fb.height, ml, mt, 1, vh, 0xFF77_7777);
            fillRect(buf, pitch_u32, fb.width, fb.height, ml + vw - 1, mt, 1, vh, 0xFF77_7777);
            // Minimalist geometric SVG T-Rex dinosaur silhouette in bottom-right corner (never hides boot logs!)
            const ubuf: [*]u32 = @ptrFromInt(fb.arm_addr);
            const dx: f32 = @floatFromInt(ml + vw - 220 * scale);
            const dy: f32 = @floatFromInt(mt + vh - 210 * scale);
            // Sleek minimalist single-line geometric T-Rex (0..100 SVG coordinate space -> 170px tall!)
            const TREX_BODY =
                "M 8 68 L 28 58 L 42 42 L 48 16 L 64 10 L 90 10 L 94 20 L 72 24 L 86 28 L 84 36 " ++
                "L 64 36 L 60 48 L 70 50 L 68 56 L 56 54 L 54 68 L 62 90 L 72 90 L 54 92 L 46 72 " ++
                "L 38 72 L 34 90 L 44 90 L 26 92 L 30 68 L 8 68 Z";
            const TREX_EYE = "M 66 17 L 70 17 L 70 20 L 66 20 Z";
            vector.drawSvgPath(ubuf, pitch_u32, fb.width, fb.height, dx, dy, 1.75 * f, 2.2 * f, 0xFFE0_4828, TREX_BODY);
            vector.drawSvgPath(ubuf, pitch_u32, fb.width, fb.height, dx, dy, 1.75 * f, 1.8 * f, 0xFFEB_EBEB, TREX_EYE);
            vector.drawTextProp(ubuf, pitch_u32, fb.width, fb.height, @intFromFloat(dx + 18 * f), @intFromFloat(dy + 174 * f), "REMOX  //  T-REX", 0xFF66_6666, 13.0 * f, 1.2 * f);
        } else {
            fillRect(buf, pitch_u32, fb.width, fb.height, ml, mt, vw, vh, 0xFF0A_1224);
        }
        return .{
            .fb = fb,
            .buf = buf,
            .pitch_u32 = pitch_u32,
            .cursor_y = if (hd) mt + 78 * scale else mt + 10,
            .margin_x = if (hd) ml + 28 * scale else ml + 6,
            .margin_r = if (hd) mr + 28 * scale else mr + 6,
            .margin_y = mt,
            .margin_b = mb,
            .bg_color = if (hd) 0xFF00_0000 else 0xFF0A_1224,
            .is_hd_vector = hd,
        };
    }

    pub fn init(fb: mailbox.Framebuffer) Console {
        return initCalibrated(fb, 0, 0, 0, 0);
    }

    pub fn printLine(self: *Console, fg: u32, scale_x: usize, comptime fmt: []const u8, args: anytype) void {
        var line_buf: [180]u8 = undefined;
        const text = std.fmt.bufPrint(&line_buf, fmt, args) catch line_buf[0..];
        hw.uartPuts(text);
        hw.uartPuts("\n");
        log_mod.appendLine(text);

        const max_y = if (self.fb.height > self.margin_b) self.fb.height - self.margin_b else self.fb.height;
        const max_x = if (self.fb.width > self.margin_r) self.fb.width - self.margin_r else self.fb.width;
        if (!self.fb.ok) return;

        if (self.is_hd_vector) {
            const scale: usize = if (self.fb.width >= 3840) 2 else 1;
            const f: f32 = @floatFromInt(scale);
            if (self.cursor_y + 34 * scale <= max_y) {
                const ubuf: [*]u32 = @ptrFromInt(self.fb.arm_addr);
                // Tone bright cyan/green boot palette down to refined OLED ink/sage/vermilion
                const col: u32 = if (fg == 0xFFFF_FFFF) 0xFFEB_EBEB else fg;
                vector.drawTextMono(ubuf, self.pitch_u32, max_x, max_y, @intCast(self.margin_x), @intCast(self.cursor_y), text, col, 18.0 * f, 1.55 * f);
                self.cursor_y += 33 * scale;
            }
            return;
        }

        if (self.cursor_y + 10 <= max_y) {
            drawStringXY(
                self.buf,
                self.pitch_u32,
                max_x,
                max_y,
                self.margin_x,
                self.cursor_y,
                text,
                fg,
                self.bg_color,
                scale_x,
                1,
            );
            self.cursor_y += 10;
        }
    }

    pub fn drawHeaderBar(self: *Console, title: []const u8) void {
        if (!self.fb.ok) return;
        if (self.is_hd_vector) {
            const scale: usize = if (self.fb.width >= 3840) 2 else 1;
            const f: f32 = @floatFromInt(scale);
            const ml = if (self.margin_x >= 28 * scale) self.margin_x - 28 * scale else 0;
            const mr = if (self.margin_r >= 28 * scale) self.margin_r - 28 * scale else 0;
            const mt = self.margin_y;
            const vw = if (self.fb.width > ml + mr) self.fb.width - ml - mr else self.fb.width;
            const ubuf: [*]u32 = @ptrFromInt(self.fb.arm_addr);
            // Vermilion status pip + crisp 1080p SVG Vector title + hairline rule
            fillRect(self.buf, self.pitch_u32, self.fb.width, self.fb.height, ml + 28 * scale, mt + 25 * scale, 10 * scale, 10 * scale, 0xFFE0_4828);
            vector.drawTextProp(ubuf, self.pitch_u32, ml + vw - 24, self.fb.height, @intCast(ml + 50 * scale), @intCast(mt + 18 * scale), title, 0xFFEB_EBEB, 22.0 * f, 2.0 * f);
            fillRect(self.buf, self.pitch_u32, self.fb.width, self.fb.height, ml + 1, mt + 60 * scale, vw - 2, 1, 0xFF3A_3A3A);
            self.cursor_y = mt + 80 * scale;
            return;
        }
        const ml = if (self.margin_x >= 6) self.margin_x - 6 else 0;
        const mr = if (self.margin_r >= 6) self.margin_r - 6 else 0;
        const mt = self.margin_y;
        const vw = if (self.fb.width > ml + mr) self.fb.width - ml - mr else self.fb.width;
        fillRect(self.buf, self.pitch_u32, self.fb.width, self.fb.height, ml, mt, vw, 24, 0xFF14_3A7A);
        fillRect(self.buf, self.pitch_u32, self.fb.width, self.fb.height, ml, mt + 24, vw, 1, 0xFF40_C8FF);
        drawStringXY(self.buf, self.pitch_u32, ml + vw, self.fb.height, self.margin_x, mt + 4, title, 0xFFFF_F080, null, 2, 2);
        self.cursor_y = mt + 30;
    }

    pub fn drawStatusFooter(self: *Console, y: usize, text: []const u8, progress_pct: u32) void {
        if (!self.fb.ok) return;
        const w = self.fb.width;
        fillRect(self.buf, self.pitch_u32, w, self.fb.height, 14, y, w - 28, 22, 0xFF0A_1224);
        drawStringXY(self.buf, self.pitch_u32, w, self.fb.height, 16, y + 1, text, 0xFF80_FF90, 0xFF0A_1224, 1, 1);
        // Progress bar
        const bar_x: usize = 16;
        const bar_y: usize = y + 12;
        const bar_w: usize = w - 32;
        const bar_h: usize = 6;
        fillRect(self.buf, self.pitch_u32, w, self.fb.height, bar_x, bar_y, bar_w, bar_h, 0xFF1E_2C48);
        const fill_w = (bar_w * @min(progress_pct, 100)) / 100;
        if (fill_w > 0) {
            fillRect(self.buf, self.pitch_u32, w, self.fb.height, bar_x, bar_y, fill_w, bar_h, 0xFF40_C8FF);
        }
    }
};
