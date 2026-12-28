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
const multikernel = @import("multikernel.zig");
const n7_assets = @import("nexus7_assets.zig");

const abi = @import("service_abi.zig");
const services = @import("matrix_services.zig");
const js: *const abi.Javascript = @ptrFromInt(abi.Role.quickjs.constants());
var player_active = false;

fn hostTime() callconv(.c) u64 {
    return hw.nowUs();
}
fn serviceLog(data: [*]const u8, len: usize) callconv(.c) void {
    log_mod.append(data[0..len]);
}

const host = abi.Host{
    .now = hostTime,
    .log = serviceLog,
    .remox_js_expired = remox_js_expired,
    .remox_js_beat = remox_js_beat,
    .remox_js_find_asset = remox_js_find_asset,
    .remox_js_asset_count = remox_js_asset_count,
    .remox_js_asset_name = remox_js_asset_name,
    .remox_js_gfx_blit_abgr = remox_js_gfx_blit_abgr,
    .remox_js_log_out = remox_js_log_out,
    .remox_js_getpid = remox_js_getpid,
    .remox_js_getcpu = remox_js_getcpu,
    .remox_js_now_ms = remox_js_now_ms,
    .remox_js_sleep_ms = remox_js_sleep_ms,
    .remox_js_gfx_width = remox_js_gfx_width,
    .remox_js_gfx_height = remox_js_gfx_height,
    .remox_js_fs_ls = remox_js_fs_ls,
    .remox_js_fs_read = remox_js_fs_read,
    .remox_js_fs_write = remox_js_fs_write,
    .remox_js_fs_rm = remox_js_fs_rm,
    .remox_js_gfx_clear = remox_js_gfx_clear,
    .remox_js_gfx_rect = remox_js_gfx_rect,
    .remox_js_gfx_text = remox_js_gfx_text,
    .remox_js_gfx_flip = remox_js_gfx_flip,
};

pub fn releasePlayer() void {
    player_active = false;
}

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
var gfx_pad_x: u32 = 0;
var gfx_pad_y: u32 = 0;
var gfx_hud_text: [96]u8 = @splat(0);
var gfx_hud_len: usize = 0;

pub fn bindJsNexus7Fb(base_addr: usize, w: u32, h: u32, virt_h: u32, pitch: u32, pad_x: u32, pad_y: u32) void {
    gfx_fb_base = base_addr;
    gfx_fb_addr = base_addr;
    gfx_fb_w = w;
    gfx_fb_h = h;
    gfx_fb_pitch = pitch;
    gfx_num_pages = if (base_addr != 0 and h > 0) @min(@max(virt_h / h, 1), 2) else 1;
    gfx_page = 0;
    gfx_use_shadow = false;
    gfx_pad_x = pad_x;
    gfx_pad_y = pad_y;
}

pub fn setJsHudText(txt: []const u8) void {
    const n = @min(txt.len, gfx_hud_text.len);
    @memcpy(gfx_hud_text[0..n], txt[0..n]);
    gfx_hud_len = n;
}

pub fn currentJsPageAddr() usize {
    return gfx_fb_base + @as(usize, gfx_page) * @as(usize, gfx_fb_h) * @as(usize, gfx_fb_pitch);
}

const policy = @import("foundation_policy.zig");
const budget_us = policy.js_budget_ms * 1000;
var js_start_us: u64 = 0;
var js_loading = false;
var js_progress_us: u64 = 0;
fn remox_js_expired() callconv(.c) c_int {
    const now = hw.nowUs();
    const elapsed = now -% js_start_us;
    if (!js_loading) return @intFromBool(elapsed >= budget_us);
    if (elapsed >= policy.js_startup_budget_ms * 1000) return 1;
    // The VM calls this from its bytecode dispatch loop. Only report
    // bounded startup work. Neither a script nor this poll can extend it.
    if (now -% js_progress_us >= policy.poll_interval_ms * 1000) {
        multikernel.beat(0);
        js_progress_us = now;
    }
    return 0;
}

fn remox_js_beat() callconv(.c) void {
    if (remox_js_expired() == 0) multikernel.beat(0);
}

fn remox_js_find_asset(name: [*]const u8, name_len: u32, out_len: *u32) callconv(.c) ?[*]const u8 {
    if (n7_assets.findAsset(name[0..name_len])) |sl| {
        out_len.* = @intCast(sl.len);
        return sl.ptr;
    }
    out_len.* = 0;
    return null;
}

fn remox_js_asset_count() callconv(.c) u32 {
    return @intCast(n7_assets.assetCount());
}

fn remox_js_asset_name(idx: u32, out_len: *u32) callconv(.c) ?[*]const u8 {
    if (idx >= n7_assets.assetCount()) {
        out_len.* = 0;
        return null;
    }
    const s = n7_assets.assetNameAt(idx);
    out_len.* = @intCast(s.len);
    return s.ptr;
}

/// Zero-copy ABGR -> ARGB 1:1 blit from QuickJS Uint32Array into off-screen double-buffer page + flip!
fn remox_js_gfx_blit_abgr(src: [*]const u32, src_len: u32, src_w: u32, src_h: u32) callconv(.c) void {
    if (gfx_fb_base == 0 or src_w == 0 or src_h == 0) return;
    if (@as(u64, src_w) * @as(u64, src_h) > src_len) return;

    const next_page: u32 = if (gfx_num_pages > 1) (gfx_page + 1) % gfx_num_pages else 0;
    const page_addr = gfx_fb_base + @as(usize, next_page) * @as(usize, gfx_fb_h) * @as(usize, gfx_fb_pitch);
    const fb_dst: [*]u32 = @ptrFromInt(page_addr);
    const fb_p32: usize = @as(usize, gfx_fb_pitch) / 4;

    const copy_w: usize = @min(src_w, if (gfx_fb_w > gfx_pad_x) gfx_fb_w - gfx_pad_x else 0);
    const copy_h: usize = @min(src_h, if (gfx_fb_h > gfx_pad_y) gfx_fb_h - gfx_pad_y else 0);

    var y: usize = 0;
    while (y < copy_h) : (y += 1) {
        const srow = src + y * @as(usize, src_w);
        const drow = fb_dst + (y + gfx_pad_y) * fb_p32 + gfx_pad_x;
        var x: usize = 0;
        while (x < copy_w) : (x += 1) {
            const p = srow[x]; // 0xAABBGGRR -> 0xFFRRGGBB
            drow[x] = 0xFF00_0000 | ((p & 0x0000_00FF) << 16) | (p & 0x0000_FF00) | ((p >> 16) & 0x0000_00FF);
        }
    }

    if (gfx_hud_len > 0) {
        const dst_vol: [*]volatile u32 = @ptrFromInt(page_addr);
        console_mod.fillRect(dst_vol, fb_p32, gfx_fb_w, gfx_fb_h, gfx_pad_x + 4, gfx_pad_y + 4, @min(gfx_hud_len * 6 + 10, copy_w - 8), 11, 0xFF00_0000);
        console_mod.drawStringProp(fb_dst, fb_p32, gfx_fb_w, gfx_fb_h, @intCast(gfx_pad_x + 8), @intCast(gfx_pad_y + 6), gfx_hud_text[0..gfx_hud_len], 0xFFEB_EBEB, 1);
    }

    hw.dsb();
    if (gfx_num_pages > 1) {
        gfx_page = next_page;
        _ = mailbox.setVirtualOffset(0, gfx_page * gfx_fb_h);
    }
}

pub fn bootJsNexus7(err_out: []u8) bool {
    if (!hw.IS_ARMV7) return false;
    if (!init()) {
        _ = std.fmt.bufPrint(err_out, "QuickJS service unavailable\x00", .{}) catch {};
        return false;
    }
    const src = n7_assets.getJsEngineSrc() orelse {
        log_mod.logFmt("QuickJS: Missing /usr/share/nexus7/engine.js on REMOXFS!", .{});
        return false;
    };
    if (!n7_assets.ensurePakLoaded()) return false;
    js_start_us = hw.nowUs();
    js_progress_us = js_start_us;
    js_loading = true;
    defer js_loading = false;
    const rc = js.boot(src.ptr, @intCast(src.len), err_out.ptr, @intCast(err_out.len));
    log_mod.logFmt("Nexus 7 JS initialization {d} ms, result {d}", .{ (hw.nowUs() -% js_start_us) / 1000, rc });
    player_active = rc == 0;
    return player_active;
}

pub fn stepJsNexus7Frame(sync_word: u32, lbl_out: []u8) ?[]const u8 {
    if (!hw.IS_ARMV7) return "ARMv7 required";
    lbl_out[0] = 0;
    js_start_us = hw.nowUs();
    if (!player_active or js.frame(sync_word, lbl_out.ptr, @intCast(lbl_out.len)) != 0) return null;
    var n: usize = 0;
    while (n < lbl_out.len and lbl_out[n] != 0) : (n += 1) {}
    return lbl_out[0..n];
}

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

fn remox_js_log_out(ptr: [*]const u8, len: u32) callconv(.c) void {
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

fn remox_js_getpid() callconv(.c) u32 {
    return sched.posixGetPid();
}

fn remox_js_getcpu() callconv(.c) u32 {
    return smp.coreId();
}

fn remox_js_now_ms() callconv(.c) u32 {
    return @truncate(hw.nowUs() / 1000);
}

fn remox_js_sleep_ms(ms: u32) callconv(.c) void {
    const remaining = budget_us -| (hw.nowUs() -% js_start_us);
    hw.delayUs(@min(@as(u64, ms) * 1000, remaining));
}

fn remox_js_gfx_width() callconv(.c) u32 {
    return gfx_fb_w;
}

fn remox_js_gfx_height() callconv(.c) u32 {
    return gfx_fb_h;
}

fn remox_js_fs_ls(buf: [*]u8, cap: u32) callconv(.c) i32 {
    const sl = remoxfs.formatLs(buf[0..cap]);
    return @intCast(sl.len);
}

fn remox_js_fs_read(name: [*]const u8, name_len: u32, buf: [*]u8, cap: u32) callconv(.c) i32 {
    const n = remoxfs.readFile(name[0..name_len], buf[0..cap]) orelse return -1;
    return @intCast(n);
}

fn remox_js_fs_write(name: [*]const u8, name_len: u32, data: [*]const u8, data_len: u32) callconv(.c) i32 {
    const ok = remoxfs.writeFile(name[0..name_len], data[0..data_len], .text, "quickjs");
    return if (ok) 1 else 0;
}

fn remox_js_fs_rm(name: [*]const u8, name_len: u32) callconv(.c) i32 {
    return if (remoxfs.deleteFile(name[0..name_len])) 1 else 0;
}

fn remox_js_gfx_clear(rgb: u32) callconv(.c) void {
    if (gfx_fb_base == 0) return;
    const d = drawDst();
    console_mod.fillRect(d.ptr, d.pitch_u32, gfx_fb_w, gfx_fb_h, 0, 0, gfx_fb_w, gfx_fb_h, 0xFF00_0000 | (rgb & 0x00FF_FFFF));
}

fn remox_js_gfx_rect(x: i32, y: i32, w: i32, h: i32, rgb: u32) callconv(.c) void {
    if (gfx_fb_base == 0 or w <= 0 or h <= 0) return;
    const x0: usize = @intCast(@max(x, 0));
    const y0: usize = @intCast(@max(y, 0));
    const d = drawDst();
    console_mod.fillRect(d.ptr, d.pitch_u32, gfx_fb_w, gfx_fb_h, x0, y0, @intCast(w), @intCast(h), 0xFF00_0000 | (rgb & 0x00FF_FFFF));
}

fn remox_js_gfx_text(x: i32, y: i32, ptr: [*]const u8, len: u32, rgb: u32) callconv(.c) void {
    if (gfx_fb_base == 0) return;
    const x0: usize = @intCast(@max(x, 0));
    const y0: usize = @intCast(@max(y, 0));
    const d = drawDst();
    console_mod.drawStringXY(d.ptr, d.pitch_u32, gfx_fb_w, gfx_fb_h, x0, y0, ptr[0..len], 0xFF00_0000 | (rgb & 0x00FF_FFFF), null, 2, 2);
}

fn remox_js_gfx_flip() callconv(.c) void {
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
    if (player_active) return true;
    if (!services.acquire(.quickjs)) return false;
    js_start_us = hw.nowUs();
    return js.init(&host) != 0;
}

/// Evaluate JavaScript source and return combined console.log output + return value!
pub fn eval(code: []const u8, out: []u8) []const u8 {
    if (!hw.IS_ARMV7) {
        return std.fmt.bufPrint(out, "QuickJS requires ARMv7 (Pi 2/3)", .{}) catch out[0..0];
    }
    if (!init()) return std.fmt.bufPrint(out, "QuickJS service unavailable", .{}) catch out[0..0];
    cap_len = 0;
    var res_buf: [512]u8 = @splat(0);
    js_start_us = hw.nowUs();
    _ = js.eval(code.ptr, @intCast(code.len), &res_buf, res_buf.len);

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
