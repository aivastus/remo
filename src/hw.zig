const build_config = @import("build_config");

pub const PERIPH_BASE: u32 = build_config.periph_base;
pub const IS_ARMV7: bool = build_config.is_armv7;
pub const KERNEL_NAME: []const u8 = build_config.kernel_name;

// Peripheral register bases (ARM physical)
pub const SYSTIMER_BASE: u32 = PERIPH_BASE + 0x0000_3000;
pub const DMA_BASE: u32 = PERIPH_BASE + 0x0000_7000;
pub const MBOX_BASE: u32 = PERIPH_BASE + 0x0000_B880;
pub const CM_BASE: u32 = PERIPH_BASE + 0x0010_1000;
pub const GPIO_BASE: u32 = PERIPH_BASE + 0x0020_0000;
pub const UART0_BASE: u32 = PERIPH_BASE + 0x0020_1000;
pub const EMMC_BASE: u32 = PERIPH_BASE + 0x0030_0000;
pub const HD_BASE: u32 = PERIPH_BASE + 0x0080_8000;
pub const HDMI_BASE: u32 = PERIPH_BASE + 0x0090_2000;
pub const USB_BASE: u32 = PERIPH_BASE + 0x0098_0000;

// VideoCore bus peripheral base (used by DMA destination addresses)
pub const BUS_PERIPH_BASE: u32 = 0x7E00_0000;
pub const BUS_HD_MAI_DATA: u32 = BUS_PERIPH_BASE + 0x0080_8020;

// Uncached SDRAM bus alias (works on both BCM2835 and BCM2836/2837)
pub inline fn toBusUncached(arm_addr: usize) u32 {
    return (@as(u32, @truncate(arm_addr)) & 0x3FFF_FFFF) | 0xC000_0000;
}

pub inline fn busToArm(bus_addr: u32) usize {
    return @as(usize, bus_addr & 0x3FFF_FFFF);
}

pub inline fn read32(addr: u32) u32 {
    const ptr: *const volatile u32 = @ptrFromInt(addr);
    return ptr.*;
}

pub inline fn write32(addr: u32, val: u32) void {
    const ptr: *volatile u32 = @ptrFromInt(addr);
    ptr.* = val;
}

pub inline fn dsb() void {
    if (IS_ARMV7) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    } else {
        asm volatile ("mcr p15, 0, %[z], c7, c10, 4"
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true }
        );
    }
}

pub inline fn dmb() void {
    if (IS_ARMV7) {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    } else {
        asm volatile ("mcr p15, 0, %[z], c7, c10, 5"
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true }
        );
    }
}

pub inline fn isb() void {
    if (IS_ARMV7) {
        asm volatile ("isb sy" ::: .{ .memory = true });
    } else {
        asm volatile ("mcr p15, 0, %[z], c7, c5, 4"
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true }
        );
    }
}

pub inline fn readMidr() u32 {
    return asm volatile ("mrc p15, 0, %[r], c0, c0, 0"
        : [r] "=r" (-> u32),
    );
}

pub inline fn readSctlr() u32 {
    return asm volatile ("mrc p15, 0, %[r], c1, c0, 0"
        : [r] "=r" (-> u32),
    );
}

pub fn decodeCpuPart(midr: u32) []const u8 {
    const part = (midr >> 4) & 0xFFF;
    return switch (part) {
        0xB76 => "ARM1176JZF-S (ARMv6)",
        0xC07 => "Cortex-A7 (ARMv7-A)",
        0xD03 => "Cortex-A53 (ARMv8/AArch32)",
        0xD08 => "Cortex-A72 (ARMv8/AArch32)",
        else => "Unknown ARM Core",
    };
}

// --- 1 MHz BCM System Timer ---
pub fn nowUs() u64 {
    // Latch consistent 64-bit value across hi/lo rollover
    while (true) {
        const hi1 = read32(SYSTIMER_BASE + 0x08);
        const lo = read32(SYSTIMER_BASE + 0x04);
        const hi2 = read32(SYSTIMER_BASE + 0x08);
        if (hi1 == hi2) {
            return (@as(u64, hi1) << 32) | @as(u64, lo);
        }
    }
}

pub fn delayUs(us: u64) void {
    const start = nowUs();
    while (nowUs() -% start < us) {}
}

pub fn delayMs(ms: u64) void {
    delayUs(ms * 1000);
}

// --- PL011 UART0 (for QEMU serial log & hardware debug cable) ---
const UART0_DR: u32 = UART0_BASE + 0x00;
const UART0_FR: u32 = UART0_BASE + 0x18;
const UART0_IBRD: u32 = UART0_BASE + 0x24;
const UART0_FBRD: u32 = UART0_BASE + 0x28;
const UART0_LCRH: u32 = UART0_BASE + 0x2C;
const UART0_CR: u32 = UART0_BASE + 0x30;
const UART0_ICR: u32 = UART0_BASE + 0x44;

pub fn uartInit() void {
    // Disable UART0 while configuring
    write32(UART0_CR, 0);
    write32(UART0_ICR, 0x7FF);
    // 115200 baud assuming 3MHz or 48MHz (QEMU ignores baud divisors)
    write32(UART0_IBRD, 26);
    write32(UART0_FBRD, 3);
    // 8N1 + FIFO enable
    write32(UART0_LCRH, (1 << 4) | (3 << 5));
    // Enable UART0 TX + RX
    write32(UART0_CR, (1 << 0) | (1 << 8) | (1 << 9));
}

pub fn uartPutc(c: u8) void {
    var timeout: u32 = 100_000;
    while ((read32(UART0_FR) & (1 << 5)) != 0 and timeout > 0) : (timeout -= 1) {}
    write32(UART0_DR, c);
}

pub fn uartPuts(s: []const u8) void {
    for (s) |c| {
        if (c == '\n') uartPutc('\r');
        uartPutc(c);
    }
}
