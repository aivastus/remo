//! REMOX v3.1 "THE FOUNDATION" — REAL ARMv7 Hardware HYP Mode (EL2, CPSR=0x1A) Hypervisor!
//!
//! Hardware-enforced privilege separation on BCM2836 Quad-Core Cortex-A7:
//!   - Runs permanently in ARMv7 HYP (32-bit EL2) with private banked `SP_hyp` (4 x 8 KB) & `HVBAR`
//!     completely unreachable from SVC (EL1) and USR (EL0).
//!   - `HCR.FMO = 1` routes physical FIQs directly to EL2 (`HVBAR + 0x1C`):
//!     Each core arms its own 50 Hz `CNTHP` EL2 Hardware Hypervisor Timer (`CORE_TIMER_IRQCNTL |= 0x40`),
//!     which preempts ANY guest (even `SVC` with `cpsid aif`!) — a hung or rogue kernel CANNOT silence EL2!
//!   - `HVC #0xF00D` Zero-Trust Foundation Quorum Vote:
//!     Translates the guest `SVC` pointer using real ARMv7 hardware `ATS1CPR` + `PAR`, rejects unmapped
//!     or out-of-bounds/MMIO pointers, copies the payload inside EL2, computes Castagnoli CRC32C, and
//!     commits directly into the cache-coherent 4x64B SWMR `foundation.g_mailboxes`.
//!   - `HVC #0xB007` & `HVC #0xB008`: Preserve real `HYP` mode (0x1A) across live `./tools/remo.py push`
//!     hot-reloads so every hot-reloaded kernel re-enters `_start` & `secondary_entry` in EL2!
//!
//! CRITICAL INVARIANT:
//!   HYP runs with `HSCTLR.M = 0` (Strongly-Ordered uncached physical RAM). Therefore:
//!   1. All shared HYP<->SVC state lives in `linksection(".dma_uncached")` (Non-Cacheable in SVC MMU).
//!   2. EL2 handlers (`remoxHypFiqHandler`, `remoxHypTrapDispatch`) use strictly 32-bit aligned accesses,
//!      zero VFP/NEON, zero `std.fmt`, and zero locks.

const std = @import("std");
const hw = @import("hw.zig");
const foundation = @import("foundation.zig");

pub const HVC_MAGIC_EL2: u32 = 0x454C_3221; // "EL2!"
pub const HVC_ERR_TRANSLATION: u32 = 0xDEAD_F001;
pub const HVC_ERR_BOUNDS: u32 = 0xDEAD_F002;
pub const HVC_ERR_UNKNOWN: u32 = 0xDEAD_F0FF;

const LOCAL_TIMER_IRQCNTL_BASE: u32 = 0x4000_0040; // + core_id * 4
const CNTHP_FIQ_BIT: u32 = 0x40; // Bit 6 = nCNTHPIRQ -> FIQ (routed to EL2 via HCR.FMO=1!)

/// Guest-supplied vote payload translated via hardware `ATS1CPR` inside `HVC #0xF00D`.
pub const HypVoteReq = extern struct {
    status: u32 = 0,
    wcet_us: u32 = 0,
    vec: [6]i32 = .{ 0, 0, 0, 0, 0, 0 },
};

/// Live EL2 Hypervisor Telemetry — strictly 32-bit aligned in `.dma_uncached` so HYP (`HSCTLR.M=0`)
/// and SVC (`SCTLR.M=1`, Non-Cacheable mapping) share 100% coherent state across all 4 cores!
pub const HypState = extern struct {
    active: u32 = 0,
    boot_cpsr: u32 = 0,
    hvbar: u32 = 0,
    hcr: u32 = 0,
    cnthp_reload: u32 = 384_000, // 20ms @ 19.2MHz (50 Hz), dynamically scaled from CNTFRQ
    vote_hvcs: u32 = 0,
    ats1cpr_ok: u32 = 0,
    ats1cpr_rejected: u32 = 0,
    last_bad_va: u32 = 0,
    last_bad_par: u32 = 0,
    fiq_ticks: [4]u32 = .{ 0, 0, 0, 0 },
    fiq_masked_hits: [4]u32 = .{ 0, 0, 0, 0 },
    hvc_calls: [4]u32 = .{ 0, 0, 0, 0 },
    cnthp_armed: [4]u32 = .{ 0, 0, 0, 0 },
    last_guest_pc: [4]u32 = .{ 0, 0, 0, 0 },
    last_guest_cpsr: [4]u32 = .{ 0, 0, 0, 0 },
};

pub var hyp_state: HypState align(64) linksection(".dma_uncached") = .{};

inline fn hypCoreId() u32 {
    if (comptime !hw.IS_ARMV7) return 0;
    const mpidr = asm volatile ("mrc p15, 0, %[r], c0, c0, 5"
        : [r] "=r" (-> u32),
    );
    return mpidr & 3;
}

inline fn hypWrite32(addr: u32, val: u32) void {
    const p: *volatile u32 = @ptrFromInt(addr);
    p.* = val;
}

inline fn hypRead32(addr: u32) u32 {
    const p: *const volatile u32 = @ptrFromInt(addr);
    return p.*;
}

/// Real ARMv7 hardware Stage-1 PL1 Read translation (`ATS1CPR` + `ISB` + `PAR`).
/// Must ONLY be called inside EL2 HYP mode!
inline fn hypAts1cpr(va: u32) u32 {
    if (comptime !hw.IS_ARMV7) return 1;
    return asm volatile (
        \\mcr p15, 0, %[va], c7, c8, 0
        \\isb
        \\mrc p15, 0, %[par], c7, c4, 0
        : [par] "=r" (-> u32),
        : [va] "r" (va),
        : .{ .memory = true }
    );
}

// ============================================================================
// EL2 (HYP MODE) EXCEPTION HANDLERS — Called directly from `remox_hyp_vectors`!
// ============================================================================

/// Un-maskable EL2 `CNTHP` Hardware Hypervisor Timer FIQ Handler (50 Hz on all 4 cores!).
/// Runs inside ARMv7 HYP (EL2) even when guest `SVC` executes `cpsid aif`!
export fn remoxHypFiqHandler(core_id: u32, guest_pc: u32, guest_cpsr: u32) callconv(.c) void {
    if (comptime !hw.IS_ARMV7) return;
    const cid: usize = core_id & 3;

    // 1. Immediately reload CNTHP_TVAL & keep CNTHP_CTL=1 (deasserts nCNTHPIRQ cleanly)
    const reload = @as(*const volatile u32, &hyp_state.cnthp_reload).*;
    const safe_reload: u32 = if (reload >= 10_000) reload else 384_000;
    asm volatile (
        \\mcr p15, 4, %[t], c14, c2, 0
        \\mov r1, #1
        \\mcr p15, 4, r1, c14, c2, 1
        :
        : [t] "r" (safe_reload),
        : .{ .r1 = true, .memory = true }
    );

    // 2. Record un-maskable EL2 telemetry directly into uncached coherent HypState
    const ticks_p: *volatile u32 = &hyp_state.fiq_ticks[cid];
    ticks_p.* = ticks_p.* +% 1;

    @as(*volatile u32, &hyp_state.last_guest_pc[cid]).* = guest_pc;
    @as(*volatile u32, &hyp_state.last_guest_cpsr[cid]).* = guest_cpsr;

    // Track preemptions where guest SVC/IRQ had I (bit 7) or F (bit 6) masked!
    if ((guest_cpsr & 0xC0) != 0) {
        const mh_p: *volatile u32 = &hyp_state.fiq_masked_hits[cid];
        mh_p.* = mh_p.* +% 1;
    }
}

/// ARMv7 HYP Trap Dispatcher (`HVC #imm16` from SVC/USR!).
/// `a0..a2` = guest `r0..r2`, `hsr` = Hyp Syndrome Register (`MRC p15, 4, r3, c5, c2, 0`).
export fn remoxHypTrapDispatch(a0: u32, a1: u32, a2: u32, hsr: u32) callconv(.c) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;
    _ = a2;

    const cid: usize = hypCoreId();
    const hvc_cnt_p: *volatile u32 = &hyp_state.hvc_calls[cid];
    hvc_cnt_p.* = hvc_cnt_p.* +% 1;

    const ec: u32 = hsr >> 26;
    if (ec != 0x12) return HVC_ERR_UNKNOWN; // Only HVC from AArch32
    const imm16: u32 = hsr & 0xFFFF;

    switch (imm16) {
        // HVC #0xF001: Hardware EL2 Attestation (reads live HVBAR & HCR from CP15 EL2 bank!)
        0xF001 => {
            const hvbar = asm volatile ("mrc p15, 4, %[r], c12, c0, 0"
                : [r] "=r" (-> u32),
            );
            const hcr = asm volatile ("mrc p15, 4, %[r], c1, c1, 0"
                : [r] "=r" (-> u32),
            );
            @as(*volatile u32, &hyp_state.hvbar).* = hvbar;
            @as(*volatile u32, &hyp_state.hcr).* = hcr;
            return HVC_MAGIC_EL2;
        },

        // HVC #0xF002: Zero-Trust Hardware `ATS1CPR` Pointer Audit -> returns raw `PAR`
        0xF002 => {
            const par = hypAts1cpr(a0);
            if ((par & 1) != 0) {
                const rej_p: *volatile u32 = &hyp_state.ats1cpr_rejected;
                rej_p.* = rej_p.* +% 1;
                @as(*volatile u32, &hyp_state.last_bad_va).* = a0;
                @as(*volatile u32, &hyp_state.last_bad_par).* = par;
            } else {
                const ok_p: *volatile u32 = &hyp_state.ats1cpr_ok;
                ok_p.* = ok_p.* +% 1;
            }
            return par;
        },

        // HVC #0xF003: Arm 50 Hz Un-maskable EL2 `CNTHP` Timer FIQ on this physical core!
        0xF003 => {
            var frq = asm volatile ("mrc p15, 0, %[r], c14, c0, 0"
                : [r] "=r" (-> u32),
            );
            if (frq == 0) frq = 19_200_000;
            const reload: u32 = frq / 50; // 20 ms = 50 Hz
            @as(*volatile u32, &hyp_state.cnthp_reload).* = reload;

            // Route nCNTHPIRQ -> FIQ (bit 6 = 0x40) on BCM2836 while preserving SVC's nCNTPNSIRQ (bit 1)!
            const reg = LOCAL_TIMER_IRQCNTL_BASE + @as(u32, @intCast(cid)) * 4;
            const cur = hypRead32(reg);
            hypWrite32(reg, cur | CNTHP_FIQ_BIT);

            // Program CNTHP_TVAL and enable CNTHP_CTL (ENABLE=1, IMASK=0)
            asm volatile (
                \\mcr p15, 4, %[t], c14, c2, 0
                \\mov r1, #1
                \\mcr p15, 4, r1, c14, c2, 1
                \\dsb sy
                \\isb
                :
                : [t] "r" (reload),
                : .{ .r1 = true, .memory = true }
            );
            @as(*volatile u32, &hyp_state.cnthp_armed[cid]).* = 1;
            return reload;
        },

        // HVC #0xF00D: Zero-Trust Foundation Quorum Vote!
        // a0 = claimed core_id (ignored: EL2 trusts ONLY hardware MPIDR!), a1 = guest SVC VA of HypVoteReq.
        0xF00D => {
            const va = a1;
            const par = hypAts1cpr(va);
            if ((par & 1) != 0) {
                const rej_p: *volatile u32 = &hyp_state.ats1cpr_rejected;
                rej_p.* = rej_p.* +% 1;
                @as(*volatile u32, &hyp_state.last_bad_va).* = va;
                @as(*volatile u32, &hyp_state.last_bad_par).* = par;
                return HVC_ERR_TRANSLATION;
            }
            const pa: u32 = (par & 0xFFFF_F000) | (va & 0x0FFF);
            // Zero-Trust physical bounds check: must be 4-byte aligned & inside ARM kernel/stack RAM
            // (rejects NULL < 0x8000, VideoCore RAM >= 0x30000000, and MMIO >= 0x3F000000!)
            if ((pa & 3) != 0 or pa < 0x0000_8000 or pa > 0x2FFF_FFC0) {
                const rej_p: *volatile u32 = &hyp_state.ats1cpr_rejected;
                rej_p.* = rej_p.* +% 1;
                @as(*volatile u32, &hyp_state.last_bad_va).* = va;
                @as(*volatile u32, &hyp_state.last_bad_par).* = par;
                return HVC_ERR_BOUNDS;
            }

            const ok_p: *volatile u32 = &hyp_state.ats1cpr_ok;
            ok_p.* = ok_p.* +% 1;
            const vh_p: *volatile u32 = &hyp_state.vote_hvcs;
            vh_p.* = vh_p.* +% 1;

            // Copy 8 x 32-bit words strictly word-aligned from physical address `pa`
            const words: [*]const volatile u32 = @ptrFromInt(pa);
            const status = words[0];
            const wcet_us = words[1];
            var vec: [6]i32 = undefined;
            vec[0] = @bitCast(words[2]);
            vec[1] = @bitCast(words[3]);
            vec[2] = @bitCast(words[4]);
            vec[3] = @bitCast(words[5]);
            vec[4] = @bitCast(words[6]);
            vec[5] = @bitCast(words[7]);

            foundation.publishVoteFromHyp(cid, status, wcet_us, vec);
            return 0;
        },

        else => return HVC_ERR_UNKNOWN,
    }
}

// ============================================================================
// SVC (EL1) -> HYP (EL2) HYPERCALL WRAPPERS & SELF-TEST
// ============================================================================

pub inline fn isActive() bool {
    if (comptime !hw.IS_ARMV7) return false;
    return @as(*const volatile u32, &hyp_state.active).* != 0;
}

/// Called once by Core 0 right after `mmu.enable(...)`: verifies whether `start_v7.S`
/// entered in real ARMv7 `HYP` mode (0x1A = EL2) and proves live hypercall attestation!
pub fn initFromBootCpsr(boot_cpsr: u32) bool {
    if (comptime !hw.IS_ARMV7) return false;
    @as(*volatile u32, &hyp_state.boot_cpsr).* = boot_cpsr;
    if ((boot_cpsr & 0x1F) != 0x1A) {
        @as(*volatile u32, &hyp_state.active).* = 0;
        return false;
    }
    const magic = callHvcAttest();
    if (magic == HVC_MAGIC_EL2) {
        @as(*volatile u32, &hyp_state.active).* = 1;
        hw.dsb();
        return true;
    }
    @as(*volatile u32, &hyp_state.active).* = 0;
    return false;
}

pub fn callHvcAttest() u32 {
    if (comptime !hw.IS_ARMV7) return 0;
    return asm volatile (
        \\.arch_extension virt
        \\mov r0, #0
        \\hvc #0xF001
        : [ret] "={r0}" (-> u32),
        :
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true }
    );
}

pub fn callHvcTranslate(va: u32) u32 {
    if (comptime !hw.IS_ARMV7) return 1;
    if (!isActive()) return 1;
    return asm volatile (
        \\.arch_extension virt
        \\hvc #0xF002
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (va),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true }
    );
}

pub fn armCnthpOnThisCore() u32 {
    if (comptime !hw.IS_ARMV7) return 0;
    if (!isActive()) return 0;
    return asm volatile (
        \\.arch_extension virt
        \\mov r0, #0
        \\hvc #0xF003
        : [ret] "={r0}" (-> u32),
        :
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true }
    );
}

/// Clean a 64-byte region from L1+L2 to Point of Coherency so HYP (`HSCTLR.M=0`) reads fresh RAM!
inline fn cleanCacheLinePoC(addr: usize) void {
    const aligned: u32 = @truncate(addr & ~@as(usize, 63));
    asm volatile (
        \\mcr p15, 0, %[a0], c7, c10, 1
        \\mcr p15, 0, %[a1], c7, c10, 1
        \\dsb sy
        :
        : [a0] "r" (aligned),
          [a1] "r" (aligned +% 64),
        : .{ .memory = true }
    );
}

/// Invoke `HVC #0xF00D` Zero-Trust Foundation Quorum Vote from guest `SVC`!
pub fn callHvcVote(core_id: u32, req: *const HypVoteReq) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;
    const va: u32 = @intFromPtr(req);
    cleanCacheLinePoC(va);
    return callHvcVoteRaw(core_id, va);
}

/// Raw `HVC #0xF00D` for testing Zero-Trust rejection with arbitrary/rogue virtual addresses!
pub fn callHvcVoteRaw(core_id: u32, va: u32) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;
    if (!isActive()) return HVC_ERR_UNKNOWN;
    return asm volatile (
        \\.arch_extension virt
        \\hvc #0xF00D
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (core_id),
          [a1] "{r1}" (va),
        : .{ .r2 = true, .r3 = true, .memory = true }
    );
}

/// Core 0 HYP-Mode Hot-Reload (`HVC #0xB007`): jumps to 0x01F00000 trampoline STILL IN HYP (0x1A)!
pub fn execHotloadInHyp(stage_addr: u32, dst_addr: u32, word_count: u32, trampoline_addr: u32) noreturn {
    if (comptime hw.IS_ARMV7) {
        asm volatile (
            \\.arch_extension virt
            \\hvc #0xB007
            :
            : [a0] "{r0}" (stage_addr),
              [a1] "{r1}" (dst_addr),
              [a2] "{r2}" (word_count),
              [a3] "{r3}" (trampoline_addr),
            : .{ .memory = true }
        );
    }
    while (true) {}
}

/// Secondary Core HYP-Mode Hot-Reload Park (`HVC #0xB008`): enters 0x01F01000 park stub STILL IN HYP (0x1A)!
pub fn parkSecondaryInHyp(park_stub_addr: u32) noreturn {
    if (comptime hw.IS_ARMV7) {
        asm volatile (
            \\.arch_extension virt
            \\hvc #0xB008
            :
            : [a0] "{r0}" (park_stub_addr),
            : .{ .memory = true }
        );
    }
    while (true) {}
}

/// Format live EL2 Hardware Hypervisor status (`ssh remox@remox.local "hyp"`).
pub fn formatStatus(out: []u8) []const u8 {
    hw.dmb();
    const act = isActive();
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX v3.1 THE FOUNDATION // ARMv7 EL2 HARDWARE HYPERVISOR (HYP MODE)\n" ++
            "  STATE     : {s} (boot_cpsr=0x{X:0>8}, mode=0x{X:0>2})\n" ++
            "  EL2 REGS  : HVBAR=0x{X:0>8}  HCR=0x{X:0>8} (FMO={d})  CNTHP_RELOAD={d} (50Hz)\n" ++
            "  ZERO-TRUST: HVC_VOTES={d}  ATS1CPR_OK={d}  REJECTED={d}  LAST_BAD=0x{X:0>8} (PAR=0x{X:0>8})\n" ++
            "  CORE  CNTHP  EL2_FIQ_TICKS  MASKED_HITS  HVC_CALLS  LAST_GUEST_PC  GUEST_CPSR\n",
        .{
            if (act) "ACTIVE (REAL EL2 HYP 0x1A)" else "INACTIVE (BOOTED IN SVC 0x13 — FLASH & REBOOT!)",
            hyp_state.boot_cpsr,
            hyp_state.boot_cpsr & 0x1F,
            hyp_state.hvbar,
            hyp_state.hcr,
            (hyp_state.hcr >> 3) & 1,
            hyp_state.cnthp_reload,
            hyp_state.vote_hvcs,
            hyp_state.ats1cpr_ok,
            hyp_state.ats1cpr_rejected,
            hyp_state.last_bad_va,
            hyp_state.last_bad_par,
        },
    ) catch return out[0..0];
    pos += hdr.len;

    for (0..4) |c| {
        const line = std.fmt.bufPrint(
            out[pos..],
            "  C{d}    {s:<5}  {d:>13}  {d:>11}  {d:>9}  0x{X:0>8}     0x{X:0>8}\n",
            .{
                c,
                if (hyp_state.cnthp_armed[c] != 0) "ARMED" else "OFF",
                hyp_state.fiq_ticks[c],
                hyp_state.fiq_masked_hits[c],
                hyp_state.hvc_calls[c],
                hyp_state.last_guest_pc[c],
                hyp_state.last_guest_cpsr[c],
            },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

/// Live Hardware Silicon Proof Suite (`ssh remox@remox.local "hyp-test"`):
///   1. Attests EL2 `HVBAR` & `HCR.FMO=1` via `HVC #0xF001`.
///   2. Executes `cpsid aif` in `SVC` for 65 ms and PROVES EL2 `CNTHP` FIQ STILL preempts the core!
///   3. Proves real hardware `ATS1CPR` translates valid stack RAM and rejects unmapped `0xDEAD_BAD0` & MMIO `0x3F20_0000`!
pub fn runHypSelfTest(out: []u8) []const u8 {
    if (comptime !hw.IS_ARMV7) {
        return std.fmt.bufPrint(out, "HYP self-test requires ARMv7 (Pi 2B/3).\n", .{}) catch out[0..0];
    }
    if (!isActive()) {
        return std.fmt.bufPrint(
            out,
            "EL2 HYP mode is INACTIVE (boot_cpsr=0x{X:0>8}). Flash KERNEL7.IMG to SD and run `reboot` first!\n",
            .{hyp_state.boot_cpsr},
        ) catch out[0..0];
    }

    const cid: usize = hypCoreId();
    // 1. Attestation check
    const magic = callHvcAttest();

    // 2. Un-maskable EL2 Preemption Proof: mask ALL interrupts (A+I+F!) in SVC for 65 ms!
    const fiq_before = @as(*const volatile u32, &hyp_state.fiq_ticks[cid]).*;
    const masked_before = @as(*const volatile u32, &hyp_state.fiq_masked_hits[cid]).*;
    const t0 = foundation.readCntpct();
    const wait_ticks: u64 = (foundation.cntpctFreqHz() * 65) / 1000; // 65 ms = 3+ EL2 20ms FIQs!

    const saved_cpsr = asm volatile ("mrs %[r], cpsr"
        : [r] "=r" (-> u32),
    );
    asm volatile ("cpsid aif" ::: .{ .memory = true });
    while ((foundation.readCntpct() -% t0) < wait_ticks) {
        asm volatile ("" ::: .{ .memory = true });
    }
    if ((saved_cpsr & 0x80) == 0) {
        asm volatile ("cpsie i" ::: .{ .memory = true });
    }
    hw.dmb();
    const fiq_after = @as(*const volatile u32, &hyp_state.fiq_ticks[cid]).*;
    const masked_after = @as(*const volatile u32, &hyp_state.fiq_masked_hits[cid]).*;
    const fiq_delta = fiq_after -% fiq_before;
    const masked_delta = masked_after -% masked_before;

    // 3. Zero-Trust Hardware `ATS1CPR` + `HVC #0xF00D` Pointer Enforcement Proofs
    var local_sentinel: u32 align(64) = 0x1234_5678;
    const valid_va: u32 = @intFromPtr(&local_sentinel);
    const valid_par = callHvcTranslate(valid_va);
    const valid_pa = (valid_par & 0xFFFF_F000) | (valid_va & 0x0FFF);

    const rogue_unmapped_va: u32 = 0xDEAD_BAD0;
    const rogue_par = callHvcTranslate(rogue_unmapped_va);
    const vote_rej_unmapped = callHvcVoteRaw(@intCast(cid), rogue_unmapped_va);

    const rogue_mmio_va: u32 = 0x3F20_0000;
    const vote_rej_mmio = callHvcVoteRaw(@intCast(cid), rogue_mmio_va);

    const p1 = (magic == HVC_MAGIC_EL2) and ((hyp_state.hcr & 0x08) != 0);
    const p2 = (fiq_delta >= 2) and (masked_delta >= 2);
    const p3 = ((valid_par & 1) == 0) and (valid_pa == valid_va);
    const p4 = ((rogue_par & 1) == 1) and (vote_rej_unmapped == HVC_ERR_TRANSLATION);
    const p5 = (vote_rej_mmio == HVC_ERR_BOUNDS);

    return std.fmt.bufPrint(
        out,
        "REMOX v3.1 EL2 HYP SILICON PROOF SUITE (Core {d})\n" ++
            "  [1] HVC #0xF001 Attestation  : {s} (magic=0x{X:0>8}, HVBAR=0x{X:0>8}, HCR=0x{X:0>8})\n" ++
            "  [2] Un-maskable EL2 CNTHP FIQ: {s} (SVC ran `cpsid aif` 65ms -> +{d} EL2 FIQs, +{d} masked-guest hits!)\n" ++
            "  [3] ATS1CPR Valid Stack VA   : {s} (VA=0x{X:0>8} -> PAR=0x{X:0>8}, PA=0x{X:0>8})\n" ++
            "  [4] ATS1CPR Rogue Unmapped   : {s} (VA=0x{X:0>8} -> PAR=0x{X:0>8} FAULT, HVC #0xF00D=0x{X:0>8})\n" ++
            "  [5] Zero-Trust MMIO Reject   : {s} (VA=0x{X:0>8} -> HVC #0xF00D=0x{X:0>8} BOUNDS-REJECT)\n" ++
            "  OVERALL VERDICT              : {s}\n",
        .{
            cid,
            if (p1) "PASS" else "FAIL",
            magic,
            hyp_state.hvbar,
            hyp_state.hcr,
            if (p2) "PASS" else "FAIL",
            fiq_delta,
            masked_delta,
            if (p3) "PASS" else "FAIL",
            valid_va,
            valid_par,
            valid_pa,
            if (p4) "PASS" else "FAIL",
            rogue_unmapped_va,
            rogue_par,
            vote_rej_unmapped,
            if (p5) "PASS" else "FAIL",
            rogue_mmio_va,
            vote_rej_mmio,
            if (p1 and p2 and p3 and p4 and p5) "ALL 5/5 REAL SILICON EL2 PROOFS PASSED!" else "CHECK FAILURES ABOVE",
        },
    ) catch out[0..0];
}
