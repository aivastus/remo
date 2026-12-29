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

// ============================================================================
// Broadcom VideoCore IV 64-bit QPU Comptime Assembler (VideoCoreIV-AG100-R)
// ============================================================================
const QpuSig = struct {
    const NONE: u32 = 1;
    const THRSW: u32 = 2;
    const THREND: u32 = 3;
    const SBWAIT: u32 = 4;
    const SBDONE: u32 = 5;
    const LDTMU0: u32 = 10;
    const SMALL_IMM: u32 = 13;
};
const QpuAdd = struct {
    const NOP: u32 = 0;
    const FADD: u32 = 1;
    const OR: u32 = 21;
};
const QpuMul = struct {
    const NOP: u32 = 0;
    const FMUL: u32 = 1;
    const V8MIN: u32 = 4;
};
const QpuMux = struct {
    const R0: u32 = 0;
    const R1: u32 = 1;
    const R2: u32 = 2;
    const R3: u32 = 3;
    const R4: u32 = 4;
    const R5: u32 = 5;
    const REGA: u32 = 6;
    const REGB: u32 = 7;
};
const QpuReg = struct {
    const R0: u32 = 32;
    const R1: u32 = 33;
    const R2: u32 = 34;
    const R3: u32 = 35;
    const VARY: u32 = 35;
    const NOP: u32 = 39;
    const TLBZ: u32 = 44;
    const TLBC: u32 = 46;
    const TMU0_S: u32 = 56;
    const TMU0_T: u32 = 57;
};

const QpuAlu = struct {
    sig: u32 = QpuSig.NONE,
    unpack: u32 = 0,
    pm: u32 = 0,
    pack: u32 = 0,
    cond_add: u32 = 0, // 0=never, 1=always
    cond_mul: u32 = 0,
    ws: u32 = 0,
    waddr_add: u32 = QpuReg.NOP,
    waddr_mul: u32 = QpuReg.NOP,
    op_mul: u32 = QpuMul.NOP,
    op_add: u32 = QpuAdd.NOP,
    raddr_a: u32 = QpuReg.NOP,
    raddr_b: u32 = QpuReg.NOP,
    add_a: u32 = 0,
    add_b: u32 = 0,
    mul_a: u32 = 0,
    mul_b: u32 = 0,
};

fn qpuEmit(a: QpuAlu) [2]u32 {
    const lo: u32 =
        (a.op_mul << 29) |
        (a.op_add << 24) |
        (a.raddr_a << 18) |
        (a.raddr_b << 12) |
        (a.add_a << 9) |
        (a.add_b << 6) |
        (a.mul_a << 3) |
        a.mul_b;
    const hi: u32 =
        (a.sig << 28) |
        (a.unpack << 25) |
        (a.pm << 24) |
        (a.pack << 20) |
        (a.cond_add << 17) |
        (a.cond_mul << 14) |
        (a.ws << 12) |
        (a.waddr_add << 6) |
        a.waddr_mul;
    return .{ lo, hi };
}

// Verify our comptime QPU assembler bit-for-bit against silicon-verified instructions!
comptime {
    const chk_tlbc = qpuEmit(.{
        .sig = QpuSig.THREND,
        .cond_add = 1,
        .waddr_add = QpuReg.TLBC,
        .op_add = QpuAdd.OR,
        .add_a = QpuMux.R3,
        .add_b = QpuMux.R3,
    });
    if (chk_tlbc[0] != 0x159e76c0 or chk_tlbc[1] != 0x30020ba7) @compileError("QPU assembler mismatch on tlbc");
    const chk_tlbz = qpuEmit(.{
        .cond_add = 1,
        .waddr_add = QpuReg.TLBZ,
        .op_add = QpuAdd.OR,
        .raddr_b = 15,
        .add_a = QpuMux.REGB,
        .add_b = QpuMux.REGB,
    });
    if (chk_tlbz[0] != 0x159cffc0 or chk_tlbz[1] != 0x10020b27) @compileError("QPU assembler mismatch on tlbz");
}

// 20-instruction (160-byte) 64-bit QPU Perspective-Correct Bilinear TMU0 Textured + Hardware 24-bit Z-Buffer Shader!
// Vertex varyings (NvVertexTex, 5 floats): v0=B, v1=G, v2=R, v3=U, v4=V; inv_w = 1/z -> ra15 = W!
// Fetches 512x512 RGBA32R bilinear-filtered texel via Hardware TMU0 (t0t/t0s -> ldtmu0 -> r4),
// multiplies texel RGB by dynamic per-vertex/flashlight lighting, tests+writes Hardware Z (tlbz), writes tlbc!
const QPU_TEX_Z_SHADER = blk: {
    const insns = [_][2]u32{
        // 0: fmul r0, ra15, vary (v0 = B * W); mov r3.8d, 1.0 (small imm 0x20 = 1.0f -> wait: use regfile B=vary so set r3.8d later!)
        qpuEmit(.{ .cond_mul = 1, .waddr_mul = QpuReg.R0, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 1: fadd r0, r0, r5 (r0 = B); fmul r1, ra15, vary (v1 = G * W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R0, .waddr_mul = QpuReg.R1, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R0, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 2: fadd r1, r1, r5 (r1 = G); fmul r2, ra15, vary (v2 = R * W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R1, .waddr_mul = QpuReg.R2, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R1, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 3: fadd r2, r2, r5 (r2 = R); mov rb0, r0 (save B -> rb0! ws=0 -> waddr_mul writes regfile B!)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R2, .waddr_mul = 0, .op_add = QpuAdd.FADD, .op_mul = QpuMul.V8MIN, .add_a = QpuMux.R2, .add_b = QpuMux.R5, .mul_a = QpuMux.R0, .mul_b = QpuMux.R0 }),
        // 4: mov ra1, r1 (save G -> ra1); fmul r0, ra15, vary (v3 = U * W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = 1, .waddr_mul = QpuReg.R0, .op_add = QpuAdd.OR, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R1, .add_b = QpuMux.R1, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 5: fadd r0, r0, r5 (r0 = U); mov rb2, r2 (save R -> rb2)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R0, .waddr_mul = 2, .op_add = QpuAdd.FADD, .op_mul = QpuMul.V8MIN, .add_a = QpuMux.R0, .add_b = QpuMux.R5, .mul_a = QpuMux.R2, .mul_b = QpuMux.R2 }),
        // 6: mov r3.8d, 1.0 (small imm 0x20 = 1.0f); nop -- wait: do v4 = V * W first!
        qpuEmit(.{ .cond_mul = 1, .waddr_mul = QpuReg.R1, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 7: fadd t0t, r1, r5 (push perspective-correct V -> TMU0 T!)
        qpuEmit(.{ .cond_add = 1, .waddr_add = QpuReg.TMU0_T, .op_add = QpuAdd.FADD, .add_a = QpuMux.R1, .add_b = QpuMux.R5 }),
        // 8: mov t0s, r0 (push perspective-correct U -> TMU0 S & FIRE HARDWARE BILINEAR FETCH!)
        qpuEmit(.{ .cond_add = 1, .waddr_add = QpuReg.TMU0_S, .op_add = QpuAdd.OR, .add_a = QpuMux.R0, .add_b = QpuMux.R0 }),
        // 9: mov r3.8d, 1.0 (small imm 0x20 = 1.0f, sets alpha=255 while TMU0 fetches!)
        qpuEmit(.{ .sig = QpuSig.SMALL_IMM, .pm = 1, .pack = 7, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .raddr_b = 0x20, .mul_a = QpuMux.REGB, .mul_b = QpuMux.REGB }),
        // 10: nop (2-instruction gap after t0s required by VC4 TMU pipeline before ldtmu0!)
        qpuEmit(.{}),
        // 11: ldtmu0 -> pops bilinear RGBA8888 texel into r4!
        qpuEmit(.{ .sig = QpuSig.LDTMU0 }),
        // 11: fmul r0, rb0, r4.8a (light_B * tex_B; pm=1, unpack=4 -> r4.8a!)
        qpuEmit(.{ .pm = 1, .unpack = 4, .cond_mul = 1, .waddr_mul = QpuReg.R0, .op_mul = QpuMul.FMUL, .raddr_b = 0, .mul_a = QpuMux.REGB, .mul_b = QpuMux.R4 }),
        // 12: fmul r1, ra1, r4.8b (light_G * tex_G; pm=1, unpack=5 -> r4.8b!)
        qpuEmit(.{ .pm = 1, .unpack = 5, .cond_mul = 1, .waddr_mul = QpuReg.R1, .op_mul = QpuMul.FMUL, .raddr_a = 1, .mul_a = QpuMux.REGA, .mul_b = QpuMux.R4 }),
        // 13: fmul r2, rb2, r4.8c (light_R * tex_R; pm=1, unpack=6 -> r4.8c!)
        qpuEmit(.{ .pm = 1, .unpack = 6, .cond_mul = 1, .waddr_mul = QpuReg.R2, .op_mul = QpuMul.FMUL, .raddr_b = 2, .mul_a = QpuMux.REGB, .mul_b = QpuMux.R4 }),
        // 14: mov r3.8a, r0; sbwait (pack B & acquire tile scoreboard!)
        qpuEmit(.{ .sig = QpuSig.SBWAIT, .pm = 1, .pack = 4, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R0, .mul_b = QpuMux.R0 }),
        // 15: mov r3.8b, r1 (pack G)
        qpuEmit(.{ .pm = 1, .pack = 5, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R1, .mul_b = QpuMux.R1 }),
        // 16: mov r3.8c, r2 (pack R)
        qpuEmit(.{ .pm = 1, .pack = 6, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R2, .mul_b = QpuMux.R2 }),
        // 17: mov tlbz, rb15 (Hardware 24-bit Z-test + Z-update!)
        qpuEmit(.{ .cond_add = 1, .waddr_add = QpuReg.TLBZ, .op_add = QpuAdd.OR, .raddr_b = 15, .add_a = QpuMux.REGB, .add_b = QpuMux.REGB }),
        // 18: mov tlbc, r3; thrend
        qpuEmit(.{ .sig = QpuSig.THREND, .cond_add = 1, .waddr_add = QpuReg.TLBC, .op_add = QpuAdd.OR, .add_a = QpuMux.R3, .add_b = QpuMux.R3 }),
        // 19: nop
        qpuEmit(.{}),
        // 20: nop; sbdone
        qpuEmit(.{ .sig = QpuSig.SBDONE }),
    };
    var out: [insns.len * 2]u32 = undefined;
    for (insns, 0..) |p, idx| {
        out[idx * 2] = p[0];
        out[idx * 2 + 1] = p[1];
    }
    break :blk out;
};

// 23-instruction 2-Thread Interleaved Multi-Threaded QPU TMU0 Textured + Hardware 24-bit Z-Buffer Shader!
// Runs 24 hardware threads (384 virtual SIMD lanes!) across all 12 VideoCore IV QPUs:
// Issues `THRSW` right after `t0s` so Thread B executes ALU/varying math with ZERO stalls while Thread A's
// bilinear T-format TMU0 lookup fetches from L2/DRAM! All live state sits in regfiles `rb0, ra1, rb2` (< 16).
const QPU_TEX_Z_MT_SHADER = blk: {
    const insns = [_][2]u32{
        // 0: fmul r0, ra15, vary (v0 = B * W)
        qpuEmit(.{ .cond_mul = 1, .waddr_mul = QpuReg.R0, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 1: fadd r0, r0, r5 (B); fmul r1, ra15, vary (v1 = G * W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R0, .waddr_mul = QpuReg.R1, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R0, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 2: fadd r1, r1, r5 (G); fmul r2, ra15, vary (v2 = R * W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R1, .waddr_mul = QpuReg.R2, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R1, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 3: fadd r2, r2, r5 (R); mov rb0, r0 (save B -> rb0, preserved across THRSW!)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R2, .waddr_mul = 0, .op_add = QpuAdd.FADD, .op_mul = QpuMul.V8MIN, .add_a = QpuMux.R2, .add_b = QpuMux.R5, .mul_a = QpuMux.R0, .mul_b = QpuMux.R0 }),
        // 4: mov ra1, r1 (save G -> ra1); fmul r0, ra15, vary (v3 = U * W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = 1, .waddr_mul = QpuReg.R0, .op_add = QpuAdd.OR, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R1, .add_b = QpuMux.R1, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 5: fadd r0, r0, r5 (U); mov rb2, r2 (save R -> rb2)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R0, .waddr_mul = 2, .op_add = QpuAdd.FADD, .op_mul = QpuMul.V8MIN, .add_a = QpuMux.R0, .add_b = QpuMux.R5, .mul_a = QpuMux.R2, .mul_b = QpuMux.R2 }),
        // 6: fmul r1, ra15, vary (v4 = V * W)
        qpuEmit(.{ .cond_mul = 1, .waddr_mul = QpuReg.R1, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 7: fadd t0t, r1, r5 (push V -> TMU0 T)
        qpuEmit(.{ .cond_add = 1, .waddr_add = QpuReg.TMU0_T, .op_add = QpuAdd.FADD, .add_a = QpuMux.R1, .add_b = QpuMux.R5 }),
        // 8: mov t0s, r0; thrsw (fire TMU0 fetch & hide memory latency via hardware 2-thread switch!)
        qpuEmit(.{ .sig = QpuSig.THRSW, .cond_add = 1, .waddr_add = QpuReg.TMU0_S, .op_add = QpuAdd.OR, .add_a = QpuMux.R0, .add_b = QpuMux.R0 }),
        // 9: nop (THRSW delay slot 1)
        qpuEmit(.{}),
        // 10: nop (THRSW delay slot 2 -> switches to peer QPU thread!)
        qpuEmit(.{}),
        // 11: ldtmu0 -> texel is already ready in TMU0 FIFO, pops into r4 with 0 stall cycles!
        qpuEmit(.{ .sig = QpuSig.LDTMU0 }),
        // 12: fmul r0, rb0, r4.8a (light_B * tex_B)
        qpuEmit(.{ .pm = 1, .unpack = 4, .cond_mul = 1, .waddr_mul = QpuReg.R0, .op_mul = QpuMul.FMUL, .raddr_b = 0, .mul_a = QpuMux.REGB, .mul_b = QpuMux.R4 }),
        // 13: fmul r1, ra1, r4.8b (light_G * tex_G)
        qpuEmit(.{ .pm = 1, .unpack = 5, .cond_mul = 1, .waddr_mul = QpuReg.R1, .op_mul = QpuMul.FMUL, .raddr_a = 1, .mul_a = QpuMux.REGA, .mul_b = QpuMux.R4 }),
        // 14: fmul r2, rb2, r4.8c (light_R * tex_R)
        qpuEmit(.{ .pm = 1, .unpack = 6, .cond_mul = 1, .waddr_mul = QpuReg.R2, .op_mul = QpuMul.FMUL, .raddr_b = 2, .mul_a = QpuMux.REGB, .mul_b = QpuMux.R4 }),
        // 15: mov r3.8d, 1.0 (alpha=255, set AFTER THRSW since accumulators aren't saved across thread switch!)
        qpuEmit(.{ .sig = QpuSig.SMALL_IMM, .pm = 1, .pack = 7, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .raddr_b = 0x20, .mul_a = QpuMux.REGB, .mul_b = QpuMux.REGB }),
        // 16: mov r3.8a, r0; sbwait (pack B & lock tile scoreboard!)
        qpuEmit(.{ .sig = QpuSig.SBWAIT, .pm = 1, .pack = 4, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R0, .mul_b = QpuMux.R0 }),
        // 17: mov r3.8b, r1 (pack G)
        qpuEmit(.{ .pm = 1, .pack = 5, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R1, .mul_b = QpuMux.R1 }),
        // 18: mov r3.8c, r2 (pack R)
        qpuEmit(.{ .pm = 1, .pack = 6, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R2, .mul_b = QpuMux.R2 }),
        // 19: mov tlbz, rb15 (Hardware 24-bit Z-test + Z-update!)
        qpuEmit(.{ .cond_add = 1, .waddr_add = QpuReg.TLBZ, .op_add = QpuAdd.OR, .raddr_b = 15, .add_a = QpuMux.REGB, .add_b = QpuMux.REGB }),
        // 20: mov tlbc, r3; thrend
        qpuEmit(.{ .sig = QpuSig.THREND, .cond_add = 1, .waddr_add = QpuReg.TLBC, .op_add = QpuAdd.OR, .add_a = QpuMux.R3, .add_b = QpuMux.R3 }),
        // 21: nop
        qpuEmit(.{}),
        // 22: nop; sbdone
        qpuEmit(.{ .sig = QpuSig.SBDONE }),
    };
    var out: [insns.len * 2]u32 = undefined;
    for (insns, 0..) |p, idx| {
        out[idx * 2] = p[0];
        out[idx * 2 + 1] = p[1];
    }
    break :blk out;
};

// 15-instruction Perspective-Correct 5-Varying UV-Test + Hardware Z Shader (ZERO TMU0, isolates perspective vs TMU0!)
const QPU_UV_TEST_SHADER = blk: {
    const insns = [_][2]u32{
        // 0: fmul r0, ra15, vary (B*W)
        qpuEmit(.{ .cond_mul = 1, .waddr_mul = QpuReg.R0, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 1: fadd r0, r0, r5; fmul r1, ra15, vary (G*W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R0, .waddr_mul = QpuReg.R1, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R0, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 2: fadd r1, r1, r5; fmul r2, ra15, vary (R*W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R1, .waddr_mul = QpuReg.R2, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R1, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 3: fadd r2, r2, r5; fmul r0, ra15, vary (U*W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R2, .waddr_mul = QpuReg.R0, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R2, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 4: fadd r0, r0, r5 (U); fmul r1, ra15, vary (V*W)
        qpuEmit(.{ .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R0, .waddr_mul = QpuReg.R1, .op_add = QpuAdd.FADD, .op_mul = QpuMul.FMUL, .raddr_a = 15, .raddr_b = QpuReg.VARY, .add_a = QpuMux.R0, .add_b = QpuMux.R5, .mul_a = QpuMux.REGA, .mul_b = QpuMux.REGB }),
        // 5: fadd r1, r1, r5 (V); mov r3.8d, 1.0
        qpuEmit(.{ .sig = QpuSig.SMALL_IMM, .pm = 1, .pack = 7, .cond_add = 1, .cond_mul = 1, .waddr_add = QpuReg.R1, .waddr_mul = QpuReg.R3, .op_add = QpuAdd.FADD, .op_mul = QpuMul.V8MIN, .raddr_b = 0x20, .add_a = QpuMux.R1, .add_b = QpuMux.R5, .mul_a = QpuMux.REGB, .mul_b = QpuMux.REGB }),
        // 6: sbwait; mov r3.8a, r0 (B = U)
        qpuEmit(.{ .sig = QpuSig.SBWAIT, .pm = 1, .pack = 4, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R0, .mul_b = QpuMux.R0 }),
        // 7: mov r3.8b, r1 (G = V)
        qpuEmit(.{ .pm = 1, .pack = 5, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R1, .mul_b = QpuMux.R1 }),
        // 8: mov r3.8c, r2 (R = light_R)
        qpuEmit(.{ .pm = 1, .pack = 6, .cond_mul = 1, .waddr_mul = QpuReg.R3, .op_mul = QpuMul.V8MIN, .mul_a = QpuMux.R2, .mul_b = QpuMux.R2 }),
        // 9: mov tlbz, rb15
        qpuEmit(.{ .cond_add = 1, .waddr_add = QpuReg.TLBZ, .op_add = QpuAdd.OR, .raddr_b = 15, .add_a = QpuMux.REGB, .add_b = QpuMux.REGB }),
        // 10: mov tlbc, r3; thrend
        qpuEmit(.{ .sig = QpuSig.THREND, .cond_add = 1, .waddr_add = QpuReg.TLBC, .op_add = QpuAdd.OR, .add_a = QpuMux.R3, .add_b = QpuMux.R3 }),
        // 11: nop
        qpuEmit(.{}),
        // 12: nop; sbdone
        qpuEmit(.{ .sig = QpuSig.SBDONE }),
    };
    var out: [insns.len * 2]u32 = undefined;
    for (insns, 0..) |p, idx| {
        out[idx * 2] = p[0];
        out[idx * 2 + 1] = p[1];
    }
    break :blk out;
};

// Silicon-verified 9-instruction (72-byte) 64-bit QPU Gouraud Fragment Shader (no Z-buffer, for legacy sorted scenes)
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

// 10-instruction (80-byte) 64-bit QPU Hardware Z-Buffer Fragment Shader!
// Writes hardware-interpolated 24-bit fragment depth `rb15` -> `tlbz` (waddr=44) before `tlbc` (waddr=46)
// so VideoCore IV's Tile Buffer performs exact per-pixel hardware Z-test & Z-update across all 192 SIMD lanes!
const QPU_GOURAUD_Z_SHADER = [_]u32{
    0x958e0dbf, 0xd1724823, // mov r0, vary; mov r3.8d, 1.0
    0x818e7176, 0x40024821, // fadd r0, r0, r5; mov r1, vary; sbwait
    0x818e7376, 0x10024862, // fadd r1, r1, r5; mov r2, vary
    0x819e7540, 0x114248a3, // fadd r2, r2, r5; mov r3.8a, r0
    0x809e7009, 0x115049e3, // nop; mov r3.8b, r1
    0x809e7012, 0x116049e3, // nop; mov r3.8c, r2
    0x159cffc0, 0x10020b27, // mov tlbz, rb15; nop  (Hardware 24-bit Z-Buffer test + update!)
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
const vertex_bytes = 1024 * 1024;
const ARENA_SIZE: u32 = 5 * 1024 * 1024; // 5 MB (includes 1 MB 512x512 RGBA32R Hardware TMU0 Texture Atlas!)
pub var corridor_mode: u32 = 0;
const OFF_TILE_ALLOC: u32 = 0x0000_0000; // 1 MB tile binning allocation pool
const TILE_ALLOC_SIZE: u32 = 0x0010_0000;
const OFF_TILE_STATE: u32 = 0x0010_0000; // 64 KB tile state, up to 30x30 tiles at 48 bytes each
const OFF_BIN_CL: u32 = 0x0011_0000; // 16 KB Binning Control List
const OFF_REN_CL: u32 = 0x0011_4000; // 32 KB Rendering Control List
const OFF_SHADER_CODE: u32 = 0x0011_C000; // 1 KB QPU Gouraud Fragment Shader code
const OFF_SHADER_Z: u32 = 0x0011_C400; // 1 KB QPU Hardware Z-Buffer Fragment Shader code
const OFF_SHADER_SOLID: u32 = 0x0011_C800; // 1 KB QPU Solid Fragment Shader code
const OFF_SHADER_TEX_Z: u32 = 0x0011_CC00; // 512 B Single-Threaded QPU Hardware TMU0 Textured + Z Shader
const OFF_SHADER_TEX_MT: u32 = 0x0011_CD00; // 512 B 2-Thread Interleaved (THRSW) QPU TMU0 Textured + Z Shader!
const OFF_SHADER_UV_Z: u32 = 0x0011_CE00; // 512 B QPU 5-Varying Perspective UV-Test + Z Shader!
const OFF_NV_STATE: u32 = 0x0011_D000; // 4 KB NV Shader State Record (16-byte aligned)
const OFF_UNIFORMS: u32 = 0x0011_E000; // 4 KB QPU Uniforms (TMU0 Config P0, P1)
const OFF_VERTICES_0: u32 = 0x0012_0000; // First vertex buffer (1 MB)
const OFF_VERTICES_1: u32 = OFF_VERTICES_0 + vertex_bytes; // Second vertex buffer (1 MB -> ends 0x320000)
const OFF_TEX_ATLAS: u32 = 0x0034_0000; // 4 KB-aligned 512x512 Linear RGBA32R Hardware TMU0 Texture Atlas (1 MB)!

// NV Shaded Vertex format (exact 24 bytes per vertex, stride = 24, 3 varyings)
const abi = @import("service_abi.zig");
const NvVertex = abi.Vertex;
// Textured NV Shaded Vertex format (exact 32 bytes per vertex, stride = 32, 5 varyings: B, G, R, U, V!)
pub const NvVertexTex = abi.NvVertexTex;
pub const TexBatch = abi.TexBatch;
var level_tex_count: u32 = 0;

/// Register a per-level pool of `count` (1..255) real Doom 3 T-Format RGBA32 textures (`tex_dim x tex_dim`)
/// with hardware GL_REPEAT wrapping into slots 1..count of OFF_UNIFORMS (slot 0 = core 512x512 atlas)!
pub fn setMultiTexPool(pool_arm: usize, count: u32, tex_dim: u32) void {
    if (!info.available) return;
    writeTexUniforms(); // Always keep slot 0 pointing to core 512x512 atlas!
    const n = @min(count, 255);
    level_tex_count = n;
    const unif: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_UNIFORMS);
    const tex_bytes: usize = @as(usize, tex_dim) * @as(usize, tex_dim) * 4;
    const type4: u32 = if (info.tex_mode == 1) 0 else (@as(u32, 1) << 31);
    const p1: u32 = type4 | ((tex_dim & 0x7FF) << 20) | ((tex_dim & 0x7FF) << 8) | (@as(u32, 1) << 4);
    const bus_hi: u32 = info.arena_bus & 0xC000_0000;
    for (0..n) |i| {
        const slot = i + 1;
        const bus = (@as(u32, @truncate(pool_arm + i * tex_bytes)) & 0x3FFF_FFFF) | bus_hi;
        const p0: u32 = bus & 0xFFFF_F000;
        unif[slot * 2 + 0] = p0;
        unif[slot * 2 + 1] = p1;
    }
    hw.dsb();
}
comptime {
    if (@sizeOf(NvVertex) != 24 or @sizeOf(NvVertexTex) != 32 or OFF_TEX_ATLAS + 512 * 512 * 4 > ARENA_SIZE) @compileError("bad VC4 arena layout");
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
    tex_mode: u8 = 1, // 0=RGBA32R linear, 1=T-format RGBA32 (default VC4 native!), 2=swapped P1/P0, 3=UV-test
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

pub fn setTexMode(mode: u8) void {
    info.tex_mode = mode;
    if (!info.available) return;
    writeTexUniforms();
}

fn writeTexUniforms() void {
    const unif: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_UNIFORMS);
    const tex_bus = info.arena_bus + OFF_TEX_ATLAS;
    // P0: BASE[31:12], CSWIZ=0, CMMODE=0, FLIPY=0, TYPE[7:4]=0, MIPLVLS[3:0]=0
    const p0: u32 = (tex_bus & 0xFFFF_F000);
    // P1: TYPE4[31] (0=T-format RGBA32, 1=Linear RGBA32R), H[30:20]=512, W[18:8]=512, MAGFILT[7]=0 (linear), MINFILT[6:4]=1 (linear, NO mipmap!), WRAP=0 (repeat)
    const type4: u32 = if (info.tex_mode == 1) 0 else (@as(u32, 1) << 31);
    const p1: u32 = type4 | (@as(u32, 512) << 20) | (@as(u32, 512) << 8) | (@as(u32, 1) << 4);
    if (info.tex_mode == 2) {
        unif[0] = p1;
        unif[1] = p0;
    } else {
        unif[0] = p0;
        unif[1] = p1;
    }
    hw.dsb();
}

fn writeNvStateForBuf(buf_idx: u32, enable_z: bool, textured: bool) void {
    const nv: [*]volatile u8 = @ptrFromInt(info.arena_arm + OFF_NV_STATE);
    const vtx_off: u32 = if ((buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    if (textured) {
        // Textured + Hardware Z-Buffer + Perspective-Correct Bilinear TMU0 Shader!
        // When shader_mode == 1 (default!), uses 2-Thread Interleaved QPU (`THRSW`, 24 threads = 384 SIMD lanes!)
        const use_mt = (info.shader_mode == 1 and info.tex_mode != 3);
        nv[0] = if (use_mt) 0x00 else 0x01;
        nv[1] = @sizeOf(NvVertexTex); // 32 bytes
        nv[2] = if (info.tex_mode == 3) 0 else 2; // 2 uniforms (P0, P1) for TMU0!
        nv[3] = 5; // 5 varyings (B, G, R, U, V)
        const sh_off: u32 = if (info.tex_mode == 3) OFF_SHADER_UV_Z else if (use_mt) OFF_SHADER_TEX_MT else OFF_SHADER_TEX_Z;
        writeU32LE(nv + 4, info.arena_bus + sh_off);
        writeU32LE(nv + 8, if (info.tex_mode == 3) 0 else info.arena_bus + OFF_UNIFORMS);
        writeU32LE(nv + 12, info.arena_bus + vtx_off);
    } else if (info.shader_mode == 2) {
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
        writeU32LE(nv + 4, info.arena_bus + (if (enable_z) OFF_SHADER_Z else OFF_SHADER_CODE));
        writeU32LE(nv + 8, 0);
        writeU32LE(nv + 12, info.arena_bus + vtx_off);
    }
    hw.dsb();
}

fn writeNvState() void {
    writeNvStateForBuf(0, false, false);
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
    const sh_z: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_Z);
    for (QPU_GOURAUD_Z_SHADER, 0..) |w, i| {
        sh_z[i] = w;
    }
    const sh_solid: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_SOLID);
    for (QPU_SOLID_SHADER, 0..) |w, i| {
        sh_solid[i] = w;
    }
    const sh_tex: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_TEX_Z);
    for (QPU_TEX_Z_SHADER, 0..) |w, i| {
        sh_tex[i] = w;
    }
    const sh_tex_mt: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_TEX_MT);
    for (QPU_TEX_Z_MT_SHADER, 0..) |w, i| {
        sh_tex_mt[i] = w;
    }
    const sh_uv: [*]volatile u32 = @ptrFromInt(info.arena_arm + OFF_SHADER_UV_Z);
    for (QPU_UV_TEST_SHADER, 0..) |w, i| {
        sh_uv[i] = w;
    }
    writeTexUniforms();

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

pub fn vertexBuffer(buf_idx: u32) [*]volatile NvVertex {
    const offset = if ((buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    return @ptrFromInt(info.arena_arm + offset);
}

pub fn texVertexBuffer(buf_idx: u32) [*]volatile NvVertexTex {
    const offset = if ((buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    return @ptrFromInt(info.arena_arm + offset);
}

pub fn texAtlasBuffer() [*]volatile u32 {
    return @ptrFromInt(info.arena_arm + OFF_TEX_ATLAS);
}

pub fn maxTriangles() u32 {
    return vertex_bytes / (@sizeOf(NvVertex) * 3);
}

pub fn maxTexTriangles() u32 {
    return vertex_bytes / (@sizeOf(NvVertexTex) * 3);
}

/// Direct bare-metal 12-QPU submission for engines that generate NvVertex triangles directly
/// into `vertexBuffer(buf_idx)` — unlocks Hardware 24-bit Tile Z-Buffer + Early-Z + Multi-Thread QPU!
pub fn renderDirectVertices(
    fb_bus_addr: u32,
    width: u32,
    height: u32,
    buf_idx: u32,
    tri_cnt: u32,
    enable_z: bool,
    multi_thread_qpu: bool,
) bool {
    if (!info.available or fb_bus_addr == 0 or tri_cnt == 0) return false;
    const saved_mode = info.shader_mode;
    info.shader_mode = if (multi_thread_qpu) 1 else 0;
    defer info.shader_mode = saved_mode;
    return submitTrianglesEx(fb_bus_addr, width, height, width, buf_idx & 1, tri_cnt, 0, .{ 0, 0 }, enable_z, false);
}

/// Hardware TMU0 Multi-Material Batched Render: binds up to 256 real GL_REPEAT Doom 3 textures in a single frame!
pub fn renderDirectTexturedBatched(
    fb_bus_addr: u32,
    width: u32,
    height: u32,
    buf_idx: u32,
    batches: []const TexBatch,
    multi_thread_qpu: bool,
) bool {
    if (!info.available or fb_bus_addr == 0 or batches.len == 0) return false;
    const saved_mode = info.shader_mode;
    info.shader_mode = if (multi_thread_qpu) 1 else 0;
    defer info.shader_mode = saved_mode;
    return submitTrianglesBatched(fb_bus_addr, width, height, width, buf_idx & 1, batches);
}

fn submitTrianglesBatched(fb_bus_addr: u32, width: u32, height: u32, stride_px: u32, render_buf_idx: u32, batches: []const TexBatch) bool {
    if (width > uhd.half_w or height > uhd.half_h) return false;
    const vtx_off: u32 = if ((render_buf_idx & 1) == 0) OFF_VERTICES_0 else OFF_VERTICES_1;
    const use_mt = (info.shader_mode == 1 and info.tex_mode != 3);
    const sh_off: u32 = if (info.tex_mode == 3) OFF_SHADER_UV_Z else if (use_mt) OFF_SHADER_TEX_MT else OFF_SHADER_TEX_Z;

    // Per-batch NV_SHADER_STATE slots (up to 256 x 16 B inside 4 KB OFF_NV_STATE):
    // Point each batch's vertex base directly to `vtx_off + first_tri * 3 * 32` so `first_vertex = 0`!
    const max_slot = @min(level_tex_count, 255);
    const max_t = maxTexTriangles();

    const tiles_w: u8 = @intCast((width + 63) / 64);
    const tiles_h: u8 = @intCast((height + 63) / 64);

    var bcl: ClWriter = .{ .base = @ptrFromInt(info.arena_arm + OFF_BIN_CL) };
    bcl.u8v(OP_TILE_BINNING_CFG);
    bcl.u32v(info.arena_bus + OFF_TILE_ALLOC);
    bcl.u32v(TILE_ALLOC_SIZE);
    bcl.u32v(info.arena_bus + OFF_TILE_STATE);
    bcl.u8v(tiles_w);
    bcl.u8v(tiles_h);
    bcl.u8v(0x04);
    bcl.u8v(OP_START_TILE_BINNING);
    bcl.u8v(OP_CLIP_WINDOW);
    bcl.u16v(0);
    bcl.u16v(0);
    bcl.u16v(@truncate(width));
    bcl.u16v(@truncate(height));
    bcl.u8v(OP_CONFIG_BITS);
    bcl.u8v(0x03);
    bcl.u8v(0xB0); // Z updates ON + ZFUNC_LE
    bcl.u8v(0x03); // Early-Z ON
    bcl.u8v(OP_VIEWPORT_OFFSET);
    bcl.i16v(0);
    bcl.i16v(0);

    var total_tris: u32 = 0;
    var nv_idx: usize = 0;
    for (batches) |b| {
        if (b.tri_cnt == 0 or b.first_tri + b.tri_cnt > max_t or nv_idx >= 256) continue;
        const slot: u32 = if (b.mat_id <= max_slot) b.mat_id else 0;
        const nv: [*]volatile u8 = @ptrFromInt(info.arena_arm + OFF_NV_STATE + nv_idx * 16);
        nv[0] = if (use_mt) 0x00 else 0x01;
        nv[1] = @sizeOf(NvVertexTex);
        nv[2] = if (info.tex_mode == 3) 0 else 2;
        nv[3] = 5;
        writeU32LE(nv + 4, info.arena_bus + sh_off);
        writeU32LE(nv + 8, if (info.tex_mode == 3) 0 else info.arena_bus + OFF_UNIFORMS + slot * 8);
        writeU32LE(nv + 12, info.arena_bus + vtx_off + b.first_tri * 3 * @sizeOf(NvVertexTex));
        bcl.u8v(OP_NV_SHADER_STATE);
        bcl.u32v(info.arena_bus + OFF_NV_STATE + @as(u32, @intCast(nv_idx * 16)));
        bcl.u8v(OP_VERTEX_ARRAY_PRIMS);
        bcl.u8v(4); // GL_TRIANGLES
        bcl.u32v(b.tri_cnt * 3);
        bcl.u32v(0);
        nv_idx += 1;
        total_tris += b.tri_cnt;
    }
    hw.dsb();
    if (total_tris == 0) return true;
    info.last_tris = total_tris;

    bcl.u8v(OP_FLUSH_ALL_STATE);
    bcl.u8v(OP_NOP);
    bcl.u8v(OP_HALT);

    const t0 = hw.nowUs();
    hw.write32(V3D_L2CACTL, (1 << 2) | (1 << 0));
    hw.write32(V3D_SLCACTL, 0x0F0F_0F0F);
    hw.write32(V3D_CT0CS, 1 << 15);
    hw.write32(V3D_BFC, 1);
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

    var rcl: ClWriter = .{ .base = @ptrFromInt(info.arena_arm + OFF_REN_CL) };
    rcl.u8v(OP_CLEAR_COLORS);
    rcl.u32v(0xFF00_0000);
    rcl.u32v(0xFF00_0000);
    rcl.u32v(0x00FF_FFFF);
    rcl.u8v(0x00);
    rcl.u8v(OP_TILE_RENDERING_CFG);
    rcl.u32v(fb_bus_addr);
    rcl.u16v(@truncate(stride_px));
    rcl.u16v(@truncate(height));
    rcl.u8v(0x04);
    rcl.u8v(0x00);
    rcl.u8v(OP_TILE_COORDS);
    rcl.u8v(0);
    rcl.u8v(0);
    rcl.u8v(OP_STORE_TILE_GEN);
    rcl.u16v(0);
    rcl.u32v(0);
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
            rcl.u8v(if (tx + 1 == tiles_w and ty + 1 == tiles_h) OP_STORE_MS_TILE_EOF else OP_STORE_MS_TILE);
        }
    }
    rcl.u8v(OP_NOP);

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
        if ((hw.read32(V3D_CT1CS) & (1 << 3)) != 0 or (hw.nowUs() -% t1) > 80_000) {
            info.timeouts +%= 1;
            info.last_ct0cs = hw.read32(V3D_CT0CS);
            info.last_ct1cs = hw.read32(V3D_CT1CS);
            const ct1ca = hw.read32(V3D_CT1CA);
            info.last_ct1_off = ct1ca -% rcl_start;
            info.last_pcs = hw.read32(V3D_PCS);
            info.last_dbge = hw.read32(V3D_DBGE);
            info.last_fdbgs = hw.read32(V3D_FDBGS);
            info.last_errstat = hw.read32(V3D_ERRSTAT);
            return false;
        }
    }
    info.last_ren_us = @intCast(hw.nowUs() -% t1);
    info.frames_rendered +%= 1;
    return true;
}

/// Hardware TMU0 Bilinear Textured + Perspective-Correct + Hardware 24-bit Z-Buffer 12-QPU Render!
pub fn renderDirectTextured(
    fb_bus_addr: u32,
    width: u32,
    height: u32,
    buf_idx: u32,
    tri_cnt: u32,
    multi_thread_qpu: bool,
) bool {
    if (!info.available or fb_bus_addr == 0 or tri_cnt == 0) return false;
    const saved_mode = info.shader_mode;
    info.shader_mode = if (multi_thread_qpu) 1 else 0;
    defer info.shader_mode = saved_mode;
    return submitTrianglesEx(fb_bus_addr, width, height, width, buf_idx & 1, tri_cnt, 0, .{ 0, 0 }, true, true);
}

/// TRUE 1:1 NATIVE 4K UHD (3840x2160 = 8,294,400 unique pixels!) Direct 4-Quadrant 12-QPU Hardware 3D!
pub fn renderDirectUhd4K(
    page_bus_addr: u32,
    buf_idx: u32,
    tri_cnt: u32,
    enable_z: bool,
    multi_thread_qpu: bool,
    textured: bool,
) bool {
    if (!info.available or page_bus_addr == 0 or tri_cnt == 0) return false;
    const saved_mode = info.shader_mode;
    info.shader_mode = if (multi_thread_qpu) 1 else 0;
    defer info.shader_mode = saved_mode;

    var sum_bin: u32 = 0;
    var sum_ren: u32 = 0;
    const half_w_bytes: u32 = uhd.half_w * 4;
    const half_h_bytes: u32 = uhd.half_h * uhd.width * 4;
    for (0..4) |q| {
        const origin: [2]i16 = .{
            if ((q & 1) == 0) uhd.half_w * 16 else 0,
            if (q < 2) uhd.half_h * 16 else 0,
        };
        const q_off: u32 = (if ((q & 1) != 0) half_w_bytes else 0) + (if (q >= 2) half_h_bytes else 0);
        if (!submitTrianglesEx(page_bus_addr + q_off, uhd.half_w, uhd.half_h, uhd.width, buf_idx & 1, tri_cnt, 0, origin, enable_z, textured)) {
            return false;
        }
        sum_bin += info.last_bin_us;
        sum_ren += info.last_ren_us;
    }
    info.last_bin_us = sum_bin;
    info.last_ren_us = sum_ren;
    return true;
}

fn submitTriangles(fb_bus_addr: u32, width: u32, height: u32, render_buf_idx: u32, tri_cnt: u32, margin: u32, origin: [2]i16) bool {
    const live = width == uhd.live_size and height == uhd.live_size;
    return submitTrianglesEx(fb_bus_addr, width, height, if (live) uhd.width else width, render_buf_idx, tri_cnt, margin, origin, false, false);
}

fn submitTrianglesEx(fb_bus_addr: u32, width: u32, height: u32, stride_px: u32, render_buf_idx: u32, tri_cnt: u32, margin: u32, origin: [2]i16, enable_z: bool, textured: bool) bool {
    // A native animation bins only the changing square, but stores its
    // tiles into full-pitch 4K pages. The rest of each page is persistent.
    const live = width == uhd.live_size and height == uhd.live_size;
    if (live) {
        if (fb_bus_addr != hw.toBusUncached(uhd.base + uhd.live_offset) and
            fb_bus_addr != hw.toBusUncached(uhd.back + uhd.live_offset)) return false;
    } else if (width > uhd.half_w or height > uhd.half_h) return false;
    const max_t = if (textured) maxTexTriangles() else maxTriangles();
    if (tri_cnt > max_t) return false;
    writeNvStateForBuf(render_buf_idx, enable_z, textured);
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
    bcl.u8v(if (enable_z) 0xB0 else 0x00); // Z updates ON (0x80) + ZFUNC_LE (0x30) when Hardware Z-Buffer enabled!
    bcl.u8v(if (enable_z) 0x03 else 0x00); // Early-Z test (0x01) + Early-Z updates (0x02) — rejects hidden pixels before QPUs!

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
    rcl.u16v(@truncate(stride_px));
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
        if ((hw.read32(V3D_CT1CS) & (1 << 3)) != 0 or (hw.nowUs() -% t1) > 80_000) {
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
