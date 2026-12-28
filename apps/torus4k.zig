//! User-mode display controller. The display service owns the VC4 and HDMI.
const std = @import("std");
const posix = @import("remox_posix.zig");
const scene = @import("geometry");
const uhd = scene.uhd;
const Geometry = scene.Geometry(true);

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("torus4k"),
    .desc = posix.padDesc("UHD gyro"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

fn reduced(hz: u16, khz: u32) uhd.Timing {
    return .{ .w = 3840, .hs = 3888, .he = 3920, .ht = 4000, .h = 2160, .vs = 2163, .ve = 2168, .vt = 2222, .khz = khz, .hz = hz };
}

fn profile(index: usize) uhd.Timing {
    return switch (index) {
        // This profile measures 23.76 Hz at the PixelValve on the Pi 2.
        else => reduced(24, 211190),
        2 => reduced(25, 220430),
        3 => reduced(28, 248140),
        4 => uhd.desktop,
        6 => uhd.rb31,
        5 => uhd.p15,
        // VESA CVT 3840 2160 24, negative horizontal and positive vertical sync.
        1 => .{ .w = 3840, .hs = 4056, .he = 4456, .ht = 5072, .h = 2160, .vs = 2163, .ve = 2168, .vt = 2192, .khz = 266750, .hz = 24, .flags = 0x22 },
    };
}

export fn _rapp_entry(index: usize) linksection(".text.entry") callconv(.c) void {
    var scratch: Geometry = .{};
    var vertices: [Geometry.capacity * 3]scene.NvVertex = undefined;
    const count = scratch.build(&vertices, uhd.width, uhd.height, 0.43);
    if (count == 0 or count >= Geometry.capacity) posix.exit(1);
    const live = index & uhd.live_flag != 0;
    const timing = profile(index & ~@as(usize, uhd.live_flag));
    const result = asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (uhd.submit_call),
          [ptr] "{r0}" (@intFromPtr(&vertices)),
          [len] "{r1}" (count * 3),
          [mode] "{r2}" (@intFromPtr(&timing)),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true });
    if (result != 0) posix.exit(result);
    var sample: uhd.Sample = undefined;
    while (true) {
        const status = exchange(uhd.sample_call, &sample);
        if (status < 0) posix.exit(0);
        if (status == 1) {
            var panel = makePanel(sample, live);
            while (true) {
                const done = exchange(uhd.overlay_call, &panel);
                if (done < 0) posix.exit(0);
                if (done == 1) break;
                posix.sched_yield();
            }
        }
        posix.usleep(50_000);
    }
}

fn exchange(comptime nr: u32, payload: anytype) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
          [ptr] "{r0}" (@intFromPtr(payload)),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true });
}

const white = 0xfff0f3f5;
const dim = 0xff9caab5;
const mint = 0xff90ebd1;
const amber = 0xffffac72;

fn line(y: u16, size: u32, color: u32, comptime fmt: []const u8, args: anytype) uhd.Line {
    var row: uhd.Line = .{ .y = y, .size = size, .color = color };
    _ = std.fmt.bufPrint(&row.text, fmt, args) catch return .{};
    return row;
}

fn makePanel(s: uhd.Sample, live: bool) uhd.Overlay {
    var p: uhd.Overlay = .{};
    const native = s.w == uhd.width and s.h == uhd.height;
    const hz = (s.refresh_mhz + 5) / 10;
    const gpu = (s.gpu_us + 50) / 100;
    p.lines[0] = line(12, 27, mint, "REMOX   /   VIDEOCORE IV", .{});
    p.lines[1] = if (live) line(82, 76, white, "4K LIVE", .{}) else line(82, 76, white, "4K STILL", .{});
    p.lines[2] = if (live) line(192, 34, dim, "3840 x 2160   V3D", .{}) else line(192, 34, dim, "3840 x 2160   RENDER", .{});
    p.lines[3] = if (native) line(300, 39, mint, "HDMI  4K NATIVE", .{}) else line(300, 39, amber, "HDMI  1080P PREVIEW", .{});
    p.lines[4] = line(370, 34, white, "{d} x {d}   {d}.{d:0>2} HZ", .{ s.w, s.h, hz / 100, hz % 100 });
    p.lines[5] = line(430, 30, dim, "PIXEL CLOCK  {d}.{d:0>3} MHZ", .{ s.pixel_khz / 1000, s.pixel_khz % 1000 });
    p.lines[6] = line(539, 31, white, "V3D   {d} QPU   {d} MHZ", .{ s.qpus, s.gpu_mhz });
    p.lines[7] = line(596, 31, dim, "{d} TRIS   {d}.{d} MS GPU", .{ s.triangles, gpu / 10, gpu % 10 });
    p.lines[8] = line(702, 31, mint, "LIVE   {d} S   {d} SCANS", .{ s.seconds, s.frames });
    if (live) {
        const fps = (s.remaining + 5) / 10;
        p.lines[8] = line(702, 40, mint, "{d}.{d:0>2} FPS", .{ fps / 100, fps % 100 });
        p.lines[9] = line(773, 28, dim, "{d} S    {d} SCANS    ESC", .{ s.seconds, s.frames });
    } else if (s.remaining != 0) p.lines[9] = line(766, 28, amber, "TEST   {d} S LEFT", .{s.remaining});
    return p;
}
