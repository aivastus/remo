//! REMOX v3.3 "THE FOUNDATION" — ARMv7 EL2 HYP Hypervisor + Per-Core LPAE Stage-2 (`VMID 1..4`)!
//!
//! Hardware-enforced 3-tier silicon privilege isolation on BCM2836 Quad-Core Cortex-A7:
//!   - EL2 HYP (`0x1A`): The Foundation — private `SP_hyp` stacks (`4x8KB`), `HVBAR`, `HCR = 0x09` (`FMO=1 | VM=1`),
//!     un-maskable 50 Hz `CNTHP` EL2 Timer FIQ on all 4 cores, and per-core ARMv7 LPAE Stage-2 (`VMID 1..4`):
//!       * `.text.foundation` (EL2 code)                  -> Stage-2 `S2AP=0b00, XN=1` (INVISIBLE to EL1/EL0!)
//!       * `.foundation_vault.stacks` (`SP_hyp`)          -> Stage-2 `S2AP=0b00, XN=1` (NO ACCESS from EL1/EL0!)
//!       * `.foundation_vault.tables` (Stage-2 L1/L2/L3)  -> Stage-2 `S2AP=0b00, XN=1` (NO ACCESS from EL1/EL0!)
//!       * `.foundation_vault.secret` (EL2 Key Vault)     -> Stage-2 `S2AP=0b00, XN=1` (NO ACCESS from EL1/EL0!)
//!       * `.foundation_vault.ro` (mailboxes/manifest)    -> Stage-2 `S2AP=0b01, XN=1` (READ-ONLY from EL1/EL0!)
//!       * Per-Core MMIO Fences (`PM_WDOG`, `RNG`, `HVS`, `PV2`, `USB`, `V3D`) -> Stage-2 `S2AP=0b01` on non-owners!
//!       * `.rapp` PL0 App Sandboxes (`0x0600_0000..`)    -> Strict split W^X (`RX` code+trampoline, `RW+XN` data+stack)!
//!       * `.rms` Signed Services                         -> TOCTOU-free SHA-256 measured `RX` gate!
//!       * Zero-Cooperation PL2 Core 0 Resurrection       -> `ELR_hyp`/`SPSR_hyp` hijack on 3-of-4 ballot!
//!
//! CRITICAL INVARIANT:
//!   HYP runs with `HSCTLR.M = 0` (Strongly-Ordered uncached physical RAM). Therefore:
//!   1. All shared HYP<->SVC state lives in `.foundation_vault.ro` (Non-Cacheable in EL1 Stage-1 MMU).
//!   2. EL2 handlers (`remoxHypFiqHandler`, `remoxHypTrapDispatch`) use strictly 32-bit aligned accesses,
//!      zero VFP/NEON, zero `std.fmt`, zero indirect calls, and zero locks.

const std = @import("std");
const hw = @import("hw.zig");
const abi = @import("foundation_abi.zig");
const crypto = @import("foundation_crypto.zig");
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
pub const HVC_ERR_LOCKED: u32 = 0xDEAD_F003;
pub const HVC_ERR_UNKNOWN: u32 = 0xDEAD_F0FF;
pub const S2_FAULT_SENTINEL: u32 = 0xDEAD_5200;

const LOCAL_TIMER_IRQCNTL_BASE: u32 = 0x4000_0040; // + core_id * 4
const CNTHP_FIQ_BIT: u32 = 0x40; // Bit 6 = nCNTHPIRQ -> FIQ (routed to EL2 via HCR.FMO=1!)

// BCM2836 Hardware RNG (0x3F10_4000) for sealing the EL2 Key Vault directly inside PL2.
const RNG_BASE: u32 = hw.PERIPH_BASE + 0x0010_4000;
const RNG_CTRL: u32 = RNG_BASE + 0x00;
const RNG_STATUS: u32 = RNG_BASE + 0x04;
const RNG_DATA: u32 = RNG_BASE + 0x08;

// ARMv7-A LPAE Stage-2 VTCR (ARM DDI 0406C B4.1.158):
//   Bit 31     = 1 (SBOP / RES1)
//   SH0[13:12] = 0b11 (Inner Shareable)
//   ORGN0[11:10]= 0b00 (Outer Non-Cacheable -> 100% coherent with HSCTLR.M=0 EL2 writes!)
//   IRGN0[9:8] = 0b00 (Inner Non-Cacheable)
//   SL0[7:6]   = 0b01 (Start lookup at Level 1 -> 4 x 1GB entries covering 32-bit 4GB IPA!)
//   S[4]       = 0, T0SZ[3:0] = 0 (32-bit IPA)
const VTCR_VAL: u32 = 0x8000_3040;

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
extern const __foundation_text_start: u8;
extern const __foundation_text_end: u8;
extern const __image_ro_end: u8;
extern const __image_text_end: u8;
extern const __jit_begin: u8;
extern const __jit_end: u8;
extern const __hyp_vault_start: u8;
extern const __hyp_vault_end: u8;
extern const __hyp_ro_start: u8;
extern const __hyp_ro_end: u8;

const L1Table = extern struct {
    entries: [4]u64 = @splat(0),
    _pad: [508]u64 = @splat(0),
};

// Stage-2 LPAE Translation Tables — sealed Stage-2 `S2AP=0b00` (NO ACCESS from EL1/EL0!)
// Per-core L1 + L2_0 tables give each CPU its own hardware VMID (1..4) and MMIO ownership view.
var s2_l1_tables: [4]L1Table align(4096) linksection(".foundation_vault.tables") = @splat(.{});
var s2_l2_table_0: [4][512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(@splat(0));
var s2_l2_table_1: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_image: [3][512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(@splat(0));
var s2_l3_jit: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_apps: [4][512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(@splat(0));
var s2_l3_peripherals: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_periph_sec_pm: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_periph_sec_hvs: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_periph_c1_usb: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_periph_c23_usb: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_periph_sec_v3d: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);
var s2_l3_vault: [512]u64 align(4096) linksection(".foundation_vault.tables") = @splat(0);

// EL2-Only Private Secret Key Vault Page — sealed Stage-2 `S2AP=0b00` (unreadable even from Ring-0 SVC!)
// [0..2]: intrusion canary, [8..16]: 256-bit hardware-sealed Foundation attestation root key.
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
    // Stage-2 Hardware Wall telemetry (SWMR per-core array -> zero SMP RMW race!)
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
pub var hyp_manifest: abi.VaultManifest align(64) linksection(".foundation_vault.ro") = .{};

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

inline fn permToS2Ap(perm: policy.MmioPerm) u64 {
    return switch (perm) {
        .none => S2_AP_NONE,
        .ro => S2_AP_RO,
        .rw => S2_AP_RW,
    };
}

fn fillPeriphBlock(table: *[512]u64, base_pa: u32, cid: usize) linksection(".foundation_text") void {
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        const addr: u32 = base_pa + @as(u32, @intCast(i * 4096));
        const ap = permToS2Ap(policy.mmioPagePerm(cid, addr -% hw.PERIPH_BASE));
        hypStoreDesc64(table, i, @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_DEV | ap | S2_AF | S2_XN);
    }
}

/// Build Per-Core ARMv7 LPAE Stage-2 Translation Tables (`VMID 1..4`) inside EL2.
fn hypBuildStage2Tables() linksection(".foundation_text") void {
    const vault_start: u32 = @intFromPtr(&__hyp_vault_start);
    const ro_start: u32 = @intFromPtr(&__hyp_ro_start);
    const ro_end: u32 = @intFromPtr(&__hyp_ro_end);
    const vault_mb2_idx: usize = vault_start >> 21;
    const image_begin: u32 = @intFromPtr(&__kernel_start);
    const ftext_start: u32 = @intFromPtr(&__foundation_text_start);
    const ftext_end: u32 = @intFromPtr(&__foundation_text_end);
    const image_end: u32 = @intFromPtr(&__image_ro_end);
    const text_end: u32 = @intFromPtr(&__image_text_end);
    const mmu = @import("mmu.zig");
    const apps_start: u32 = mmu.USER_SANDBOX_MB_START << 20;
    const apps_end: u32 = apps_start + (mmu.USER_SANDBOX_COUNT << 20);
    const apps_mb2_start: usize = apps_start >> 21;
    const apps_mb2_end: usize = apps_end >> 21;

    // 1. Level-3 Vault Table (2 MiB EL2 Foundation Vault):
    //    - [__hyp_ro_start, __hyp_ro_end) and Gollum final 4 KiB page: Stage-2 READ-ONLY (S2AP=0b01)
    //    - Stacks, Stage-2 page tables, Key Vault: Stage-2 NO ACCESS (S2AP=0b00)!
    var p: usize = 0;
    while (p < 512) : (p += 1) {
        const pa: u32 = vault_start + @as(u32, @intCast(p * 4096));
        const ap: u64 = if ((pa >= ro_start and pa < ro_end) or pa == @intFromPtr(&__hyp_vault_end) - 4096) S2_AP_RO else S2_AP_NONE;
        const desc: u64 = @as(u64, pa) | S2_DESC_PAGE | S2_MEMATTR_WB | ap | S2_SH_IS | S2_AF | S2_XN;
        hypStoreDesc64(&s2_l3_vault, p, desc);
    }

    // 2. Level-3 App Sandbox Tables (8 x 1 MiB = 4 x 2 MiB blocks):
    //    Start strictly RW+XN (zero RWX pages anywhere in memory!). `HVC #0xF007` seals
    //    installed `.rapp` code pages + exit trampoline as RX while keeping data/stack RW+XN.
    var ab: usize = 0;
    while (ab < 4) : (ab += 1) {
        const base_pa: u32 = apps_start + @as(u32, @intCast(ab << 21));
        var i: usize = 0;
        while (i < 512) : (i += 1) {
            const addr = base_pa + @as(u32, @intCast(i * 4096));
            hypStoreDesc64(&s2_l3_apps[ab], i, @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_WB | S2_AP_RW | S2_SH_IS | S2_AF | S2_XN);
        }
    }

    // 3. Per-Core Peripheral L3 Fence Tables:
    //    - Core 0: PM_WDOG RO, owns RNG/HVS/PV2/USB/V3D RW.
    //    - Core 1: PM_WDOG/RNG/HVS/PV2/V3D RO, owns USB RW (HID/Net workers).
    //    - Cores 2..3: PM_WDOG/RNG/HVS/PV2/USB/V3D RO.
    const pm_blk_pa: u32 = (hw.PERIPH_BASE + 0x0010_0000) & ~@as(u32, 0x1F_FFFF);
    const hvs_blk_pa: u32 = (hw.PERIPH_BASE + 0x0040_0000) & ~@as(u32, 0x1F_FFFF);
    const usb_blk_pa: u32 = (hw.PERIPH_BASE + 0x0098_0000) & ~@as(u32, 0x1F_FFFF);
    const v3d_blk_pa: u32 = (hw.PERIPH_BASE + 0x00C0_0000) & ~@as(u32, 0x1F_FFFF);
    fillPeriphBlock(&s2_l3_peripherals, pm_blk_pa, 0);
    fillPeriphBlock(&s2_l3_periph_sec_pm, pm_blk_pa, 1);
    fillPeriphBlock(&s2_l3_periph_sec_hvs, hvs_blk_pa, 1);
    fillPeriphBlock(&s2_l3_periph_c1_usb, usb_blk_pa, 1);
    fillPeriphBlock(&s2_l3_periph_c23_usb, usb_blk_pa, 2);
    fillPeriphBlock(&s2_l3_periph_sec_v3d, v3d_blk_pa, 1);

    // 4. Shared L3 Image & JIT Tables (populated once on Core 0's L2 pass, then mirrored across Cores 0..3):
    var b: usize = 0;
    while (b < 512) : (b += 1) {
        const pa: u32 = @intCast(b << 21);
        var common_desc: u64 = 0;
        if (b == vault_mb2_idx) {
            common_desc = @as(u64, @intFromPtr(&s2_l3_vault)) | S2_DESC_TABLE;
        } else if (b == image_begin >> 21 or b == (text_end - 1) >> 21 or b == (image_end - 1) >> 21 or b == @intFromPtr(&__jit_begin) >> 21) {
            const table = if (b == @intFromPtr(&__jit_begin) >> 21) &s2_l3_jit else if (b == image_begin >> 21) &s2_l3_image[0] else if (b == (text_end - 1) >> 21) &s2_l3_image[1] else &s2_l3_image[2];
            var i: usize = 0;
            while (i < table.len) : (i += 1) {
                const addr: u32 = pa + @as(u32, @intCast(i * 4096));
                const in_foundation = addr >= ftext_start and addr < ftext_end;
                const ap: u64 = if (in_foundation) S2_AP_NONE else if (addr >= image_begin and addr < image_end) S2_AP_RO else S2_AP_RW;
                const xn: u64 = if (!in_foundation and addr >= image_begin and addr < text_end) @as(u64, 0) else S2_XN;
                hypStoreDesc64(table, i, @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_WB | ap | S2_SH_IS | S2_AF | xn);
            }
            common_desc = @as(u64, @intFromPtr(table)) | S2_DESC_TABLE;
        } else if (pa >= image_begin and pa < image_end) {
            const xn: u64 = if (pa < text_end) @as(u64, 0) else S2_XN;
            common_desc = @as(u64, pa) | S2_DESC_BLOCK | S2_MEMATTR_WB | S2_AP_RO | S2_SH_IS | S2_AF | xn;
        } else if (b >= apps_mb2_start and b < apps_mb2_end) {
            common_desc = @as(u64, @intFromPtr(&s2_l3_apps[b - apps_mb2_start])) | S2_DESC_TABLE;
        } else if (pa >= hw.PERIPH_BASE) {
            common_desc = @as(u64, pa) | S2_DESC_BLOCK | S2_MEMATTR_DEV | S2_AP_RW | S2_AF | S2_XN;
        } else {
            common_desc = @as(u64, pa) | S2_DESC_BLOCK | S2_MEMATTR_WB | S2_AP_RW | S2_SH_IS | S2_AF | S2_XN;
        }

        // Write per-core L2_0 entries with per-core MMIO fences on peripheral blocks!
        var c: usize = 0;
        while (c < 4) : (c += 1) {
            var desc = common_desc;
            if (b == pm_blk_pa >> 21) {
                desc = @as(u64, @intFromPtr(if (c == 0) &s2_l3_peripherals else &s2_l3_periph_sec_pm)) | S2_DESC_TABLE;
            } else if (c != 0 and b == hvs_blk_pa >> 21) {
                desc = @as(u64, @intFromPtr(&s2_l3_periph_sec_hvs)) | S2_DESC_TABLE;
            } else if (c == 1 and b == usb_blk_pa >> 21) {
                desc = @as(u64, @intFromPtr(&s2_l3_periph_c1_usb)) | S2_DESC_TABLE;
            } else if (c >= 2 and b == usb_blk_pa >> 21) {
                desc = @as(u64, @intFromPtr(&s2_l3_periph_c23_usb)) | S2_DESC_TABLE;
            } else if (c != 0 and b == v3d_blk_pa >> 21) {
                desc = @as(u64, @intFromPtr(&s2_l3_periph_sec_v3d)) | S2_DESC_TABLE;
            }
            hypStoreDesc64(&s2_l2_table_0[c], b, desc);
        }
    }

    // 5. Level-2 Table 1 (0x4000_0000 .. 0x7FFF_FFFF): ONLY 0x4000_0000..0x401F_FFFF (BCM2836 Local MMIO) mapped!
    hypStoreDesc64(&s2_l2_table_1, 0, @as(u64, 0x4000_0000) | S2_DESC_BLOCK | S2_MEMATTR_DEV | S2_AP_RW | S2_AF | S2_XN);
    var b1: usize = 1;
    while (b1 < 512) : (b1 += 1) {
        hypStoreDesc64(&s2_l2_table_1, b1, 0);
    }

    // 6. Per-Core Level-1 Tables (4 x 1GB = 4GB IPA per core VMID 1..4):
    var c: usize = 0;
    while (c < 4) : (c += 1) {
        hypStoreDesc64(&s2_l1_tables[c].entries, 0, @as(u64, @intFromPtr(&s2_l2_table_0[c])) | S2_DESC_TABLE);
        hypStoreDesc64(&s2_l1_tables[c].entries, 1, @as(u64, @intFromPtr(&s2_l2_table_1)) | S2_DESC_TABLE);
        hypStoreDesc64(&s2_l1_tables[c].entries, 2, 0);
        hypStoreDesc64(&s2_l1_tables[c].entries, 3, 0);
    }

    asm volatile ("dsb sy" ::: .{ .memory = true });
    @as(*volatile u32, &hyp_state.s2_tables_ready).* = 1;
}

inline fn hypBroadcastTlbi() void {
    asm volatile (
        \\dsb sy
        \\mcr p15, 4, %[z], c8, c3, 4
        \\dsb sy
        \\isb
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true });
}

/// Only CPU 0 compiles and runs REX. Break before make, broadcast
/// TLBIALLNSNHIS and publish each page's valid bit last.
fn jitPermissions(execute: bool) linksection(".foundation_text") void {
    const start = @intFromPtr(&__jit_begin);
    const end = @intFromPtr(&__jit_end);
    const words: [*]volatile u32 = @ptrCast(&s2_l3_jit);
    var addr = start;
    while (addr < end) : (addr += 4096) words[((addr >> 12) & 511) * 2] = 0;
    hypBroadcastTlbi();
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

/// Update fixed 2 MiB service banks across ALL 4 cores' L2 tables with TOCTOU-free SHA-256 measurement!
/// On `execute == true`:
///   1. Seal both `code` and `ro` banks RO+XN first so NO core can mutate bytes during measurement.
///   2. Hash physical `code` + `constants` directly inside EL2 into `hyp_manifest.service_sha256[role]`.
///   3. Flip `code` from RO+XN to RO+RX only after the measurement is recorded.
fn servicePermissions(role: service.Role, execute: bool, code_len: u32, const_len: u32) linksection(".foundation_text") void {
    const code: u32 = @intCast(role.text());
    const ro: u32 = @intCast(role.constants());
    const role_idx: usize = @backingInt(role);
    const role_bit: u32 = @as(u32, 1) << @intCast(role_idx);

    if (!execute) {
        // Clear measurement bit before making service memory writable again.
        const mask_p: *volatile u32 = &hyp_manifest.service_measured_mask;
        mask_p.* = mask_p.* & ~role_bit;
    }

    // Break-before-make across all 4 cores' Stage-2 L2 tables.
    var c: usize = 0;
    while (c < 4) : (c += 1) {
        const words: [*]volatile u32 = @ptrCast(&s2_l2_table_0[c]);
        words[2 * (code >> 21)] = 0;
        words[2 * (ro >> 21)] = 0;
    }
    hypBroadcastTlbi();

    // First phase: when sealing for execution, map BOTH banks RO+XN before hashing (zero TOCTOU!).
    c = 0;
    while (c < 4) : (c += 1) {
        const words: [*]volatile u32 = @ptrCast(&s2_l2_table_0[c]);
        const flags = if (execute) S2_AP_RO else S2_AP_RW;
        inline for (.{ code, ro }) |addr| {
            const desc = @as(u64, addr) | S2_DESC_BLOCK | S2_MEMATTR_WB | flags | S2_SH_IS | S2_AF | S2_XN;
            const index = 2 * (addr >> 21);
            words[index + 1] = @truncate(desc >> 32);
            hw.dmb();
            words[index] = @truncate(desc);
        }
    }
    hw.dsb();
    hw.isb();

    if (!execute) return;

    // Measure immutable RO service bytes inside PL2 using pure-u32 SHA-256!
    const clamped_code: u32 = if (code_len == 0) 4096 else @min(code_len, @as(u32, @intCast(service.block)));
    const clamped_const: u32 = if (const_len == 0) 4096 else @min(const_len, @as(u32, @intCast(service.block)));
    var sha = crypto.Sha256State.init();
    sha.updateLe32Raw(@intCast(role_idx));
    sha.updateLe32Raw(clamped_code);
    sha.updateLe32Raw(clamped_const);
    sha.updatePhysWords(code, clamped_code >> 2);
    sha.updatePhysWords(ro, clamped_const >> 2);
    var digest: [8]u32 = undefined;
    sha.final(&digest);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        @as(*volatile u32, &hyp_manifest.service_sha256[role_idx][i]).* = digest[i];
    }
    const mask_p: *volatile u32 = &hyp_manifest.service_measured_mask;
    mask_p.* = mask_p.* | role_bit;
    hw.dsb();

    // Final phase: flip `code` block from RO+XN to RO+RX across all 4 cores!
    c = 0;
    while (c < 4) : (c += 1) {
        const words: [*]volatile u32 = @ptrCast(&s2_l2_table_0[c]);
        words[2 * (code >> 21)] = 0;
    }
    hypBroadcastTlbi();
    c = 0;
    while (c < 4) : (c += 1) {
        const words: [*]volatile u32 = @ptrCast(&s2_l2_table_0[c]);
        const desc = @as(u64, code) | S2_DESC_BLOCK | S2_MEMATTR_WB | S2_AP_RO | S2_SH_IS | S2_AF;
        const index = 2 * (code >> 21);
        words[index + 1] = @truncate(desc >> 32);
        hw.dmb();
        words[index] = @truncate(desc);
    }
    hw.dsb();
    hw.isb();
}

/// Enforce strict Split W^X on a 1 MiB (256 x 4 KiB) `.rapp` PL0 app sandbox slot (`0..7`).
/// - `code_pages == 0`: unlock entire slot to RW+XN (for installation or Sin City wipe; never executable!).
/// - `1..128`: seal `[0..code_pages)` + exit trampoline page 255 as RO+RX, and `[code_pages..255)` as RW+XN.
fn appPermissions(slot: u32, code_pages: u32) linksection(".foundation_text") bool {
    if (slot >= abi.APP_SLOT_COUNT or !policy.validAppCodePages(code_pages)) return false;
    const mmu = @import("mmu.zig");
    const apps_start: u32 = mmu.USER_SANDBOX_MB_START << 20;
    const tbl_idx: usize = slot >> 1; // 2 x 1 MiB slots per 2 MiB L3 table
    const page_base: usize = (slot & 1) * 256;
    const slot_pa: u32 = apps_start + (slot << 20);
    const words: [*]volatile u32 = @ptrCast(&s2_l3_apps[tbl_idx]);

    // Break-before-make on all 256 pages of this 1 MiB sandbox slot
    var p: usize = 0;
    while (p < 256) : (p += 1) {
        words[(page_base + p) * 2] = 0;
    }
    hypBroadcastTlbi();

    p = 0;
    while (p < 256) : (p += 1) {
        const addr: u32 = slot_pa + @as(u32, @intCast(p * 4096));
        const is_rx = (code_pages != 0) and (p < code_pages or p == 255);
        const ap: u64 = if (is_rx) S2_AP_RO else S2_AP_RW;
        const xn: u64 = if (is_rx) @as(u64, 0) else S2_XN;
        const desc = @as(u64, addr) | S2_DESC_PAGE | S2_MEMATTR_WB | ap | S2_SH_IS | S2_AF | xn;
        const w = (page_base + p) * 2;
        words[w + 1] = @truncate(desc >> 32);
        hw.dmb();
        words[w] = @truncate(desc);
    }
    @as(*volatile u32, &hyp_manifest.app_wx_pages[slot]).* = code_pages;
    hw.dsb();
    hw.isb();
    return true;
}

/// Seed and permanently seal the 256-bit Foundation Key Vault inside `.foundation_vault.secret` (`S2AP=0b00`).
/// Uses BCM2836 Hardware RNG directly inside EL2 when present, with bounded spin + CNTPCT/MIDR fallback.
fn vaultSealKey() linksection(".foundation_text") void {
    if (@as(*const volatile u32, &hyp_manifest.vault_key_sealed).* != 0) return;

    // Enable BCM HW RNG if not already running; bounded wait so QEMU never blocks.
    const ctrl = hypRead32(RNG_CTRL);
    if ((ctrl & 1) == 0) {
        hypWrite32(RNG_STATUS, 0x40000);
        hypWrite32(RNG_CTRL, ctrl | 1);
    }

    var sha = crypto.Sha256State.init();
    sha.updateLe32Raw(0xF00D_CAFE);
    sha.updateLe32Raw(0x5EED_E120);
    sha.updateLe32Raw(hw.readMidr());
    sha.updateLe32Raw(hypRead32(hw.SYSTIMER_BASE + 4));

    var rng_words: u32 = 0;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        var spin: u32 = 0;
        var got = false;
        while (spin < 4000) : (spin += 1) {
            if ((hypRead32(RNG_STATUS) >> 24) != 0) {
                sha.updateLe32Raw(hypRead32(RNG_DATA));
                rng_words += 1;
                got = true;
                break;
            }
        }
        const t = foundation.readCntpct();
        sha.updateLe32Raw(@truncate(t));
        sha.updateLe32Raw(@truncate(t >> 32));
        if (!got) break;
    }

    var key_words: [8]u32 = undefined;
    sha.final(&key_words);
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        @as(*volatile u32, &hyp_vault_secret[8 + k]).* = key_words[k];
    }
    @as(*volatile u32, &hyp_manifest.vault_rng_source).* = if (rng_words == 8) 1 else 2;
    @as(*volatile u32, &hyp_manifest.vault_key_sealed).* = 1;
    hw.dsb();
}

/// Compute hardware-sealed HMAC-SHA256 attestation over guest nonce + live Foundation state (`HVC #0xF008`).
/// The root key in `hyp_vault_secret[8..16]` NEVER leaves Stage-2 `S2AP=0b00` memory!
fn vaultAttest(pa: u32) linksection(".foundation_text") void {
    const words: [*]volatile u32 = @ptrFromInt(pa);
    var key: [8]u32 = undefined;
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        key[k] = @as(*const volatile u32, &hyp_vault_secret[8 + k]).*;
    }

    var s2_mask: u32 = 0;
    var c: usize = 0;
    while (c < 4) : (c += 1) {
        if (@as(*const volatile u32, &hyp_state.s2_armed[c]).* != 0) {
            s2_mask |= (@as(u32, 1) << @intCast(c));
        }
    }

    var msg: [16]u32 = undefined;
    k = 0;
    while (k < 8) : (k += 1) msg[k] = words[k]; // Caller 32-byte challenge nonce
    msg[8] = @as(*const volatile u32, &hyp_manifest.abi_version).*;
    msg[9] = @as(*const volatile u32, &hyp_manifest.features).*;
    msg[10] = s2_mask;
    msg[11] = @as(*const volatile u32, &hyp_manifest.service_measured_mask).*;
    msg[12] = @as(*const volatile u32, &hyp_manifest.foundation_code_start).*;
    msg[13] = @as(*const volatile u32, &hyp_manifest.foundation_code_end).*;
    msg[14] = @as(*const volatile u32, &hyp_manifest.pl2_resurrections).*;
    msg[15] = @as(*const volatile u32, &hyp_state.s2_faults).*;

    var mac: [8]u32 = undefined;
    crypto.hmacSha256Words(&key, &msg, &mac);

    k = 0;
    while (k < 8) : (k += 1) {
        words[8 + k] = mac[k];
    }
    // Scrub temporary key copy from SP_hyp stack before returning to guest!
    k = 0;
    while (k < 8) : (k += 1) key[k] = 0;

    const cnt_p: *volatile u32 = &hyp_manifest.vault_attest_count;
    cnt_p.* = cnt_p.* +% 1;
    hw.dsb();
}

/// Called from `foundation.completeIncident` (inside PL2 FIQ) when 3-of-4 PL2 ballots accept Core 0 restart.
pub fn requestPl2Resurrect(incident_id: u32) linksection(".foundation_text") void {
    if (@as(*const volatile u32, &hyp_manifest.resurrect_latched).* == 0) return;
    @as(*volatile u32, &hyp_manifest.pl2_resurrect_pending).* = incident_id;
    hw.dsb();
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

fn translateGuestPtr(va: u32, size: u32) linksection(".foundation_text") ?u32 {
    const par = hypAts1cpr(va);
    if ((par & 1) != 0) {
        const rej_p: *volatile u32 = &hyp_state.ats1cpr_rejected;
        rej_p.* = rej_p.* +% 1;
        @as(*volatile u32, &hyp_state.last_bad_va).* = va;
        @as(*volatile u32, &hyp_state.last_bad_par).* = par;
        return null;
    }
    const pa: u32 = (par & 0xFFFF_F000) | (va & 0x0FFF);
    const vault_s: u32 = @intFromPtr(&__hyp_vault_start);
    const vault_e: u32 = @intFromPtr(&__hyp_vault_end);
    if ((pa & 3) != 0 or (pa & 0xFFF) > 4096 - size or pa < 0x0000_8000 or pa > 0x2FFF_FFC0 or (pa >= vault_s and pa < vault_e)) {
        const rej_p: *volatile u32 = &hyp_state.ats1cpr_rejected;
        rej_p.* = rej_p.* +% 1;
        @as(*volatile u32, &hyp_state.last_bad_va).* = va;
        @as(*volatile u32, &hyp_state.last_bad_par).* = par;
        return null;
    }
    const ok_p: *volatile u32 = &hyp_state.ats1cpr_ok;
    ok_p.* = ok_p.* +% 1;
    return pa;
}

// ============================================================================
// EL2 (HYP MODE) EXCEPTION HANDLERS — Sealed in `.text.foundation` (`S2AP=0b00`)!
// ============================================================================

/// Un-maskable EL2 `CNTHP` Hardware Hypervisor Timer FIQ Handler (50 Hz on all 4 cores!).
/// Runs inside ARMv7 HYP (EL2) even when guest `SVC` executes `cpsid aif`!
export fn remoxHypFiqHandler(core_id: u32, guest_pc: u32, guest_cpsr: u32) linksection(".foundation_text") callconv(.c) void {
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

    // 3. Zero-Cooperation PL2 Core 0 Resurrection:
    //    If 3-of-4 PL2 ballots ordered Core 0 restart, hijack ELR_hyp & SPSR_hyp right here
    //    in un-maskable PL2 FIQ context — rescuing Core 0 even from `cpsid aif; b .`!
    if (cid == 0 and @as(*const volatile u32, &hyp_manifest.pl2_resurrect_pending).* != 0 and
        @as(*const volatile u32, &hyp_manifest.resurrect_latched).* != 0)
    {
        @as(*volatile u32, &hyp_manifest.pl2_resurrect_pending).* = 0;
        const cnt_p: *volatile u32 = &hyp_manifest.pl2_resurrections;
        cnt_p.* = cnt_p.* +% 1;
        const res_p: *volatile u32 = &foundation.resurrections[0];
        res_p.* = res_p.* +% 1;
        const target_pc = @as(*const volatile u32, &hyp_manifest.resurrect_entry).*;
        const svc_cpsr: u32 = 0x1D3; // Clean SVC mode, A/I/F masked
        asm volatile (
            \\.arch_extension virt
            \\msr ELR_hyp, %[pc]
            \\msr spsr_cxsf, %[cpsr]
            \\isb
            :
            : [pc] "r" (target_pc),
              [cpsr] "r" (svc_cpsr),
            : .{ .memory = true });
    }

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
export fn remoxHypTrapDispatch(a0: u32, a1: u32, a2: u32, hsr: u32) linksection(".foundation_text") callconv(.c) u32 {
    if (comptime !hw.IS_ARMV7) return HVC_ERR_UNKNOWN;

    const cid: usize = hypCoreId();
    const ec: u32 = hsr >> 26;

    // Hardware Stage-2 Data Abort (EC=0x24) or Prefetch Abort (EC=0x20) from EL1/EL0!
    // Triggered automatically by ARMv7 silicon whenever EL1/EL0 attempts to touch sealed EL2 memory or fenced MMIO!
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
        // A four-byte skip is defined only for the explicit ARM-state diagnostics.
        const probe = cid == 0 and ec == 0x24 and
            @as(*const volatile u32, &hyp_state.s2_probe_armed).* != 0 and
            (hdfar == @intFromPtr(&hyp_vault_secret) or hdfar == @intFromPtr(&foundation.g_mailboxes) or
                hdfar == @intFromPtr(&s2_l3_vault) or hdfar == @intFromPtr(&__foundation_text_start));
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
        // HVC #0xF001: Hardware EL2 Attestation, Manifest Init & Key Vault Seal (`a0 = boot_cpsr`)
        abi.HVC_ATTEST => {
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
                // Seal EL2 private secret canary + 256-bit hardware attestation root key!
                @as(*volatile u32, &hyp_vault_secret[0]).* = 0xF00D_CAFE;
                @as(*volatile u32, &hyp_vault_secret[1]).* = 0x5EED_E120;
                @as(*volatile u32, &hyp_manifest.magic_lo).* = abi.magicLo();
                @as(*volatile u32, &hyp_manifest.magic_hi).* = abi.magicHi();
                @as(*volatile u32, &hyp_manifest.abi_version).* = abi.ABI_VERSION;
                @as(*volatile u32, &hyp_manifest.features).* = abi.ALL_FEATURES;
                @as(*volatile u32, &hyp_manifest.foundation_code_start).* = @intFromPtr(&__foundation_text_start);
                @as(*volatile u32, &hyp_manifest.foundation_code_end).* = @intFromPtr(&__foundation_text_end);
                vaultSealKey();
            }
            return HVC_MAGIC_EL2;
        },

        // HVC #0xF002: Zero-Trust Hardware `ATS1CPR` Pointer Audit -> returns raw `PAR`
        abi.HVC_TRANSLATE => {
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
        abi.HVC_ARM_CNTHP => {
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

        // HVC #0xF004: Build & Arm Per-Core ARMv7 LPAE Stage-2 (`VMID 1..4` + `VTTBR` + `HCR.VM=1`)!
        abi.HVC_ARM_STAGE2 => {
            if (@as(*const volatile u32, &hyp_state.s2_tables_ready).* == 0) {
                hypBuildStage2Tables();
            }
            const vmid: u32 = policy.coreVmid(cid);
            const vttbr_lo: u32 = @intFromPtr(&s2_l1_tables[cid].entries);
            const vttbr_hi: u32 = vmid << 16; // VTTBR[55:48] = per-core hardware VMID (1..4)!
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
            if (cid == 0) {
                @as(*volatile u32, &hyp_state.vttbr_lo).* = vttbr_lo;
                @as(*volatile u32, &hyp_state.vttbr_hi).* = vttbr_hi;
            }
            @as(*volatile u32, &hyp_state.hcr).* = new_hcr;
            @as(*volatile u32, &hyp_state.s2_armed[cid]).* = 1;
            @as(*volatile u32, &hyp_manifest.core_vmid[cid]).* = vmid;
            return HVC_MAGIC_S2_OK;
        },

        // HVC #0xF005: Arm/Disarm intentional Stage-2 intrusion self-test probe flag (`a0 = 0|1`)
        abi.HVC_PROBE_MODE => {
            if (cid != 0 or a0 > 1) return HVC_ERR_BOUNDS;
            @as(*volatile u32, &hyp_state.s2_probe_armed).* = a0;
            @as(*volatile u32, &hyp_state.s2_probe_caught).* = 0;
            return 0;
        },

        // HVC #0xF006: Foundation Control + TOCTOU-Free Measured Service W^X Gate!
        // `a0 = Control`, `a1 = code_len (optional)`, `a2 = const_len (optional)`.
        abi.HVC_CONTROL => {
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
                @backingInt(Control.js_write) => servicePermissions(.quickjs, false, 0, 0),
                @backingInt(Control.js_execute) => servicePermissions(.quickjs, true, a1, a2),
                @backingInt(Control.player_write) => servicePermissions(.nexus7, false, 0, 0),
                @backingInt(Control.player_execute) => servicePermissions(.nexus7, true, a1, a2),
                @backingInt(Control.tvcal_write) => servicePermissions(.tvcal, false, 0, 0),
                @backingInt(Control.tvcal_execute) => servicePermissions(.tvcal, true, a1, a2),
                @backingInt(Control.desktop_write) => servicePermissions(.desktop, false, 0, 0),
                @backingInt(Control.desktop_execute) => servicePermissions(.desktop, true, a1, a2),
                @backingInt(Control.scenes_write) => servicePermissions(.scenes, false, 0, 0),
                @backingInt(Control.scenes_execute) => servicePermissions(.scenes, true, a1, a2),
                @backingInt(Control.quake_write) => servicePermissions(.quake, false, 0, 0),
                @backingInt(Control.quake_execute) => servicePermissions(.quake, true, a1, a2),
                @backingInt(Control.doom3_write) => servicePermissions(.doom3, false, 0, 0),
                @backingInt(Control.doom3_execute) => servicePermissions(.doom3, true, a1, a2),
                else => return HVC_ERR_UNKNOWN,
            }
            return 0;
        },

        // HVC #0xF007: Strict Split W^X Control for `.rapp` PL0 App Sandboxes (`a0 = slot 0..7`, `a1 = code_pages 0..128`)
        abi.HVC_APP_WX => {
            if (!appPermissions(a0, a1)) return HVC_ERR_BOUNDS;
            return 0;
        },

        // HVC #0xF008: Sealed Key Vault Hardware Attestation (`a0 = guest VA of AttestReq`)
        abi.HVC_VAULT_ATTEST => {
            if (@as(*const volatile u32, &hyp_manifest.vault_key_sealed).* == 0) return HVC_ERR_LOCKED;
            const pa = translateGuestPtr(a0, @sizeOf(abi.AttestReq)) orelse return HVC_ERR_BOUNDS;
            vaultAttest(pa);
            return 0;
        },

        // HVC #0xF009: Write-Once Latch for Zero-Cooperation PL2 Core 0 Resurrection Entry (`a0 = entry VA/PA`)
        abi.HVC_RESURRECT_LATCH => {
            if (cid != 0) return HVC_ERR_BOUNDS;
            if (@as(*const volatile u32, &hyp_manifest.resurrect_latched).* != 0) return HVC_ERR_LOCKED;
            const kstart: u32 = @intFromPtr(&__kernel_start);
            const fstart: u32 = @intFromPtr(&__foundation_text_start);
            if ((a0 & 3) != 0 or a0 < kstart or a0 >= fstart) return HVC_ERR_BOUNDS;
            @as(*volatile u32, &hyp_manifest.resurrect_entry).* = a0;
            @as(*volatile u32, &hyp_manifest.resurrect_latched).* = 1;
            hw.dsb();
            return 0;
        },

        // HVC #0xF00D: Zero-Trust Foundation Quorum Vote!
        // a0 = claimed core_id (ignored: EL2 trusts ONLY hardware MPIDR!), a1 = guest SVC VA of HypVoteReq.
        abi.HVC_VOTE => {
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
/// and initializes EL2 vault state & sealed attestation key inside EL2 via `HVC #0xF001`.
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

pub const Control = enum(u32) { start = 1, reload = 3, reset, recovered, jit_write, jit_execute, js_write, js_execute, player_write, player_execute, tvcal_write, tvcal_execute, desktop_write, desktop_execute, scenes_write, scenes_execute, quake_write, quake_execute, doom3_write, doom3_execute };

pub fn control(op: Control) bool {
    return controlMeasured(op, 0, 0);
}

pub fn controlMeasured(op: Control, code_len: u32, const_len: u32) bool {
    if (comptime !hw.IS_ARMV7) return false;
    if (!isActive()) return false;
    const result = asm volatile (
        \\.arch_extension virt
        \\hvc #0xF006
        : [ret] "={r0}" (-> u32),
        : [op] "{r0}" (@backingInt(op)),
          [a1] "{r1}" (code_len),
          [a2] "{r2}" (const_len),
        : .{ .r3 = true, .memory = true });
    return result == 0;
}

pub fn setAppPermissions(slot: u32, code_pages: u32) bool {
    if (comptime !hw.IS_ARMV7) return false;
    if (!isActive()) return false;
    const result = asm volatile (
        \\.arch_extension virt
        \\hvc #0xF007
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (slot),
          [a1] "{r1}" (code_pages),
        : .{ .r2 = true, .r3 = true, .memory = true });
    return result == 0;
}

pub fn latchResurrectEntry(entry_addr: usize) bool {
    if (comptime !hw.IS_ARMV7) return false;
    if (!isActive()) return false;
    const result = asm volatile (
        \\.arch_extension virt
        \\hvc #0xF009
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (@as(u32, @truncate(entry_addr))),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
    return result == 0;
}

pub fn callHvcVaultAttest(req: *abi.AttestReq) bool {
    if (comptime !hw.IS_ARMV7) return false;
    if (!isActive()) return false;
    const va: u32 = @intFromPtr(req);
    cleanInvalidateCacheLinePoC(va);
    const res = asm volatile (
        \\.arch_extension virt
        \\hvc #0xF008
        : [ret] "={r0}" (-> u32),
        : [a0] "{r0}" (va),
        : .{ .r1 = true, .r2 = true, .r3 = true, .memory = true });
    cleanInvalidateCacheLinePoC(va);
    return res == 0;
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

/// Enable Per-Core ARMv7 LPAE Stage-2 Hardware Memory Isolation (`VMID 1..4` + `VTTBR` + `HCR.VM=1`)!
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

inline fn cleanInvalidateCacheLinePoC(addr: usize) void {
    const aligned: u32 = @truncate(addr & ~@as(usize, 63));
    asm volatile (
        \\mcr p15, 0, %[a0], c7, c14, 1
        \\mcr p15, 0, %[a1], c7, c14, 1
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

/// Format live EL2 Hardware Hypervisor + Per-Core LPAE Stage-2 status (`ssh remox@remox.local "hyp"`).
pub fn formatStatus(out: []u8) []const u8 {
    hw.dmb();
    const act = isActive();
    const s2_mask = stage2Mask();
    const s2_cnt: u32 = @popCount(s2_mask & 0xF);
    var pos: usize = 0;
    const hdr1 = std.fmt.bufPrint(
        out[pos..],
        "REMOX v3.3 THE FOUNDATION // FOUR SEASONS EL2 HYP + STAGE-2 (VMID 1..4)\n" ++
            "  STATE     : {s} (ABI v{d}, features=0x{X:0>2}, boot_cpsr=0x{X:0>8})\n" ++
            "  EL2 REGS  : HVBAR=0x{X:0>8}  HCR=0x{X:0>8} (FMO={d} VM={d})  CNTHP_RELOAD={d} (50Hz)\n" ++
            "  SEASONS   : {s} ({d}/4 cores)  VMID={d}/{d}/{d}/{d}  VTCR=0x{X:0>8}  FAULTS={d}\n",
        .{
            if (act) "ACTIVE (REAL EL2 HYP 0x1A)" else "INACTIVE (BOOTED IN SVC 0x13)",
            hyp_manifest.abi_version,
            hyp_manifest.features,
            hyp_state.boot_cpsr,
            hyp_state.hvbar,
            hyp_state.hcr,
            (hyp_state.hcr >> 3) & 1,
            hyp_state.hcr & 1,
            hyp_state.cnthp_reload,
            if (s2_cnt == 4) "SEALED (4/4 CORES)" else if (s2_cnt > 0) "PARTIAL" else "OFF",
            s2_cnt,
            hyp_manifest.core_vmid[0],
            hyp_manifest.core_vmid[1],
            hyp_manifest.core_vmid[2],
            hyp_manifest.core_vmid[3],
            hyp_state.vtcr,
            hyp_state.s2_faults,
        },
    ) catch return out[0..0];
    pos += hdr1.len;
    const hdr2 = std.fmt.bufPrint(
        out[pos..],
        "  CODE SEAL : 0x{X:0>8}..0x{X:0>8} ({d}B S2AP=0 XN=1) | RESURRECT=0x{X:0>8} (latched={d}, count={d})\n" ++
            "  KEY VAULT : sealed={d} (rng={s})  attestations={d}  measured_services=0x{X:0>2}\n" ++
            "  VAULT MAP : 0x{X:0>8}..0x{X:0>8} (STACKS+S2+KEY=NO-ACCESS, RO=0x{X:0>8}..0x{X:0>8})\n" ++
            "  ZERO-TRUST: HVC_VOTES={d}  ATS1CPR_OK={d}  REJECTED={d}  LAST_S2_HDFAR=0x{X:0>8}\n" ++
            "  CORE  SEASON  VMID  CNTHP  S2_MMU  EL2_FIQ_TICKS  MASKED_HITS  HVC_CALLS  LAST_GUEST_PC\n",
        .{
            hyp_manifest.foundation_code_start,
            hyp_manifest.foundation_code_end,
            hyp_manifest.foundation_code_end -% hyp_manifest.foundation_code_start,
            hyp_manifest.resurrect_entry,
            hyp_manifest.resurrect_latched,
            hyp_manifest.pl2_resurrections,
            hyp_manifest.vault_key_sealed,
            if (hyp_manifest.vault_rng_source == 1) "BCM-HW-RNG" else "CNTPCT-FALLBACK",
            hyp_manifest.vault_attest_count,
            hyp_manifest.service_measured_mask,
            @intFromPtr(&__hyp_vault_start),
            @intFromPtr(&__hyp_vault_end),
            @intFromPtr(&__hyp_ro_start),
            @intFromPtr(&__hyp_ro_end),
            hyp_state.vote_hvcs,
            hyp_state.ats1cpr_ok,
            hyp_state.ats1cpr_rejected,
            hyp_state.last_s2_hdfar,
        },
    ) catch return out[0..pos];
    pos += hdr2.len;

    for (0..4) |c| {
        const s2_on = ((s2_mask >> @intCast(c)) & 1) != 0;
        const line = std.fmt.bufPrint(
            out[pos..],
            "  C{d}    {s:<6}  {d:<4}  {s:<5}  {s:<6}  {d:>13}  {d:>11}  {d:>9}  0x{X:0>8}\n",
            .{
                c,
                policy.coreSeason(c).name(),
                hyp_manifest.core_vmid[c],
                if (hyp_state.cnthp_armed[c] != 0) "ARMED" else "OFF",
                if (s2_on) "VM=1" else "OFF",
                hyp_state.fiq_ticks[c],
                hyp_state.fiq_masked_hits[c],
                hyp_state.hvc_calls[c],
                hyp_state.last_guest_pc[c],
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

    // [6] Sealed Key Vault Hardware Attestation (HVC #0xF008)
    var attest: abi.AttestReq align(64) = .{
        .nonce = .{ 0x1111_2222, 0x3333_4444, 0x5555_6666, 0x7777_8888, 0x9999_AAAA, 0xBBBB_CCCC, 0xDDDD_EEEE, 0xFFFF_0001 },
    };
    const attest_ok = callHvcVaultAttest(&attest) and (attest.mac[0] != 0 or attest.mac[1] != 0);
    // [7] Write-Once Resurrection Latch rejects second attempt
    const latch_locked = (hyp_manifest.resurrect_latched == 1) and !latchResurrectEntry(@intFromPtr(&__kernel_start));

    const p1 = (magic == HVC_MAGIC_EL2) and ((hyp_state.hcr & 0x08) != 0);
    const p2 = (fiq_delta >= 2) and (masked_delta >= 2);
    const p3 = ((valid_par & 1) == 0) and (valid_pa == valid_va);
    const p4 = ((rogue_par & 1) == 1) and (vote_rej_unmapped == HVC_ERR_TRANSLATION);
    const p5 = (vote_rej_mmio == HVC_ERR_BOUNDS);

    return std.fmt.bufPrint(
        out,
        "REMOX v3.3 EL2 HYP SILICON PROOF SUITE (Core {d})\n" ++
            "  [1] HVC #0xF001 Attestation  : {s} (magic=0x{X:0>8}, ABI v{d}, HVBAR=0x{X:0>8})\n" ++
            "  [2] Un-maskable EL2 CNTHP FIQ: {s} (SVC ran `cpsid aif` 65ms -> +{d} EL2 FIQs, +{d} masked-guest hits!)\n" ++
            "  [3] ATS1CPR Valid Stack VA   : {s} (VA=0x{X:0>8} -> PA=0x{X:0>8})\n" ++
            "  [4] ATS1CPR Rogue Unmapped   : {s} (VA=0x{X:0>8} -> FAULT, HVC #0xF00D=0x{X:0>8})\n" ++
            "  [5] Zero-Trust MMIO Reject   : {s} (VA=0x{X:0>8} -> HVC #0xF00D=0x{X:0>8})\n" ++
            "  [6] Sealed Key Vault HMAC    : {s} (mac[0..1]=0x{X:0>8}_{X:0>8}, attestations={d})\n" ++
            "  [7] PL2 Resurrect Write-Once : {s} (entry=0x{X:0>8}, re-latch blocked!)\n" ++
            "  OVERALL VERDICT              : {s}\n",
        .{
            cid,
            if (p1) "PASS" else "FAIL",
            magic,
            hyp_manifest.abi_version,
            hyp_state.hvbar,
            if (p2) "PASS" else "FAIL",
            fiq_delta,
            masked_delta,
            if (p3) "PASS" else "FAIL",
            valid_va,
            valid_pa,
            if (p4) "PASS" else "FAIL",
            rogue_unmapped_va,
            vote_rej_unmapped,
            if (p5) "PASS" else "FAIL",
            rogue_mmio_va,
            vote_rej_mmio,
            if (attest_ok) "PASS" else "FAIL",
            attest.mac[0],
            attest.mac[1],
            hyp_manifest.vault_attest_count,
            if (latch_locked) "PASS" else "FAIL",
            hyp_manifest.resurrect_entry,
            if (p1 and p2 and p3 and p4 and p5 and attest_ok and latch_locked) "ALL 7/7 REAL SILICON EL2 PROOFS PASSED!" else "CHECK FAILURES ABOVE",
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
    const vmids_ok = hyp_manifest.core_vmid[0] == 1 and hyp_manifest.core_vmid[1] == 2 and
        hyp_manifest.core_vmid[2] == 3 and hyp_manifest.core_vmid[3] == 4;
    const p1 = (mask == 0x0F) and ((hyp_state.hcr & 0x09) == 0x09) and vmids_ok;

    // [2] Ring-0 SVC tries to READ EL2 Private Key Vault (S2AP=0b00 NO-ACCESS!)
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

    // [5] Ring-0 SVC tries to READ sealed `.text.foundation` PL2 hypervisor code (S2AP=0b00 NO-ACCESS!)
    const fc_va: u32 = @intFromPtr(&__foundation_text_start);
    const f_before5 = hyp_state.s2_faults;
    const fc_val = s2ProbeLoad32(fc_va);
    const hsr5 = hyp_state.last_s2_hsr;
    const hdfar5 = hyp_state.last_s2_hdfar;
    const p5 = (hyp_state.s2_faults == f_before5 + 1) and (fc_val == S2_FAULT_SENTINEL) and
        ((hsr5 >> 26) == 0x24) and (hdfar5 == fc_va);
    setStage2ProbeMode(0);

    // [6] Legitimate SVC Read of g_mailboxes[0] (S2AP=0b01) + Legitimate EL2 HVC #0xF00D Vote -> 0 new faults!
    const f_before6 = hyp_state.s2_faults;
    const seq_legit_before = @as(*const volatile u32, @ptrFromInt(mb_va)).*;
    var req: HypVoteReq align(64) = .{ .status = 0, .wcet_us = 12, .vec = .{ 1, 2, 3, 4, 5, 6 } };
    const hvc_rc = callHvcVote(hypCoreId(), &req);
    const seq_legit_after = @as(*const volatile u32, @ptrFromInt(mb_va)).*;
    const p6 = (hvc_rc == 0) and (hyp_state.s2_faults == f_before6) and (seq_legit_after > seq_legit_before);

    return std.fmt.bufPrint(
        out,
        "REMOX v3.3 FOUR SEASONS ARMv7 LPAE STAGE-2 PROOF SUITE (FROM RING-0 SVC!)\n" ++
            "  [1] Four Seasons VMID 1..4     : {s} (mask=0x{X:0>2}, VMID={d}/{d}/{d}/{d}, HCR=0x{X:0>8})\n" ++
            "  [2] SVC Read EL2 Key Vault     : {s} (VA=0x{X:0>8} -> BLOCKED! EC=0x{X:0>2} ret=0x{X:0>8})\n" ++
            "  [3] SVC Forge Quorum Mailbox   : {s} (VA=0x{X:0>8} -> BLOCKED! WnR={d} seq={d} intact!)\n" ++
            "  [4] SVC Tamper S2 Page Table   : {s} (VA=0x{X:0>8} -> BLOCKED! EC=0x{X:0>2})\n" ++
            "  [5] SVC Read .text.foundation  : {s} (VA=0x{X:0>8} -> BLOCKED! EC=0x{X:0>2} ret=0x{X:0>8})\n" ++
            "  [6] Legit RO Read + HVC Vote   : {s} (seq {d} -> {d}, 0 faults)\n" ++
            "  OVERALL STAGE-2 VERDICT        : {s}\n",
        .{
            if (p1) "PASS" else "FAIL",
            mask,
            hyp_manifest.core_vmid[0],
            hyp_manifest.core_vmid[1],
            hyp_manifest.core_vmid[2],
            hyp_manifest.core_vmid[3],
            hyp_state.hcr,
            if (p2) "PASS" else "FAIL",
            secret_va,
            hsr2 >> 26,
            read_val,
            if (p3) "PASS" else "FAIL",
            mb_va,
            wnr3,
            seq_after,
            if (p4) "PASS" else "FAIL",
            pt_va,
            hsr4 >> 26,
            if (p5) "PASS" else "FAIL",
            fc_va,
            hsr5 >> 26,
            fc_val,
            if (p6) "PASS" else "FAIL",
            seq_legit_before,
            seq_legit_after,
            if (p1 and p2 and p3 and p4 and p5 and p6) "ALL 6/6 ARMv7 LPAE STAGE-2 HARDWARE WALLS VERIFIED!" else "CHECK FAILURES ABOVE",
        },
    ) catch out[0..0];
}
