//! REMOX Bare-Metal Broadcom VideoCore IV 3D GPU Driver (V3D @ 0x3FC0_0000)!
//! Zero Linux, zero OpenGL, zero Mesa, zero DRM — pure Amiga-style custom-chip banging:
//!   - Powers up the 12 VideoCore IV QPUs (3 slices x 4 QPUs = 192 parallel SIMD lanes!)
//!   - Builds raw Tile Binning (CT0) & Tile Rendering (CT1) Control Lists in coherent GPU RAM
//!   - Runs genuine 64-bit QPU Fragment Shader machine code directly on the 12 GPU cores!
//!   - Hardware-rasterizes 1920x1080 @ 60 FPS 3D Gouraud-shaded geometry straight to HDMI!

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const log_mod = @import("log.zig");

// BCM2835/2836 VideoCore IV V3D MMIO Registers (Broadcom VideoCoreIV-AG100-R)
const V3D_BASE: u32 = hw.PERIPH_BASE + 0x00C0_0000;
const V3D_IDENT0: u32 = V3D_BASE + 0x0000; // Expected: 0x0244_3356 ("V3D\x02")
const V3D_IDENT1: u32 = V3D_BASE + 0x0004; // Slices, QPUs/slice, TMUs/slice, VPM KB
const V3D_IDENT2: u32 = V3D_BASE + 0x0008;
const V3D_L2CACTL: u32 = V3D_BASE + 0x0020; // L2 Cache Control
const V3D_SLCACTL: u32 = V3D_BASE + 0x0024; // Slices Cache Control
const V3D_INTCTL: u32 = V3D_BASE + 0x0030;
const V3D_CT0CS: u32 = V3D_BASE + 0x0100; // Control List Executor Thread 0 (Binner)
const V3D_CT1CS: u32 = V3D_BASE + 0x0104; // Control List Executor Thread 1 (Renderer)
const V3D_CT0EA: u32 = V3D_BASE + 0x0108;
const V3D_CT1EA: u32 = V3D_BASE + 0x010C;
const V3D_CT0CA: u32 = V3D_BASE + 0x0110;
const V3D_CT1CA: u32 = V3D_BASE + 0x0114;
const V3D_PCS: u32 = V3D_BASE + 0x0130; // V3D Pipeline Control & Status
const V3D_BFC: u32 = V3D_BASE + 0x0134; // Binning Mode Flush Count
const V3D_RFC: u32 = V3D_BASE + 0x0138; // Rendering Mode Frame Count
const V3D_SRQCS: u32 = V3D_BASE + 0x0430; // QPU User Program Request Control & Status
const V3D_DBGE: u32 = V3D_BASE + 0x0F04; // PSE Error Signals
const V3D_FDBGO: u32 = V3D_BASE + 0x0F08; // FEP Overrun Error Signals
const V3D_FDBGB: u32 = V3D_BASE + 0x0F0C; // FEP Interface Ready & Stall Signals
const V3D_FDBGR: u32 = V3D_BASE + 0x0F10; // FEP Internal Ready Signals
const V3D_FDBGS: u32 = V3D_BASE + 0x0F14; // FEP Internal Stall Input Signals
const V3D_ERRSTAT: u32 = V3D_BASE + 0x0F20; // Miscellaneous Error Status

// VideoCore IV Control List Packet Opcodes
const OP_HALT: u8 = 0x00;
const OP_NOP: u8 = 0x01;
const OP_FLUSH_ALL_STATE: u8 = 0x05;
const OP_START_TILE_BINNING: u8 = 0x06;
const OP_BRANCH_SUB_LIST: u8 = 0x11;
const OP_STORE_MS_TILE: u8 = 0x18;
const OP_STORE_MS_TILE_EOF: u8 = 0x19;
const OP_STORE_TILE_GEN: u8 = 0x1C;
const OP_VERTEX_ARRAY_PRIMS: u8 = 0x21;
const OP_NV_SHADER_STATE: u8 = 0x41; // 65 = NV_SHADER_STATE (No-Vertex-Shader mode!)
const OP_CONFIG_BITS: u8 = 0x60;
const OP_CLIP_WINDOW: u8 = 0x66;
const OP_VIEWPORT_OFFSET: u8 = 0x67;
const OP_TILE_BINNING_CFG: u8 = 0x70;
const OP_TILE_RENDERING_CFG: u8 = 0x71;
const OP_CLEAR_COLORS: u8 = 0x72;
const OP_TILE_COORDS: u8 = 0x73;

// Silicon-verified 9-instruction (72-byte) 64-bit QPU Gouraud Fragment Shader:
// Interpolates 3 perspective-correct varyings (vary0, vary1, vary2) in hardware across 16 SIMD lanes,
// packs RGBA8888 into r3, writes Tile Buffer Color (tlbc), and signals thrend + sbdone!
const QPU_GOURAUD_SHADER = [_]u32{
    0x958e0dbf, 0xd1724823, // mov r0, vary; mov r3.8d, 1.0
    0x818e7176, 0x40024821, // fadd r0, r0, r5; mov r1, vary; sbwait
    0x818e7376, 0x10024862, // fadd r1, r1, r5; mov r2, vary
    0x819e7540, 0x114248a3, // fadd r2, r2, r5; mov r3.8a, r0
    0x809e7009, 0x115049e3, // nop; mov r3.8b, r1
    0x809e7012, 0x116049e3, // nop; mov r3.8c, r2
    0x159e76c0, 0x30020ba7, // mov tlbc, r3; nop; thrend
    0x009e7000, 0x100009e7, // nop
    0x009e7000, 0x500009e7, // nop; nop; sbdone
};

// Ultra-minimal 5-instruction (40-byte) 0-varying solid-color QPU diagnostic shader (vermilion 0xFF2848E0)
const QPU_SOLID_SHADER = [_]u32{
    0xFF2848E0, 0xe00208e7, // ldi r3, 0xFF2848E0
    0x009e7000, 0x400009e7, // nop; sbwait
    0x159e76c0, 0x30020ba7, // mov tlbc, r3; nop; thrend
    0x009e7000, 0x100009e7, // nop
    0x009e7000, 0x500009e7, // nop; sbdone
};

// Memory map inside our 2 MB Coherent GPU Arena (Mailbox ALLOC_MEM, MEM_FLAG_DIRECT | MEM_FLAG_COHERENT = 0x0C)
pub const has_corridor = @import("build_config").corridor;
const vertex_bytes = if (has_corridor) 1024 * 1024 else 256 * 1024;
const ARENA_SIZE: u32 = if (has_corridor) 4 * 1024 * 1024 else 2 * 1024 * 1024;
pub var corridor_mode: u32 = 0;
const OFF_TILE_ALLOC: u32 = 0x0000_0000; // 1 MB tile binning allocation pool
const TILE_ALLOC_SIZE: u32 = 0x0010_0000;
const OFF_TILE_STATE: u32 = 0x0010_0000; // 64 KB Tile State Data Array (48B * 30*17 = 24.5 KB)
const OFF_BIN_CL: u32 = 0x0011_0000; // 16 KB Binning Control List
const OFF_REN_CL: u32 = 0x0011_4000; // 32 KB Rendering Control List
const OFF_SHADER_CODE: u32 = 0x0011_C000; // 4 KB QPU Gouraud Fragment Shader code
const OFF_SHADER_SOLID: u32 = 0x0011_C800; // 2 KB QPU Solid Fragment Shader code
const OFF_NV_STATE: u32 = 0x0011_D000; // 4 KB NV Shader State Record (16-byte aligned)
const OFF_VERTICES_0: u32 = 0x0012_0000; // 256 KB Shaded Vertex Ping-Pong Buffer 0 (Core 1 <-> V3D!)
const OFF_VERTICES_1: u32 = OFF_VERTICES_0 + vertex_bytes; // Shaded Vertex Ping-Pong Buffer 1 (Core 1 <-> V3D!)

// NV Shaded Vertex format (exact 24 bytes per vertex, stride = 24, 3 varyings)
const NvVertex = extern struct {
    xs: i16, // 12.4 fixed-point screen X
    ys: i16, // 12.4 fixed-point screen Y
    zs: f32, // Depth Z in [0.0, 1.0]
    inv_w: f32, // 1.0 / W
    v0: f32, // Varying 0 (B channel for BGR8888 fb)
    v1: f32, // Varying 1 (G channel)
    v2: f32, // Varying 2 (R channel)
};

pub const V3dInfo = struct {
    available: bool = false,
    ident0: u32 = 0,
    ident1: u32 = 0,
    ident2: u32 = 0,
    v3d_hz: u32 = 0,
    slices: u32 = 0,
    qpus_per_slice: u32 = 0,
    total_qpus: u32 = 0,
    tmus_per_slice: u32 = 0,
    vpm_kb: u32 = 0,
    arena_handle: u32 = 0,
    arena_bus: u32 = 0,
    arena_arm: usize = 0,
    last_bin_us: u32 = 0,
    last_ren_us: u32 = 0,
    last_c1_geom_us: u32 = 0,
    last_tris: u32 = 0,
    c1_frames: u32 = 0,
    last_errstat: u32 = 0,
    last_ct0cs: u32 = 0,
    last_ct1cs: u32 = 0,
    last_ct1_off: u32 = 0,
    last_ct1_len: u32 = 0,
    last_pcs: u32 = 0,
    last_dbge: u32 = 0,
    last_fdbgs: u32 = 0,
    shader_mode: u8 = 0, // 0=Gouraud(single-thread), 1=Gouraud(multi-thread), 2=Solid(0-varying)
    frames_rendered: u32 = 0,
    timeouts: u32 = 0,
};

pub var info: V3dInfo = .{};

pub fn setShaderMode(mode: u8) void {
    info.shader_mode = mode;
    if (!info.available) return;
    writeNvState();
}

fn writeNvStateForBuf(buf_idx: u32) void {
    const nv: [*]volatile u8 = @ptrFromInt(info.arena_arm + OFF_NV_STATE);
    const vtx_off: u32 = if ((buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    if (info.shader_mode == 2) {
        nv[0] = 0x01; // Single-threaded
        nv[1] = @sizeOf(NvVertex); // 24 bytes
        nv[2] = 0; // uniforms
        nv[3] = 0; // 0 varyings for solid shader!
        writeU32LE(nv + 4, info.arena_bus + OFF_SHADER_SOLID);
        writeU32LE(nv + 8, 0);
        writeU32LE(nv + 12, info.arena_bus + vtx_off);
    } else {
        nv[0] = if (info.shader_mode == 1) 0x00 else 0x01;
        nv[1] = @sizeOf(NvVertex); // 24 bytes
        nv[2] = 0; // uniforms
        nv[3] = 3; // 3 varyings (B, G, R)
        writeU32LE(nv + 4, info.arena_bus + OFF_SHADER_CODE);
        writeU32LE(nv + 8, 0);
        writeU32LE(nv + 12, info.arena_bus + vtx_off);
    }
    hw.dsb();
}

fn writeNvState() void {
    writeNvStateForBuf(0);
}

pub fn hardReset() bool {
    // Power-cycle VideoCore IV QPU silicon via Mailbox so any previously wedged CT1/QPU state is 100% cleared!
    _ = mailbox.enableQpu(false);
    hw.delayMs(12);
    _ = mailbox.enableQpu(true);
    info.v3d_hz = mailbox.setV3dClock(300_000_000);
    hw.delayMs(5);

    const id0 = hw.read32(V3D_IDENT0);
    info.ident0 = id0;
    if (id0 != 0x0244_3356) return false;

    hw.write32(V3D_CT0CS, 1 << 15);
    hw.write32(V3D_CT1CS, 1 << 15);
    hw.write32(V3D_L2CACTL, (1 << 2) | (1 << 0));
    hw.write32(V3D_SLCACTL, 0x0F0F_0F0F);
    hw.dsb();
    return true;
}

pub fn init() bool {
    info = .{};
    if (!hw.IS_ARMV7) return false;

    // 1. Power up VideoCore IV QPU silicon & set 300 MHz clock via Mailbox!
    // (Never call enableQpu(false) on cold boot when QPU is already off!)
    _ = mailbox.enableQpu(true);
    info.v3d_hz = mailbox.setV3dClock(300_000_000);
    hw.delayMs(5);
    const id0 = hw.read32(V3D_IDENT0);
    info.ident0 = id0;
    if (id0 != 0x0244_3356) return false;

    const id1 = hw.read32(V3D_IDENT1);
    const id2 = hw.read32(V3D_IDENT2);
    info.ident1 = id1;
    info.ident2 = id2;
    info.slices = (id1 >> 4) & 0xF;
    info.qpus_per_slice = (id1 >> 8) & 0xF;
    info.total_qpus = info.slices * info.qpus_per_slice;
    info.tmus_per_slice = (id1 >> 12) & 0xF;
    info.vpm_kb = (id1 >> 28) & 0xF;

    // 3. Allocate 2 MB Direct+Coherent GPU Arena inside vc_mem (0x0C = MEM_FLAG_DIRECT | MEM_FLAG_COHERENT -> 0x8000_0000!)
    const handle = mailbox.allocGpuMem(ARENA_SIZE, 4096, 0x0C);
    if (handle == 0) return false;
    const bus = mailbox.lockGpuMem(handle);
    if (bus == 0) return false;

    info.arena_handle = handle;
    info.arena_bus = bus;
    info.arena_arm = hw.busToArm(bus);

    // Zero tile state + shader/control region explicitly
    const zero_ptr: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_TILE_STATE);
    for (0..(0x0002_0000 / 4)) |zi| zero_ptr[zi] = 0;

    // 4. Upload 64-bit QPU Fragment Shaders into coherent GPU memory!
    const sh_dst: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_CODE);
    for (QPU_GOURAUD_SHADER, 0..) |w, i| {
        sh_dst[i] = w;
    }
    const sh_solid: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_SOLID);
    for (QPU_SOLID_SHADER, 0..) |w, i| {
        sh_solid[i] = w;
    }

    // 5. Write NV Shader State Record (Broadcom VideoCoreIV-AG100-R Table 48 — 16 bytes!)
    writeNvState();

    // Enable V3D L2 cache & flush slice caches
    hw.write32(V3D_L2CACTL, (1 << 2) | (1 << 0)); // L2CCLR | L2CENA
    hw.write32(V3D_SLCACTL, 0x0F0F_0F0F);
    hw.dsb();

    info.available = true;
    log_mod.logFmt("V3D GPU  : VideoCore IV ONLINE! IDENT0=0x{X:0>8} | {d} slices x {d} QPUs = {d} QPUs ({d} SIMD lanes) @ {d}MHz", .{
        id0, info.slices, info.qpus_per_slice, info.total_qpus, info.total_qpus * 16, info.v3d_hz / 1_000_000,
    });
    return true;
}

inline fn writeU16LE(p: [*]volatile u8, v: u16) void {
    p[0] = @truncate(v);
    p[1] = @truncate(v >> 8);
}

inline fn writeU32LE(p: [*]volatile u8, v: u32) void {
    p[0] = @truncate(v);
    p[1] = @truncate(v >> 8);
    p[2] = @truncate(v >> 16);
    p[3] = @truncate(v >> 24);
}

const ClWriter = struct {
    base: [*]volatile u8,
    pos: usize = 0,

    inline fn u8v(self: *ClWriter, v: u8) void {
        self.base[self.pos] = v;
        self.pos += 1;
    }
    inline fn u16v(self: *ClWriter, v: u16) void {
        writeU16LE(self.base + self.pos, v);
        self.pos += 2;
    }
    inline fn i16v(self: *ClWriter, v: i16) void {
        self.u16v(@bitCast(v));
    }
    inline fn u32v(self: *ClWriter, v: u32) void {
        writeU32LE(self.base + self.pos, v);
        self.pos += 4;
    }
};

const Vec3 = struct { x: f32, y: f32, z: f32 };
const TriSort = struct { z_avg: f32, v: [3]NvVertex };

// Scratch buffer for Core 1 painter-sorted 3D triple-torus geometry (up to 1536 triangles!)
const MAX_TRIS: usize = 1536;
var tri_buf: [MAX_TRIS]TriSort align(32) = undefined;

// Lock-free Core 1 (OS-1: 3D-COMPUTE) <-> Core 0 (OS-0: V3D-SUBMIT) Geometry Pipeline!
var c1_req_seq: u32 align(32) = 0;
var c1_done_seq: u32 align(32) = 0;
var c1_job_angle: f32 align(32) = 0.0;
var c1_job_w: u32 align(32) = 1920;
var c1_job_h: u32 align(32) = 1080;
var c1_job_buf: u32 align(32) = 0;
var c1_out_tris: [2]u32 align(32) = .{ 0, 0 };
var c1_active_buf: u32 = 0;
var c1_primed: bool = false;

fn buildGeometryIntoBuf(buf_idx: u32, width: u32, height: u32, t_rad: f32) u32 {
    const t0 = hw.nowUs();
    if (has_corridor) {
        const mode = @atomicLoad(u32, &corridor_mode, .acquire);
        if (mode != 0) return drawCorridor(buf_idx, width, height, t_rad, mode, t0);
    }
    var tri_cnt: usize = 0;
    const focal: f32 = @as(f32, @floatFromInt(height)) * 0.88;
    const half_w: f32 = @as(f32, @floatFromInt(width)) * 0.5;
    const half_h: f32 = @as(f32, @floatFromInt(height)) * 0.5;

    // 1. Outer surgical-vermilion sculptural torus
    addTorus(&tri_buf, &tri_cnt, 24, 16, 1.55, 0.44, t_rad * 0.9, t_rad * 1.2, t_rad * 0.4, 5.4, focal, half_w, half_h, 0.94, 0.34, 0.20);
    // 2. Inner sage-emerald interlocking gyro ring
    addTorus(&tri_buf, &tri_cnt, 20, 12, 0.96, 0.21, -t_rad * 1.5, t_rad * 0.7, t_rad * 1.1, 5.4, focal, half_w, half_h, 0.36, 0.82, 0.62);
    // 3. Innermost warm-silver core ring (spins fast on orthogonal axis!)
    addTorus(&tri_buf, &tri_cnt, 16, 10, 0.50, 0.13, t_rad * 2.1, -t_rad * 1.7, t_rad * 0.8, 5.4, focal, half_w, half_h, 0.90, 0.86, 0.74);

    // Back-to-front painter sort (fast shell sort over ~750 visible triangles = ~0.12ms on Core 1!)
    var gap: usize = tri_cnt / 2;
    while (gap > 0) : (gap /= 2) {
        var i: usize = gap;
        while (i < tri_cnt) : (i += 1) {
            const tmp = tri_buf[i];
            var j = i;
            while (j >= gap and tri_buf[j - gap].z_avg < tmp.z_avg) : (j -= gap) {
                tri_buf[j] = tri_buf[j - gap];
            }
            tri_buf[j] = tmp;
        }
    }

    // Upload sorted triangles straight into coherent GPU ping-pong vertex buffer `buf_idx`
    const vtx_off: u32 = if ((buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    const vdst: [*]volatile NvVertex = @ptrFromInt(info.arena_arm + vtx_off);
    var vidx: usize = 0;
    for (tri_buf[0..tri_cnt]) |tr| {
        vdst[vidx] = tr.v[0];
        vdst[vidx + 1] = tr.v[1];
        vdst[vidx + 2] = tr.v[2];
        vidx += 3;
    }
    hw.dsb();
    const dt_us: u32 = @truncate(hw.nowUs() -% t0);
    @atomicStore(u32, &info.last_c1_geom_us, dt_us, .monotonic);
    return @intCast(tri_cnt);
}

/// Dedicated Physical Core 1 (OS-1: 3D-COMPUTE) asynchronous vertex & lighting worker!
/// Runs completely in parallel with Core 0 (UI/VSync/Net), Core 2 (HDMI Audio), Core 3 (Stream/Dbg),
/// and the 12 VideoCore IV GPU QPUs!
pub fn core1GeomPump() callconv(.c) void {
    if (!info.available) return;
    const req = @atomicLoad(u32, &c1_req_seq, .acquire);
    const done = @atomicLoad(u32, &c1_done_seq, .acquire);
    if (req == done) return;

    const b = @atomicLoad(u32, &c1_job_buf, .acquire) & 1;
    const w = @atomicLoad(u32, &c1_job_w, .acquire);
    const h = @atomicLoad(u32, &c1_job_h, .acquire);
    const a = c1_job_angle;
    const tris = buildGeometryIntoBuf(b, w, h, a);
    @atomicStore(u32, &c1_out_tris[b], tris, .release);
    const prev_f = @atomicLoad(u32, &info.c1_frames, .monotonic);
    @atomicStore(u32, &info.c1_frames, prev_f +% 1, .monotonic);
    hw.dsb();
    @atomicStore(u32, &c1_done_seq, req, .release);
}

pub fn resetAsyncPipeline() void {
    c1_primed = false;
    c1_active_buf = 0;
}

fn rotXYZ(p: Vec3, ax: f32, ay: f32, az: f32) Vec3 {
    const cx = @cos(ax);
    const sx = @sin(ax);
    const cy = @cos(ay);
    const sy = @sin(ay);
    const cz = @cos(az);
    const sz = @sin(az);
    // Rotate X
    const y1 = p.y * cx - p.z * sx;
    const z1 = p.y * sx + p.z * cx;
    // Rotate Y
    const x2 = p.x * cy + z1 * sy;
    const z2 = -p.x * sy + z1 * cy;
    // Rotate Z
    return .{
        .x = x2 * cz - y1 * sz,
        .y = x2 * sz + y1 * cz,
        .z = z2,
    };
}

fn addTorus(
    tris: []TriSort,
    tri_cnt: *usize,
    seg_u: usize,
    seg_v: usize,
    r_maj: f32,
    r_min: f32,
    ax: f32,
    ay: f32,
    az: f32,
    z_cam: f32,
    focal: f32,
    half_w: f32,
    half_h: f32,
    tint_r: f32,
    tint_g: f32,
    tint_b: f32,
) void {
    const two_pi: f32 = 2.0 * std.math.pi;
    var grid_p: [24][16]Vec3 = undefined;
    var grid_n: [24][16]Vec3 = undefined;

    for (0..seg_u) |iu| {
        const u = two_pi * @as(f32, @floatFromInt(iu)) / @as(f32, @floatFromInt(seg_u));
        const cu = @cos(u);
        const su = @sin(u);
        for (0..seg_v) |iv| {
            const v = two_pi * @as(f32, @floatFromInt(iv)) / @as(f32, @floatFromInt(seg_v));
            const cv = @cos(v);
            const sv = @sin(v);
            const ring = r_maj + r_min * cv;
            const p0: Vec3 = .{ .x = ring * cu, .y = ring * su, .z = r_min * sv };
            const n0: Vec3 = .{ .x = cv * cu, .y = cv * su, .z = sv };
            grid_p[iu][iv] = rotXYZ(p0, ax, ay, az);
            grid_n[iu][iv] = rotXYZ(n0, ax, ay, az);
        }
    }

    // Light vector (normalized upper-left key + subtle vermilion rim!)
    const lx: f32 = -0.45;
    const ly: f32 = -0.60;
    const lz: f32 = -0.66;

    for (0..seg_u) |iu| {
        const iu1 = (iu + 1) % seg_u;
        for (0..seg_v) |iv| {
            const iv1 = (iv + 1) % seg_v;
            const corners = [4]struct { p: Vec3, n: Vec3 }{
                .{ .p = grid_p[iu][iv], .n = grid_n[iu][iv] },
                .{ .p = grid_p[iu1][iv], .n = grid_n[iu1][iv] },
                .{ .p = grid_p[iu1][iv1], .n = grid_n[iu1][iv1] },
                .{ .p = grid_p[iu][iv1], .n = grid_n[iu][iv1] },
            };

            var nv4: [4]NvVertex = undefined;
            var z4: [4]f32 = undefined;
            for (corners, 0..) |c, ci| {
                const z = c.p.z + z_cam;
                const inv_z = 1.0 / @max(z, 0.5);
                const sx = half_w + c.p.x * focal * inv_z;
                const sy = half_h + c.p.y * focal * inv_z;
                // Directional diffuse + specular highlight + rim glow
                const ndl = @max(c.n.x * lx + c.n.y * ly + c.n.z * lz, 0.0);
                const rim = @max(1.0 - @abs(c.n.z), 0.0);
                const spec = ndl * ndl * ndl * ndl * ndl * ndl * 0.75;
                const rr = std.math.clamp(0.08 * tint_r + ndl * tint_r + spec + rim * 0.25 * 0.90, 0.0, 1.0);
                const gg = std.math.clamp(0.08 * tint_g + ndl * tint_g + spec + rim * 0.14 * 0.30, 0.0, 1.0);
                const bb = std.math.clamp(0.10 * tint_b + ndl * tint_b + spec + rim * 0.22 * 0.95, 0.0, 1.0);
                nv4[ci] = .{
                    .xs = @intFromFloat(std.math.clamp(sx * 16.0, 0.0, 32700.0)),
                    .ys = @intFromFloat(std.math.clamp(sy * 16.0, 0.0, 32700.0)),
                    .zs = std.math.clamp(z * 0.08, 0.05, 0.99),
                    .inv_w = 1.0,
                    .v0 = bb, // BGR8888 byte 0 = Blue
                    .v1 = gg, // BGR8888 byte 1 = Green
                    .v2 = rr, // BGR8888 byte 2 = Red
                };
                z4[ci] = z;
            }

            const idx_pairs = [2][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
            for (idx_pairs) |tp| {
                if (tri_cnt.* >= tris.len) return;
                const a = nv4[tp[0]];
                const b = nv4[tp[1]];
                const c = nv4[tp[2]];
                // 2D screen-space backface cull!
                const cross = (@as(i32, b.xs) - @as(i32, a.xs)) * (@as(i32, c.ys) - @as(i32, a.ys)) -
                    (@as(i32, b.ys) - @as(i32, a.ys)) * (@as(i32, c.xs) - @as(i32, a.xs));
                if (cross >= 0) continue;
                tris[tri_cnt.*] = .{
                    .z_avg = (z4[tp[0]] + z4[tp[1]] + z4[tp[2]]) * 0.3333,
                    .v = .{ a, b, c },
                };
                tri_cnt.* += 1;
            }
        }
    }
}

/// Hardware-render one full 1920x1080 3D frame across Core 1 (geometry) + all 12 VideoCore IV QPUs!
pub fn renderHardware3DFrame(fb_bus_addr: u32, width: u32, height: u32, t_rad: f32) bool {
    if (!info.available or fb_bus_addr == 0) return false;

    // 1. Pipelined Core 1 (OS-1) <-> VideoCore IV (12-QPU) double-buffered vertex handoff!
    //    Core 1 computes frame N+1 into buffer (1 - cur) WHILE all 12 GPU QPUs rasterize frame N from buffer (cur)!
    var render_buf_idx: u32 = 0;
    var tri_cnt: u32 = 0;
    if (!c1_primed) {
        // Prime buffer 0 on first frame and immediately kick Core 1 for frame 1 into buffer 1!
        tri_cnt = buildGeometryIntoBuf(0, width, height, t_rad);
        c1_out_tris[0] = tri_cnt;
        c1_active_buf = 0;
        c1_primed = true;
        render_buf_idx = 0;
        // Kick Core 1 asynchronously for next frame (buffer 1)
        c1_job_angle = t_rad + 0.025;
        @atomicStore(u32, &c1_job_w, width, .release);
        @atomicStore(u32, &c1_job_h, height, .release);
        @atomicStore(u32, &c1_job_buf, 1, .release);
        hw.dsb();
        @atomicStore(u32, &c1_req_seq, @atomicLoad(u32, &c1_req_seq, .acquire) +% 1, .release);
    } else {
        // Wait briefly (normally already 100% done in <0.5ms!) for Core 1's pre-built buffer
        const target_seq = @atomicLoad(u32, &c1_req_seq, .acquire);
        const w0 = hw.nowUs();
        while (@atomicLoad(u32, &c1_done_seq, .acquire) != target_seq) {
            if ((hw.nowUs() -% w0) > 10_000) {
                // Fallback if Core 1 wasn't scheduled (e.g. single-core)
                const fb_b = @atomicLoad(u32, &c1_job_buf, .acquire) & 1;
                c1_out_tris[fb_b] = buildGeometryIntoBuf(fb_b, width, height, t_rad);
                @atomicStore(u32, &c1_done_seq, target_seq, .release);
                break;
            }
            asm volatile ("nop");
        }
        render_buf_idx = @atomicLoad(u32, &c1_job_buf, .acquire) & 1;
        tri_cnt = @atomicLoad(u32, &c1_out_tris[render_buf_idx], .acquire);

        // Immediately kick Core 1 to compute frame N+1 into the OTHER vertex buffer while V3D renders this one!
        const next_buf: u32 = 1 - render_buf_idx;
        c1_job_angle = t_rad + 0.025;
        @atomicStore(u32, &c1_job_w, width, .release);
        @atomicStore(u32, &c1_job_h, height, .release);
        @atomicStore(u32, &c1_job_buf, next_buf, .release);
        hw.dsb();
        @atomicStore(u32, &c1_req_seq, target_seq +% 1, .release);
    }

    writeNvStateForBuf(render_buf_idx);
    const vidx: usize = @as(usize, tri_cnt) * 3;
    info.last_tris = tri_cnt;

    const tiles_w: u8 = @intCast((width + 63) / 64);
    const tiles_h: u8 = @intCast((height + 63) / 64);

    // 2. Build Tile Binning Control List (CT0)
    var bcl: ClWriter = .{ .base = @ptrFromInt(info.arena_arm + OFF_BIN_CL) };
    bcl.u8v(OP_TILE_BINNING_CFG);
    bcl.u32v(info.arena_bus + OFF_TILE_ALLOC);
    bcl.u32v(TILE_ALLOC_SIZE);
    bcl.u32v(info.arena_bus + OFF_TILE_STATE);
    bcl.u8v(tiles_w);
    bcl.u8v(tiles_h);
    bcl.u8v(0x04); // Auto-initialize Tile State Data Array!

    bcl.u8v(OP_START_TILE_BINNING);

    bcl.u8v(OP_CLIP_WINDOW);
    bcl.u16v(0);
    bcl.u16v(0);
    bcl.u16v(@truncate(width));
    bcl.u16v(@truncate(height));

    bcl.u8v(OP_CONFIG_BITS);
    bcl.u8v(0x03); // Forward + reverse facing enabled
    bcl.u8v(0x00);
    bcl.u8v(0x00);

    bcl.u8v(OP_VIEWPORT_OFFSET);
    bcl.i16v(0);
    bcl.i16v(0);

    bcl.u8v(OP_NV_SHADER_STATE);
    bcl.u32v(info.arena_bus + OFF_NV_STATE);

    bcl.u8v(OP_VERTEX_ARRAY_PRIMS);
    bcl.u8v(4); // GL_TRIANGLES
    bcl.u32v(@intCast(vidx));
    bcl.u32v(0);

    bcl.u8v(OP_FLUSH_ALL_STATE);
    bcl.u8v(OP_NOP);
    bcl.u8v(OP_HALT);

    // 3. Execute Binning Thread 0 (CT0) on VideoCore IV!
    const t0 = hw.nowUs();
    hw.write32(V3D_L2CACTL, (1 << 2) | (1 << 0));
    hw.write32(V3D_SLCACTL, 0x0F0F_0F0F);
    hw.write32(V3D_CT0CS, 1 << 15); // Reset CT0
    hw.write32(V3D_BFC, 1); // Clear binning flush count
    hw.dsb();
    hw.write32(V3D_CT0CA, info.arena_bus + OFF_BIN_CL);
    hw.write32(V3D_CT0EA, info.arena_bus + OFF_BIN_CL + @as(u32, @intCast(bcl.pos)));
    hw.dsb();

    while (hw.read32(V3D_BFC) == 0) {
        if ((hw.read32(V3D_CT0CS) & (1 << 3)) != 0 or (hw.nowUs() -% t0) > 30_000) {
            info.timeouts +%= 1;
            info.last_ct0cs = hw.read32(V3D_CT0CS);
            info.last_errstat = hw.read32(V3D_ERRSTAT);
            return false;
        }
    }
    info.last_bin_us = @intCast(hw.nowUs() -% t0);

    // 4. Build Tile Rendering Control List (CT1) -> rasterizes ALL tiles directly to 1920x1080 fb!
    var rcl: ClWriter = .{ .base = @ptrFromInt(info.arena_arm + OFF_REN_CL) };
    rcl.u8v(OP_CLEAR_COLORS);
    rcl.u32v(0xFF00_0000); // True OLED pure black clear color!
    rcl.u32v(0xFF00_0000);
    rcl.u32v(0x00FF_FFFF); // Z clear
    rcl.u8v(0x00);

    rcl.u8v(OP_TILE_RENDERING_CFG);
    rcl.u32v(fb_bus_addr);
    rcl.u16v(@truncate(width));
    rcl.u16v(@truncate(height));
    rcl.u8v(0x04); // RGBA8888 Linear Raster format (0x04 = non-HDR RGBA8888, linear memory!)
    rcl.u8v(0x00);

    // Initial dummy tile clear trigger
    rcl.u8v(OP_TILE_COORDS);
    rcl.u8v(0);
    rcl.u8v(0);
    rcl.u8v(OP_STORE_TILE_GEN);
    rcl.u16v(0);
    rcl.u32v(0);

    // Walk all 64x64 hardware tiles -> 12 QPUs shade every pixel in parallel!
    var ty: u8 = 0;
    while (ty < tiles_h) : (ty += 1) {
        var tx: u8 = 0;
        while (tx < tiles_w) : (tx += 1) {
            rcl.u8v(OP_TILE_COORDS);
            rcl.u8v(tx);
            rcl.u8v(ty);
            rcl.u8v(OP_BRANCH_SUB_LIST);
            const tile_idx: u32 = @as(u32, ty) * @as(u32, tiles_w) + @as(u32, tx);
            rcl.u32v(info.arena_bus + OFF_TILE_ALLOC + tile_idx * 32);
            if (tx + 1 == tiles_w and ty + 1 == tiles_h) {
                rcl.u8v(OP_STORE_MS_TILE_EOF);
            } else {
                rcl.u8v(OP_STORE_MS_TILE);
            }
        }
    }
    rcl.u8v(OP_NOP);

    // 5. Execute Rendering Thread 1 (CT1) across all 12 VideoCore IV QPUs!
    const t1 = hw.nowUs();
    hw.write32(V3D_L2CACTL, (1 << 2) | (1 << 0));
    hw.write32(V3D_SLCACTL, 0x0F0F_0F0F);
    hw.write32(V3D_CT1CS, 1 << 15);
    hw.write32(V3D_RFC, 1);
    hw.dsb();
    const rcl_start = info.arena_bus + OFF_REN_CL;
    const rcl_len: u32 = @intCast(rcl.pos);
    info.last_ct1_len = rcl_len;
    hw.write32(V3D_CT1CA, rcl_start);
    hw.write32(V3D_CT1EA, rcl_start + rcl_len);
    hw.dsb();

    while (hw.read32(V3D_RFC) == 0) {
        if ((hw.read32(V3D_CT1CS) & (1 << 3)) != 0 or (hw.nowUs() -% t1) > 30_000) {
            info.timeouts +%= 1;
            info.last_ct0cs = hw.read32(V3D_CT0CS);
            info.last_ct1cs = hw.read32(V3D_CT1CS);
            info.last_ct1_off = hw.read32(V3D_CT1CA) -% rcl_start;
            info.last_pcs = hw.read32(V3D_PCS);
            info.last_dbge = hw.read32(V3D_DBGE);
            info.last_fdbgs = hw.read32(V3D_FDBGS);
            info.last_errstat = hw.read32(V3D_ERRSTAT);
            return false;
        }
    }
    info.last_ren_us = @intCast(hw.nowUs() -% t1);
    info.last_ct0cs = hw.read32(V3D_CT0CS);
    info.last_ct1cs = hw.read32(V3D_CT1CS);
    info.last_ct1_off = hw.read32(V3D_CT1CA) -% rcl_start;
    info.last_pcs = hw.read32(V3D_PCS);
    info.last_dbge = hw.read32(V3D_DBGE);
    info.last_fdbgs = hw.read32(V3D_FDBGS);
    info.last_errstat = hw.read32(V3D_ERRSTAT);
    info.frames_rendered +%= 1;
    return true;
}

pub fn formatInfo(out: []u8) []const u8 {
    if (!info.available) {
        return std.fmt.bufPrint(out, "V3D GPU: offline (IDENT0=0x{X:0>8})\n", .{info.ident0}) catch out[0..0];
    }
    return std.fmt.bufPrint(
        out,
        "V3D GPU : VideoCore IV ONLINE! IDENT0=0x{X:0>8} IDENT1=0x{X:0>8} mode={d}\n" ++
            "CORES   : {d} slices x {d} QPUs = {d} QPUs ({d} SIMD lanes) | {d} TMUs/slice | VPM={d}KB @ {d}MHz\n" ++
            "ARENA   : bus=0x{X:0>8} arm=0x{X:0>8} (2 MB direct+coherent, ping-pong Core 1 <-> V3D)\n" ++
            "PERF    : frames={d} c1_frames={d} tris={d} c1_geom={d}us bin={d}us ren={d}us timeouts={d}\n" ++
            "REGS    : CT0CS=0x{X:0>8} CT1CS=0x{X:0>8} CT1={d}/{d} PCS=0x{X:0>4} DBGE=0x{X:0>8} FDBGS=0x{X:0>8} ERR=0x{X:0>8}\n",
        .{
            info.ident0,
            info.ident1,
            info.shader_mode,
            info.slices,
            info.qpus_per_slice,
            info.total_qpus,
            info.total_qpus * 16,
            info.tmus_per_slice,
            info.vpm_kb,
            info.v3d_hz / 1_000_000,
            info.arena_bus,
            info.arena_arm,
            info.frames_rendered,
            info.c1_frames,
            info.last_tris,
            info.last_c1_geom_us,
            info.last_bin_us,
            info.last_ren_us,
            info.timeouts,
            info.last_ct0cs,
            info.last_ct1cs,
            info.last_ct1_off,
            info.last_ct1_len,
            info.last_pcs,
            info.last_dbge,
            info.last_fdbgs,
            info.last_errstat,
        },
    ) catch out[0..0];
}

// Static opaque geometry in projection-scaled camera space. Only the original
// view is valid because the host resolved visibility before packing.
fn drawCorridor(buf: u32, w: u32, h: u32, angle: f32, mode: u32, start: u64) u32 {
    const Vertex = extern struct { x: f32, y: f32, z: f32, r: u8, g: u8, b: u8, pad: u8 };
    const data = @embedFile("corridor.bin");
    const count = data.len / @sizeOf(Vertex);
    if (data.len == 0 or data.len % 48 != 0 or count * @sizeOf(NvVertex) > vertex_bytes)
        @compileError("invalid corridor mesh or vertex budget exceeded");
    const vertices: [*]align(1) const Vertex = @ptrCast(data.ptr);
    const dst: [*]volatile NvVertex = @ptrFromInt(info.arena_arm + OFF_VERTICES_0 + (buf & 1) * vertex_bytes);
    const hw16 = @as(f32, @floatFromInt(w)) * 8;
    const hh16 = @as(f32, @floatFromInt(h)) * 8;
    const lx = @sin(angle) * 0.65;
    const ly = @cos(angle * 1.6) * 0.22;
    for (vertices[0..count], 0..) |v, i| {
        const iz = 1.0 / v.z;
        const x = v.x * iz;
        const y = v.y * iz;
        const dx = (x - lx) * 1.78;
        const dy = y - ly;
        const cone = @max(0.0, 1.0 - 3.5 * (dx * dx + dy * dy));
        const gain = if (mode == 7) (0.56 + 2.2 * cone * cone) / 255.0 else 1.0 / 255.0;
        dst[i] = .{
            .xs = @intFromFloat((1.0 + x) * hw16 + 0.5),
            .ys = @intFromFloat((1.0 - y) * hh16 + 0.5),
            .zs = 1.0 - iz,
            .inv_w = 1,
            .v0 = @min(1.0, @as(f32, @floatFromInt(v.b)) * gain),
            .v1 = @min(1.0, @as(f32, @floatFromInt(v.g)) * gain),
            .v2 = @min(1.0, @as(f32, @floatFromInt(v.r)) * gain),
        };
    }
    hw.dsb();
    @atomicStore(u32, &info.last_c1_geom_us, @truncate(hw.nowUs() -% start), .monotonic);
    return count / 3;
}
