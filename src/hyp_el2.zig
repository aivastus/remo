//! REMOX v3.2 "THE FOUNDATION" — REAL ARMv7 EL2 HYP Hypervisor + LPAE Stage-2 (`VTTBR` + `HCR.VM=1`) Hardware Wall!
//!
//! Hardware-enforced 3-tier silicon privilege isolation on BCM2836 Quad-Core Cortex-A7:
//!   - EL2 HYP (`0x1A`): The Foundation — private `SP_hyp` stacks (`4x8KB`), `HVBAR`, `HCR = 0x09` (`FMO=1 | VM=1`),
//!     un-maskable 50 Hz `CNTHP` EL2 Timer FIQ on all 4 cores, and ARMv7 LPAE Stage-2 `VTTBR` Memory Walls:
//!       * `.foundation_vault.stacks` (`SP_hyp`)         -> Stage-2 `S2AP=0b00` (NO ACCESS from EL1/EL0!)
//!       * `.foundation_vault.tables` (Stage-2 L1/L2/L3) -> Stage-2 `S2AP=0b00` (NO ACCESS from EL1/EL0!)
//!       * `.foundation_vault.secret` (EL2 Secret Vault) -> Stage-2 `S2AP=0b00` (NO ACCESS from EL1/EL0!)
//!       * `.foundation_vault.ro` (`g_mailboxes`+state)  -> Stage-2 `S2AP=0b01` (READ-ONLY from EL1/EL0; ONLY EL2 writes!)
//!   - EL1 SVC (`0x13`): The Matrix — cannot read EL2 secrets, cannot tamper with Stage-2 page tables,
//!     and CANNOT forge votes in `g_mailboxes` (any write triggers a hardware Stage-2 Permission Fault `EC=0x24`!).
//!   - EL0 USR (`0x10`): Sin City — isolated in 16 ARMv7 MMU Domains (`DACR`) + hardware `CNTP` WCET fuse!
//!
//! CRITICAL INVARIANT:
//!   HYP runs with `HSCTLR.M = 0` (Strongly-Ordered uncached physical RAM). Therefore:
//!   1. All shared HYP<->SVC state lives in `.foundation_vault.ro` (Non-Cacheable in EL1 Stage-1 MMU).
//!   2. EL2 handlers (`remoxHypFiqHandler`, `remoxHypTrapDispatch`) use strictly 32-bit aligned accesses,
//!      zero VFP/NEON, zero `std.fmt`, and zero locks.

const std = @import("std");
const hw = @import("hw.zig");
const foundation = @import("foundation.zig");
const gollum = @import("gollum.zig");
const policy = @import("foundation_policy.zig");
const service = @import("service_abi.zig");
const hotload = @import("hotload.zig");
const smp = @import("smp.zig");

pub const HVC_MAGIC_EL2: u32 = 0x454C_3221; // "EL2!"
pub const HVC_MAGIC_S2_OK: u32 = 0x5200_0001; // Stage-2 armed OK
pub const HVC_ERR_TRANSLATION: u32 = 0xDEAD_F001;
pub const HVC_ERR_BOUNDS: u32 = 0xDEAD_F002;
pub const HVC_ERR_UNKNOWN: u32 = 0xDEAD_F0FF;
pub const S2_FAULT_SENTINEL: u32 = 0xDEAD_5200;

const LOCAL_TIMER_IRQCNTL_BASE: u32 = 0x4000_0040; // + core_id * 4
const CNTHP_FIQ_BIT: u32 = 0x40; // Bit 6 = nCNTHPIRQ -> FIQ (routed to EL2 via HCR.FMO=1!)

// ARMv7-A LPAE Stage-2 VTCR (ARM DDI 0406C B4.1.158):
//   Bit 31     = 1 (SBOP / RES1)
//   SH0[13:12] = 0b11 (Inner Shareable)
//   ORGN0[11:10]= 0b00 (Outer Non-Cacheable -> 100% coherent with HSCTLR.M=0 EL2 writes!)
//   IRGN0[9:8] = 0b00 (Inner Non-Cacheable)
//   SL0[7:6]   = 0b01 (Start lookup at Level 1 -> 4 x 1GB entries covering 32-bit 4GB IPA!)
//   S[4]       = 0, T0SZ[3:0] = 0 (32-bit IPA)
const VTCR_VAL: u32 = 0x8000_3040;
const VTTBR_VMID_HI: u32 = 0x0001_0000; // VMID = 1 (bits [55:48])

// ARMv7-A LPAE Stage-2 64-bit Descriptor Bits (ARM DDI 0406C Fig. B3-16 & B3-17)
const S2_DESC_BLOCK: u64 = 0x1; // L1 (1GB) or L2 (2MB) Block
const S2_DESC_TABLE: u64 = 0x3; // L1/L2 Table pointer
const S2_DESC_PAGE: u64 = 0x3; // L3 (4KB) Page
const S2_MEMATTR_DEV: u64 = (0x1 << 2); // Device memory
const S2_MEMATTR_WB: u64 = (0xF << 2); // Normal Outer/Inner WB (defers to Stage-1 NC/WBWA!)
const S2_AP_NONE: u64 = (0x0 << 6); // EL1 & EL0: NO ACCESS (Stage-2 Permission Fault!)
const S2_AP_RO: u64 = (0x1 << 6); // EL1 & EL0: READ-ONLY (Writes -> Stage-2 Permission Fault!)
const S2_AP_RW: u64 = (0x3 << 6); // EL1 & EL0: READ/WRITE
const S2_SH_IS: u64 = (0x3 << 8); // Inner Shareable
const S2_AF: u64 = (1 << 10); // Access Flag (MUST be 1)
const S2_XN: u64 = (@as(u64, 1) << 54); // Execute-Never

extern const __kernel_start: u8;
extern const __image_ro_end: u8;
extern const __image_text_end: u8;
extern const __jit_begin: u8;
extern const __jit_end: u8;
extern const __hyp_vault_start: u8;
extern const __hyp_vault_end: u8;
extern const __hyp_ro_start: u8;
extern const __hyp_ro_end: u8;

// Stage-2 LPAE Translation Tables — sealed Stage-2 `S2AP=0b00` (NO ACCESS from EL1/EL0!)
var s2_l1_table: [4]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l2_table_0: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l2_table_1: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_image: [3][512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(@splat(0));
var s2_l3_jit: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_peripherals: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_vault: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);

// EL2-Only Private Secret Vault Page — sealed Stage-2 `S2AP=0b00` (unreadable even from Ring-0 SVC!)
pub var hyp_vault_secret: [16]u32 align(4096) linksection(".foundation_vault.secret") = @splat(0);

/// Guest-supplied vote payload translated via hardware `ATS1CPR` inside `HVC #0xF00D`.
pub const HypVoteReq = extern struct {
    status: u32 = 0,
    wcet_us: u32 = 0,
    vec: [6]i32 = .{ 0, 0, 0, 0, 0, 0 },
};

/// Live EL2 Hypervisor Telemetry — placed in `.foundation_vault.ro` so EL1/EL0 can READ at wire speed,
/// while Stage-2 (`S2AP=0b01`) hardware-blocks ALL EL1/EL0 writes! ONLY EL2 can write this struct!
pub const HypState = extern struct {
    active: u32 = 0,
    boot_cpsr: u32 = 0,
    hvbar: u32 = 0,
    hcr: u32 = 0,
    cnthp_reload: u32 = 0, // Calibrated against the BCM system timer.
    vote_hvcs: u32 = 0,
    ats1cpr_ok: u32 = 0,
    ats1cpr_rejected: u32 = 0,
    last_bad_va: u32 = 0,
    last_bad_par: u32 = 0,
    fiq_ticks: [4]u32 = .{ 0, 0, 0, 0 },
    max_handler_us: [4]u32 = @splat(0),
    fiq_masked_hits: [4]u32 = .{ 0, 0, 0, 0 },
    hvc_calls: [4]u32 = .{ 0, 0, 0, 0 },
    cnthp_armed: [4]u32 = .{ 0, 0, 0, 0 },
    last_guest_pc: [4]u32 = .{ 0, 0, 0, 0 },
    last_guest_cpsr: [4]u32 = .{ 0, 0, 0, 0 },
    // Phase 3A: ARMv7 LPAE Stage-2 Hardware Wall telemetry (SWMR per-core array -> zero SMP RMW race!)
    s2_tables_ready: u32 = 0,
    s2_armed: [4]u32 = .{ 0, 0, 0, 0 },
    vtcr: u32 = 0,
    vttbr_lo: u32 = 0,
    vttbr_hi: u32 = 0,
    s2_faults: u32 = 0,
    s2_probe_armed: u32 = 0,
    s2_probe_caught: u32 = 0,
    last_s2_hsr: u32 = 0,
    last_s2_hdfar: u32 = 0,
    last_s2_hpfar: u32 = 0,
    last_s2_elr: u32 = 0,
};

pub var hyp_state: HypState align(64) linksection(".foundation_vault.ro") = .{};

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

/// Strictly 32-bit aligned 64-bit descriptor store (100% Strongly-Ordered EL2 safe, zero NEON/VFP!).
inline fn hypStoreDesc64(table_ptr: [*]u64, idx: usize, desc: u64) void {
    const w: [*]volatile u32 = @ptrCast(table_ptr);
    w[idx * 2] = @truncate(desc);
    w[idx * 2 + 1] = @truncate(desc >> 32);
}

/// Build ARMv7 LPAE Stage-2 Translation Tables inside EL2 (once, called by Core 0 via HVC #0xF004!).
fn hypBuildStage2Tables() void {
    const vault_start: u32 = @intFromPtr(&__hyp_vault_start);
    const ro_start: u32 = @intFromPtr(&__hyp_ro_start);
    const ro_end: u32 = @intFromPtr(&__hyp_ro_end);
    const vault_mb2_idx: usize = vault_start >> 21;
    const image_begin = @intFromPtr(&__kernel_start);
    const image_end = @intFromPtr(&__image_ro_end);
    const text_end = @intFromPtr(&__image_text_end);
    const mmu = @import("mmu.zig");
    const apps_start = mmu.USER_SANDBOX_MB_START << 20;
    const apps_end = apps_start + (mmu.USER_SANDBOX_COUNT << 20);

    // 1. Level-3 Table (512 x 4KB = 2 MB EL2 Foundation Vault):
    //    - [__hyp_ro_start, __hyp_ro_end): Stage-2 READ-ONLY (S2AP=0b01) -> EL1/EL0 can read, ONLY EL2 writes!
    //    - All other vault pages (SP_hyp stacks, S2 page tables, EL2 Secret Vault): Stage-2 NO ACCESS (S2AP=0b00)!
    var p: usize = 0;
    while (p < 512) : (p += 1) {
        const pa: u32 = vault_start + @as(u32, @intCast(p * 4096));
        const ap: u64 = if ((pa >= ro_start and pa < ro_end) or pa == @intFromPtr(&__hyp_vault_end) - 4096) S2_AP_RO else S2_AP_NONE;
        const desc: u64 = @as(u64, pa) | S2_DESC_PAGE | S2_MEMATTR_WB | ap | S2_SH_IS | S2_AF | S2_XN;
        hypStoreDesc64(&s2_l3_vault, p, desc);
    }

    // 2. Level-2 Table 0 (512 x 2MB = 0x0000_0000 .. 0x3FFF_FFFF):
    var b: usize = 0;
    while (b < 512) : (b += 1) {
        const pa: u32 = @intCast(b << 21);
        if (b == vault_mb2_idx) {
            const l3_pa: u64 = @intFromPtr(&s2_l3_vault);
            hypStoreDesc64(&s2_l2_table_0, b, l3_pa | S2_DESC_TABLE);
        } else if (b == image_begin >> 21 or b == (text_end - 1) >> 21 or b == (image_end - 1) >> 21 or b == @intFromPtr(&__jit_begin) >> 21) {
            // Split the blocks at permission boundaries. Code is RX,
            // constants R, and other memory starts RW and execute-never.
            const table = if (b == @intFromPtr(&__jit_begin) >> 21) &s2_l3_jit else if (b == image_begin >> 21) &s2_l3_image[0] else if (b == (text_end - 1) >> 21) &s2_l3_image[1] else &s2_l3_image[2];
            var i: usize = 0;
            while (i < table.len) : (i += 1) {
                const addr = pa + i * 4096;
                const ap = if (addr >= image_begin and addr < image_end) S2_AP_RO else S2_AP_RW;
                const xn = if (addr >= image_begin and addr < text_end) @as(u64, 0) else S2_XN;
                hypStoreDesc64(table, i, @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_WB | ap | S2_SH_IS | S2_AF | xn);
            }
            hypStoreDesc64(&s2_l2_table_0, b, @as(u64, @intFromPtr(table)) | S2_DESC_TABLE);
        } else if (pa >= image_begin and pa < image_end) {
            const xn = if (pa < text_end) @as(u64, 0) else S2_XN;
            hypStoreDesc64(&s2_l2_table_0, b, @as(u64, pa) | S2_DESC_BLOCK | S2_MEMATTR_WB | S2_AP_RO | S2_SH_IS | S2_AF | xn);
        } else if (b == hotload.PM_BASE >> 21) {
            // Split the peripheral block so only the power-manager page is
            // read-only to the Matrix. Clock, timer and DMA retain their APIs.
            var i: usize = 0;
            while (i < 512) : (i += 1) {
                const addr = pa + i * 4096;
                const ap = if (addr == hotload.PM_BASE) S2_AP_RO else S2_AP_RW;
                hypStoreDesc64(&s2_l3_peripherals, i, @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_DEV | ap | S2_AF | S2_XN);
            }
            hypStoreDesc64(&s2_l2_table_0, b, @as(u64, @intFromPtr(&s2_l3_peripherals)) | S2_DESC_TABLE);
        } else if (pa >= 0x3F00_0000) {
            // BCM2836 SoC Peripherals (0x3F00_0000..0x3FFF_FFFF): Device, RW, XN
            const desc: u64 = @as(u64, pa) | S2_DESC_BLOCK | S2_MEMATTR_DEV | S2_AP_RW | S2_AF | S2_XN;
            hypStoreDesc64(&s2_l2_table_0, b, desc);
        } else {
            // Legacy .rapp slots mix code, BSS and their stack within a
            // domain. Keep that exception confined to those four blocks.
            const xn = if (pa >= apps_start and pa < apps_end) @as(u64, 0) else S2_XN;
            const desc: u64 = @as(u64, pa) | S2_DESC_BLOCK | S2_MEMATTR_WB | S2_AP_RW | S2_SH_IS | S2_AF | xn;
            hypStoreDesc64(&s2_l2_table_0, b, desc);
        }
    }

    // 3. Level-2 Table 1 (0x4000_0000 .. 0x7FFF_FFFF): ONLY 0x4000_0000..0x401F_FFFF (BCM2836 Local MMIO) mapped!
    hypStoreDesc64(&s2_l2_table_1, 0, @as(u64, 0x4000_0000) | S2_DESC_BLOCK | S2_MEMATTR_DEV | S2_AP_RW | S2_AF | S2_XN);
    var b1: usize = 1;
    while (b1 < 512) : (b1 += 1) {
        hypStoreDesc64(&s2_l2_table_1, b1, 0);
    }

    // 4. Level-1 Table (4 x 1GB = 4GB IPA):
    hypStoreDesc64(&s2_l1_table, 0, @as(u64, @intFromPtr(&s2_l2_table_0)) | S2_DESC_TABLE);
    hypStoreDesc64(&s2_l1_table, 1, @as(u64, @intFromPtr(&s2_l2_table_1)) | S2_DESC_TABLE);
    hypStoreDesc64(&s2_l1_table, 2, 0);
    hypStoreDesc64(&s2_l1_table, 3, 0);

    asm volatile ("dsb sy" ::: .{ .memory = true });
    @as(*volatile u32, &hyp_state.s2_tables_ready).* = 1;
}

/// Only CPU 0 compiles and runs REX. Break before make, broadcast
/// TLBIALLNSNHIS and publish each page's valid bit last. The HVC accepts
/// neither an address nor a size from the caller.
fn jitPermissions(execute: bool) void {
    const start = @intFromPtr(&__jit_begin);
    const end = @intFromPtr(&__jit_end);
    const words: [*]volatile u32 = @ptrCast(&s2_l3_jit);
    var addr = start;
    while (addr < end) : (addr += 4096) words[((addr >> 12) & 511) * 2] = 0;
    asm volatile (
        \\dsb sy
        \\mcr p15, 4, %[z], c8, c3, 4
        \\dsb sy
        \\isb
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true });
    const access = if (execute) S2_AP_RO else S2_AP_RW | S2_XN;
    addr = start;
    while (addr < end) : (addr += 4096) {
        const word = ((addr >> 12) & 511) * 2;
        const desc = @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_WB | access | S2_SH_IS | S2_AF;
        words[word + 1] = @truncate(desc >> 32);
        hw.dmb();
        words[word] = @truncate(desc);
    }
    hw.dsb();
    hw.isb();
}

// Only fixed 2 MiB service banks are affected. Break before make on the
// code and constant blocks. Writable state stays execute-never throughout.
fn servicePermissions(role: service.Role, execute: bool) void {
    const words: [*]volatile u32 = @ptrCast(&s2_l2_table_0);
    const code: u32 = @intCast(role.text());
    const ro: u32 = @intCast(role.constants());
    words[2 * (code >> 21)] = 0;
    words[2 * (ro >> 21)] = 0;
    asm volatile (
        \\dsb sy
        \\mcr p15, 4, %[z], c8, c3, 4
        \\dsb sy
        \\isb
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true });
    inline for (.{ code, ro }, 0..) |addr, i| {
        const flags = if (execute) S2_AP_RO else S2_AP_RW;
        const xn = if (execute and i == 0) @as(u64, 0) else S2_XN;
        const desc = @as(u64, addr) | S2_DESC_BLOCK | S2_MEMATTR_WB | flags | S2_SH_IS | S2_AF | xn;
        const index = 2 * (addr >> 21);
        words[index + 1] = @truncate(desc >> 32);
        hw.dmb();
        words[index] = @truncate(desc);
    }
    hw.dsb();
    hw.isb();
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
        : .{ .memory = true });
}

// ============================================================================
// EL2 (HYP MODE) EXCEPTION HANDLERS — Called directly from `remox_hyp_vectors`!
// ============================================================================

/// Un-maskable EL2 `CNTHP` Hardware Hypervisor Timer FIQ Handler (50 Hz on all 4 cores!).
/// Runs inside ARMv7 HYP (EL2) even when guest `SVC` executes `cpsid aif`!
export fn remoxHypFiqHandler(core_id: u32, guest_pc: u32, guest_cpsr: u32) callconv(.c) void {
    if (comptime !hw.IS_ARMV7) return;
    const cid: usize = core_id & 3;
    const begin_us = hw.read32(hw.SYSTIMER_BASE + 4);

    // 1. Immediately reload CNTHP_TVAL & keep CNTHP_CTL=1 (deasserts nCNTHPIRQ cleanly)
    const reload = @as(*const volatile u32, &hyp_state.cnthp_reload).*;
    const safe_reload: u32 = if (reload != 0) reload else policy.default_counter_hz / policy.supervisor_hz;
    asm volatile (
        \\mcr p15, 4, %[t], c14, c2, 0
        \\mov r1, #1
        \\mcr p15, 4, r1, c14, c2, 1
        :
        : [t] "r" (safe_reload),
        : .{ .r1 = true, .memory = true });

    // 2. Record un-maskable EL2 telemetry directly into Stage-2-protected HypState
    const ticks_p: *volatile u32 = &hyp_state.fiq_ticks[cid];
    ticks_p.* = ticks_p.* +% 1;

    @as(*volatile u32, &hyp_state.last_guest_pc[cid]).* = guest_pc;
    @as(*volatile u32, &hyp_state.last_guest_cpsr[cid]).* = guest_cpsr;

    gollum.capture(cid, guest_pc, guest_cpsr);
    foundation.supervisorTick(cid);
    const dt = hw.read32(hw.SYSTIMER_BASE + 4) -% begin_us;
    const high: *volatile u32 = &hyp_state.max_handler_us[cid];
    high.* = @max(high.*, dt);

    // Track preemptions where guest SVC/IRQ had I (bit 7) or F (bit 6) masked!
    if ((guest_cpsr & 0xC0) != 0) {
        const mh_p: *volatile u32 = &hyp_state.fiq_masked_hits[cid];
        mh_p.* = mh_p.* +% 1;
    }
}

/// ARMv7 HYP Trap Dispatcher (`HVC #imm16` + Stage-2 Data/Prefetch Abort Traps from EL1/EL0!).
/// `a0..a2` = guest `r0..r2`, `hsr` = Hyp Syndrome Register (`MRC p15, 4, r3, c5, c2, 0`).
export fn remoxHypTrapDispatch(a0: u32, a1: u32, a2: u32, hsr: u32) callconv(.c) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;
    _ = a2;

    const cid: usize = hypCoreId();
    const ec: u32 = hsr >> 26;

    // Hardware Stage-2 Data Abort (EC=0x24) or Prefetch Abort (EC=0x20) from EL1/EL0!
    // Triggered automatically by ARMv7 silicon whenever EL1/EL0 attempts to touch sealed EL2 memory!
    if (ec == 0x24 or ec == 0x20) {
        const hdfar = asm volatile ("mrc p15, 4, %[r], c6, c0, 0"
            : [r] "=r" (-> u32),
        );
        const hpfar = asm volatile ("mrc p15, 4, %[r], c6, c0, 4"
            : [r] "=r" (-> u32),
        );
        const elr = asm volatile (
            \\.arch_extension virt
            \\mrs %[r], ELR_hyp
            : [r] "=r" (-> u32),
        );
        gollum.recordFault(cid, elr, hsr, hdfar);
        const fc_p: *volatile u32 = &hyp_state.s2_faults;
        fc_p.* = fc_p.* +% 1;
        @as(*volatile u32, &hyp_state.last_s2_hsr).* = hsr;
        @as(*volatile u32, &hyp_state.last_s2_hdfar).* = hdfar;
        @as(*volatile u32, &hyp_state.last_s2_hpfar).* = hpfar;
        @as(*volatile u32, &hyp_state.last_s2_elr).* = elr;
        // A four-byte skip is defined only for the explicit ARM-state
        // diagnostics. Never resume past a real fault with unknown effects.
        const probe = cid == 0 and ec == 0x24 and
            @as(*const volatile u32, &hyp_state.s2_probe_armed).* != 0 and
            (hdfar == @intFromPtr(&hyp_vault_secret) or hdfar == @intFromPtr(&foundation.g_mailboxes) or
                hdfar == @intFromPtr(&s2_l3_vault));
        if (!probe) {
            foundation.publishVoteFromHyp(cid, hsr, 0, &@as([6]i32, @splat(0)));
            hw.dsb();
            while (true) asm volatile ("wfe" ::: .{ .memory = true });
        }
        @as(*volatile u32, &hyp_state.s2_probe_caught).* = 1;
        const next_elr = elr +% 4;
        asm volatile (
            \\.arch_extension virt
            \\msr ELR_hyp, %[v]
            :
            : [v] "r" (next_elr),
            : .{ .memory = true });
        return S2_FAULT_SENTINEL;
    }

    const hvc_cnt_p: *volatile u32 = &hyp_state.hvc_calls[cid];
    hvc_cnt_p.* = hvc_cnt_p.* +% 1;

    if (ec != 0x12) return HVC_ERR_UNKNOWN; // Only HVC from AArch32
    const imm16: u32 = hsr & 0xFFFF;

    switch (imm16) {
        // HVC #0xF001: Hardware EL2 Attestation & Vault Seal Init (`a0 = boot_cpsr`)
        0xF001 => {
            const hvbar = asm volatile ("mrc p15, 4, %[r], c12, c0, 0"
                : [r] "=r" (-> u32),
            );
            const hcr = asm volatile ("mrc p15, 4, %[r], c1, c1, 0"
                : [r] "=r" (-> u32),
            );
            @as(*volatile u32, &hyp_state.hvbar).* = hvbar;
            @as(*volatile u32, &hyp_state.hcr).* = hcr;
            if (a0 != 0 and cid == 0 and !isActive()) {
                gollum.begin();
                @as(*volatile u32, &hyp_state.boot_cpsr).* = a0;
                @as(*volatile u32, &hyp_state.active).* = 1;
                // Seal EL2 private secret canary (unreadable by EL1/EL0 once Stage-2 is armed!)
                @as(*volatile u32, &hyp_vault_secret[0]).* = 0xF00D_CAFE;
                @as(*volatile u32, &hyp_vault_secret[1]).* = 0x5EED_E120;
            }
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
            const reload = smp.timer_freq_hz / policy.supervisor_hz;
            @as(*volatile u32, &hyp_state.cnthp_reload).* = reload;

            const reg = LOCAL_TIMER_IRQCNTL_BASE + @as(u32, @intCast(cid)) * 4;
            const cur = hypRead32(reg);
            hypWrite32(reg, cur | CNTHP_FIQ_BIT);

            asm volatile (
                \\mcr p15, 4, %[t], c14, c2, 0
                \\mov r1, #1
                \\mcr p15, 4, r1, c14, c2, 1
                \\dsb sy
                \\isb
                :
                : [t] "r" (reload),
                : .{ .r1 = true, .memory = true });
            @as(*volatile u32, &hyp_state.cnthp_armed[cid]).* = 1;
            return reload;
        },

        // HVC #0xF004: Build & Arm ARMv7 LPAE Stage-2 Hardware Memory Wall (`VTTBR` + `VTCR` + `HCR.VM=1`) on this core!
        0xF004 => {
            if (@as(*const volatile u32, &hyp_state.s2_tables_ready).* == 0) {
                hypBuildStage2Tables();
            }
            const vttbr_lo: u32 = @intFromPtr(&s2_l1_table);
            const vttbr_hi: u32 = VTTBR_VMID_HI;
            const vtcr: u32 = VTCR_VAL;
            const new_hcr: u32 = 0x09; // HCR.FMO (bit 3) | HCR.VM (bit 0 = Stage-2 MMU ON!)

            asm volatile (
                \\mcr  p15, 4, %[vtcr], c2, c1, 2
                \\mcrr p15, 6, %[vlo], %[vhi], c2
                \\dsb  sy
                \\isb
                \\mov  r1, #0
                \\mcr  p15, 4, r1, c8, c7, 4
                \\dsb  sy
                \\isb
                \\mcr  p15, 4, %[hcr], c1, c1, 0
                \\dsb  sy
                \\isb
                :
                : [vtcr] "r" (vtcr),
                  [vlo] "r" (vttbr_lo),
                  [vhi] "r" (vttbr_hi),
                  [hcr] "r" (new_hcr),
                : .{ .r1 = true, .memory = true });

            @as(*volatile u32, &hyp_state.vtcr).* = vtcr;
            @as(*volatile u32, &hyp_state.vttbr_lo).* = vttbr_lo;
            @as(*volatile u32, &hyp_state.vttbr_hi).* = vttbr_hi;
            @as(*volatile u32, &hyp_state.hcr).* = new_hcr;
            @as(*volatile u32, &hyp_state.s2_armed[cid]).* = 1;
            return HVC_MAGIC_S2_OK;
        },

        // HVC #0xF005: Arm/Disarm intentional Stage-2 intrusion self-test probe flag (`a0 = 0|1`)
        0xF005 => {
            if (cid != 0 or a0 > 1) return HVC_ERR_BOUNDS;
            @as(*volatile u32, &hyp_state.s2_probe_armed).* = a0;
            @as(*volatile u32, &hyp_state.s2_probe_caught).* = 0;
            return 0;
        },

        // A Matrix can request startup, image handoff, or reset. There
        // is deliberately no hypercall for feeding the running watchdog.
        0xF006 => {
            if (cid != 0) return HVC_ERR_BOUNDS;
            switch (a0) {
                @backingInt(Control.start) => {
                    if (foundation.started()) return HVC_ERR_BOUNDS;
                    hotload.armWatchdog(policy.watchdog_seconds);
                    foundation.start();
                },
                @backingInt(Control.reload) => {
                    if (!smp.isParkRequested()) return HVC_ERR_BOUNDS;
                    hotload.armWatchdog(policy.hotload_watchdog_seconds);
                },
                @backingInt(Control.reset) => hotload.resetHardware(),
                @backingInt(Control.recovered) => foundation.acknowledge(),
                @backingInt(Control.jit_write) => jitPermissions(false),
                @backingInt(Control.jit_execute) => jitPermissions(true),
                @backingInt(Control.js_write) => servicePermissions(.quickjs, false),
                @backingInt(Control.js_execute) => servicePermissions(.quickjs, true),
                @backingInt(Control.player_write) => servicePermissions(.nexus7, false),
                @backingInt(Control.player_execute) => servicePermissions(.nexus7, true),
                @backingInt(Control.tvcal_write) => servicePermissions(.tvcal, false),
                @backingInt(Control.tvcal_execute) => servicePermissions(.tvcal, true),
                @backingInt(Control.desktop_write) => servicePermissions(.desktop, false),
                @backingInt(Control.desktop_execute) => servicePermissions(.desktop, true),
                @backingInt(Control.scenes_write) => servicePermissions(.scenes, false),
                @backingInt(Control.scenes_execute) => servicePermissions(.scenes, true),
                else => return HVC_ERR_UNKNOWN,
            }
            return 0;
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
            const vault_s: u32 = @intFromPtr(&__hyp_vault_start);
            const vault_e: u32 = @intFromPtr(&__hyp_vault_end);
            // Zero-Trust physical bounds check: must be 4-byte aligned, inside ARM guest RAM,
            // and NEVER inside EL2's own `.foundation_vault` or MMIO!
            if ((pa & 3) != 0 or (pa & 0xFFF) > 4096 - @sizeOf(HypVoteReq) or pa < 0x0000_8000 or pa > 0x2FFF_FFC0 or (pa >= vault_s and pa < vault_e)) {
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

            foundation.publishVoteFromHyp(cid, status, wcet_us, &vec);
            return 0;
        },

        else => return HVC_ERR_UNKNOWN,
    }
}

// ============================================================================
// SVC (EL1) -> HYP (EL2) HYPERCALL WRAPPERS & SILICON PROOF SUITES
// ============================================================================

pub inline fn isActive() bool {
    if (comptime !hw.IS_ARMV7) return false;
    return @as(*const volatile u32, &hyp_state.active).* != 0;
}

pub inline fn stage2Mask() u32 {
    if (comptime !hw.IS_ARMV7) return 0;
    var m: u32 = 0;
    for (0..4) |c| {
        if (@as(*const volatile u32, &hyp_state.s2_armed[c]).* != 0) {
            m |= (@as(u32, 1) << @intCast(c));
        }
    }
    return m;
}

pub inline fn isStage2Active() bool {
    return stage2Mask() != 0;
}

/// Called once by Core 0 right after `mmu.enable(...)`: attests real ARMv7 `HYP` mode (0x1A)
/// and initializes EL2 vault state inside EL2 via `HVC #0xF001`.
pub fn initFromBootCpsr(boot_cpsr: u32) bool {
    if (comptime !hw.IS_ARMV7) return false;
    if ((boot_cpsr & 0x1F) != 0x1A) {
        @as(*volatile u32, &hyp_state.boot_cpsr).* = boot_cpsr;
        @as(*volatile u32, &hyp_state.active).* = 0;
        return false;
    }
    const magic = callHvcAttestWithCpsr(boot_cpsr);
    hw.dsb();
    return magic == HVC_MAGIC_EL2;
}

pub fn callHvcAttest() u32 {
    return callHvcAttestWithCpsr(0);
}

fn callHvcAttestWithCpsr(cpsr: u32) u32 {
    if (comptime !hw.IS_ARMV7) return 0;
    return asm volatile (
        \\.arch_extension virt
        \\hvc #0xF001
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (cpsr),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
}

pub fn callHvcTranslate(va: u32) u32 {
    if (comptime !hw.IS_ARMV7) return 1;
    if (!isActive()) return 1;
    return asm volatile (
        \\.arch_extension virt
        \\hvc #0xF002
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (va),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
}

pub const Control = enum(u32) { start = 1, reload = 3, reset, recovered, jit_write, jit_execute, js_write, js_execute, player_write, player_execute, tvcal_write, tvcal_execute, desktop_write, desktop_execute, scenes_write, scenes_execute };
pub fn control(op: Control) bool {
    if (comptime !hw.IS_ARMV7) return false;
    if (!isActive()) return false;
    const result = asm volatile (
        \\.arch_extension virt
        \\hvc #0xF006
        : [ret] "={r0}" (-> u32),
        : [op] "{r0}" (@backingInt(op)),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
    return result == 0;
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
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
}

/// Enable ARMv7 LPAE Stage-2 Hardware Memory Isolation (`VTTBR` + `VTCR` + `HCR.VM=1`) on this core!
pub fn armStage2OnThisCore() bool {
    if (comptime !hw.IS_ARMV7) return false;
    if (!isActive()) return false;
    const res = asm volatile (
        \\.arch_extension virt
        \\mov r0, #0
        \\hvc #0xF004
        : [ret] "={r0}" (-> u32),
        :
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
    return res == HVC_MAGIC_S2_OK;
}

fn setStage2ProbeMode(armed: u32) void {
    if (comptime !hw.IS_ARMV7) return;
    if (!isActive()) return;
    _ = asm volatile (
        \\.arch_extension virt
        \\hvc #0xF005
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (armed),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
}

inline fn cleanCacheLinePoC(addr: usize) void {
    const aligned: u32 = @truncate(addr & ~@as(usize, 63));
    asm volatile (
        \\mcr p15, 0, %[a0], c7, c10, 1
        \\mcr p15, 0, %[a1], c7, c10, 1
        \\dsb sy
        :
        : [a0] "r" (aligned),
          [a1] "r" (aligned +% 64),
        : .{ .memory = true });
}

pub fn callHvcVote(core_id: u32, req: *const HypVoteReq) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;
    const va: u32 = @intFromPtr(req);
    cleanCacheLinePoC(va);
    return callHvcVoteRaw(core_id, va);
}

pub fn callHvcVoteRaw(core_id: u32, va: u32) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;
    if (!isActive()) return HVC_ERR_UNKNOWN;
    return asm volatile (
        \\.arch_extension virt
        \\hvc #0xF00D
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (core_id),
          [a1] "{r1}" (va),
        : .{ .r2 = true, .r3 = true, .memory = true });
}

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
            : .{ .memory = true });
    }
    while (true) {}
}

pub fn parkSecondaryInHyp(park_stub_addr: u32) noreturn {
    if (comptime hw.IS_ARMV7) {
        asm volatile (
            \\.arch_extension virt
            \\hvc #0xB008
            :
            : [a0] "{r0}" (park_stub_addr),
            : .{ .memory = true });
    }
    while (true) {}
}

/// Format live EL2 Hardware Hypervisor + LPAE Stage-2 status (`ssh remox@remox.local "hyp"`).
pub fn formatStatus(out: []u8) []const u8 {
    hw.dmb();
    const act = isActive();
    const s2_mask = stage2Mask();
    const s2_cnt: u32 = @popCount(s2_mask & 0xF);
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX v3.2 THE FOUNDATION // ARMv7 EL2 HYP + LPAE STAGE-2 HARDWARE WALL\n" ++
            "  STATE     : {s} (boot_cpsr=0x{X:0>8}, mode=0x{X:0>2})\n" ++
            "  EL2 REGS  : HVBAR=0x{X:0>8}  HCR=0x{X:0>8} (FMO={d} VM={d})  CNTHP_RELOAD={d} (50Hz)\n" ++
            "  STAGE-2   : {s} ({d}/4 cores)  VTCR=0x{X:0>8}  VTTBR=0x{X:0>8}_{X:0>8}  FAULTS={d}\n" ++
            "  VAULT MAP : 0x{X:0>8}..0x{X:0>8} (STACKS+S2+SECRET=NO-ACCESS, RO=0x{X:0>8}..0x{X:0>8})\n" ++
            "  ZERO-TRUST: HVC_VOTES={d}  ATS1CPR_OK={d}  REJECTED={d}  LAST_S2_HDFAR=0x{X:0>8}\n" ++
            "  CORE  CNTHP  S2_MMU  EL2_FIQ_TICKS  MASKED_HITS  HVC_CALLS  LAST_GUEST_PC  GUEST_CPSR\n",
        .{
            if (act) "ACTIVE (REAL EL2 HYP 0x1A)" else "INACTIVE (BOOTED IN SVC 0x13 — FLASH & REBOOT!)",
            hyp_state.boot_cpsr,
            hyp_state.boot_cpsr & 0x1F,
            hyp_state.hvbar,
            hyp_state.hcr,
            (hyp_state.hcr >> 3) & 1,
            hyp_state.hcr & 1,
            hyp_state.cnthp_reload,
            if (s2_cnt == 4) "SEALED (4/4 CORES)" else if (s2_cnt > 0) "PARTIAL" else "OFF",
            s2_cnt,
            hyp_state.vtcr,
            hyp_state.vttbr_hi,
            hyp_state.vttbr_lo,
            hyp_state.s2_faults,
            @intFromPtr(&__hyp_vault_start),
            @intFromPtr(&__hyp_vault_end),
            @intFromPtr(&__hyp_ro_start),
            @intFromPtr(&__hyp_ro_end),
            hyp_state.vote_hvcs,
            hyp_state.ats1cpr_ok,
            hyp_state.ats1cpr_rejected,
            hyp_state.last_s2_hdfar,
        },
    ) catch return out[0..0];
    pos += hdr.len;

    for (0..4) |c| {
        const s2_on = ((s2_mask >> @intCast(c)) & 1) != 0;
        const line = std.fmt.bufPrint(
            out[pos..],
            "  C{d}    {s:<5}  {s:<6}  {d:>13}  {d:>11}  {d:>9}  0x{X:0>8}     0x{X:0>8}\n",
            .{
                c,
                if (hyp_state.cnthp_armed[c] != 0) "ARMED" else "OFF",
                if (s2_on) "VM=1" else "OFF",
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

/// Live EL2 Silicon Proof Suite (`ssh remox@remox.local "hyp-test"`).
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
    const magic = callHvcAttest();

    const fiq_before = @as(*const volatile u32, &hyp_state.fiq_ticks[cid]).*;
    const masked_before = @as(*const volatile u32, &hyp_state.fiq_masked_hits[cid]).*;
    const t0 = foundation.readCntpct();
    const wait_ticks: u64 = (foundation.cntpctFreqHz() * 65) / 1000;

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
        "REMOX v3.2 EL2 HYP SILICON PROOF SUITE (Core {d})\n" ++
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

noinline fn s2ProbeLoad32(addr: u32) u32 {
    if (comptime !hw.IS_ARMV7) return 0;
    return asm volatile (
        \\ldr r0, [%[a]]
        : [ret] "={r0}" (-> u32),
        : [a] "r" (addr),
        : .{ .memory = true });
}

noinline fn s2ProbeStore32(addr: u32, val: u32) void {
    if (comptime !hw.IS_ARMV7) return;
    asm volatile (
        \\str %[v], [%[a]]
        :
        : [a] "r" (addr),
          [v] "r" (val),
        : .{ .r0 = true, .memory = true });
}

/// Live ARMv7 LPAE Stage-2 Hardware Intrusion Proof Suite (`ssh remox@remox.local "s2-test"`):
/// Executes REAL Ring-0 SVC kernel reads/writes against EL2-sealed pages to prove ARMv7 silicon blocks them!
pub fn runStage2SelfTest(out: []u8) []const u8 {
    if (comptime !hw.IS_ARMV7) {
        return std.fmt.bufPrint(out, "Stage-2 self-test requires ARMv7 (Pi 2B/3).\n", .{}) catch out[0..0];
    }
    if (!isActive() or !isStage2Active()) {
        return std.fmt.bufPrint(out, "Stage-2 VTTBR is INACTIVE (boot in EL2 HYP mode first!).\n", .{}) catch out[0..0];
    }

    const mask = stage2Mask();
    const p1 = (mask == 0x0F) and ((hyp_state.hcr & 0x09) == 0x09);

    // [2] Ring-0 SVC tries to READ EL2 Private Secret Vault (S2AP=0b00 NO-ACCESS!)
    const secret_va: u32 = @intFromPtr(&hyp_vault_secret[0]);
    setStage2ProbeMode(1);
    const f_before2 = hyp_state.s2_faults;
    const read_val = s2ProbeLoad32(secret_va);
    const hsr2 = hyp_state.last_s2_hsr;
    const hdfar2 = hyp_state.last_s2_hdfar;
    const p2 = (hyp_state.s2_faults == f_before2 + 1) and (read_val == S2_FAULT_SENTINEL) and
        ((hsr2 >> 26) == 0x24) and (hdfar2 == secret_va);

    // [3] Ring-0 SVC tries to FORGE Core 0's Quorum Vote directly in g_mailboxes[0] (S2AP=0b01 READ-ONLY!)
    const mb_va: u32 = @intFromPtr(&foundation.g_mailboxes[0]);
    const seq_before = @as(*const volatile u32, @ptrFromInt(mb_va)).*;
    const f_before3 = hyp_state.s2_faults;
    s2ProbeStore32(mb_va, 0xDEAD_BEEF);
    const seq_after = @as(*const volatile u32, @ptrFromInt(mb_va)).*;
    const hsr3 = hyp_state.last_s2_hsr;
    const hdfar3 = hyp_state.last_s2_hdfar;
    const wnr3 = (hsr3 >> 6) & 1;
    const p3 = (hyp_state.s2_faults == f_before3 + 1) and (seq_after != 0xDEAD_BEEF) and (seq_after >= seq_before) and
        ((hsr3 >> 26) == 0x24) and (wnr3 == 1) and (hdfar3 == mb_va);

    // [4] Ring-0 SVC tries to TAMPER with Stage-2 Page Table itself (s2_l3_vault, S2AP=0b00 NO-ACCESS!)
    const pt_va: u32 = @intFromPtr(&s2_l3_vault[0]);
    const f_before4 = hyp_state.s2_faults;
    s2ProbeStore32(pt_va, 0);
    const hsr4 = hyp_state.last_s2_hsr;
    const hdfar4 = hyp_state.last_s2_hdfar;
    const p4 = (hyp_state.s2_faults == f_before4 + 1) and ((hsr4 >> 26) == 0x24) and (hdfar4 == pt_va);
    setStage2ProbeMode(0);

    // [5] Legitimate SVC Read of g_mailboxes[0] (S2AP=0b01) + Legitimate EL2 HVC #0xF00D Vote -> 0 new faults!
    const f_before5 = hyp_state.s2_faults;
    const seq_legit_before = @as(*const volatile u32, @ptrFromInt(mb_va)).*;
    var req: HypVoteReq align(64) = .{ .status = 0, .wcet_us = 12, .vec = .{ 1, 2, 3, 4, 5, 6 } };
    const hvc_rc = callHvcVote(hypCoreId(), &req);
    const seq_legit_after = @as(*const volatile u32, @ptrFromInt(mb_va)).*;
    const p5 = (hvc_rc == 0) and (hyp_state.s2_faults == f_before5) and (seq_legit_after > seq_legit_before);

    return std.fmt.bufPrint(
        out,
        "REMOX v3.2 ARMv7 LPAE STAGE-2 HARDWARE WALL PROOF SUITE (FROM RING-0 SVC!)\n" ++
            "  [1] Stage-2 Active 4/4 Cores : {s} (mask=0x{X:0>2}, HCR=0x{X:0>8}, VTCR=0x{X:0>8}, VTTBR=0x{X:0>8})\n" ++
            "  [2] SVC Read EL2 Secret Vault: {s} (VA=0x{X:0>8} -> BLOCKED! EC=0x{X:0>2} DFSC=0x{X:0>2} ret=0x{X:0>8})\n" ++
            "  [3] SVC Forge Quorum Mailbox : {s} (VA=0x{X:0>8} -> BLOCKED! EC=0x{X:0>2} WnR={d} DFSC=0x{X:0>2} seq={d} intact!)\n" ++
            "  [4] SVC Tamper S2 Page Table : {s} (VA=0x{X:0>8} -> BLOCKED! EC=0x{X:0>2} DFSC=0x{X:0>2})\n" ++
            "  [5] Legit RO Read + HVC Vote : {s} (seq {d} -> {d}, 0 faults, ONLY EL2 can write g_mailboxes!)\n" ++
            "  OVERALL STAGE-2 VERDICT      : {s}\n",
        .{
            if (p1) "PASS" else "FAIL",
            mask,
            hyp_state.hcr,
            hyp_state.vtcr,
            hyp_state.vttbr_lo,
            if (p2) "PASS" else "FAIL",
            secret_va,
            hsr2 >> 26,
            hsr2 & 0x3F,
            read_val,
            if (p3) "PASS" else "FAIL",
            mb_va,
            hsr3 >> 26,
            wnr3,
            hsr3 & 0x3F,
            seq_after,
            if (p4) "PASS" else "FAIL",
            pt_va,
            hsr4 >> 26,
            hsr4 & 0x3F,
            if (p5) "PASS" else "FAIL",
            seq_legit_before,
            seq_legit_after,
            if (p1 and p2 and p3 and p4 and p5) "ALL 5/5 ARMv7 LPAE STAGE-2 HARDWARE WALLS VERIFIED!" else "CHECK FAILURES ABOVE",
        },
    ) catch out[0..0];
}
