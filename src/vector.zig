//! REMOX Bare-Metal Anti-Aliased Vector Graphics, SVG Path Parser & Scalable Minimal Sans-Serif Font.
//! Zero bitmaps, zero intentional pixelation, zero serifs ("no Sheriffs!").
//! Renders razor-sharp SDF anti-aliased strokes & quadratic Bezier curves at ANY scale (native 1080p+).

const std = @import("std");

inline fn blendPx(dst: u32, fg: u32, alpha_u8: u32) u32 {
    if (alpha_u8 == 0) return dst;
    if (alpha_u8 >= 255) return fg;
    const inv: u32 = 255 - alpha_u8;
    const dr: u32 = (dst >> 16) & 0xFF;
    const dg: u32 = (dst >> 8) & 0xFF;
    const db: u32 = dst & 0xFF;
    const fr: u32 = (fg >> 16) & 0xFF;
    const fg_c: u32 = (fg >> 8) & 0xFF;
    const fb: u32 = fg & 0xFF;
    const r: u32 = (fr * alpha_u8 + dr * inv + 127) / 255;
    const g: u32 = (fg_c * alpha_u8 + dg * inv + 127) / 255;
    const b: u32 = (fb * alpha_u8 + db * inv + 127) / 255;
    return 0xFF00_0000 | (r << 16) | (g << 8) | b;
}

/// Anti-aliased capsule stroke segment (x0,y0) -> (x1,y1) with floating-point stroke thickness.
/// Uses exact Euclidean distance-to-segment with smooth rounded joins (zero cracks, zero jaggies!).
pub fn drawStrokeAA(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    thickness: f32,
    col: u32,
) void {
    const r = thickness * 0.5;
    const pad = r + 1.0;

    const min_xf = @min(x0, x1) - pad;
    const max_xf = @max(x0, x1) + pad;
    const min_yf = @min(y0, y1) - pad;
    const max_yf = @max(y0, y1) + pad;

    const w_i: i32 = @intCast(fb_w);
    const h_i: i32 = @intCast(fb_h);
    const ix0: i32 = @max(@as(i32, @intFromFloat(@floor(min_xf))), 0);
    const ix1: i32 = @min(@as(i32, @intFromFloat(@ceil(max_xf))), w_i - 1);
    const iy0: i32 = @max(@as(i32, @intFromFloat(@floor(min_yf))), 0);
    const iy1: i32 = @min(@as(i32, @intFromFloat(@ceil(max_yf))), h_i - 1);
    if (ix0 > ix1 or iy0 > iy1) return;

    const dx = x1 - x0;
    const dy = y1 - y0;
    const len_sq = dx * dx + dy * dy;
    const inv_len_sq: f32 = if (len_sq > 1e-6) (1.0 / len_sq) else 0.0;
    const outer = r + 0.55;
    const outer_sq = outer * outer;
    const inner = @max(r - 0.55, 0.0);
    const inner_sq = inner * inner;

    var py: i32 = iy0;
    while (py <= iy1) : (py += 1) {
        const fy = @as(f32, @floatFromInt(py)) + 0.5;
        const row = buf + @as(usize, @intCast(py)) * pitch;
        const py_y0 = fy - y0;
        var px: i32 = ix0;
        while (px <= ix1) : (px += 1) {
            const fx = @as(f32, @floatFromInt(px)) + 0.5;
            const px_x0 = fx - x0;
            var t: f32 = if (len_sq > 1e-6) ((px_x0 * dx + py_y0 * dy) * inv_len_sq) else 0.0;
            if (t < 0.0) t = 0.0 else if (t > 1.0) t = 1.0;
            const cx = px_x0 - t * dx;
            const cy = py_y0 - t * dy;
            const d2 = cx * cx + cy * cy;
            if (d2 >= outer_sq) continue;
            if (d2 <= inner_sq and inner > 0.0) {
                row[@intCast(px)] = col;
            } else {
                const dist = @sqrt(d2);
                const cov = std.math.clamp(outer - dist, 0.0, 1.0);
                const a: u32 = @intFromFloat(cov * 255.0 + 0.5);
                if (a > 0) {
                    row[@intCast(px)] = blendPx(row[@intCast(px)], col, a);
                }
            }
        }
    }
}

/// Anti-aliased Quadratic Bezier curve (p0 -> ctrl -> p2) via smooth adaptive chord subdivision.
pub fn drawQuadBezierAA(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    x0: f32,
    y0: f32,
    cx: f32,
    cy: f32,
    x2: f32,
    y2: f32,
    thickness: f32,
    col: u32,
) void {
    // Estimate arc length to pick crisp subpixel-smooth step count (4..12)
    const d1 = @abs(cx - x0) + @abs(cy - y0);
    const d2 = @abs(x2 - cx) + @abs(y2 - cy);
    const steps: usize = std.math.clamp(@as(usize, @intFromFloat((d1 + d2) * 0.35)) + 3, 4, 12);
    const inv_s: f32 = 1.0 / @as(f32, @floatFromInt(steps));
    var px = x0;
    var py = y0;
    var i: usize = 1;
    while (i <= steps) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) * inv_s;
        const omt = 1.0 - t;
        const nx = omt * omt * x0 + 2.0 * omt * t * cx + t * t * x2;
        const ny = omt * omt * y0 + 2.0 * omt * t * cy + t * t * y2;
        drawStrokeAA(buf, pitch, fb_w, fb_h, px, py, nx, ny, thickness, col);
        px = nx;
        py = ny;
    }
}

/// Anti-aliased vector circle outline.
pub fn drawCircleAA(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    cx: f32,
    cy: f32,
    radius: f32,
    thickness: f32,
    col: u32,
) void {
    const half = thickness * 0.5;
    const outer = radius + half + 0.6;
    const inner = @max(radius - half - 0.6, 0.0);
    const w_i: i32 = @intCast(fb_w);
    const h_i: i32 = @intCast(fb_h);
    const ix0: i32 = @max(@as(i32, @intFromFloat(@floor(cx - outer))), 0);
    const ix1: i32 = @min(@as(i32, @intFromFloat(@ceil(cx + outer))), w_i - 1);
    const iy0: i32 = @max(@as(i32, @intFromFloat(@floor(cy - outer))), 0);
    const iy1: i32 = @min(@as(i32, @intFromFloat(@ceil(cy + outer))), h_i - 1);
    if (ix0 > ix1 or iy0 > iy1) return;

    const outer_sq = outer * outer;
    const inner_sq = inner * inner;
    var py: i32 = iy0;
    while (py <= iy1) : (py += 1) {
        const dy = (@as(f32, @floatFromInt(py)) + 0.5) - cy;
        const dy2 = dy * dy;
        const row = buf + @as(usize, @intCast(py)) * pitch;
        var px: i32 = ix0;
        while (px <= ix1) : (px += 1) {
            const dx = (@as(f32, @floatFromInt(px)) + 0.5) - cx;
            const d2 = dx * dx + dy2;
            if (d2 > outer_sq or d2 < inner_sq) continue;
            const dist = @abs(@sqrt(d2) - radius);
            const cov = std.math.clamp(half + 0.55 - dist, 0.0, 1.0);
            const a: u32 = @intFromFloat(cov * 255.0 + 0.5);
            if (a > 0) row[@intCast(px)] = blendPx(row[@intCast(px)], col, a);
        }
    }
}

/// Anti-aliased filled vector disc.
pub fn fillCircleAA(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    cx: f32,
    cy: f32,
    radius: f32,
    col: u32,
) void {
    const outer = radius + 0.6;
    const w_i: i32 = @intCast(fb_w);
    const h_i: i32 = @intCast(fb_h);
    const ix0: i32 = @max(@as(i32, @intFromFloat(@floor(cx - outer))), 0);
    const ix1: i32 = @min(@as(i32, @intFromFloat(@ceil(cx + outer))), w_i - 1);
    const iy0: i32 = @max(@as(i32, @intFromFloat(@floor(cy - outer))), 0);
    const iy1: i32 = @min(@as(i32, @intFromFloat(@ceil(cy + outer))), h_i - 1);
    if (ix0 > ix1 or iy0 > iy1) return;

    const outer_sq = outer * outer;
    var py: i32 = iy0;
    while (py <= iy1) : (py += 1) {
        const dy = (@as(f32, @floatFromInt(py)) + 0.5) - cy;
        const dy2 = dy * dy;
        const row = buf + @as(usize, @intCast(py)) * pitch;
        var px: i32 = ix0;
        while (px <= ix1) : (px += 1) {
            const dx = (@as(f32, @floatFromInt(px)) + 0.5) - cx;
            const d2 = dx * dx + dy2;
            if (d2 > outer_sq) continue;
            const cov = std.math.clamp(radius + 0.55 - @sqrt(d2), 0.0, 1.0);
            const a: u32 = @intFromFloat(cov * 255.0 + 0.5);
            if (a > 0) row[@intCast(px)] = blendPx(row[@intCast(px)], col, a);
        }
    }
}

// ============================================================================
// Lightweight Bare-Metal SVG `d="..."` Path Engine (M, L, H, V, Q, Z)
// ============================================================================

fn skipSep(s: []const u8, pos: *usize) void {
    while (pos.* < s.len) {
        const c = s[pos.*];
        if (c == ' ' or c == ',' or c == '\t' or c == '\n' or c == '\r') {
            pos.* += 1;
        } else break;
    }
}

fn parseFloat(s: []const u8, pos: *usize) ?f32 {
    skipSep(s, pos);
    if (pos.* >= s.len) return null;
    var sign: f32 = 1.0;
    if (s[pos.*] == '-') {
        sign = -1.0;
        pos.* += 1;
    } else if (s[pos.*] == '+') {
        pos.* += 1;
    }
    var val: f32 = 0.0;
    var any = false;
    while (pos.* < s.len and s[pos.*] >= '0' and s[pos.*] <= '9') {
        val = val * 10.0 + @as(f32, @floatFromInt(s[pos.*] - '0'));
        pos.* += 1;
        any = true;
    }
    if (pos.* < s.len and s[pos.*] == '.') {
        pos.* += 1;
        var frac: f32 = 0.1;
        while (pos.* < s.len and s[pos.*] >= '0' and s[pos.*] <= '9') {
            val += @as(f32, @floatFromInt(s[pos.*] - '0')) * frac;
            frac *= 0.1;
            pos.* += 1;
            any = true;
        }
    }
    return if (any) (sign * val) else null;
}

/// Render an SVG path string (`M`, `L`, `H`, `V`, `Q`, `Z` + relative lowercase `m/l/h/v/q/z`)
/// scaled cleanly onto any 32-bit surface with anti-aliased strokes!
pub fn drawSvgPath(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    ox: f32,
    oy: f32,
    scale: f32,
    thickness: f32,
    col: u32,
    d: []const u8,
) void {
    var pos: usize = 0;
    var cmd: u8 = 0;
    var cx: f32 = 0;
    var cy: f32 = 0;
    var sx: f32 = 0;
    var sy: f32 = 0;

    while (pos < d.len) {
        skipSep(d, &pos);
        if (pos >= d.len) break;
        const c = d[pos];
        if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z')) {
            cmd = c;
            pos += 1;
        }
        switch (cmd) {
            'M', 'm' => {
                const x = parseFloat(d, &pos) orelse break;
                const y = parseFloat(d, &pos) orelse break;
                if (cmd == 'm') {
                    cx += x;
                    cy += y;
                } else {
                    cx = x;
                    cy = y;
                }
                sx = cx;
                sy = cy;
                // Subsequent coordinate pairs after M/m are implicit L/l!
                cmd = if (cmd == 'm') 'l' else 'L';
            },
            'L', 'l' => {
                const x = parseFloat(d, &pos) orelse break;
                const y = parseFloat(d, &pos) orelse break;
                const nx = if (cmd == 'l') cx + x else x;
                const ny = if (cmd == 'l') cy + y else y;
                drawStrokeAA(buf, pitch, fb_w, fb_h, ox + cx * scale, oy + cy * scale, ox + nx * scale, oy + ny * scale, thickness, col);
                cx = nx;
                cy = ny;
            },
            'H', 'h' => {
                const x = parseFloat(d, &pos) orelse break;
                const nx = if (cmd == 'h') cx + x else x;
                drawStrokeAA(buf, pitch, fb_w, fb_h, ox + cx * scale, oy + cy * scale, ox + nx * scale, oy + cy * scale, thickness, col);
                cx = nx;
            },
            'V', 'v' => {
                const y = parseFloat(d, &pos) orelse break;
                const ny = if (cmd == 'v') cy + y else y;
                drawStrokeAA(buf, pitch, fb_w, fb_h, ox + cx * scale, oy + cy * scale, ox + cx * scale, oy + ny * scale, thickness, col);
                cy = ny;
            },
            'Q', 'q' => {
                const qx = parseFloat(d, &pos) orelse break;
                const qy = parseFloat(d, &pos) orelse break;
                const x = parseFloat(d, &pos) orelse break;
                const y = parseFloat(d, &pos) orelse break;
                const acx = if (cmd == 'q') cx + qx else qx;
                const acy = if (cmd == 'q') cy + qy else qy;
                const nx = if (cmd == 'q') cx + x else x;
                const ny = if (cmd == 'q') cy + y else y;
                drawQuadBezierAA(buf, pitch, fb_w, fb_h, ox + cx * scale, oy + cy * scale, ox + acx * scale, oy + acy * scale, ox + nx * scale, oy + ny * scale, thickness, col);
                cx = nx;
                cy = ny;
            },
            'Z', 'z' => {
                drawStrokeAA(buf, pitch, fb_w, fb_h, ox + cx * scale, oy + cy * scale, ox + sx * scale, oy + sy * scale, thickness, col);
                cx = sx;
                cy = sy;
            },
            else => {
                pos += 1;
            },
        }
    }
}

// ============================================================================
// REMOX Minimal Geometric Sans-Serif Vector Font (ASCII 32..126)
// Pure single-stroke SVG paths: y=0 (cap top), y=3.4 (x-height), y=10 (baseline), y=12.6 (descender).
// Zero serifs ("no Sheriffs!"), zero decorative gimmicks — scales cleanly to any Full HD / 4K size!
// ============================================================================

const VecGlyph = struct {
    w: f32, // Exact proportional visual width in 0..10 coordinate units
    d: []const u8, // Pure SVG path string
};

const GLYPHS = [95]VecGlyph{
    // 32 ' '
    .{ .w = 3.2, .d = "" },
    // 33 '!'
    .{ .w = 1.4, .d = "M0.7 0 V6.8 M0.7 9.5 V10" },
    // 34 '"'
    .{ .w = 3.4, .d = "M0.7 0 V2.8 M2.7 0 V2.8" },
    // 35 '#'
    .{ .w = 6.2, .d = "M2 0 L1.2 10 M5 0 L4.2 10 M0 3.3 H6.2 M0 6.7 H6.2" },
    // 36 '$'
    .{ .w = 5.8, .d = "M5.4 2.2 Q5.2 0.8 2.9 0.8 Q0.5 0.8 0.5 2.7 Q0.5 4.4 2.9 4.8 Q5.4 5.2 5.4 7.3 Q5.4 9.2 2.9 9.2 Q0.5 9.2 0.4 7.6 M2.9 0 V10.6" },
    // 37 '%'
    .{ .w = 7.4, .d = "M6.4 0.4 L1 9.6 M1.6 0.6 Q2.7 0.6 2.7 1.8 Q2.7 3 1.6 3 Q0.5 3 0.5 1.8 Q0.5 0.6 1.6 0.6 M5.8 7 Q6.9 7 6.9 8.2 Q6.9 9.4 5.8 9.4 Q4.7 9.4 4.7 8.2 Q4.7 7 5.8 7" },
    // 38 '&'
    .{ .w = 6.6, .d = "M6.2 9.6 L1.5 3.8 Q0.8 2.8 0.8 1.8 Q0.8 0.2 2.6 0.2 Q4.4 0.2 4.4 1.8 Q4.4 3 2.8 4.2 L1.4 5.2 Q0.4 6.1 0.4 7.5 Q0.4 9.8 2.8 9.8 Q4.6 9.8 6.2 6.8" },
    // 39 '\''
    .{ .w = 1.4, .d = "M0.7 0 V2.8" },
    // 40 '('
    .{ .w = 2.8, .d = "M2.5 0 Q0.3 5 2.5 10" },
    // 41 ')'
    .{ .w = 2.8, .d = "M0.3 0 Q2.5 5 0.3 10" },
    // 42 '*'
    .{ .w = 4.6, .d = "M2.3 1.2 V5.6 M0.4 2.3 L4.2 4.5 M4.2 2.3 L0.4 4.5" },
    // 43 '+'
    .{ .w = 5.4, .d = "M2.7 2.2 V7.8 M0 5 H5.4" },
    // 44 ','
    .{ .w = 1.8, .d = "M1.2 9.2 L0.4 11.6" },
    // 45 '-'
    .{ .w = 4.2, .d = "M0.2 5.2 H4" },
    // 46 '.'
    .{ .w = 1.4, .d = "M0.7 9.5 V10" },
    // 47 '/'
    .{ .w = 4.4, .d = "M4.1 0 L0.3 10" },
    // 48 '0'
    .{ .w = 5.8, .d = "M2.9 0 Q5.8 0 5.8 5 Q5.8 10 2.9 10 Q0 10 0 5 Q0 0 2.9 0" },
    // 49 '1'
    .{ .w = 3.8, .d = "M0.6 2.1 L2.6 0 V10" },
    // 50 '2'
    .{ .w = 5.6, .d = "M0.3 2.6 Q0.4 0 2.9 0 Q5.4 0 5.4 2.6 Q5.4 4.6 3.2 6.6 L0.2 10 H5.6" },
    // 51 '3'
    .{ .w = 5.6, .d = "M0.4 1.6 Q1.2 0 2.9 0 Q5.3 0 5.3 2.4 Q5.3 4.6 2.7 4.8 Q5.5 5 5.5 7.5 Q5.5 10 2.8 10 Q1.0 10 0.2 8.4" },
    // 52 '4'
    .{ .w = 5.8, .d = "M4.4 10 V0 L0.1 6.8 H5.8" },
    // 53 '5'
    .{ .w = 5.6, .d = "M5.2 0 H0.7 L0.4 4.5 Q1.4 3.7 2.9 3.7 Q5.5 3.7 5.5 6.8 Q5.5 10 2.8 10 Q1.0 10 0.2 8.5" },
    // 54 '6'
    .{ .w = 5.8, .d = "M5.2 1.3 Q4.4 0 2.9 0 Q0.2 0 0.2 5 Q0.2 10 3.0 10 Q5.6 10 5.6 7.0 Q5.6 4.1 2.9 4.1 Q0.6 4.1 0.2 6.0" },
    // 55 '7'
    .{ .w = 5.4, .d = "M0.1 0 H5.3 L1.8 10" },
    // 56 '8'
    .{ .w = 5.8, .d = "M2.9 4.7 Q0.5 4.7 0.5 2.4 Q0.5 0 2.9 0 Q5.3 0 5.3 2.4 Q5.3 4.7 2.9 4.7 Q5.6 4.7 5.6 7.4 Q5.6 10 2.9 10 Q0.2 10 0.2 7.4 Q0.2 4.7 2.9 4.7" },
    // 57 '9'
    .{ .w = 5.8, .d = "M0.6 8.7 Q1.4 10 2.9 10 Q5.6 10 5.6 5 Q5.6 0 2.8 0 Q0.2 0 0.2 3.0 Q0.2 5.9 2.9 5.9 Q5.2 5.9 5.6 4.0" },
    // 58 ':'
    .{ .w = 1.4, .d = "M0.7 3.4 V3.9 M0.7 9.5 V10" },
    // 59 ';'
    .{ .w = 1.8, .d = "M1.1 3.4 V3.9 M1.1 9.2 L0.3 11.6" },
    // 60 '<'
    .{ .w = 4.8, .d = "M4.6 1.8 L0.2 5 L4.6 8.2" },
    // 61 '='
    .{ .w = 5.2, .d = "M0.2 3.5 H5 M0.2 6.7 H5" },
    // 62 '>'
    .{ .w = 4.8, .d = "M0.2 1.8 L4.6 5 L0.2 8.2" },
    // 63 '?'
    .{ .w = 5.4, .d = "M0.4 2.4 Q0.5 0 2.8 0 Q5.2 0 5.2 2.4 Q5.2 4.4 2.7 5.2 V7.0 M2.7 9.5 V10" },
    // 64 '@'
    .{ .w = 8.0, .d = "M5.8 6.8 Q5.2 7.6 3.9 7.6 Q2.2 7.6 2.2 5.2 Q2.2 2.8 4.1 2.8 Q5.8 2.8 5.8 4.8 V6.6 Q5.8 7.8 6.8 7.6 Q7.8 7.3 7.8 5.0 Q7.8 0.4 4.0 0.4 Q0.2 0.4 0.2 5.1 Q0.2 9.8 4.2 9.8 Q5.8 9.8 7.0 9.0" },
    // 65 'A' (clean geometric minimal sans!)
    .{ .w = 6.4, .d = "M0.2 10 L3.2 0 L6.2 10 M1.3 6.6 H5.1" },
    // 66 'B'
    .{ .w = 6.0, .d = "M0.4 10 V0 H3.4 Q5.6 0 5.6 2.3 Q5.6 4.7 3.2 4.7 H0.4 M3.2 4.7 Q5.9 4.7 5.9 7.4 Q5.9 10 3.4 10 H0.4" },
    // 67 'C'
    .{ .w = 5.8, .d = "M5.6 2.2 Q4.8 0 3.0 0 Q0.2 0 0.2 5 Q0.2 10 3.0 10 Q4.8 10 5.6 7.8" },
    // 68 'D'
    .{ .w = 6.2, .d = "M0.4 10 V0 H2.8 Q6.0 0 6.0 5 Q6.0 10 2.8 10 Z" },
    // 69 'E'
    .{ .w = 5.2, .d = "M5.0 0 H0.4 V10 H5.2 M0.4 4.8 H4.2" },
    // 70 'F'
    .{ .w = 5.0, .d = "M4.9 0 H0.4 V10 M0.4 4.8 H4.0" },
    // 71 'G'
    .{ .w = 6.2, .d = "M5.8 2.2 Q5.0 0 3.1 0 Q0.2 0 0.2 5 Q0.2 10 3.2 10 Q5.8 10 5.9 7.2 V5.2 H3.4" },
    // 72 'H'
    .{ .w = 6.0, .d = "M0.4 0 V10 M5.6 0 V10 M0.4 4.8 H5.6" },
    // 73 'I'
    .{ .w = 1.4, .d = "M0.7 0 V10" },
    // 74 'J'
    .{ .w = 4.6, .d = "M4.2 0 V7.2 Q4.2 10 2.0 10 Q0.3 10 0.1 8.2" },
    // 75 'K'
    .{ .w = 5.8, .d = "M0.4 0 V10 M5.5 0 L0.5 5.4 M2.2 3.7 L5.7 10" },
    // 76 'L'
    .{ .w = 4.8, .d = "M0.4 0 V10 H4.8" },
    // 77 'M'
    .{ .w = 7.6, .d = "M0.4 10 V0 L3.8 6.8 L7.2 0 V10" },
    // 78 'N'
    .{ .w = 6.0, .d = "M0.4 10 V0 L5.6 10 V0" },
    // 79 'O'
    .{ .w = 6.4, .d = "M3.2 0 Q6.2 0 6.2 5 Q6.2 10 3.2 10 Q0.2 10 0.2 5 Q0.2 0 3.2 0" },
    // 80 'P'
    .{ .w = 5.8, .d = "M0.4 10 V0 H3.3 Q5.6 0 5.6 2.6 Q5.6 5.2 3.3 5.2 H0.4" },
    // 81 'Q'
    .{ .w = 6.6, .d = "M3.2 0 Q6.2 0 6.2 5 Q6.2 10 3.2 10 Q0.2 10 0.2 5 Q0.2 0 3.2 0 M4.0 7.4 L6.4 10.6" },
    // 82 'R'
    .{ .w = 5.8, .d = "M0.4 10 V0 H3.3 Q5.6 0 5.6 2.5 Q5.6 5.0 3.3 5.0 H0.4 M3.4 5.0 L5.7 10" },
    // 83 'S'
    .{ .w = 5.6, .d = "M5.3 1.9 Q4.6 0 2.8 0 Q0.4 0 0.4 2.4 Q0.4 4.3 2.9 4.8 Q5.5 5.4 5.5 7.5 Q5.5 10 2.8 10 Q0.8 10 0.2 8.2" },
    // 84 'T'
    .{ .w = 5.6, .d = "M0 0 H5.6 M2.8 0 V10" },
    // 85 'U'
    .{ .w = 6.0, .d = "M0.4 0 V6.6 Q0.4 10 3.0 10 Q5.6 10 5.6 6.6 V0" },
    // 86 'V'
    .{ .w = 6.0, .d = "M0.2 0 L3.0 10 L5.8 0" },
    // 87 'W'
    .{ .w = 8.4, .d = "M0.2 0 L2.1 10 L4.2 3.2 L6.3 10 L8.2 0" },
    // 88 'X'
    .{ .w = 5.8, .d = "M0.3 0 L5.5 10 M5.5 0 L0.3 10" },
    // 89 'Y'
    .{ .w = 5.8, .d = "M0.2 0 L2.9 5.0 L5.6 0 M2.9 5.0 V10" },
    // 90 'Z'
    .{ .w = 5.6, .d = "M0.2 0 H5.4 L0.2 10 H5.5" },
    // 91 '['
    .{ .w = 2.6, .d = "M2.4 0 H0.4 V10 H2.4" },
    // 92 '\\'
    .{ .w = 4.4, .d = "M0.3 0 L4.1 10" },
    // 93 ']'
    .{ .w = 2.6, .d = "M0.2 0 H2.2 V10 H0.2" },
    // 94 '^'
    .{ .w = 4.6, .d = "M0.3 3.8 L2.3 0.4 L4.3 3.8" },
    // 95 '_'
    .{ .w = 5.6, .d = "M0 10.6 H5.6" },
    // 96 '`'
    .{ .w = 2.4, .d = "M0.4 0.2 L2.0 2.2" },
    // 97 'a'
    .{ .w = 5.4, .d = "M0.8 4.2 Q1.5 3.1 3.0 3.1 Q5.0 3.1 5.0 5.4 V10 M5.0 6.2 H2.4 Q0.3 6.2 0.3 8.1 Q0.3 10 2.5 10 Q4.2 10 5.0 8.5" },
    // 98 'b'
    .{ .w = 5.6, .d = "M0.4 0 V10 M0.4 5.2 Q1.0 3.1 3.0 3.1 Q5.4 3.1 5.4 6.6 Q5.4 10 3.0 10 Q1.0 10 0.4 8.0" },
    // 99 'c'
    .{ .w = 5.0, .d = "M4.8 4.6 Q4.2 3.1 2.6 3.1 Q0.3 3.1 0.3 6.6 Q0.3 10 2.6 10 Q4.2 10 4.8 8.5" },
    // 100 'd'
    .{ .w = 5.6, .d = "M5.2 0 V10 M5.2 5.2 Q4.6 3.1 2.6 3.1 Q0.2 3.1 0.2 6.6 Q0.2 10 2.6 10 Q4.6 10 5.2 8.0" },
    // 101 'e'
    .{ .w = 5.4, .d = "M0.4 6.4 H5.2 Q5.2 3.1 2.8 3.1 Q0.3 3.1 0.3 6.6 Q0.3 10 2.9 10 Q4.4 10 5.0 8.8" },
    // 102 'f'
    .{ .w = 3.8, .d = "M3.6 0.2 Q1.5 0 1.5 2.0 V10 M0.1 3.4 H3.4" },
    // 103 'g'
    .{ .w = 5.6, .d = "M5.2 3.1 V10.4 Q5.2 12.6 2.6 12.6 Q1.0 12.6 0.4 11.4 M5.2 5.2 Q4.6 3.1 2.6 3.1 Q0.2 3.1 0.2 6.5 Q0.2 9.9 2.6 9.9 Q4.6 9.9 5.2 7.8" },
    // 104 'h'
    .{ .w = 5.4, .d = "M0.4 0 V10 M0.4 5.2 Q1.1 3.1 2.9 3.1 Q5.0 3.1 5.0 5.5 V10" },
    // 105 'i'
    .{ .w = 1.4, .d = "M0.7 0.5 V1.1 M0.7 3.3 V10" },
    // 106 'j'
    .{ .w = 2.4, .d = "M1.8 0.5 V1.1 M1.8 3.3 V10.6 Q1.8 12.6 0.2 12.4" },
    // 107 'k'
    .{ .w = 5.0, .d = "M0.4 0 V10 M4.7 3.2 L0.5 7.0 M1.9 5.7 L4.9 10" },
    // 108 'l'
    .{ .w = 1.4, .d = "M0.7 0 V10" },
    // 109 'm'
    .{ .w = 8.2, .d = "M0.4 3.1 V10 M0.4 5.0 Q1.0 3.1 2.3 3.1 Q4.1 3.1 4.1 5.2 V10 M4.1 5.0 Q4.8 3.1 6.1 3.1 Q7.8 3.1 7.8 5.2 V10" },
    // 110 'n'
    .{ .w = 5.4, .d = "M0.4 3.1 V10 M0.4 5.2 Q1.1 3.1 2.9 3.1 Q5.0 3.1 5.0 5.5 V10" },
    // 111 'o'
    .{ .w = 5.6, .d = "M2.8 3.1 Q5.4 3.1 5.4 6.6 Q5.4 10 2.8 10 Q0.2 10 0.2 6.6 Q0.2 3.1 2.8 3.1" },
    // 112 'p'
    .{ .w = 5.6, .d = "M0.4 3.1 V12.6 M0.4 5.2 Q1.0 3.1 3.0 3.1 Q5.4 3.1 5.4 6.6 Q5.4 10 3.0 10 Q1.0 10 0.4 8.0" },
    // 113 'q'
    .{ .w = 5.6, .d = "M5.2 3.1 V12.6 M5.2 5.2 Q4.6 3.1 2.6 3.1 Q0.2 3.1 0.2 6.6 Q0.2 10 2.6 10 Q4.6 10 5.2 8.0" },
    // 114 'r'
    .{ .w = 3.8, .d = "M0.4 3.1 V10 M0.4 5.4 Q1.1 3.1 3.4 3.2" },
    // 115 's'
    .{ .w = 4.8, .d = "M4.5 4.4 Q4.0 3.1 2.4 3.1 Q0.4 3.1 0.4 4.8 Q0.4 6.1 2.4 6.5 Q4.6 6.9 4.6 8.3 Q4.6 10 2.4 10 Q0.8 10 0.2 8.7" },
    // 116 't'
    .{ .w = 3.8, .d = "M1.6 0.8 V8.2 Q1.6 10 3.4 9.9 M0.1 3.3 H3.4" },
    // 117 'u'
    .{ .w = 5.4, .d = "M0.4 3.1 V7.6 Q0.4 10 2.5 10 Q4.4 10 5.0 8.0 M5.0 3.1 V10" },
    // 118 'v'
    .{ .w = 5.2, .d = "M0.2 3.1 L2.6 10 L5.0 3.1" },
    // 119 'w'
    .{ .w = 7.8, .d = "M0.2 3.1 L1.9 10 L3.9 4.5 L5.9 10 L7.6 3.1" },
    // 120 'x'
    .{ .w = 5.0, .d = "M0.3 3.1 L4.7 10 M4.7 3.1 L0.3 10" },
    // 121 'y'
    .{ .w = 5.2, .d = "M0.2 3.1 L2.6 9.8 M5.0 3.1 L1.6 12.6" },
    // 122 'z'
    .{ .w = 4.8, .d = "M0.2 3.1 H4.6 L0.2 10 H4.7" },
    // 123 '{'
    .{ .w = 3.2, .d = "M3.0 0 Q1.4 0 1.4 2.0 V3.8 Q1.4 5.0 0.2 5.0 Q1.4 5.0 1.4 6.2 V8.0 Q1.4 10 3.0 10" },
    // 124 '|'
    .{ .w = 1.4, .d = "M0.7 0 V10.6" },
    // 125 '}'
    .{ .w = 3.2, .d = "M0.2 0 Q1.8 0 1.8 2.0 V3.8 Q1.8 5.0 3.0 5.0 Q1.8 5.0 1.8 6.2 V8.0 Q1.8 10 0.2 10" },
    // 126 '~'
    .{ .w = 5.4, .d = "M0.2 5.6 Q1.5 3.6 2.7 5.2 Q3.9 6.8 5.2 4.8" },
};

const TRACKING: f32 = 1.75; // Proportional inter-character breathing space (in 0..10 units)
const MONO_CELL: f32 = 7.4; // Strict fixed-width cell for tabular monospace alignment

/// Exact pixel width of a proportional vector string at any height_px!
pub fn measureTextProp(text: []const u8, height_px: f32) i32 {
    if (text.len == 0 or height_px <= 0) return 0;
    const scale = height_px * 0.1;
    var total: f32 = 0;
    for (text, 0..) |raw_ch, i| {
        const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
        total += GLYPHS[ch - 32].w;
        if (i + 1 < text.len) total += TRACKING;
    }
    return @intFromFloat(@ceil(total * scale));
}

/// Exact pixel width of a fixed-width monospace vector string at any height_px!
pub fn measureTextMono(text: []const u8, height_px: f32) i32 {
    if (text.len == 0 or height_px <= 0) return 0;
    const scale = height_px * 0.1;
    return @intFromFloat(@ceil(@as(f32, @floatFromInt(text.len)) * MONO_CELL * scale));
}

// Only the disk desktop needs this workspace. Keep fractional advances
// and cache rasterized coverage at half-pixel horizontal positions. The
// underlying glyph paths, scaling and antialiasing are shared with TV Calib.
const GlyphCache = struct {
    const cols = 40;
    const rows = 56;
    const pad = 4;
    const slots = 896;
    const Key = struct { ch: u8, phase: u8, scale: f32, stroke: f32 };
    var keys: [slots]Key = @splat(.{ .ch = 0, .phase = 0, .scale = 0, .stroke = 0 });
    var masks: [slots][cols * rows]u8 = undefined;
    var scratch: [cols * rows]u32 = undefined;
    var replace: usize = 0;

    fn coverage(key: Key) *const [cols * rows]u8 {
        for (&keys, 0..) |*k, i| {
            if (k.ch == key.ch and k.phase == key.phase and k.scale == key.scale and k.stroke == key.stroke) return &masks[i];
            if (k.ch == 0) break;
        }
        const index = replace;
        replace = (replace + 1) % slots;
        @memset(&scratch, 0xff000000);
        drawSvgPath(&scratch, cols, cols, rows, if (key.phase == 0) pad else pad + 0.5, pad, key.scale, key.stroke, 0xffffffff, GLYPHS[key.ch - 32].d);
        for (&masks[index], &scratch) |*a, px| a.* = @truncate(px);
        keys[index] = key;
        return &masks[index];
    }

    fn draw(buf: [*]u32, pitch: usize, w: usize, h: usize, x: f32, y: f32, ch: u8, scale: f32, stroke: f32, color: u32) void {
        if (scale > 3.61 or stroke > 4) return drawSvgPath(buf, pitch, w, h, x, y, scale, stroke, color, GLYPHS[ch - 32].d);
        const half: i32 = @intFromFloat(@round(x * 2));
        const left = @divFloor(half, 2) - pad;
        const top = @as(i32, @intFromFloat(y)) - pad;
        const x0 = @max(0, left);
        const x1 = @min(@as(i32, @intCast(w)), left + cols);
        const y0 = @max(0, top);
        const y1 = @min(@as(i32, @intCast(h)), top + rows);
        if (x1 <= x0 or y1 <= y0) return;
        const mask = coverage(.{ .ch = ch, .phase = @intCast(@mod(half, 2)), .scale = scale, .stroke = stroke });
        for (@intCast(y0)..@intCast(y1)) |py| {
            const row = buf + py * pitch + @as(usize, @intCast(x0));
            const offset: usize = @intCast((@as(i32, @intCast(py)) - top) * cols + x0 - left);
            for (mask[offset..][0..@intCast(x1 - x0)], 0..) |alpha, px| {
                if (alpha != 0) row[px] = blendPx(row[px], color, alpha);
            }
        }
    }
};

/// Render crisp scalable proportional Sans-Serif vector typography at ANY pixel height!
pub fn drawTextProp(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    text: []const u8,
    col: u32,
    height_px: f32,
    stroke_px: f32,
) void {
    const scale = height_px * 0.1;
    var cx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const max_x: f32 = @floatFromInt(fb_w);
    for (text) |raw_ch| {
        const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
        const gl = GLYPHS[ch - 32];
        const gw = gl.w * scale;
        if (cx > max_x) break;
        if (gl.d.len > 0 and cx + gw >= 0) {
            if (@hasDecl(@import("root"), "disk_desktop")) GlyphCache.draw(buf, pitch, fb_w, fb_h, cx, fy, ch, scale, stroke_px, col) else drawSvgPath(buf, pitch, fb_w, fb_h, cx, fy, scale, stroke_px, col, gl.d);
        }
        cx += (gl.w + TRACKING) * scale;
    }
}

/// Render crisp scalable FIXED-WIDTH Sans-Serif vector typography strictly for tabular columns!
pub fn drawTextMono(
    buf: [*]u32,
    pitch: usize,
    fb_w: usize,
    fb_h: usize,
    x: i32,
    y: i32,
    text: []const u8,
    col: u32,
    height_px: f32,
    stroke_px: f32,
) void {
    const scale = height_px * 0.1;
    const cell_px = MONO_CELL * scale;
    var cx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const max_x: f32 = @floatFromInt(fb_w);
    for (text) |raw_ch| {
        const ch: u8 = if (raw_ch >= 32 and raw_ch <= 126) raw_ch else ' ';
        const gl = GLYPHS[ch - 32];
        if (cx > max_x) break;
        if (gl.d.len > 0 and cx + cell_px >= 0) {
            // Center glyph inside its fixed cell for balanced monospace rhythm
            const off_x = @max((MONO_CELL - 1.2 - gl.w) * 0.5, 0.0) * scale;
            if (@hasDecl(@import("root"), "disk_desktop")) GlyphCache.draw(buf, pitch, fb_w, fb_h, cx + off_x, fy, ch, scale, stroke_px, col) else drawSvgPath(buf, pitch, fb_w, fb_h, cx + off_x, fy, scale, stroke_px, col, gl.d);
        }
        cx += cell_px;
    }
}

test "cached glyphs preserve strokes and clip at all four sides" {
    var a: [64 * 64]u32 = undefined;
    var b: [64 * 64]u32 = undefined;
    for ([_]f32{ -6, 8.5, 59 }) |x| {
        for ([_]f32{ -12, 8, 57 }) |y| {
            @memset(&a, 0xff000000);
            @memset(&b, 0xff000000);
            GlyphCache.draw(&a, 64, 64, 64, x, y, 'g', 3.5, 3.0, 0xffffffff);
            drawSvgPath(&b, 64, 64, 64, x, y, 3.5, 3.0, 0xffffffff, GLYPHS['g' - 32].d);
            for (a, b) |ca, cb| try std.testing.expect(@abs(@as(i32, @intCast(ca & 255)) - @as(i32, @intCast(cb & 255))) <= 1);
        }
    }
}
