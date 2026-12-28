//! Live bare-metal OS hot-reload (L1+L2 DCCMVAC coherent!) + BCM Hardware Watchdog auto-recovery.

const hw = @import("hw.zig");
const mmu = @import("mmu.zig");
const smp = @import("smp.zig");
const hyp_el2 = @import("hyp_el2.zig");

pub const STAGE_ADDR: usize = 0x0200_0000; // 32 MB mark (safe above ~18 MB kernel+vault)
pub const STAGE_COMP_ADDR: usize = 0x02C0_0000; // 44 MB mark (LZ4 wire-compressed staging buffer)
pub const MAX_IMAGE_SIZE: usize = 12 * 1024 * 1024;
const TRAMPOLINE_ADDR: usize = 0x01F0_0000; // 31 MB mark (untouched by 0x8000 copy)

// BCM2835/2836/2837 Power Manager / Hardware Watchdog registers
pub const PM_BASE: u32 = hw.PERIPH_BASE + 0x0010_0000;
const PM_RSTC: u32 = PM_BASE + 0x1C;
const PM_WDOG: u32 = PM_BASE + 0x24;
const PM_PASSWORD: u32 = 0x5A00_0000;
const PM_RSTC_WRCFG_FULL_RESET: u32 = 0x0000_0020;
const PM_RSTC_WRCFG_CLR: u32 = 0xFFFF_FFCF;

extern const hotload_trampoline_start: u8;
extern const hotload_trampoline_end: u8;

pub fn stageSlice(size: usize) []u8 {
    const ptr: [*]u8 = @ptrFromInt(STAGE_ADDR);
    return ptr[0..size];
}

pub fn stageCompSlice(size: usize) []u8 {
    const ptr: [*]u8 = @ptrFromInt(STAGE_COMP_ADDR);
    return ptr[0..size];
}

// 244..256 MiB on Pi 2, above the Matrix service staging area.
pub fn deltaScratch(size: usize) []u8 {
    const layout = @import("service_abi.zig");
    const ptr: [*]u8 = @ptrFromInt(layout.staging + layout.max_image);
    return ptr[0..size];
}

pub fn crc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= @as(u32, b);
        var bit: u32 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 1) != 0) {
                crc = (crc >> 1) ^ 0xEDB8_8320;
            } else {
                crc >>= 1;
            }
        }
    }
    return ~crc;
}

pub var hw_wdog_armed: u32 align(32) linksection(".foundation_vault.ro") = 0;

/// Arm BCM hardware watchdog timer (65536 ticks/sec, max ~15s).
/// If not fed before expiry, BCM2836 silicon performs a full hardware reboot back to golden SD ROM!
pub fn armWatchdog(seconds: u32) void {
    const secs: u32 = @min(@max(seconds, 1), 15);
    const ticks: u32 = secs * 65536;
    hw.write32(PM_WDOG, PM_PASSWORD | (ticks & 0x000F_FFFF));
    const cur = hw.read32(PM_RSTC);
    hw.write32(PM_RSTC, PM_PASSWORD | (cur & PM_RSTC_WRCFG_CLR) | PM_RSTC_WRCFG_FULL_RESET);
    hw.dsb();
    @atomicStore(u32, &hw_wdog_armed, 1, .release);
}

/// Only the Foundation coordinator feeds the running-system watchdog.
pub fn feedWatchdog(seconds: u32) void {
    if (@atomicLoad(u32, &hw_wdog_armed, .acquire) == 0) return;
    const secs: u32 = @min(@max(seconds, 1), 15);
    const ticks: u32 = secs * 65536;
    hw.write32(PM_WDOG, PM_PASSWORD | (ticks & 0x000F_FFFF));
    hw.dsb();
}

/// Disarm hardware watchdog (used only in QEMU / clean shutdown).
pub fn disarmWatchdog() void {
    @atomicStore(u32, &hw_wdog_armed, 0, .release);
    hw.write32(PM_RSTC, PM_PASSWORD | 0x0000_0102); // Reset/stop watchdog
    hw.dsb();
}

/// Trigger an immediate clean hardware reboot (~15ms) back to the SD card golden ROM.
pub fn hardReboot() noreturn {
    if (hyp_el2.isActive()) {
        _ = hyp_el2.control(.reset);
        while (true) {}
    }
    resetHardware();
}

pub fn resetHardware() noreturn {
    @atomicStore(u32, &hw_wdog_armed, 0, .release);
    hw.write32(PM_WDOG, PM_PASSWORD | 1024); // ~15 ms
    const cur = hw.read32(PM_RSTC);
    hw.write32(PM_RSTC, PM_PASSWORD | (cur & PM_RSTC_WRCFG_CLR) | PM_RSTC_WRCFG_FULL_RESET);
    hw.dsb();
    while (true) {}
}

/// Clean an address range from ALL cache levels (L1 + L2) to Point of Coherency (physical SDRAM)
/// using DCCMVAC (mcr p15, 0, addr, c7, c10, 1). Works on both ARMv6 (Pi 1) and ARMv7 (Pi 2/3)!
fn cleanRangeToPoC(start: usize, len: usize) void {
    const line_size: usize = 32; // Safe for both 32B (ARM1176) and 64B (Cortex-A7) cache lines
    var addr: usize = start & ~(line_size - 1);
    const end: usize = start + len;
    while (addr < end) : (addr += line_size) {
        asm volatile ("mcr p15, 0, %[a], c7, c10, 1"
            :
            : [a] "r" (@as(u32, @truncate(addr))),
            : .{ .memory = true });
    }
    hw.dsb();
}

/// Copies the staged kernel image from 0x02000000 to 0x00008000 via high-RAM trampoline
/// and cold-boots it immediately with a 15-second hardware watchdog safety net! Never returns.
pub fn execStagedKernel(image_size: usize) noreturn {
    // 0. Safely park secondary cores (Cores 1..3) into high-RAM stub (0x01F01000) & stop Core 0 timer!
    smp.disableIrq();
    smp.disableCoreTimer(0);
    if (!smp.parkSecondaryCoresForHotload()) {
        // Other CPUs may already be parked. Recover from the SD image.
        hardReboot();
    }

    // 1. Arm Mars-Rover 15s hardware watchdog so any broken kernel auto-recovers to SD ROM!
    if (hyp_el2.isActive()) {
        if (!hyp_el2.control(.reload)) hardReboot();
    } else armWatchdog(@import("foundation_policy.zig").hotload_watchdog_seconds);

    // 1. Copy position-independent trampoline to 0x01F00000
    const t_start = @intFromPtr(&hotload_trampoline_start);
    const t_end = @intFromPtr(&hotload_trampoline_end);
    const t_len = t_end - t_start;
    const src_bytes: [*]const u8 = @ptrFromInt(t_start);
    const dst_bytes: [*]u8 = @ptrFromInt(TRAMPOLINE_ADDR);
    @memcpy(dst_bytes[0..t_len], src_bytes[0..t_len]);

    // 2. Clean BOTH staged kernel and trampoline through L1 + L2 all the way to physical SDRAM!
    cleanRangeToPoC(TRAMPOLINE_ADDR, t_len + 64);
    cleanRangeToPoC(STAGE_ADDR, image_size + 64);

    // On ARMv7 (Pi 2B), clean & invalidate ALL of L1 + L2 by set/way so zero stale cache lines survive!
    if (hw.IS_ARMV7) {
        mmu.maintainAllCachesV7(true);
    }

    // Invalidate entire I-cache
    asm volatile ("mcr p15, 0, %[z], c7, c5, 0"
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true });
    hw.dsb();
    hw.isb();

    const word_count: u32 = @intCast((image_size + 3) / 4);

    // If booted in real ARMv7 EL2 HYP mode (0x1A), elevate back into HYP via HVC #0xB007 so the
    // trampoline copies & enters the new kernel's `_start` STILL IN REAL EL2 HYP MODE!
    if (hyp_el2.isActive()) {
        hyp_el2.execHotloadInHyp(@intCast(STAGE_ADDR), 0x0000_8000, word_count, @intCast(TRAMPOLINE_ADDR));
    }

    // 3. Fallback (SVC-only / ARMv6): Disable MMU, D-cache, I-cache, Branch prediction
    var sctlr = hw.readSctlr();
    sctlr &= ~@as(u32, (1 << 0) | (1 << 2) | (1 << 11) | (1 << 12));
    asm volatile ("mcr p15, 0, %[v], c1, c0, 0"
        :
        : [v] "r" (sctlr),
        : .{ .memory = true });
    hw.dsb();
    hw.isb();

    // 4. Jump to high-RAM trampoline(src=0x02000000, dst=0x00008000, words)
    const TrampFn = *const fn (u32, u32, u32) callconv(.c) noreturn;
    const tramp: TrampFn = @ptrFromInt(TRAMPOLINE_ADDR);
    tramp(@intCast(STAGE_ADDR), 0x0000_8000, word_count);
}
