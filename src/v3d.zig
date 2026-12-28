//! REMOX Bare-Metal Broadcom VideoCore IV 3D GPU Driver (V3D @ 0x3FC0_0000)!
//! Zero Linux, zero OpenGL, zero Mesa, zero DRM — pure Amiga-style custom-chip banging:
//!   - Powers up the 12 VideoCore IV QPUs (3 slices x 4 QPUs = 192 parallel SIMD lanes!)
//!   - Builds raw Tile Binning (CT0) & Tile Rendering (CT1) Control Lists in coherent GPU RAM
//!   - Runs genuine 64-bit QPU Fragment Shader machine code directly on the 12 GPU cores!
//!   - Hardware-rasterizes 1920x1080 @ 60 FPS 3D Gouraud-shaded geometry straight to HDMI!

const std = @import("std");
const hw = @import("hw.zig");
const uhd = @import("uhd.zig");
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

// Program launches happen only on the desktop, after the last Core 1 job.
const layout = @import("storage_layout.zig");
var scene_data: []const u8 = &.{};
pub const default_program = "bin/doom3.prg";

pub fn loadProgram(path: []const u8) !void {
    if (!has_corridor) return error.NoRenderer;
    if (@atomicLoad(u32, &corridor_mode, .acquire) != 0 or
        @atomicLoad(u32, &c1_done_seq, .acquire) != @atomicLoad(u32, &c1_req_seq, .acquire)) return error.Busy;
    const memory: [*]u8 = @ptrFromInt(layout.scratch);
    const target: [*]u8 = @ptrFromInt(layout.mesh);
    const mesh = try @import("rpg.zig").loadProgram(path, memory[0..layout.scratch_bytes], target[0..layout.mesh_bytes]);
    if (!acquireScene()) return error.NoRenderer;
    if (!scene_api.validate(mesh.ptr, mesh.len, vertex_bytes / @sizeOf(NvVertex))) return error.BadMesh;
    scene_data = mesh;
    hw.dmb();
    log_mod.logFmt("P2D3: {s} loaded {d} mesh bytes from REMOXFS v3", .{ path, mesh.len });
}

// Memory map inside the coherent GPU arena (Mailbox ALLOC_MEM, MEM_FLAG_DIRECT | MEM_FLAG_COHERENT = 0x0C)
pub const has_corridor = @import("build_config").corridor;
const vertex_bytes = if (has_corridor) 1024 * 1024 else 512 * 1024;
const ARENA_SIZE: u32 = if (has_corridor) 4 * 1024 * 1024 else 3 * 1024 * 1024;
pub var corridor_mode: u32 = 0;
const OFF_TILE_ALLOC: u32 = 0x0000_0000; // 1 MB tile binning allocation pool
const TILE_ALLOC_SIZE: u32 = 0x0010_0000;
const OFF_TILE_STATE: u32 = 0x0010_0000; // 64 KB tile state, up to 30x30 tiles at 48 bytes each
const OFF_BIN_CL: u32 = 0x0011_0000; // 16 KB Binning Control List
const OFF_REN_CL: u32 = 0x0011_4000; // 32 KB Rendering Control List
const OFF_SHADER_CODE: u32 = 0x0011_C000; // 4 KB QPU Gouraud Fragment Shader code
const OFF_SHADER_SOLID: u32 = 0x0011_C800; // 2 KB QPU Solid Fragment Shader code
const OFF_NV_STATE: u32 = 0x0011_D000; // 4 KB NV Shader State Record (16-byte aligned)
const OFF_VERTICES_0: u32 = 0x0012_0000; // First vertex buffer
const OFF_VERTICES_1: u32 = OFF_VERTICES_0 + vertex_bytes; // Second vertex buffer

// NV Shaded Vertex format (exact 24 bytes per vertex, stride = 24, 3 varyings)
const abi = @import("service_abi.zig");
const NvVertex = abi.Vertex;
comptime {
    if (@sizeOf(NvVertex) != 24 or OFF_VERTICES_1 + vertex_bytes > ARENA_SIZE) @compileError("bad VC4 vertex layout");
}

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
    geometry_reuses: u32 = 0,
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

const scene_api: *const abi.Scenes = @ptrFromInt(abi.Role.scenes.constants());

// A prior geometry job must finish before changing code or the mesh.
pub fn acquireScene() bool {
    if (!hw.IS_ARMV7) return false;
    if (@atomicLoad(u32, &c1_done_seq, .acquire) != @atomicLoad(u32, &c1_req_seq, .acquire)) return false;
    if (!@import("matrix_services.zig").acquire(.scenes)) return false;
    if (@atomicLoad(u32, &corridor_mode, .acquire) == 0) return true;
    return scene_data.len > 0 and scene_api.validate(scene_data.ptr, scene_data.len, vertex_bytes / @sizeOf(NvVertex));
}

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
// A fixed camera and fixed light can share the immutable VC4 vertex
// buffer across frames. Rebuild whenever the scene or viewport changes.
var static_view: ?struct { w: u32, h: u32, tris: u32 } = null;

fn buildGeometryIntoBuf(buf_idx: u32, width: u32, height: u32, t_rad: f32) u32 {
    const t0 = hw.nowUs();
    const offset = if ((buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    const dst: [*]volatile NvVertex = @ptrFromInt(info.arena_arm + offset);
    const mode = @atomicLoad(u32, &corridor_mode, .acquire);
    const tri_cnt = scene_api.draw(dst, width, height, t_rad, mode, scene_data.ptr, scene_data.len);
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
    static_view = null;
    c1_primed = false;
    c1_active_buf = 0;
}

/// Hardware-render one full 1920x1080 3D frame across Core 1 (geometry) + all 12 VideoCore IV QPUs!
pub fn renderHardware3DFrame(fb_bus_addr: u32, width: u32, height: u32, t_rad: f32) bool {
    if (!info.available or fb_bus_addr == 0) return false;

    // 1. Pipelined Core 1 (OS-1) <-> VideoCore IV (12-QPU) double-buffered vertex handoff!
    //    Core 1 computes frame N+1 into buffer (1 - cur) WHILE all 12 GPU QPUs rasterize frame N from buffer (cur)!
    var render_buf_idx: u32 = 0;
    var tri_cnt: u32 = 0;
    const pending = @atomicLoad(u32, &c1_req_seq, .acquire) != @atomicLoad(u32, &c1_done_seq, .acquire);
    const fixed_view = has_corridor and @atomicLoad(u32, &corridor_mode, .acquire) == 6;
    if (!fixed_view) static_view = null;
    if (fixed_view) {
        c1_primed = false;
        if (pending) return false;
        if (static_view != null and static_view.?.w == width and static_view.?.h == height) {
            tri_cnt = static_view.?.tris;
            info.geometry_reuses +%= 1;
            @atomicStore(u32, &info.last_c1_geom_us, 0, .monotonic);
        } else {
            tri_cnt = buildGeometryIntoBuf(0, width, height, t_rad);
            static_view = .{ .w = width, .h = height, .tris = tri_cnt };
        }
    } else if (!@import("smp.zig").isCoreOnline(1)) {
        if (pending) return false;
        tri_cnt = buildGeometryIntoBuf(0, width, height, t_rad);
    } else if (!c1_primed) {
        if (pending) return false;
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
            // The producer owns its buffer until completion. A slow job
            // may drop a frame, but Core 0 must never write the same buffer.
            if ((hw.nowUs() -% w0) > @import("foundation_policy.zig").geometry_timeout_us) return false;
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

    return submitTriangles(fb_bus_addr, width, height, render_buf_idx, tri_cnt, 0, .{ 0, 0 });
}

/// The service may fill vertices only. Command lists, shaders, device
/// addresses, and timeout handling remain in the Matrix driver.
pub fn renderPlayerFrame(bus: u32, w: u32, h: u32, draw: abi.Scene) bool {
    if (!info.available or bus == 0 or w != 1920 or h != 1080) return false;
    if (@atomicLoad(u32, &c1_req_seq, .acquire) != @atomicLoad(u32, &c1_done_seq, .acquire)) return false;
    resetAsyncPipeline();
    const start = hw.nowUs();
    const capacity = vertex_bytes / @sizeOf(NvVertex);
    const count = draw(@ptrFromInt(info.arena_arm + OFF_VERTICES_0), capacity, w, h);
    if (count == 0 or count > capacity or count % 3 != 0) return false;
    hw.dsb();
    @atomicStore(u32, &info.last_c1_geom_us, @truncate(hw.nowUs() -% start), .monotonic);
    const saved = info.shader_mode;
    info.shader_mode = 0;
    defer info.shader_mode = saved;
    return submitTriangles(bus, w, h, 0, @intCast(count / 3), (w - h * 4 / 3) / 2, .{ 0, 0 });
}

/// Render exactly one pose. Each pass covers a different 1920x1080
/// section of the 3840x2160 camera, without resizing or reprojecting.
pub fn renderUhdStill(vertices: []const NvVertex) bool {
    if (!info.available or @atomicLoad(u32, &corridor_mode, .acquire) != 0) return false;
    if (@atomicLoad(u32, &c1_req_seq, .acquire) != @atomicLoad(u32, &c1_done_seq, .acquire)) return false;
    resetAsyncPipeline();
    const saved = info.shader_mode;
    info.shader_mode = 0;
    defer info.shader_mode = saved;
    if (vertices.len == 0 or vertices.len % 3 != 0 or vertices.len > vertex_bytes / @sizeOf(NvVertex)) return false;
    const n: u32 = @intCast(vertices.len / 3);
    const dst: [*]volatile NvVertex = @ptrFromInt(info.arena_arm + OFF_VERTICES_0);
    for (vertices, 0..) |v, i| dst[i] = v;
    hw.dsb();
    const frame: [*]u32 = @ptrFromInt(uhd.base);
    const scratch: [*]const u32 = @ptrFromInt(uhd.tile);
    var bin: u32 = 0;
    var render: u32 = 0;
    for (0..4) |q| {
        const origin: [2]i16 = .{
            if (q & 1 == 0) uhd.half_w * 16 else 0,
            if (q < 2) uhd.half_h * 16 else 0,
        };
        if (!submitTriangles(hw.toBusUncached(uhd.tile), uhd.half_w, uhd.half_h, 0, n, 0, origin)) return false;
        bin += info.last_bin_us;
        render += info.last_ren_us;
        hw.dsb();
        @import("multikernel.zig").beat(0);
        uhd.store(@intCast(q), frame[0 .. uhd.page_bytes / 4], scratch[0 .. uhd.tile_bytes / 4]);
        hw.dsb();
    }
    info.last_bin_us = bin;
    info.last_ren_us = render;
    return true;
}

fn submitTriangles(fb_bus_addr: u32, width: u32, height: u32, render_buf_idx: u32, tri_cnt: u32, margin: u32, origin: [2]i16) bool {
    // A native animation bins only the changing square, but stores its
    // tiles into full-pitch 4K pages. The rest of each page is persistent.
    const live = width == uhd.live_size and height == uhd.live_size;
    if (live) {
        if (fb_bus_addr != hw.toBusUncached(uhd.base + uhd.live_offset) and
            fb_bus_addr != hw.toBusUncached(uhd.back + uhd.live_offset)) return false;
    } else if (width > uhd.half_w or height > uhd.half_h) return false;
    if (tri_cnt > vertex_bytes / (@sizeOf(NvVertex) * 3)) return false;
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
    bcl.u16v(@intCast(margin));
    bcl.u16v(0);
    bcl.u16v(@truncate(width - 2 * margin));
    bcl.u16v(@truncate(height));

    bcl.u8v(OP_CONFIG_BITS);
    bcl.u8v(0x03); // Forward + reverse facing enabled
    bcl.u8v(0x00);
    bcl.u8v(0x00);

    bcl.u8v(OP_VIEWPORT_OFFSET);
    bcl.i16v(origin[0]);
    bcl.i16v(origin[1]);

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
    rcl.u16v(if (live) uhd.width else @truncate(width));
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
