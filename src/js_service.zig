//! QuickJS disk service. All device and filesystem operations go through the Matrix.
const abi = @import("service_abi.zig");
comptime {
    _ = @import("js_libc.zig");
}
pub var host: *const abi.Host = undefined;
extern fn remox_qjs_init() callconv(.c) c_int;
fn initialize(callbacks: *const abi.Host) callconv(.c) c_int {
    host = callbacks;
    return remox_qjs_init();
}
export const service_api: abi.Javascript linksection(".service_api") = .{
    .init = initialize,
    .eval = remox_qjs_eval,
    .boot = remox_qjs_n7_boot,
    .frame = remox_qjs_n7_frame,
};
export fn remox_js_expired() callconv(.c) c_int {
    return host.remox_js_expired();
}
export fn remox_js_beat() callconv(.c) void {
    return host.remox_js_beat();
}
export fn remox_js_find_asset(name: [*]const u8, name_len: u32, out_len: *u32) callconv(.c) ?[*]const u8 {
    return host.remox_js_find_asset(name, name_len, out_len);
}
export fn remox_js_asset_count() callconv(.c) u32 {
    return host.remox_js_asset_count();
}
export fn remox_js_asset_name(idx: u32, out_len: *u32) callconv(.c) ?[*]const u8 {
    return host.remox_js_asset_name(idx, out_len);
}
export fn remox_js_gfx_blit_abgr(src: [*]const u32, src_len: u32, src_w: u32, src_h: u32) callconv(.c) void {
    return host.remox_js_gfx_blit_abgr(src, src_len, src_w, src_h);
}
export fn remox_js_log_out(ptr: [*]const u8, len: u32) callconv(.c) void {
    return host.remox_js_log_out(ptr, len);
}
export fn remox_js_getpid() callconv(.c) u32 {
    return host.remox_js_getpid();
}
export fn remox_js_getcpu() callconv(.c) u32 {
    return host.remox_js_getcpu();
}
export fn remox_js_now_ms() callconv(.c) u32 {
    return host.remox_js_now_ms();
}
export fn remox_js_sleep_ms(ms: u32) callconv(.c) void {
    return host.remox_js_sleep_ms(ms);
}
export fn remox_js_gfx_width() callconv(.c) u32 {
    return host.remox_js_gfx_width();
}
export fn remox_js_gfx_height() callconv(.c) u32 {
    return host.remox_js_gfx_height();
}
export fn remox_js_fs_ls(buf: [*]u8, cap: u32) callconv(.c) i32 {
    return host.remox_js_fs_ls(buf, cap);
}
export fn remox_js_fs_read(name: [*]const u8, name_len: u32, buf: [*]u8, cap: u32) callconv(.c) i32 {
    return host.remox_js_fs_read(name, name_len, buf, cap);
}
export fn remox_js_fs_write(name: [*]const u8, name_len: u32, data: [*]const u8, data_len: u32) callconv(.c) i32 {
    return host.remox_js_fs_write(name, name_len, data, data_len);
}
export fn remox_js_fs_rm(name: [*]const u8, name_len: u32) callconv(.c) i32 {
    return host.remox_js_fs_rm(name, name_len);
}
export fn remox_js_gfx_clear(rgb: u32) callconv(.c) void {
    return host.remox_js_gfx_clear(rgb);
}
export fn remox_js_gfx_rect(x: i32, y: i32, w: i32, h: i32, rgb: u32) callconv(.c) void {
    return host.remox_js_gfx_rect(x, y, w, h, rgb);
}
export fn remox_js_gfx_text(x: i32, y: i32, ptr: [*]const u8, len: u32, rgb: u32) callconv(.c) void {
    return host.remox_js_gfx_text(x, y, ptr, len, rgb);
}
export fn remox_js_gfx_flip() callconv(.c) void {
    return host.remox_js_gfx_flip();
}
extern fn remox_qjs_eval(code: [*]const u8, code_len: u32, out_buf: [*]u8, out_cap: u32) callconv(.c) c_int;
extern fn remox_qjs_n7_boot(engine_src: [*]const u8, engine_len: u32, err_buf: [*]u8, err_cap: u32) callconv(.c) c_int;
extern fn remox_qjs_n7_frame(sync_word: u32, lbl_buf: [*]u8, lbl_cap: u32) callconv(.c) c_int;
