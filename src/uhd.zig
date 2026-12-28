//! The Pi 2 has one HDMI output. A 15 Hz UHD raster has the same 148.5 MHz
//! pixel clock as the usual 1080p60 output. Both use positive sync.
const std = @import("std");

pub const width = 3840;
pub const height = 2160;
pub const pitch = width * 4;
pub const page_bytes = height * pitch;
pub const half_w = width / 2;
pub const half_h = height / 2;
pub const tile_bytes = half_w * half_h * 4;

// The kernel patch workspace ends at 256 MiB. Keep scanout and the
// reusable VC4 quadrant separate from it and from the VideoCore heap.
pub const base_mb = 256;
pub const end_mb = 296;
// Keep the cached desktop canvas clear of the stream buffers at 80 MiB.
pub const canvas = end_mb << 20;
pub const required = canvas + page_bytes;
pub const base = base_mb << 20;
pub const tile = base + page_bytes;
// A second scanout page above the signed service banks. A live frame
// updates a square of native pixels, leaving the instrument panel untouched.
pub const back_mb = 354;
pub const back = back_mb << 20;
pub const live_required = back + page_bytes;
// A scrolling surface reuses the second page and extends it only while
// holding an exclusive display lease. The HVS reads a moving 4K window.
pub const max_period = 8192;
pub const strip_end = back + stripStride(max_period) * height * 4;
pub fn stripStride(period: usize) usize {
    return (width + period + 15) & ~@as(usize, 15);
}

pub const Strip = struct {
    period: u32,
    step: u32,
    pitch: u32,

    pub fn init(period: usize, step: usize) ?Strip {
        // A single, non-scrolling page uses the two native 4K buffers.
        if (period == 0 and step == 0) return .{ .period = 0, .step = 0, .pitch = width * 4 };
        if (period == 0 or period > max_period or step == 0 or step > period or
            period % 8 != 0 or step % 8 != 0) return null;
        return .{ .period = @intCast(period), .step = @intCast(step), .pitch = @intCast(stripStride(period) * 4) };
    }

    pub fn next(self: Strip, x: u32) u32 {
        if (self.period == 0) return 0;
        return (x + self.step) % self.period;
    }
};

pub fn pageInput(current: u16, key: u8, repeated: bool, left: bool, right: bool) ?u16 {
    if (left != right) return if (left) current +% 1 else current -% 1;
    if (repeated) return null;
    return switch (key) {
        0x4f, 0x51, 0x4e, 0x2c => current +% 1, // Right, Down, Page Down, Space
        0x50, 0x52, 0x4b => current -% 1, // Left, Up, Page Up
        0x4a => 0, // Home
        else => null,
    };
}

test "page turns use key-down and mouse click edges" {
    const t = std.testing;
    for ([_]u8{ 0x4f, 0x51, 0x4e, 0x2c }) |key| try t.expectEqual(2, pageInput(1, key, false, false, false).?);
    for ([_]u8{ 0x50, 0x52, 0x4b }) |key| try t.expectEqual(0, pageInput(1, key, false, false, false).?);
    try t.expectEqual(0, pageInput(10, 0x4a, false, false, false).?);
    try t.expect(pageInput(1, 0x4f, true, false, false) == null);
    try t.expect(pageInput(1, 0, false, false, false) == null);
    try t.expectEqual(65535, pageInput(0, 0, false, false, true).?);
    try t.expectEqual(0, pageInput(65535, 0, false, true, false).?);
}

pub const live_flag = 0x80;
pub const live_size = 1920;
pub const live_x = 1152;
pub const live_y = (height - live_size) / 2;
pub const live_offset = live_y * pitch + live_x * 4;
comptime {
    if (tile + tile_bytes > end_mb << 20) @compileError("UHD surfaces exceed reservation");
    const bank = @import("service_abi.zig").Role.scenes;
    if (back < bank.data() + bank.capacity()) @compileError("Live page overlaps Matrix services");
    if (live_size % 64 != 0 or live_x + live_size > width or live_y + live_size > height)
        @compileError("Live viewport exceeds 4K page");
}

pub const Timing = extern struct {
    display: u8 = 2,
    pad: u8 = 0,
    vic: u16 = 0,
    khz: u32 = 148500,
    w: u16,
    hs: u16,
    he: u16,
    ht: u16,
    skew: u16 = 0,
    h: u16,
    vs: u16,
    ve: u16,
    vt: u16,
    scan: u16 = 0,
    hz: u16,
    pad2: u16 = 0,
    flags: u32 = 3 | (2 << 4),
};

pub const desktop: Timing = .{ .w = width, .hs = 3888, .he = 3920, .ht = 4000, .h = height, .vs = 2163, .ve = 2168, .vt = 2222, .khz = 266610, .hz = 30 };
pub const p15: Timing = .{ .w = width, .hs = 4016, .he = 4104, .ht = 4400, .h = height, .vs = 2168, .ve = 2178, .vt = 2250, .hz = 15 };
pub const hd: Timing = .{ .w = half_w, .hs = 2008, .he = 2052, .ht = 2200, .h = half_h, .vs = 1084, .ve = 1089, .vt = 1125, .hz = 60, .vic = 16, .flags = 0x123 };
pub const rb31: Timing = .{ .w = width, .hs = 3848, .he = 3880, .ht = 3920, .h = height, .vs = 2163, .ve = 2168, .vt = 2194, .khz = 266610, .hz = 31 };

test "31 Hz fits the tested clock while 40 Hz exceeds PLLH even before blanking" {
    try std.testing.expect(validMode(rb31));
    const max_pixel_hz = 3_000_000_000 / 10;
    try std.testing.expect(width * height * 40 > max_pixel_hz);
    var trial = rb31;
    trial.hz = 40;
    trial.khz = @as(u32, trial.ht) * trial.vt * trial.hz / 1000;
    try std.testing.expect(!validMode(trial));
}

pub fn offset(q: u2) usize {
    return @as(usize, q >> 1) * half_h * pitch + @as(usize, q & 1) * half_w * 4;
}

// The VC4 tile store is tightly packed. Copy each finished quadrant
// directly into its 1:1 position in the full-pitch scanout.
pub fn copy(dst: []u32, src: []const u32) void {
    // ReleaseSmall memcpy works one byte at a time. On non-cacheable
    // display RAM that can exceed the watchdog deadline for one picture.
    const Burst = @Vector(16, u32);
    std.debug.assert(dst.len == src.len and dst.len % 16 == 0);
    const out: [*]align(4) volatile Burst = @ptrCast(dst.ptr);
    const in: [*]align(4) const volatile Burst = @ptrCast(src.ptr);
    for (0..dst.len / 16) |i| out[i] = in[i];
}

pub fn store(q: u2, dst: []u32, src: []const u32) void {
    const start = offset(q) / 4;
    for (0..half_h) |y| {
        copy(dst[start + y * width ..][0..half_w], src[y * half_w ..][0..half_w]);
    }
}

test "four quadrants fill the entire raster and preserve the common pixel clock" {
    const t = std.testing;
    try t.expectEqual(36, @sizeOf(Timing));
    for ([_]Timing{ hd, p15 }) |m| {
        try t.expectEqual(m.khz * 1000, @as(u32, m.ht) * m.vt * m.hz);
    }
    const a = t.allocator;
    const frame = try a.alloc(u32, width * height);
    defer a.free(frame);
    const quadrant = try a.alloc(u32, half_w * half_h);
    defer a.free(quadrant);
    for (0..4) |q| {
        @memset(quadrant, @intCast(q + 1));
        store(@intCast(q), frame, quadrant);
    }
    for (frame, 0..) |v, i| try t.expectEqual(1 + i % width / half_w + 2 * (i / width / half_h), v);
}

pub const submit_call = 0x524d01;
// Core 0 copies the launch request before the receive packet is reused.
var path_buf: [234]u8 = undefined;
pub var path: []const u8 = "";
pub var argument: u8 = 0;
pub var active = false;
pub fn prepare(name: []const u8, arg: u8) bool {
    if (name.len > path_buf.len or !std.mem.endsWith(u8, name, ".rapp") or std.mem.indexOfScalar(u8, name, 0) != null) return false;
    @memcpy(path_buf[0..name.len], name);
    path = path_buf[0..name.len];
    argument = arg;
    return true;
}

pub const Vertex = @import("service_abi.zig").Vertex;
pub const max_vertices = 3 * 6000;
pub fn validMode(m: Timing) bool {
    if (m.display != 2 or m.pad != 0 or m.pad2 != 0 or m.vic != 0 or m.skew != 0 or m.scan != 0) return false;
    if (m.flags != 0x23 and m.flags != 0x22) return false;
    if (m.w != width or m.h != height or m.hs <= m.w or m.he <= m.hs or m.ht <= m.he or m.ht > 5500 or
        m.vs <= m.h or m.ve <= m.vs or m.vt <= m.ve or m.vt > 2250) return false;
    if (m.khz < 148500 or m.khz > 266750 or m.hz < 15 or m.hz > 31) return false;
    const target = @as(u32, m.ht) * m.vt * m.hz;
    return @abs(@as(i32, @intCast(m.khz * 1000)) - @as(i32, @intCast(target))) <= target / 80;
}

pub fn inSlot(base_addr: usize, len: usize, ptr: usize, bytes: usize) bool {
    return ptr % 4 == 0 and ptr >= base_addr and bytes <= len and ptr - base_addr <= len - bytes;
}

pub fn validVertex(v: Vertex) bool {
    return v.xs >= -30720 and v.xs <= 30720 and v.ys >= -17280 and v.ys <= 17280 and
        v.zs >= 0 and v.zs <= 1 and v.inv_w == 1 and v.v0 >= 0 and v.v0 <= 1 and
        v.v1 >= 0 and v.v1 <= 1 and v.v2 >= 0 and v.v2 <= 1;
}

// A single-use reply channel. Only the PID dispatched for this still may
// publish. The display side owns the copy after the user process exits.
const writing = std.math.maxInt(u32);
const ready = writing - 1;
var state: u32 align(32) = 0;
var buffer: [max_vertices]Vertex align(64) = undefined;
var count: usize = 0;
var requested: Timing = undefined;
pub const Frame = struct { vertices: []const Vertex, mode: Timing, strip: ?Strip = null };
pub const strip_call = submit_call + 3;
pub const page_call = submit_call + 4;
var strip: ?Strip = null;
var strip_rows: usize = 0;
var page_index: u16 = 0;
var write_primary = false;
pub const Surfaces = struct { primary: []u32 = &.{}, secondary: []u32 };

// Only the display service picks a destination. Each request authorizes
// the same disk process to fill one hidden page, one row at a time.
pub fn requestPage(index: u16, primary: bool) ?u32 {
    const pid = @atomicLoad(u32, &owner, .acquire);
    if (pid == 0 or @atomicLoad(u32, &state, .acquire) != 0 or strip == null or strip.?.period != 0) return null;
    page_index = index;
    write_primary = primary;
    strip_rows = 0;
    @atomicStore(u32, &state, pid, .release);
    return pid;
}

pub fn pollPage(pid: u32) i32 {
    if (pid == 0 or pid != @atomicLoad(u32, &owner, .acquire)) return -1;
    if (@atomicLoad(u32, &state, .acquire) != pid) return 0;
    return @as(i32, page_index) + 1;
}

// The only writable destination is the next whole row, never an address
// selected by a user task. Publish only after all 2160 rows are present.
pub fn submitRow(pid: u32, slot: usize, capacity: usize, ptr: usize, period: usize, step: usize, surfaces: Surfaces) i32 {
    const plan = Strip.init(period, step) orelse return -22;
    const stride = stripStride(period);
    if (pid == 0 or pid >= ready or !inSlot(slot, capacity, ptr, plan.pitch)) return -14;
    if (@cmpxchgStrong(u32, &state, pid, writing, .acq_rel, .acquire) != null) return -1;
    const memory = if (write_primary) surfaces.primary else surfaces.secondary;
    if (memory.len < height * stride) {
        @atomicStore(u32, &state, pid, .release);
        return -14;
    }
    if (strip_rows >= height or (strip != null and !std.meta.eql(strip.?, plan))) {
        @atomicStore(u32, &state, pid, .release);
        return -22;
    }
    strip = plan;
    const source: [*]const u32 = @ptrFromInt(ptr);
    copy(memory[strip_rows * stride ..][0..stride], source[0..stride]);
    strip_rows += 1;
    if (strip_rows == height) {
        requested = desktop;
        count = 0;
        @atomicStore(u32, &state, ready, .release);
    } else @atomicStore(u32, &state, pid, .release);
    return 0;
}

pub fn expect(pid: u32) void {
    write_primary = false;
    page_index = 0;
    strip = null;
    strip_rows = 0;
    if (acquire()) {
        phase = .idle;
        @atomicStore(u32, &owner, pid, .release);
        release();
    }
    @atomicStore(u32, &state, pid, .release);
}

pub fn submit(pid: u32, slot: usize, capacity: usize, ptr: usize, n: usize, addr: usize) i32 {
    if (pid == 0 or pid >= ready or n == 0 or n % 3 != 0 or n > max_vertices) return -22;
    if (!inSlot(slot, capacity, ptr, n * @sizeOf(Vertex)) or !inSlot(slot, capacity, addr, @sizeOf(Timing))) return -14;
    if (@cmpxchgStrong(u32, &state, pid, writing, .acq_rel, .acquire) != null) return -1;
    const source: [*]const Vertex = @ptrFromInt(ptr);
    requested = @as(*const Timing, @ptrFromInt(addr)).*;
    @memcpy(buffer[0..n], source[0..n]);
    count = n;
    @atomicStore(u32, &state, ready, .release);
    return 0;
}

pub fn received() bool {
    return @atomicLoad(u32, &state, .acquire) == ready;
}

pub fn cancel(pid: u32) bool {
    return @cmpxchgStrong(u32, &state, pid, 0, .acq_rel, .acquire) == null;
}

pub fn take() ?Frame {
    if (!received()) return null;
    @atomicStore(u32, &state, 0, .release);
    if (!validMode(requested)) return null;
    if (strip) |plan| {
        if (strip_rows != height or count != 0) return null;
        return .{ .vertices = &.{}, .mode = desktop, .strip = plan };
    }
    for (buffer[0..count]) |v| if (!validVertex(v)) return null;
    return .{ .vertices = buffer[0..count], .mode = requested };
}

test "SVC bounds, mode limits, origin and single-use delivery" {
    const t = std.testing;
    try t.expect(!inSlot(0x6000000, 1 << 20, 0x5fffffc, 16));
    try t.expect(!inSlot(0x6000000, 1 << 20, 0x60ffffc, 16));
    try t.expect(!inSlot(0x6000000, 1 << 20, 0x6000001, 16));
    var packet: extern struct { mode: Timing, vertices: [3]Vertex } = .{
        .mode = p15,
        .vertices = @splat(.{ .xs = 0, .ys = 0, .zs = 0.5, .inv_w = 1, .v0 = 0, .v1 = 0, .v2 = 1 }),
    };
    const start = @intFromPtr(&packet);
    const len = @sizeOf(@TypeOf(packet));
    const data = @intFromPtr(&packet.vertices);
    expect(7);
    try t.expectEqual(-1, submit(6, start, len, data, 3, start));
    try t.expectEqual(-22, submit(7, start, len, data, 4, start));
    try t.expectEqual(0, submit(7, start, len, data, 3, start));
    packet.vertices[0].v0 = std.math.nan(f32);
    try t.expect(take() != null);
    try t.expect(take() == null);
    expect(8);
    try t.expectEqual(0, submit(8, start, len, data, 3, start));
    try t.expect(take() == null);
    var m = p15;
    m.khz = 400000;
    try t.expect(!validMode(m));
    try t.expect(!validMode(hd));
}

// A leased process can read one telemetry sample and return a bounded
// text overlay. Neither side waits inside SVC or hands out a framebuffer.
pub const sample_call = submit_call + 1;
pub const overlay_call = submit_call + 2;
pub const Sample = extern struct {
    w: u32,
    h: u32,
    refresh_mhz: u32,
    pixel_khz: u32,
    triangles: u32,
    qpus: u32,
    gpu_mhz: u32,
    gpu_us: u32,
    frames: u32,
    seconds: u32,
    // Timed stills report seconds left. The live lease reports completed
    // page flips per second in millihertz in the same ABI word.
    remaining: u32,
};
pub const Line = extern struct {
    x: u16 = 0,
    y: u16 = 0,
    size: u32 = 0,
    color: u32 = 0,
    text: [32]u8 = @splat(0),
};
pub const Overlay = extern struct {
    lines: [12]Line = @splat(.{}),
};
const Phase = enum { idle, sample, sent, drawn };
var phase: Phase = .idle;
var owner: u32 = 0;
var gate: u32 = 0;
var telemetry: Sample = undefined;
var panel: Overlay = undefined;

fn acquire() bool {
    return @cmpxchgStrong(u32, &gate, 0, 1, .acquire, .monotonic) == null;
}
fn release() void {
    @atomicStore(u32, &gate, 0, .release);
}
pub fn close() void {
    @atomicStore(u32, &owner, 0, .release);
}

pub fn publish(sample: Sample) bool {
    if (!acquire()) return false;
    defer release();
    if (phase != .idle) return false;
    telemetry = sample;
    phase = .sample;
    return true;
}
pub fn collect() ?Overlay {
    if (!acquire()) return null;
    defer release();
    if (phase != .drawn) return null;
    phase = .idle;
    return panel;
}
pub fn exchange(pid: u32, slot: usize, capacity: usize, ptr: usize, is_overlay: bool) i32 {
    if (!inSlot(slot, capacity, ptr, if (is_overlay) @sizeOf(Overlay) else @sizeOf(Sample))) return -14;
    if (!acquire()) return 0;
    defer release();
    if (pid == 0 or @atomicLoad(u32, &owner, .acquire) != pid) return -1;
    if (is_overlay) {
        if (phase != .sent) return -1;
        panel = @as(*const Overlay, @ptrFromInt(ptr)).*;
        phase = .drawn;
    } else {
        if (phase != .sample) return 0;
        @as(*Sample, @ptrFromInt(ptr)).* = telemetry;
        phase = .sent;
    }
    return 1;
}

test "overlay access follows display lease and sample delivery" {
    const t = std.testing;
    var packet: extern struct { sample: Sample, panel: Overlay } = undefined;
    const base_addr = @intFromPtr(&packet);
    const len = @sizeOf(@TypeOf(packet));
    const ptr = @intFromPtr(&packet.panel);
    expect(77);
    defer close();
    try t.expect(cancel(77));
    try t.expectEqual(0, exchange(77, base_addr, len, base_addr, false));
    var sample = std.mem.zeroes(Sample);
    sample.w = 3840;
    try t.expect(publish(sample));
    try t.expectEqual(-1, exchange(78, base_addr, len, base_addr, false));
    try t.expectEqual(-14, exchange(77, base_addr, len, ptr + 4, true));
    try t.expectEqual(1, exchange(77, base_addr, len, base_addr, false));
    try t.expectEqual(3840, packet.sample.w);
    packet.panel = .{};
    packet.panel.lines[0].size = 64;
    try t.expectEqual(1, exchange(77, base_addr, len, ptr, true));
    try t.expectEqual(64, collect().?.lines[0].size);
    close();
    try t.expectEqual(-1, exchange(77, base_addr, len, base_addr, false));
}

/// Frame the calibrated rectangle in physical pixels regardless of UI scale.
pub const border_color = 0xff00ff00;
pub const frame_px = 2;
pub fn edgeFrame(dst: []u32, cols: usize, rows: usize, margins: [4]usize, comptime thickness: usize) void {
    std.debug.assert(cols > 1 and rows > 1 and dst.len == cols * rows);
    const l, const r, const t, const b = margins;
    const end = cols -| r;
    const bottom = rows -| b;
    if (l >= end or t >= bottom) return;
    for (t..bottom) |y| {
        const row = dst[y * cols + l .. y * cols + end];
        if (y - t < thickness or bottom - y <= thickness or row.len <= 2 * thickness) {
            @memset(row, border_color);
        } else {
            @memset(row[0..thickness], border_color);
            @memset(row[row.len - thickness ..], border_color);
        }
    }
}

test "visibility frame touches only the outermost physical pixels" {
    const pixels = try std.testing.allocator.alloc(u32, width * height);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0);
    edgeFrame(pixels, width, height, .{ 0, 0, 0, 0 }, 1);
    var n: usize = 0;
    for (pixels, 0..) |pixel, i| {
        const x = i % width;
        const y = i / width;
        const edge = x == 0 or y == 0 or x == width - 1 or y == height - 1;
        if (edge) n += 1;
        try std.testing.expectEqual(@as(u32, if (edge) border_color else 0), pixel);
    }
    try std.testing.expectEqual(11996, n);
}

test "second row and column stay inside each calibrated edge" {
    var pixels: [20 * 16]u32 = @splat(0);
    edgeFrame(&pixels, 20, 16, .{ 3, 5, 2, 6 }, frame_px);
    for (pixels, 0..) |pixel, i| {
        const x = i % 20;
        const y = i / 20;
        const edge = x >= 3 and x <= 14 and y >= 2 and y <= 9 and (x <= 4 or x >= 13 or y <= 3 or y >= 8);
        try std.testing.expectEqual(@as(u32, if (edge) border_color else 0), pixel);
    }
}

test "strip submission is bounded, single owner and all-or-nothing" {
    const t = std.testing;
    try t.expect(Strip.init(0, 8) == null and Strip.init(max_period + 8, 8) == null and Strip.init(256, 1) == null);
    const stride = comptime stripStride(16);
    const pixels = try t.allocator.alloc(u32, height * stride);
    defer t.allocator.free(pixels);
    var row: [stride]u32 = @splat(1);
    const ptr = @intFromPtr(&row);
    const bytes = @sizeOf(@TypeOf(row));
    const surfaces: Surfaces = .{ .secondary = pixels };
    expect(77);
    try t.expectEqual(-1, submitRow(78, ptr, bytes, ptr, 16, 8, surfaces));
    try t.expectEqual(-14, submitRow(77, ptr, bytes, ptr + 4, 16, 8, surfaces));
    try t.expectEqual(-14, submitRow(77, ptr, bytes, ptr, 16, 8, .{ .secondary = pixels[1..] }));
    try t.expectEqual(0, submitRow(77, ptr, bytes, ptr, 16, 8, surfaces));
    try t.expectEqual(-22, submitRow(77, ptr, bytes, ptr, 16, 16, surfaces));
    try t.expect(take() == null);
    for (1..height) |y| {
        row[stride - 1] = @intCast(y);
        try t.expectEqual(0, submitRow(77, ptr, bytes, ptr, 16, 8, surfaces));
    }
    const plan = take().?.strip.?;
    try t.expectEqual(height - 1, pixels[pixels.len - 1]);
    try t.expectEqual(0, plan.next(plan.next(0)));
    try t.expectEqual(-1, submitRow(77, ptr, bytes, ptr, 16, 8, surfaces));
    try t.expect(requestPage(1, true) == null);
    close();
}

test "paged raster writes only the hidden surface and stops at lease close" {
    const t = std.testing;
    const pages = Surfaces{
        .primary = try t.allocator.alloc(u32, width * height),
        .secondary = try t.allocator.alloc(u32, width * height),
    };
    defer t.allocator.free(pages.primary);
    defer t.allocator.free(pages.secondary);
    var row: [width]u32 = undefined;
    const ptr = @intFromPtr(&row);
    const bytes = @sizeOf(@TypeOf(row));
    expect(77);
    try t.expectEqual(-1, pollPage(78));
    for (0..3) |page| {
        if (page > 0) try t.expectEqual(77, requestPage(@intCast(page), page == 1).?);
        try t.expectEqual(@as(i32, @intCast(page + 1)), pollPage(77));
        try t.expect(requestPage(3, false) == null);
        @memset(&row, @intCast(page));
        for (0..height) |_| try t.expectEqual(0, submitRow(77, ptr, bytes, ptr, 0, 0, pages));
        try t.expectEqual(0, pollPage(77));
        try t.expectEqual(0, take().?.strip.?.period);
        try t.expectEqual(-1, submitRow(77, ptr, bytes, ptr, 0, 0, pages));
        try t.expectEqual(if (page == 1) @as(usize, 0) else page, pages.secondary[0]);
        if (page > 0) try t.expectEqual(1, pages.primary[width * height - 1]);
    }
    close();
    try t.expectEqual(-1, pollPage(77));
    try t.expect(requestPage(0, false) == null);
}
