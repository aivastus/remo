//! REMOX-JS Runtime: Bare-Metal Fabrice Bellard QuickJS (ES2023) on ARMv7 Cortex-A7!
//! Provides console.log(), remox.* (POSIX/SMP), and gfx.* (direct TV framebuffer graphics!)
//! with zero Linux and zero glibc. Gracefully stubs out on Pi 1 (ARMv6).

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const console_mod = @import("console.zig");
const desktop_mod = @import("desktop.zig");
const sched = @import("sched.zig");
const smp = @import("smp.zig");
const remoxfs = @import("remoxfs.zig");
const log_mod = @import("log.zig");

// Force inclusion of freestanding C libc symbols on ARMv7
comptime {
    if (hw.IS_ARMV7) {
        _ = @import("js_libc.zig");
    }
}

extern fn remox_qjs_init() callconv(.c) c_int;
extern fn remox_qjs_eval(code: [*]const u8, code_len: u32, out_buf: [*]u8, out_cap: u32) callconv(.c) c_int;

// Live stdout capture buffer during a JS eval call (returned straight to `./tools/remo.py js`)
var cap_buf: [1024]u8 = undefined;
var cap_len: usize = 0;

// Direct Triple-Buffered + Hardware VSync shadow canvas for 100% tear-free `gfx.*`!
var gfx_fb_base: usize = 0;
var gfx_fb_addr: usize = 0;
var gfx_fb_w: u32 = 960;
var gfx_fb_h: u32 = 540;
var gfx_fb_pitch: u32 = 960 * 4;
var gfx_num_pages: u32 = 1;
var gfx_page: u32 = 0;
var gfx_use_shadow: bool = false;

pub fn bindFramebuffer(base_addr: usize, cur_addr: usize, w: u32, h: u32, virt_h: u32, pitch: u32) void {
    gfx_fb_base = if (base_addr != 0) base_addr else cur_addr;
    gfx_fb_addr = cur_addr;
    gfx_fb_w = w;
    gfx_fb_h = h;
    gfx_fb_pitch = pitch;
    gfx_num_pages = if (gfx_fb_base != 0 and h > 0) @min(@max(virt_h / h, 1), 3) else 1;
    const page_stride: usize = @as(usize, h) * @as(usize, pitch);
    gfx_page = if (gfx_num_pages > 1 and page_stride > 0 and cur_addr >= gfx_fb_base)
        @intCast(@min((cur_addr - gfx_fb_base) / page_stride, gfx_num_pages - 1))
    else
        0;
    gfx_use_shadow = (w == desktop_mod.DESK_W and h == desktop_mod.DESK_H);
}

inline fn drawDst() struct { ptr: [*]volatile u32, pitch_u32: usize } {
    if (gfx_use_shadow) {
        return .{ .ptr = @ptrCast(desktop_mod.canvasPtr()), .pitch_u32 = desktop_mod.DESK_W };
    }
    return .{ .ptr = @ptrFromInt(gfx_fb_addr), .pitch_u32 = @as(usize, gfx_fb_pitch) / 4 };
}

export fn remox_js_log_out(ptr: [*]const u8, len: u32) callconv(.c) void {
    const sl = ptr[0..len];
    hw.uartPuts(sl);
    log_mod.append(sl);
    const space = cap_buf.len - cap_len;
    const n = @min(sl.len, space);
    if (n > 0) {
        @memcpy(cap_buf[cap_len .. cap_len + n], sl[0..n]);
        cap_len += n;
    }
}

export fn remox_js_getpid() callconv(.c) u32 {
    return sched.posixGetPid();
}

export fn remox_js_getcpu() callconv(.c) u32 {
    return smp.coreId();
}

export fn remox_js_now_ms() callconv(.c) u32 {
    return @truncate(hw.nowUs() / 1000);
}

export fn remox_js_sleep_ms(ms: u32) callconv(.c) void {
    const clamped = @min(ms, 5000);
    hw.delayMs(clamped);
}

export fn remox_js_gfx_width() callconv(.c) u32 {
    return gfx_fb_w;
}

export fn remox_js_gfx_height() callconv(.c) u32 {
    return gfx_fb_h;
}

export fn remox_js_fs_ls(buf: [*]u8, cap: u32) callconv(.c) i32 {
    const sl = remoxfs.formatLs(buf[0..cap]);
    return @intCast(sl.len);
}

export fn remox_js_fs_read(name: [*]const u8, name_len: u32, buf: [*]u8, cap: u32) callconv(.c) i32 {
    const n = remoxfs.readFile(name[0..name_len], buf[0..cap]) orelse return -1;
    return @intCast(n);
}

export fn remox_js_fs_write(name: [*]const u8, name_len: u32, data: [*]const u8, data_len: u32) callconv(.c) i32 {
    const ok = remoxfs.writeFile(name[0..name_len], data[0..data_len], .text, "quickjs");
    return if (ok) 1 else 0;
}

export fn remox_js_fs_rm(name: [*]const u8, name_len: u32) callconv(.c) i32 {
    return if (remoxfs.deleteFile(name[0..name_len])) 1 else 0;
}

export fn remox_js_gfx_clear(rgb: u32) callconv(.c) void {
    if (gfx_fb_base == 0) return;
    const d = drawDst();
    console_mod.fillRect(d.ptr, d.pitch_u32, gfx_fb_w, gfx_fb_h, 0, 0, gfx_fb_w, gfx_fb_h, 0xFF00_0000 | (rgb & 0x00FF_FFFF));
}

export fn remox_js_gfx_rect(x: i32, y: i32, w: i32, h: i32, rgb: u32) callconv(.c) void {
    if (gfx_fb_base == 0 or w <= 0 or h <= 0) return;
    const x0: usize = @intCast(@max(x, 0));
    const y0: usize = @intCast(@max(y, 0));
    const d = drawDst();
    console_mod.fillRect(d.ptr, d.pitch_u32, gfx_fb_w, gfx_fb_h, x0, y0, @intCast(w), @intCast(h), 0xFF00_0000 | (rgb & 0x00FF_FFFF));
}

export fn remox_js_gfx_text(x: i32, y: i32, ptr: [*]const u8, len: u32, rgb: u32) callconv(.c) void {
    if (gfx_fb_base == 0) return;
    const x0: usize = @intCast(@max(x, 0));
    const y0: usize = @intCast(@max(y, 0));
    const d = drawDst();
    console_mod.drawStringXY(d.ptr, d.pitch_u32, gfx_fb_w, gfx_fb_h, x0, y0, ptr[0..len], 0xFF00_0000 | (rgb & 0x00FF_FFFF), null, 2, 2);
}

export fn remox_js_gfx_flip() callconv(.c) void {
    if (gfx_fb_base == 0) return;
    if (gfx_use_shadow) {
        // 1. Burst copy completed frame into next unused Triple-Buffer page (never touches active scanout!)
        const next_page: u32 = (gfx_page + 1) % gfx_num_pages;
        const page_addr = gfx_fb_base + @as(usize, next_page) * @as(usize, gfx_fb_h) * @as(usize, gfx_fb_pitch);
        const fb_dst: [*]u32 = @ptrFromInt(page_addr);
        const fb_p32: usize = @as(usize, gfx_fb_pitch) / 4;
        const src_buf = desktop_mod.canvasPtr();
        if (fb_p32 == desktop_mod.DESK_W) {
            @memcpy(fb_dst[0 .. desktop_mod.DESK_W * desktop_mod.DESK_H], src_buf[0 .. desktop_mod.DESK_W * desktop_mod.DESK_H]);
        } else {
            var ry: usize = 0;
            while (ry < desktop_mod.DESK_H) : (ry += 1) {
                @memcpy(fb_dst[ry * fb_p32 ..][0..desktop_mod.DESK_W], src_buf[ry * desktop_mod.DESK_W ..][0..desktop_mod.DESK_W]);
            }
        }
        hw.dsb();
        // 2. Lock flip to the exact BCM283x HVS Hardware VSync VBlank edge (Amiga WAITVBL!)
        _ = mailbox.waitVSync();
        if (gfx_num_pages > 1) {
            gfx_page = next_page;
            _ = mailbox.setVirtualOffset(0, gfx_page * gfx_fb_h);
        }
        return;
    }
    _ = mailbox.waitVSync();
    hw.dsb();
}

pub fn init() bool {
    if (!hw.IS_ARMV7) return false;
    return remox_qjs_init() != 0;
}

/// Evaluate JavaScript source and return combined console.log output + return value!
pub fn eval(code: []const u8, out: []u8) []const u8 {
    if (!hw.IS_ARMV7) {
        return std.fmt.bufPrint(out, "QuickJS requires ARMv7 (Pi 2/3)", .{}) catch out[0..0];
    }
    cap_len = 0;
    var res_buf: [512]u8 = @splat(0);
    _ = remox_qjs_eval(code.ptr, @intCast(code.len), &res_buf, res_buf.len);

    var rlen: usize = 0;
    while (rlen < res_buf.len and res_buf[rlen] != 0) : (rlen += 1) {}

    var pos: usize = 0;
    const copy_cap = @min(cap_len, out.len);
    if (copy_cap > 0) {
        @memcpy(out[0..copy_cap], cap_buf[0..copy_cap]);
        pos += copy_cap;
    }
    if (rlen > 0 and pos + 4 < out.len) {
        const prefix = "=> ";
        @memcpy(out[pos .. pos + prefix.len], prefix);
        pos += prefix.len;
        const n = @min(rlen, out.len - pos - 1);
        @memcpy(out[pos .. pos + n], res_buf[0..n]);
        pos += n;
        out[pos] = '\n';
        pos += 1;
    }
    return out[0..pos];
}
