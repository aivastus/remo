//! CPU register readback and driver counters. Querying the board never
//! starts a stream, changes a clock, or runs a hardware self-test.
const std = @import("std");
const hw = @import("hw.zig");
const hyp = @import("hyp_el2.zig");
const entropy = @import("entropy.zig");
const mailbox = @import("mailbox.zig");
const v3d = @import("v3d.zig");
const video = @import("vchiq.zig");
const hls = @import("hls.zig");
const hdmi = @import("hdmi_audio.zig");
const smp = @import("smp.zig");

pub fn format(out: []u8) []const u8 {
    if (!hw.IS_ARMV7) return "Pi 2 required\n";
    const cpu = hw.readMidr();
    const flags = hw.readSctlr();
    const aux = asm volatile ("mrc p15, 0, %[r], c1, c0, 1"
        : [r] "=r" (-> u32),
    );
    const reg: *const volatile hyp.HypState = &hyp.hyp_state;
    const gpu = &v3d.info;
    const enc: *const volatile video.HwEncoder = &video.hw_enc;
    const first = std.fmt.bufPrint(out, "CPU {s} MIDR=0x{X:0>8} cores={d} SMP={d} MMU={d} I-cache={d} D-cache={d} branch={d}\n" ++
        "Hyp={d} HCR=0x{X} stage2-mask=0x{X} faults={d} CNTHP reload={d} max handler us={d}/{d}/{d}/{d}\n" ++
        "BCM RNG words={d} failures={d} HVS channel={d} vsyncs={d}\n", .{
        hw.decodeCpuPart(cpu),  cpu,                   smp.online_core_count, (aux >> 6) & 1,               flags & 1,
        (flags >> 12) & 1,      (flags >> 2) & 1,      (flags >> 11) & 1,     @intFromBool(hyp.isActive()), reg.hcr,
        hyp.stage2Mask(),       reg.s2_faults,         reg.cnthp_reload,      reg.max_handler_us[0],        reg.max_handler_us[1],
        reg.max_handler_us[2],  reg.max_handler_us[3], entropy.good_words,    entropy.failures,             mailbox.vsync_active_ch,
        mailbox.vsync_hw_count,
    }) catch return out[0..0];
    const second = std.fmt.bufPrint(out[first.len..], "V3D ready={d} ident=0x{X:0>8} slices={d} QPUs={d} configured Hz={d} frames={d} timeouts={d}\n" ++
        "Triangles={d} geometry us={d} bin us={d} render us={d} reused={d}\n" ++
        "MMAL encoder ready={d} H264={d} {d}x{d} frames={d} ISP={d} CPU conversion={d} convert us={d} encode us={d} flip DMA us={d}\n", .{
        @intFromBool(gpu.available),                        gpu.ident0,                                           gpu.slices,      gpu.total_qpus,
        gpu.v3d_hz,                                         gpu.frames_rendered,                                  gpu.timeouts,    gpu.last_tris,
        @atomicLoad(u32, &gpu.last_c1_geom_us, .monotonic), gpu.last_bin_us,                                      gpu.last_ren_us, gpu.geometry_reuses,
        @intFromBool(enc.ready),                            @intFromBool(enc.ready and enc.is_h264),              enc.width,       enc.height,
        enc.frames_encoded,                                 enc.isp_frames,                                       enc.cpu_frames,  enc.last_yuv_us,
        enc.last_vc4_us,                                    @atomicLoad(u32, &video.v3d_snapshot_us, .monotonic),
    }) catch return first;
    const n = first.len + second.len;
    const audio = std.fmt.bufPrint(out[n..], "HLS AAC frames={d} max bytes={d} padded={d} tap overruns={d}\n", .{
        @atomicLoad(u32, &hls.audio_frames, .monotonic),  @atomicLoad(u32, &hls.audio_max_bytes, .monotonic),
        @atomicLoad(u32, &hls.audio_padding, .monotonic), @atomicLoad(u32, &hdmi.tap_overruns, .monotonic),
    }) catch return out[0..n];
    const usb = @import("usb_eth.zig");
    const extra = std.fmt.bufPrint(out[n + audio.len ..], "USB HID ticks={d} events={d} max gap us={d} cursor updates={d} LAN RX frames={d}\n", .{
        @atomicLoad(u32, &usb.hid_ticks, .monotonic), @atomicLoad(u32, &usb.hid_events, .monotonic), @atomicLoad(u32, &usb.hid_peak_us, .monotonic), @atomicLoad(u32, &@import("pointer.zig").moves, .monotonic), @atomicLoad(u32, &usb.rx_ticks, .monotonic),
    }) catch return out[0 .. n + audio.len];
    return out[0 .. n + audio.len + extra.len];
}
