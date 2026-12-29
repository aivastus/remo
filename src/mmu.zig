const hw = @import("hw.zig");
const uhd = @import("uhd.zig");

extern const __dma_start: u8;
extern const __dma_end: u8;
extern const __hyp_vault_start: u8;
extern const __hyp_vault_end: u8;

// 16KB-aligned L1 translation table: 4096 x 1MB flat sections covering 4GB
var l1_table: [4096]u32 align(16384) linksection(".mmu_table") = undefined;

// Section descriptor flags (ARMv6/ARMv7 short-descriptor format):
// Bits [1:0] = 0b10 (Section)
// AP[1:0] (bits 11:10): 0b01 = Privileged RW / User NO ACCESS, 0b11 = Full User+Kernel RW
// Domain (bits 8:5) = 0 (Kernel/MMIO) or 1..8 (Isolated 1MB User App Sandboxes!)
const DESC_SECTION: u32 = 0x2;
const DESC_AP_PRIV_RW: u32 = 0x1 << 10;
const DESC_AP_USER_RW: u32 = 0x3 << 10;
const DESC_XN: u32 = 1 << 4;
const DESC_S: u32 = 1 << 16;

pub const USER_SANDBOX_MB_START: u32 = 96; // 0x0600_0000 (8 x 1MB isolated user domains 1..8)
pub const USER_SANDBOX_COUNT: u32 = 8;
pub const SHM_MB_START: u32 = 104; // 0x0680_0000 (4 x 1MB isolated W^X SHM domains 9..12!)
pub const SHM_COUNT: u32 = 4;
pub const DACR_KERNEL: u32 = 0x5555_5555; // All 16 domains = Client (kernel honors AP bits)

pub inline fn dacrForUserDomain(domain_id: u8) u32 {
    return dacrForUserAndShm(domain_id, 0);
}

pub inline fn dacrForUserAndShm(domain_id: u8, shm_mask: u8) u32 {
    if (domain_id == 0 or domain_id > 15) return DACR_KERNEL;
    // Domain 0 = Client (AP=01 blocks USR access to kernel+MMIO!), ONLY domain_id = Client (AP=11),
    // plus any explicitly mmap()'d SHM domains (9..12, AP=11 + XN!).
    var dacr: u32 = (@as(u32, 1) << 0) | (@as(u32, 1) << (@as(u5, @truncate(domain_id)) * 2));
    var s: u3 = 0;
    while (s < SHM_COUNT) : (s += 1) {
        if ((shm_mask & (@as(u8, 1) << s)) != 0) {
            const dom: u5 = @intCast(9 + @as(u32, s));
            dacr |= (@as(u32, 1) << (dom * 2));
        }
    }
    return dacr;
}

pub inline fn setDacr(val: u32) void {
    if (!hw.IS_ARMV7) return;
    asm volatile ("mcr p15, 0, %[d], c3, c0, 0"
        :
        : [d] "r" (val),
        : .{ .memory = true });
    hw.isb();
}

// Normal Memory, Outer & Inner Write-Back, Write-Allocate (TEX=001, C=1, B=1)
const ATTR_NORMAL_WBWA: u32 = (1 << 12) | (1 << 3) | (1 << 2);
// Normal Memory, Outer & Inner Non-Cacheable (TEX=001, C=0, B=0)
const ATTR_NORMAL_NC: u32 = (1 << 12);
// Device / Write-Combining (TEX=000, C=0, B=1)
const ATTR_DEVICE: u32 = (1 << 2) | DESC_XN;
// Strongly-ordered (TEX=000, C=0, B=0)
const ATTR_STRONGLY_ORDERED: u32 = DESC_XN;

pub const MmuReport = struct {
    sctlr_before: u32,
    sctlr_after: u32,
    dma_mb_start: u32,
    dma_mb_end: u32,
    fb_mb_start: u32,
    fb_mb_end: u32,
};

/// Iterate all ARMv7 data/unified cache levels (L1 + L2 via CLIDR) and either
/// invalidate (clean=false -> DCISW) or clean+invalidate (clean=true -> DCCISW) by set/way.
/// Essential on Cortex-A7 (Pi 2B 512KB L2) so hot-reloaded kernels never hit stale L2 lines!
pub fn maintainAllCachesV7(comptime clean: bool) void {
    const clidr = asm volatile ("mrc p15, 1, %[r], c0, c0, 1"
        : [r] "=r" (-> u32),
    );
    const loc: u32 = (clidr >> 24) & 0x7;
    if (loc == 0) return;

    var level: u32 = 0;
    while (level < loc) : (level += 1) {
        const shift: u5 = @intCast(level * 3);
        const ctype: u32 = (clidr >> shift) & 0x7;
        // 2 = Data only, 3 = Separate I+D, 4 = Unified (L2!)
        if (ctype < 2 or ctype > 4) continue;

        const csselr: u32 = level << 1;
        asm volatile ("mcr p15, 2, %[v], c0, c0, 0"
            :
            : [v] "r" (csselr),
            : .{ .memory = true });
        hw.isb();

        const ccsidr = asm volatile ("mrc p15, 1, %[r], c0, c0, 0"
            : [r] "=r" (-> u32),
        );
        const line_len_shift: u5 = @truncate((ccsidr & 0x7) + 4);
        const max_way: u32 = (ccsidr >> 3) & 0x3FF;
        const max_set: u32 = (ccsidr >> 13) & 0x7FFF;
        const way_shift: u5 = if (max_way == 0) 0 else @intCast(@clz(max_way));

        var way: u32 = 0;
        while (way <= max_way) : (way += 1) {
            var set: u32 = 0;
            while (set <= max_set) : (set += 1) {
                const val: u32 = (way << way_shift) | (set << line_len_shift) | csselr;
                if (clean) {
                    asm volatile ("mcr p15, 0, %[v], c7, c14, 2" // DCCISW
                        :
                        : [v] "r" (val),
                        : .{ .memory = true });
                } else {
                    asm volatile ("mcr p15, 0, %[v], c7, c6, 2" // DCISW
                        :
                        : [v] "r" (val),
                        : .{ .memory = true });
                }
            }
        }
        hw.dsb();
    }
    // Restore CSSELR = 0 (L1 D-cache)
    asm volatile ("mcr p15, 2, %[v], c0, c0, 0"
        :
        : [v] "r" (@as(u32, 0)),
        : .{ .memory = true });
    hw.dsb();
    hw.isb();
}

fn invalidateDcacheV7() void {
    maintainAllCachesV7(false);
}

/// Clean & invalidate ONLY this core's private L1 D-cache (level 0, DCCISW) without touching shared L2.
/// Essential before a secondary Cortex-A7 core disables SCTLR.C|M and exits ACTLR.SMP during hot-reload!
pub fn cleanInvalidateL1DcacheV7() void {
    if (!hw.IS_ARMV7) return;
    asm volatile ("mcr p15, 2, %[v], c0, c0, 0"
        :
        : [v] "r" (@as(u32, 0)),
        : .{ .memory = true });
    hw.isb();
    const ccsidr = asm volatile ("mrc p15, 1, %[r], c0, c0, 0"
        : [r] "=r" (-> u32),
    );
    const line_len_shift: u5 = @truncate((ccsidr & 0x7) + 4);
    const max_way: u32 = (ccsidr >> 3) & 0x3FF;
    const max_set: u32 = (ccsidr >> 13) & 0x7FFF;
    const way_shift: u5 = if (max_way == 0) 0 else @intCast(@clz(max_way));
    var way: u32 = 0;
    while (way <= max_way) : (way += 1) {
        var set: u32 = 0;
        while (set <= max_set) : (set += 1) {
            const val: u32 = (way << way_shift) | (set << line_len_shift);
            asm volatile ("mcr p15, 0, %[v], c7, c14, 2" // DCCISW
                :
                : [v] "r" (val),
                : .{ .memory = true });
        }
    }
    hw.dsb();
    hw.isb();
}

/// Enable 1:1 flat MMU + L1/L2 caches + branch prediction.
/// Keeps `.dma_uncached` and the entire VideoCore RAM aperture Non-Cacheable so runtime
/// framebuffer resolution switching (640x360 <-> 1920x1080) is always coherent!
pub fn enable(vc_mem_base: usize, vc_mem_size: usize) MmuReport {
    const sctlr_before = hw.readSctlr();

    const dma_mb_start: u32 = @truncate(@intFromPtr(&__dma_start) >> 20);
    const dma_mb_end: u32 = @truncate((@intFromPtr(&__dma_end) + 0xFFFFF) >> 20);
    const vault_mb_start: u32 = @truncate(@intFromPtr(&__hyp_vault_start) >> 20);
    const vault_mb_end: u32 = @truncate((@intFromPtr(&__hyp_vault_end) + 0xFFFFF) >> 20);
    const fb_mb_start: u32 = @truncate(vc_mem_base >> 20);
    const fb_mb_end: u32 = if (vc_mem_size > 0) @truncate((vc_mem_base + vc_mem_size + 0xFFFFF) >> 20) else fb_mb_start;
    const periph_mb: u32 = hw.PERIPH_BASE >> 20;

    const share_bit: u32 = if (hw.IS_ARMV7) DESC_S else 0;

    for (0..4096) |mb_usize| {
        const mb: u32 = @intCast(mb_usize);
        const base_addr: u32 = mb << 20;

        var attrs: u32 = undefined;
        var ap_dom: u32 = DESC_AP_PRIV_RW; // Domain 0, Privileged-Only RW (blocks USR mode!)
        if (mb >= periph_mb and mb < periph_mb + 32) {
            // SoC peripherals (+ ARM local peripherals at 0x40000000 on Pi 2/3) — Kernel-ONLY!
            attrs = ATTR_DEVICE;
        } else if (mb >= dma_mb_start and mb < dma_mb_end) {
            // Uncached DMA & Mailbox buffer region — Kernel-ONLY!
            attrs = ATTR_NORMAL_NC | share_bit;
        } else if (mb >= vault_mb_start and mb < vault_mb_end) {
            // EL2 Foundation Vault (Stage-2 VTTBR hardware-sealed! Non-Cacheable so HYP & SVC stay coherent)
            attrs = ATTR_NORMAL_NC | share_bit;
        } else if (vc_mem_size > 0 and mb >= fb_mb_start and mb < fb_mb_end) {
            // Entire VideoCore RAM aperture — Kernel-ONLY!
            attrs = ATTR_NORMAL_NC | share_bit;
        } else if (hw.IS_ARMV7 and ((mb >= uhd.base_mb and mb < uhd.end_mb) or
            (mb >= uhd.back_mb and base_addr < uhd.strip_end)))
        {
            // VC4 renders into shared physical pages. Avoid cached CPU aliases.
            attrs = ATTR_NORMAL_NC | share_bit | DESC_XN;
        } else if (hw.IS_ARMV7 and mb >= USER_SANDBOX_MB_START and mb < USER_SANDBOX_MB_START + USER_SANDBOX_COUNT) {
            // Hardware-isolated 1 MB User App Sandbox (Domain 1..8, AP=11 User RW!)
            const dom: u32 = (mb - USER_SANDBOX_MB_START) + 1;
            attrs = ATTR_NORMAL_WBWA | share_bit;
            ap_dom = DESC_AP_USER_RW | (dom << 5);
        } else if (hw.IS_ARMV7 and mb >= SHM_MB_START and mb < SHM_MB_START + SHM_COUNT) {
            // Hardware-isolated 1 MB W^X Shared Memory Arena (Domains 9..12, AP=11 User RW, strictly XN!)
            const dom: u32 = (mb - SHM_MB_START) + 9;
            attrs = ATTR_NORMAL_WBWA | share_bit | DESC_XN;
            ap_dom = DESC_AP_USER_RW | (dom << 5);
        } else if (mb < periph_mb) {
            // Kernel Normal RAM: Write-Back Write-Allocate Cacheable, Kernel-ONLY!
            attrs = ATTR_NORMAL_WBWA | share_bit;
        } else if (mb < 0x500) {
            // Extended BCM2836/2837 local aperture (0x4000_0000..0x4FFF_FFFF)
            attrs = ATTR_STRONGLY_ORDERED;
        } else {
            // Unmapped upper virtual address space (>= 0x5000_0000): hardware Section Translation Fault!
            // Catches wild pointers AND makes EL2 ATS1CPR reject rogue addresses (e.g. 0xDEAD_BAD0) in silicon!
            l1_table[mb_usize] = 0;
            continue;
        }

        l1_table[mb_usize] = base_addr | DESC_SECTION | ap_dom | attrs;
    }

    hw.dsb();

    // On Cortex-A7 (0xC07), ensure ACTLR.SMP (bit 6) is set so caches work properly
    const cpu_part = (hw.readMidr() >> 4) & 0xFFF;
    if (hw.IS_ARMV7 and cpu_part == 0xC07) {
        var actlr = asm volatile ("mrc p15, 0, %[r], c1, c0, 1"
            : [r] "=r" (-> u32),
        );
        actlr |= (1 << 6);
        asm volatile ("mcr p15, 0, %[v], c1, c0, 1"
            :
            : [v] "r" (actlr),
            : .{ .memory = true });
        hw.isb();
    }

    // Invalidate caches, branch predictor, and TLBs
    if (hw.IS_ARMV7) {
        invalidateDcacheV7();
        // Invalidate I-cache + branch predictor + TLB
        asm volatile (
            \\mcr p15, 0, %[z], c7, c5, 0
            \\mcr p15, 0, %[z], c7, c5, 6
            \\mcr p15, 0, %[z], c8, c7, 0
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true });
    } else {
        // ARMv6: invalidate I+D caches, branch target cache, TLB
        asm volatile (
            \\mcr p15, 0, %[z], c7, c7, 0
            \\mcr p15, 0, %[z], c7, c5, 6
            \\mcr p15, 0, %[z], c8, c7, 0
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true });
    }
    hw.dsb();

    // Set TTBCR = 0 (use TTBR0 for all 4GB)
    asm volatile ("mcr p15, 0, %[z], c2, c0, 2"
        :
        : [z] "r" (@as(u32, 0)),
    );

    // Set TTBR0 = l1_table physical address (with inner/outer WBWA walk attributes on ARMv7)
    const ttbr0_val: u32 = @as(u32, @intFromPtr(&l1_table)) | (if (hw.IS_ARMV7) @as(u32, 0x4A) else @as(u32, 0x00));
    asm volatile ("mcr p15, 0, %[t], c2, c0, 0"
        :
        : [t] "r" (ttbr0_val),
    );

    // Domain 0 = Client (0b01)
    asm volatile ("mcr p15, 0, %[d], c3, c0, 0"
        :
        : [d] "r" (@as(u32, 0x5555_5555)),
    );
    hw.isb();

    // Enable MMU (M=0), D-cache (C=2), Branch prediction (Z=11), I-cache (I=12)
    // Clear strict alignment fault (A=1) and set unaligned support (U=22 on ARMv6)
    var sctlr = hw.readSctlr();
    sctlr &= ~@as(u32, (1 << 1) | (1 << 28) | (1 << 29)); // Clear A, TRE, AFE
    sctlr |= (1 << 0) | (1 << 2) | (1 << 11) | (1 << 12); // M | C | Z | I
    if (!hw.IS_ARMV7) {
        sctlr |= (1 << 22) | (1 << 23); // U (unaligned) | XP (ARMv6 extended page tables)
    }

    asm volatile ("mcr p15, 0, %[v], c1, c0, 0"
        :
        : [v] "r" (sctlr),
        : .{ .memory = true });
    hw.dsb();
    hw.isb();

    return .{
        .sctlr_before = sctlr_before,
        .sctlr_after = hw.readSctlr(),
        .dma_mb_start = dma_mb_start,
        .dma_mb_end = dma_mb_end,
        .fb_mb_start = fb_mb_start,
        .fb_mb_end = fb_mb_end,
    };
}

/// Enable MMU + L1/L2 caches on a secondary Cortex-A7 core (Cores 1..3) sharing Core 0's l1_table!
/// CRITICAL: Only invalidates THIS core's L1 D-cache (CSSELR=0) — NEVER touches shared L2 while Core 0 is live!
pub fn enableSecondaryV7() void {
    if (!hw.IS_ARMV7) return;

    // Set ACTLR.SMP (bit 6) so this core joins the inner-shareable coherency domain
    var actlr = asm volatile ("mrc p15, 0, %[r], c1, c0, 1"
        : [r] "=r" (-> u32),
    );
    actlr |= (1 << 6);
    asm volatile ("mcr p15, 0, %[v], c1, c0, 1"
        :
        : [v] "r" (actlr),
        : .{ .memory = true });
    hw.isb();

    // Invalidate ONLY this core's private L1 D-cache (level 0)
    asm volatile ("mcr p15, 2, %[v], c0, c0, 0"
        :
        : [v] "r" (@as(u32, 0)),
        : .{ .memory = true });
    hw.isb();
    const ccsidr = asm volatile ("mrc p15, 1, %[r], c0, c0, 0"
        : [r] "=r" (-> u32),
    );
    const line_len_shift: u5 = @truncate((ccsidr & 0x7) + 4);
    const max_way: u32 = (ccsidr >> 3) & 0x3FF;
    const max_set: u32 = (ccsidr >> 13) & 0x7FFF;
    const way_shift: u5 = if (max_way == 0) 0 else @intCast(@clz(max_way));
    var way: u32 = 0;
    while (way <= max_way) : (way += 1) {
        var set: u32 = 0;
        while (set <= max_set) : (set += 1) {
            const val: u32 = (way << way_shift) | (set << line_len_shift);
            asm volatile ("mcr p15, 0, %[v], c7, c6, 2"
                :
                : [v] "r" (val),
                : .{ .memory = true });
        }
    }
    // Invalidate I-cache + branch predictor + TLB
    asm volatile (
        \\mcr p15, 0, %[z], c7, c5, 0
        \\mcr p15, 0, %[z], c7, c5, 6
        \\mcr p15, 0, %[z], c8, c7, 0
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true });
    hw.dsb();

    // Load identical TTBR0 / TTBCR / DACR as Core 0
    asm volatile ("mcr p15, 0, %[z], c2, c0, 2"
        :
        : [z] "r" (@as(u32, 0)),
    );
    const ttbr0_val: u32 = @as(u32, @intFromPtr(&l1_table)) | 0x4A;
    asm volatile ("mcr p15, 0, %[t], c2, c0, 0"
        :
        : [t] "r" (ttbr0_val),
    );
    asm volatile ("mcr p15, 0, %[d], c3, c0, 0"
        :
        : [d] "r" (@as(u32, 0x5555_5555)),
    );
    hw.isb();

    var sctlr = hw.readSctlr();
    sctlr &= ~@as(u32, (1 << 1) | (1 << 28) | (1 << 29));
    sctlr |= (1 << 0) | (1 << 2) | (1 << 11) | (1 << 12);
    asm volatile ("mcr p15, 0, %[v], c1, c0, 0"
        :
        : [v] "r" (sctlr),
        : .{ .memory = true });
    hw.dsb();
    hw.isb();
}
