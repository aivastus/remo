//! REMOX Quake 1 Shareware Signed Matrix Disk Service (`sys/services/quake.rms`)
//! Runs genuine GPLv2 id Software Quake 1 with ARMv7 NEON + Dual-Core SMP + VideoCore IV HVS scaling!
const abi = @import("service_abi.zig");

comptime {
    _ = @import("js_libc.zig");
}

pub var host: *const abi.QuakeHost = undefined;

extern fn remox_quake_init(pak_ptr: [*]const u8, pak_len: u32, w: u32, h: u32, opt_level: c_int) callconv(.c) c_int;
extern fn remox_quake_frame(dt_sec: f32) callconv(.c) c_int;
extern fn remox_quake_cmd(cmd: [*:0]const u8) callconv(.c) void;
extern fn remox_quake_input(key: c_int, down: c_int, dx: c_int, dy: c_int) callconv(.c) void;
extern fn remox_quake_pad(lx: i8, ly: i8, rx: i8, ry: i8, l2: u8, r2: u8, gyro_yaw: i16, gyro_pitch: i16, buttons: u32, dpad: u8) callconv(.c) u32;
extern fn remox_quake_work_run(job_kind: u32) callconv(.c) void;
extern fn remox_quake_stats(out_buf: [*]u8, cap: u32, out_blit_us: *u32) callconv(.c) u32;

fn initialize(callbacks: *const abi.QuakeHost, pak_ptr: [*]const u8, pak_len: u32, w: u32, h: u32, opt_level: c_int) callconv(.c) c_int {
    host = callbacks;
    return remox_quake_init(pak_ptr, pak_len, w, h, opt_level);
}

export const service_api: abi.Quake linksection(".service_api") = .{
    .init = initialize,
    .frame = remox_quake_frame,
    .cmd = remox_quake_cmd,
    .input = remox_quake_input,
    .pad = remox_quake_pad,
    .work_run = remox_quake_work_run,
    .stats = remox_quake_stats,
};

export fn remox_qk_now_us() callconv(.c) u64 {
    return host.now();
}
export fn remox_qk_log(ptr: [*]const u8, len: u32) callconv(.c) void {
    host.log(ptr, len);
}
export fn remox_qk_present(out_fb: *?[*]u32, out_pitch_px: *u32) callconv(.c) void {
    host.present(out_fb, out_pitch_px);
}
export fn remox_qk_audio_push(stereo_44k: [*]const i16, frames: u32) callconv(.c) void {
    host.audio_push(stereo_44k, frames);
}
export fn remox_qk_smp_kick(job_kind: u32, total_h: u32) callconv(.c) void {
    host.smp_kick(job_kind, total_h);
}
export fn remox_qk_smp_wait() callconv(.c) void {
    host.smp_wait();
}
