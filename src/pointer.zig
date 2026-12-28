//! Single-plane UHD cursor. The HID worker owns motion. Desktop copies
//! bounded strips under the same gate, including the cursor pixels when
//! they intersect. Rendering the windows never takes this gate.
const std = @import("std");
const uhd = @import("uhd.zig");
const hw = @import("hw.zig");

const w = 64;
const h = 80;
const pad = 6;
const Sprite = [w * h]u32;
var bg: Sprite align(64) = undefined;
var black: Sprite align(64) = undefined;
var white: Sprite align(64) = undefined;
var composed: Sprite align(64) = undefined;
var gate: u32 align(64) = 0;
var enabled: u32 = 0;
var target: u32 = 0;
var shown: u32 = 0;
var limits: [4]i32 = undefined;
var visible = false;
var fine_drag = false;
const Box = @import("outline.zig").Box;
var footprint: ?Box = null;
pub var moves: u32 = 0;

fn acquire() bool {
    return @cmpxchgStrong(u32, &gate, 0, 1, .acquire, .monotonic) == null;
}
fn lock() void {
    while (!acquire()) hw.delayUs(2);
}
fn release() void {
    @atomicStore(u32, &gate, 0, .release);
}
fn pack(x: i32, y: i32) u32 {
    return @as(u32, @intCast(x)) | (@as(u32, @intCast(y)) << 16);
}
const Rect = struct {
    x: usize,
    y: usize,
    rows: usize,
    fn at(pos: u32) Rect {
        const x = @min((pos & 65535) -| pad, uhd.width - w);
        const y = @min((pos >> 16) -| pad, uhd.height - 1);
        return .{ .x = x, .y = y, .rows = @min(uhd.height - y, h) };
    }
    fn offset(r: Rect, row: usize) usize {
        return (r.y + row) * uhd.width + r.x;
    }
};

pub fn start(x: i32, y: i32, bounds: [4]i32, calibration: bool, comptime draw: anytype) void {
    lock();
    defer release();
    footprint = null;
    limits = bounds;
    fine_drag = calibration;
    @memset(&black, 0xff000000);
    @memset(&white, 0xffffffff);
    draw(&black, w, w, h, pad, pad);
    draw(&white, w, w, h, pad, pad);
    visible = false;
    @atomicStore(u32, &target, pack(x, y), .release);
    @atomicStore(u32, &enabled, 1, .release);
}
pub fn stop() void {
    lock();
    defer release();
    @atomicStore(u32, &enabled, 0, .release);
    visible = false;
}

pub fn move(dx: i8, dy: i8, buttons: u8) void {
    if ((dx == 0 and dy == 0) or @atomicLoad(u32, &enabled, .acquire) == 0) return;
    lock();
    defer release();
    if (@atomicLoad(u32, &enabled, .acquire) == 0) return;
    const pos = @atomicLoad(u32, &target, .acquire);
    const speed: i32 = if (fine_drag and (buttons & 1 != 0)) 1 else 4;
    const x = std.math.clamp(@as(i32, @intCast(pos & 65535)) + @as(i32, dx) * speed, limits[0], limits[1]);
    const y = std.math.clamp(@as(i32, @intCast(pos >> 16)) + @as(i32, dy) * speed, limits[2], limits[3]);
    @atomicStore(u32, &target, pack(x, y), .release);
}

// Anti-alias coverage is the difference of the sprite drawn over
// white and black. The cursor is monochrome, so one coverage suffices.
fn blend(i: usize, rect: Rect, pos: u32) u32 {
    const sx = (rect.x + i % w + pad) -% (pos & 65535);
    const sy = (rect.y + i / w + pad) -% (pos >> 16);
    if (sx >= w or sy >= h) return bg[i];
    const j = sy * w + sx;
    const ink = black[j];
    const a = (white[j] & 255) -| (ink & 255);
    if (a == 255) return bg[i];
    if (a == 0) return ink;
    const rb = (((bg[i] & 0xff00ff) * (a + 1)) >> 8) & 0xff00ff;
    const g = (((bg[i] & 0xff00) * (a + 1)) >> 8) & 0xff00;
    return ink +% rb +% g;
}

pub fn pump() void {
    if (@atomicLoad(u32, &enabled, .acquire) == 0 or !acquire()) return;
    defer release();
    if (@atomicLoad(u32, &enabled, .acquire) == 0) return;
    const next = @atomicLoad(u32, &target, .acquire);
    if (visible and next == shown) return;
    const fb: [*]u32 = @ptrFromInt(uhd.base);
    if (visible) {
        const old = Rect.at(shown);
        for (0..old.rows) |y| uhd.copy(fb[old.offset(y)..][0..w], bg[y * w ..][0..w]);
    }
    const rect = Rect.at(next);
    for (0..rect.rows) |y| uhd.copy(bg[y * w ..][0..w], fb[rect.offset(y)..][0..w]);
    for (0..rect.rows * w) |i| composed[i] = blend(i, rect, next);
    for (0..rect.rows) |y| uhd.copy(fb[rect.offset(y)..][0..w], composed[y * w ..][0..w]);
    hw.dsb();
    shown = next;
    visible = true;
    _ = @atomicRmw(u32, &moves, .Add, 1, .monotonic);
}

// Update the perimeter and recompose the cursor under one gate. The
// pointer worker never samples a half-erased background under its sprite.
pub fn outline(next: ?Box) void {
    lock();
    defer release();
    if (footprint == null and next == null) return;
    if (next != null and footprint != null and std.meta.eql(next.?, footprint.?)) return;
    const screen: *[uhd.width * uhd.height]u32 = @ptrFromInt(uhd.base);
    const canvas: *const [uhd.width * uhd.height]u32 = @ptrFromInt(uhd.canvas);
    const rect = Rect.at(shown);
    if (visible) for (0..rect.rows) |y| {
        uhd.copy(screen[rect.offset(y)..][0..w], bg[y * w ..][0..w]);
    };
    if (footprint) |old| old.paint(screen, canvas, uhd.width, true);
    if (next) |new| new.paint(screen, canvas, uhd.width, false);
    footprint = next;
    if (visible) {
        for (0..rect.rows) |y| uhd.copy(bg[y * w ..][0..w], screen[rect.offset(y)..][0..w]);
        for (0..rect.rows * w) |i| composed[i] = blend(i, rect, shown);
        for (0..rect.rows) |y| uhd.copy(screen[rect.offset(y)..][0..w], composed[y * w ..][0..w]);
    }
    hw.dsb();
}

pub fn present(dst: [*]u32, canvas: [*]u32) void {
    const rows = 8;
    var y: usize = 0;
    while (y < uhd.height) : (y += rows) {
        lock();
        const rect = Rect.at(shown);
        const first = @max(rect.y, y);
        const end = @min(rect.y + rect.rows, y + rows);
        const overlaps = visible and first < end;
        if (overlaps) {
            for (first..end) |line| {
                const offset = rect.offset(line - rect.y);
                const i = (line - rect.y) * w;
                @memcpy(bg[i..][0..w], canvas[offset..][0..w]);
                for (0..w) |x| canvas[offset + x] = blend(i + x, rect, shown);
            }
        }
        const offset = y * uhd.width;
        uhd.copy(dst[offset..][0 .. rows * uhd.width], canvas[offset..][0 .. rows * uhd.width]);
        if (overlaps) {
            for (first..end) |line| {
                const i = (line - rect.y) * w;
                @memcpy(canvas[rect.offset(line - rect.y)..][0..w], bg[i..][0..w]);
            }
        }
        release();
    }
}

test "cursor patches stay inside the scanout at the four edges" {
    for ([_]i32{ 0, 3839 }) |x| for ([_]i32{ 0, 2159 }) |y| {
        const r = Rect.at(pack(x, y));
        try std.testing.expect(r.offset(r.rows - 1) + w <= uhd.width * uhd.height);
    };
}
