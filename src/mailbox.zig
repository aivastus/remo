const std = @import("std");
const hw = @import("hw.zig");

const MBOX_READ: u32 = hw.MBOX_BASE + 0x00;
const MBOX_STATUS: u32 = hw.MBOX_BASE + 0x18;
const MBOX_WRITE: u32 = hw.MBOX_BASE + 0x20;

const MBOX_FULL: u32 = 0x8000_0000;
const MBOX_EMPTY: u32 = 0x4000_0000;
const CH_PROP: u32 = 8;

// 16-byte aligned mailbox buffer in uncached DMA RAM + SMP spinlock (Core 0..3 safe!)
var mbox_buf: [64]u32 align(16) linksection(".dma_uncached") = undefined;
var mbox_lock: u32 align(32) = 0;

inline fn lockMbox() void {
    // ARMv7 LDREX/STREX only works after MMU is enabled (SCTLR.M == 1; single-core before MMU anyway!)
    if ((hw.readSctlr() & 1) == 0) return;
    while (@cmpxchgWeak(u32, &mbox_lock, 0, 1, .acquire, .monotonic) != null) {
        hw.delayUs(5);
    }
}

inline fn unlockMbox() void {
    if ((hw.readSctlr() & 1) == 0) return;
    hw.dsb();
    @atomicStore(u32, &mbox_lock, 0, .release);
}

pub fn callProp(word_count: usize) bool {
    mbox_buf[0] = @intCast(word_count * 4);
    mbox_buf[1] = 0; // Request

    hw.dsb();
    const bus_addr = hw.toBusUncached(@intFromPtr(&mbox_buf));
    const msg = (bus_addr & ~@as(u32, 0xF)) | CH_PROP;

    // Drain any stale unread messages from the RX FIFO
    while ((hw.read32(MBOX_STATUS) & MBOX_EMPTY) == 0) {
        _ = hw.read32(MBOX_READ);
    }

    // Wait up to 500ms until mailbox TX is not full (real System Timer!)
    const tx_start = hw.nowUs();
    while ((hw.read32(MBOX_STATUS) & MBOX_FULL) != 0) {
        if (hw.nowUs() -% tx_start > 500_000) return false;
    }

    hw.write32(MBOX_WRITE, msg);

    // Wait up to 2.0 real seconds for VideoCore response (USB power-on can take ~200ms!)
    const rx_start = hw.nowUs();
    while (hw.nowUs() -% rx_start < 2_000_000) {
        if ((hw.read32(MBOX_STATUS) & MBOX_EMPTY) != 0) continue;
        const resp = hw.read32(MBOX_READ);
        if (resp == msg) {
            hw.dsb();
            return mbox_buf[1] == 0x8000_0000;
        }
    }
    return false;
}

pub fn queryU32(tag: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = tag;
    mbox_buf[3] = 4;
    mbox_buf[4] = 0;
    mbox_buf[5] = 0;
    mbox_buf[6] = 0; // End tag
    if (!callProp(7)) return 0;
    return mbox_buf[5];
}

pub fn queryPairU32(tag: u32) [2]u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = tag;
    mbox_buf[3] = 8;
    mbox_buf[4] = 0;
    mbox_buf[5] = 0;
    mbox_buf[6] = 0;
    mbox_buf[7] = 0; // End tag
    if (!callProp(8)) return .{ 0, 0 };
    return .{ mbox_buf[5], mbox_buf[6] };
}

pub fn getClockRate(clk_id: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_0002; // Get clock rate
    mbox_buf[3] = 8;
    mbox_buf[4] = 4;
    mbox_buf[5] = clk_id;
    mbox_buf[6] = 0;
    mbox_buf[7] = 0;
    if (!callProp(8)) return 0;
    return mbox_buf[6];
}

pub fn getClockMeasured(clk_id: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_0047; // Get clock rate measured
    mbox_buf[3] = 8;
    mbox_buf[4] = 4;
    mbox_buf[5] = clk_id;
    mbox_buf[6] = 0;
    mbox_buf[7] = 0;
    if (!callProp(8)) return 0;
    return mbox_buf[6];
}

pub fn getMaxClockRate(clk_id: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_0004; // Get max clock rate
    mbox_buf[3] = 8;
    mbox_buf[4] = 4;
    mbox_buf[5] = clk_id;
    mbox_buf[6] = 0;
    mbox_buf[7] = 0;
    if (!callProp(8)) return 0;
    return mbox_buf[6];
}

pub fn setClockRate(clk_id: u32, rate_hz: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_8002; // Set clock rate
    mbox_buf[3] = 12;
    mbox_buf[4] = 12;
    mbox_buf[5] = clk_id;
    mbox_buf[6] = rate_hz;
    mbox_buf[7] = 0; // Allow turbo voltage scaling
    mbox_buf[8] = 0;
    if (!callProp(9)) return 0;
    return mbox_buf[6];
}

/// Bare-metal CPU/Core turbo governor: raises ARM (clk 3) and Core (clk 4)
/// to their firmware-configured maximums from config.txt (e.g. 1000MHz / 500MHz).
pub fn boostTurboClocks() void {
    const max_arm = getMaxClockRate(3);
    if (max_arm > 700_000_000) {
        _ = setClockRate(3, max_arm);
    }
    const max_core = getMaxClockRate(4);
    if (max_core > 250_000_000) {
        _ = setClockRate(4, max_core);
    }
}

/// Set power state for a VideoCore device (device 3 = USB HCD).
/// state bit 0 = ON, bit 1 = wait for stable.
pub fn setPowerState(device_id: u32, state: u32) bool {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0002_8001;
    mbox_buf[3] = 8;
    mbox_buf[4] = 0; // Request code = 0 per RPi Mailbox Property spec
    mbox_buf[5] = device_id;
    mbox_buf[6] = state;
    mbox_buf[7] = 0;
    if (!callProp(8)) return false;
    return (mbox_buf[6] & 1) != 0;
}

/// Query Raspberry Pi's factory Ethernet MAC address (6 bytes).
pub fn getBoardMac() [6]u8 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0001_0003;
    mbox_buf[3] = 8;
    mbox_buf[4] = 0;
    mbox_buf[5] = 0;
    mbox_buf[6] = 0;
    mbox_buf[7] = 0;
    if (!callProp(8)) return .{ 0xB8, 0x27, 0xEB, 0x52, 0x45, 0x4D };
    const w0 = mbox_buf[5];
    const w1 = mbox_buf[6];
    const mac = [6]u8{
        @truncate(w0 & 0xFF),
        @truncate((w0 >> 8) & 0xFF),
        @truncate((w0 >> 16) & 0xFF),
        @truncate((w0 >> 24) & 0xFF),
        @truncate(w1 & 0xFF),
        @truncate((w1 >> 8) & 0xFF),
    };
    // Fallback if QEMU returns all zeros
    if (mac[0] == 0 and mac[1] == 0 and mac[2] == 0 and mac[3] == 0) {
        return .{ 0xB8, 0x27, 0xEB, 0x52, 0x45, 0x4D };
    }
    return mac;
}

pub const BoardInfo = struct {
    firmware_rev: u32,
    board_model: u32,
    board_rev: u32,
    serial_lo: u32,
    serial_hi: u32,
    arm_mem_base: u32,
    arm_mem_size: u32,
    vc_mem_base: u32,
    vc_mem_size: u32,
    disp_w: u32,
    disp_h: u32,
    clk_arm: u32,
    clk_core: u32,
    clk_pixel: u32,
    clk_pwm: u32,
};

pub fn queryBoardInfo() BoardInfo {
    const serial = queryPairU32(0x0001_0004);
    const arm_mem = queryPairU32(0x0001_0005);
    const vc_mem = queryPairU32(0x0001_0006);
    const disp = queryPairU32(0x0004_0003);
    return .{
        .firmware_rev = queryU32(0x0000_0001),
        .board_model = queryU32(0x0001_0001),
        .board_rev = queryU32(0x0001_0002),
        .serial_lo = serial[0],
        .serial_hi = serial[1],
        .arm_mem_base = arm_mem[0],
        .arm_mem_size = arm_mem[1],
        .vc_mem_base = vc_mem[0],
        .vc_mem_size = vc_mem[1],
        .disp_w = disp[0],
        .disp_h = disp[1],
        .clk_arm = getClockRate(3),
        .clk_core = getClockRate(4),
        .clk_pixel = getClockRate(9),
        .clk_pwm = getClockRate(10),
    };
}

pub fn decodeBoardName(rev: u32) []const u8 {
    // New-style revision code (bit 23 set)
    if ((rev & (1 << 23)) != 0) {
        const typ = (rev >> 4) & 0xFF;
        return switch (typ) {
            0x00 => "Raspberry Pi 1 Model A",
            0x01 => "Raspberry Pi 1 Model B",
            0x02 => "Raspberry Pi 1 Model A+",
            0x03 => "Raspberry Pi 1 Model B+",
            0x04 => "Raspberry Pi 2 Model B",
            0x06 => "Compute Module 1",
            0x08 => "Raspberry Pi 3 Model B",
            0x09 => "Raspberry Pi Zero",
            0x0A => "Compute Module 3",
            0x0C => "Raspberry Pi Zero W",
            0x0D => "Raspberry Pi 3 Model B+",
            0x0E => "Raspberry Pi 3 Model A+",
            0x11 => "Raspberry Pi 4 Model B",
            0x12 => "Raspberry Pi Zero 2 W",
            else => "Raspberry Pi (New-style)",
        };
    }
    // Old-style revision codes (Pi 1 A/B/A+/B+)
    return switch (rev & 0xFFFF) {
        0x0002, 0x0003 => "Raspberry Pi 1 Model B Rev 1 (256MB)",
        0x0004, 0x0005, 0x0006 => "Raspberry Pi 1 Model B Rev 2 (256MB)",
        0x0007, 0x0008, 0x0009 => "Raspberry Pi 1 Model A (256MB)",
        0x000D, 0x000E, 0x000F => "Raspberry Pi 1 Model B Rev 2 (512MB)",
        0x0010, 0x0013 => "Raspberry Pi 1 Model B+ (512MB)",
        0x0011, 0x0014 => "Compute Module 1 (512MB)",
        0x0012, 0x0015 => "Raspberry Pi 1 Model A+ (256/512MB)",
        else => "Raspberry Pi (Legacy/QEMU)",
    };
}

pub fn decodeSocName(rev: u32) []const u8 {
    if ((rev & (1 << 23)) != 0) {
        const proc = (rev >> 12) & 0xF;
        return switch (proc) {
            0 => "BCM2835",
            1 => "BCM2836",
            2 => "BCM2837",
            3 => "BCM2711",
            else => "BCM283x",
        };
    }
    return "BCM2835";
}

pub const Framebuffer = extern struct {
    width: u32,
    height: u32,
    virt_height: u32,
    pitch: u32,
    depth: u32,
    pixel_order: u32,
    bus_addr: u32,
    arm_addr: usize,
    size: u32,
    ok: bool,

    pub fn backBuffer(self: *const Framebuffer, page: u32) [*]volatile u32 {
        const offset = @as(usize, page) * @as(usize, self.height) * @as(usize, self.pitch);
        return @ptrFromInt(self.arm_addr + offset);
    }
};

pub fn initFramebufferPages(width: u32, height: u32, num_pages: u32) Framebuffer {
    lockMbox();
    defer unlockMbox();
    const pages: u32 = @max(num_pages, 1);
    const virt_h: u32 = height * pages;
    var i: usize = 2;

    // Set physical display size
    mbox_buf[i] = 0x0004_8003;
    mbox_buf[i + 1] = 8;
    mbox_buf[i + 2] = 8;
    mbox_buf[i + 3] = width;
    mbox_buf[i + 4] = height;
    const phys_idx = i + 3;
    i += 5;

    // Set virtual buffer size
    mbox_buf[i] = 0x0004_8004;
    mbox_buf[i + 1] = 8;
    mbox_buf[i + 2] = 8;
    mbox_buf[i + 3] = width;
    mbox_buf[i + 4] = virt_h;
    const virt_idx = i + 3;
    i += 5;

    // Set virtual offset = (0, 0)
    mbox_buf[i] = 0x0004_8009;
    mbox_buf[i + 1] = 8;
    mbox_buf[i + 2] = 8;
    mbox_buf[i + 3] = 0;
    mbox_buf[i + 4] = 0;
    i += 5;

    // Set depth = 32 bpp
    mbox_buf[i] = 0x0004_8005;
    mbox_buf[i + 1] = 4;
    mbox_buf[i + 2] = 4;
    mbox_buf[i + 3] = 32;
    const depth_idx = i + 3;
    i += 4;

    // Set pixel order = BGR (0) -> little-endian 0xXXRRGGBB matches Nexus 7 XRGB8888!
    mbox_buf[i] = 0x0004_8006;
    mbox_buf[i + 1] = 4;
    mbox_buf[i + 2] = 4;
    mbox_buf[i + 3] = 0; // 0 = BGR in byte order -> [B, G, R, X] -> u32 0xXXRRGGBB
    const order_idx = i + 3;
    i += 4;

    // Allocate framebuffer (16-byte aligned)
    mbox_buf[i] = 0x0004_0001;
    mbox_buf[i + 1] = 8;
    mbox_buf[i + 2] = 4;
    mbox_buf[i + 3] = 4096;
    mbox_buf[i + 4] = 0;
    const alloc_idx = i + 3;
    i += 5;

    // Get pitch
    mbox_buf[i] = 0x0004_0008;
    mbox_buf[i + 1] = 4;
    mbox_buf[i + 2] = 0;
    mbox_buf[i + 3] = 0;
    const pitch_idx = i + 3;
    i += 4;

    // End tag
    mbox_buf[i] = 0;
    i += 1;

    if (!callProp(i)) {
        return .{
            .width = 0,
            .height = 0,
            .virt_height = 0,
            .pitch = 0,
            .depth = 0,
            .pixel_order = 0,
            .bus_addr = 0,
            .arm_addr = 0,
            .size = 0,
            .ok = false,
        };
    }

    const bus_addr = mbox_buf[alloc_idx];
    const fb_size = mbox_buf[alloc_idx + 1];
    return .{
        .width = mbox_buf[phys_idx],
        .height = mbox_buf[phys_idx + 1],
        .virt_height = mbox_buf[virt_idx + 1],
        .pitch = mbox_buf[pitch_idx],
        .depth = mbox_buf[depth_idx],
        .pixel_order = mbox_buf[order_idx],
        .bus_addr = bus_addr,
        .arm_addr = hw.busToArm(bus_addr),
        .size = fb_size,
        .ok = (bus_addr != 0 and fb_size != 0),
    };
}

pub fn initFramebuffer(width: u32, height: u32, double_buffer: bool) Framebuffer {
    return initFramebufferPages(width, height, if (double_buffer) 2 else 1);
}

pub fn setVirtualOffset(x: u32, y: u32) bool {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0004_8009;
    mbox_buf[3] = 8;
    mbox_buf[4] = 8;
    mbox_buf[5] = x;
    mbox_buf[6] = y;
    mbox_buf[7] = 0;
    return callProp(8);
}

/// Power on/off VideoCore IV 12-QPU 3D GPU silicon (`TAG_ENABLE_QPU = 0x0003_0012`).
pub fn enableQpu(enable: bool) bool {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_0012;
    mbox_buf[3] = 4;
    mbox_buf[4] = 4;
    mbox_buf[5] = if (enable) 1 else 0;
    mbox_buf[6] = 0;
    return callProp(7) and mbox_buf[5] == 0;
}

/// Set V3D GPU clock rate (CLK_V3D = 5, e.g. 250_000_000 or 300_000_000 Hz).
pub fn setV3dClock(hz: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_8002;
    mbox_buf[3] = 12;
    mbox_buf[4] = 12;
    mbox_buf[5] = 5; // CLK_V3D
    mbox_buf[6] = hz;
    mbox_buf[7] = 0;
    mbox_buf[8] = 0;
    if (!callProp(9)) return 0;
    return mbox_buf[6];
}

/// Allocate coherent VideoCore GPU memory (`TAG_ALLOC_MEM = 0x0003_000C`), returns handle (0 on failure).
pub fn allocGpuMem(size: u32, alignment: u32, flags: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_000C;
    mbox_buf[3] = 12;
    mbox_buf[4] = 12;
    mbox_buf[5] = size;
    mbox_buf[6] = alignment;
    mbox_buf[7] = flags;
    mbox_buf[8] = 0;
    if (!callProp(9)) return 0;
    return mbox_buf[5];
}

/// Query VideoCore IV for the exact bitmask of DMA channels free for ARM (`TAG_GET_DMA_CHANNELS = 0x0006_0001`).
/// Bit N == 1 means Channel N is guaranteed free and NOT used by VideoCore firmware!
pub fn getDmaChannels() u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0006_0001;
    mbox_buf[3] = 4;
    mbox_buf[4] = 0;
    mbox_buf[5] = 0;
    mbox_buf[6] = 0;
    if (!callProp(7)) return 0;
    return mbox_buf[5];
}

/// Register VCHIQ shared slot-zero bus address with VideoCore IV (`RPI_FIRMWARE_VCHIQ_INIT = 0x0004_8010`).
pub fn initVchiq(channelbase: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0004_8010;
    mbox_buf[3] = 4;
    mbox_buf[4] = 4;
    mbox_buf[5] = channelbase;
    mbox_buf[6] = 0;
    if (!callProp(7)) return 0xFFFF_FFFF;
    return mbox_buf[5];
}

/// Lock allocated VideoCore GPU memory handle (`TAG_LOCK_MEM = 0x0003_000D`), returns bus address!
pub fn lockGpuMem(handle: u32) u32 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x0003_000D;
    mbox_buf[3] = 4;
    mbox_buf[4] = 4;
    mbox_buf[5] = handle;
    mbox_buf[6] = 0;
    if (!callProp(7)) return 0;
    return mbox_buf[5];
}

// ============================================================================
// BCM283x Hardware Video Scaler (HVS) Raster-Beam VSync + PixelValve2 + AMD FreeSync Lab
// ============================================================================
const HVS_BASE: u32 = hw.PERIPH_BASE + 0x0040_0000;
const HVS_DISPSTAT0: u32 = HVS_BASE + 0x48;
const HVS_DISPSTAT1: u32 = HVS_BASE + 0x58; // Channel 1 = HDMI on Pi 1/2/3!
const HVS_DISPSTAT2: u32 = HVS_BASE + 0x68;

// PixelValve 2 (HDMI timing generator on BCM2835/2836/2837)
const PV2_BASE: u32 = hw.PERIPH_BASE + 0x0080_7000;
const PV_CONTROL: u32 = PV2_BASE + 0x00;
const PV_V_CONTROL: u32 = PV2_BASE + 0x04;
const PV_HORZA: u32 = PV2_BASE + 0x0C;
const PV_HORZB: u32 = PV2_BASE + 0x10;
const PV_VERTA: u32 = PV2_BASE + 0x14;
const PV_VERTB: u32 = PV2_BASE + 0x18; // Bits [31:16] = VFP, [15:0] = VACTIVE!
const PV_INTSTAT: u32 = PV2_BASE + 0x28;

// HDMI Packet RAM Slot 6 (SPD InfoFrame — used by AMD FreeSync over HDMI 1.4!)
const HDMI_RAM_PACKET_CONFIG: u32 = hw.HDMI_BASE + 0x0A0;
const HDMI_RAM_PACKET_STATUS: u32 = hw.HDMI_BASE + 0x0A4;
const HDMI_RAM_PACKET_SPD_0: u32 = hw.HDMI_BASE + 0x4D8; // 0x400 + 6 * 0x24
const RAM_PKT_SPD_ID: u32 = 1 << 6;

pub var vsync_hw_count: u64 = 0;
pub var vsync_active_ch: u8 = 255; // 0/1/2 when real HVS channel detected, 255 in QEMU
var orig_pv_vertb: u32 = 0;
pub var freesync_enabled: bool = false;
pub var freesync_vfp_extra: u16 = 0;

fn activeHvsDispstatReg() ?u32 {
    // Check Channel 1 (HDMI) first, then 0 and 2
    const regs = [3]u32{ HVS_DISPSTAT1, HVS_DISPSTAT0, HVS_DISPSTAT2 };
    const chs = [3]u8{ 1, 0, 2 };
    for (regs, chs) |reg, ch| {
        const v = hw.read32(reg);
        const mode = (v >> 30) & 3;
        if (mode >= 2) {
            vsync_active_ch = ch;
            return reg;
        }
    }
    vsync_active_ch = 255;
    return null;
}

/// Read current 6-bit HVS hardware frame counter (or null in QEMU) so loops can poll net/HID during VSync wait!
pub fn currentHvsFrame() ?u32 {
    if (activeHvsDispstatReg()) |reg| {
        return (hw.read32(reg) >> 12) & 0x3F;
    }
    return null;
}

/// Wait for the exact hardware HDMI VBlank edge via BCM283x HVS Frame Counter (Amiga WAITVBL!).
/// Falls back cleanly to a 20ms software timer in QEMU where HVS isn't emulated.
pub fn waitVSync() bool {
    const t0 = hw.nowUs();
    if (activeHvsDispstatReg()) |reg| {
        const start_frame: u32 = (hw.read32(reg) >> 12) & 0x3F;
        while ((hw.nowUs() -% t0) < 45_000) {
            const cur_frame: u32 = (hw.read32(reg) >> 12) & 0x3F;
            if (cur_frame != start_frame) {
                vsync_hw_count +%= 1;
                return true;
            }
            asm volatile ("nop");
        }
        return false;
    }
    // QEMU fallback: 20ms PAL pacing
    hw.delayMs(20);
    return false;
}

/// Read live HVS + PixelValve 2 + HDMI Packet RAM telemetry (`./tools/remo.py hdmi-regs`).
pub fn formatDisplayRegs(out: []u8) []const u8 {
    const d0 = hw.read32(HVS_DISPSTAT0);
    const d1 = hw.read32(HVS_DISPSTAT1);
    const d2 = hw.read32(HVS_DISPSTAT2);
    const pv_ctl = hw.read32(PV_CONTROL);
    const pv_ha = hw.read32(PV_HORZA);
    const pv_hb = hw.read32(PV_HORZB);
    const pv_va = hw.read32(PV_VERTA);
    const pv_vb = hw.read32(PV_VERTB);
    const pkt_cfg = hw.read32(HDMI_RAM_PACKET_CONFIG);
    const pkt_sts = hw.read32(HDMI_RAM_PACKET_STATUS);

    const vact = pv_vb & 0xFFFF;
    const vfp = (pv_vb >> 16) & 0xFFFF;
    const vsync = pv_va & 0xFFFF;
    const vbp = (pv_va >> 16) & 0xFFFF;
    const vtotal = vact + vfp + vsync + vbp;
    const hact = pv_hb & 0xFFFF;
    const hfp = (pv_hb >> 16) & 0xFFFF;
    const hsync = pv_ha & 0xFFFF;
    const hbp = (pv_ha >> 16) & 0xFFFF;
    const htotal = hact + hfp + hsync + hbp;

    const info = std.fmt.bufPrint(
        out,
        "HVS  : ch0=0x{X:0>8}(line={d},f={d}) ch1=0x{X:0>8}(line={d},f={d}) ch2=0x{X:0>8} vsyncs={d}\n" ++
            "PV2  : CTL=0x{X:0>8} H={d} (sync={d} bp={d} fp={d} tot={d}) V={d} (sync={d} bp={d} fp={d} tot={d})\n" ++
            "HDMI : PKT_CFG=0x{X:0>8} PKT_STS=0x{X:0>8} FreeSync={s} (+VFP={d})\n",
        .{
            d0,                                    d0 & 0xFFF,         (d0 >> 12) & 0x3F,
            d1,                                    d1 & 0xFFF,         (d1 >> 12) & 0x3F,
            d2,                                    vsync_hw_count,     pv_ctl,
            hact,                                  hsync,              hbp,
            hfp,                                   htotal,             vact,
            vsync,                                 vbp,                vfp,
            vtotal,                                pkt_cfg,            pkt_sts,
            if (freesync_enabled) "ON" else "OFF", freesync_vfp_extra,
        },
    ) catch return out[0..0];
    const size = scanoutSize();
    const caps = displayCaps();
    const extra = std.fmt.bufPrint(out[info.len..], "HDMI0: HVS1={d}x{d} UHD plane={d} limit Hz={d} EDID VIC93..97=0x{X}\n" ++
        "EDID : CTA1 ALLM={d} VRR={d}-{d} Hz AMD={d}-{d} Hz (0=unreported)\n", .{
        size[0],                 size[1],      @intFromBool(uhdActive()), queryPairU32(0x00040018)[0], caps.uhd_modes,
        @intFromBool(caps.allm), caps.vrr_min, caps.vrr_max,              caps.amd_min,                caps.amd_max,
    }) catch return info;
    return out[0 .. info.len + extra.len];
}

/// Experimental AMD FreeSync over HDMI 1.4!
/// Injects CEA-861 SPD InfoFrame (Type 0x83, AMD OUI 0x00001A, 40-60 Hz) into HDMI Packet RAM Slot 6,
/// and optionally stretches PixelValve2 VFP (`PV_VERTB[31:16]`) cleanly at VSync to vary refresh rate!
pub fn setFreeSync(enable: bool, vfp_extra: u16, min_hz: u8, max_hz: u8) bool {
    const cfg = hw.read32(HDMI_RAM_PACKET_CONFIG);
    if ((cfg & (1 << 16)) == 0) return false; // Not in HDMI mode (e.g., QEMU)

    // Snapshot original PixelValve2 PV_VERTB once so disable always restores exact 50.00 Hz timing!
    if (orig_pv_vertb == 0) {
        orig_pv_vertb = hw.read32(PV_VERTB);
    }

    // 1. Stop Slot 6 while updating Packet RAM
    hw.write32(HDMI_RAM_PACKET_CONFIG, cfg & ~RAM_PKT_SPD_ID);
    var t: u32 = 0;
    while (((hw.read32(HDMI_RAM_PACKET_STATUS) & RAM_PKT_SPD_ID) != 0) and t < 50_000) : (t += 1) {
        hw.delayUs(1);
    }

    if (enable) {
        const mn: u8 = if (min_hz >= 30 and min_hz <= 60) min_hz else 40;
        const mx: u8 = if (max_hz >= mn and max_hz <= 120) max_hz else 60;
        const flags_byte: u8 = 0x07; // Supported (bit 0) | Enabled (bit 1) | Active (bit 2)
        // CEA-861 SPD InfoFrame checksum: sum(HB0..HB2, PB0..PB8) mod 256 == 0
        const sum: u32 = 0x83 + 0x01 + 0x08 + 0x1A + 0x00 + 0x00 + 0x00 + 0x00 + flags_byte + mn + mx;
        const csum: u8 = @truncate((0 -% sum) & 0xFF);

        // BCM2835 Packet RAM subpacket layout (word0=HB0..2, word1=PB0..3, word2=PB4..6, word3=PB7..10)
        hw.write32(HDMI_RAM_PACKET_SPD_0 + 0x00, 0x0008_0183); // Type=0x83 (SPD), Ver=1, Len=8
        hw.write32(HDMI_RAM_PACKET_SPD_0 + 0x04, @as(u32, csum) | (@as(u32, 0x1A) << 8)); // PB0=csum, PB1=0x1A, PB2=0, PB3=0
        hw.write32(HDMI_RAM_PACKET_SPD_0 + 0x08, @as(u32, flags_byte) << 16); // PB4=0, PB5=0, PB6=0x07
        hw.write32(HDMI_RAM_PACKET_SPD_0 + 0x0C, @as(u32, mn) | (@as(u32, mx) << 8)); // PB7=min_hz, PB8=max_hz
        var off: u32 = 0x10;
        while (off <= 0x20) : (off += 4) hw.write32(HDMI_RAM_PACKET_SPD_0 + off, 0);

        hw.dsb();
        hw.write32(HDMI_RAM_PACKET_CONFIG, hw.read32(HDMI_RAM_PACKET_CONFIG) | RAM_PKT_SPD_ID);

        // Stretch PixelValve2 VFP cleanly right on hardware VSync!
        if (orig_pv_vertb != 0) {
            _ = waitVSync();
            const base_vact: u32 = orig_pv_vertb & 0xFFFF;
            const base_vfp: u32 = (orig_pv_vertb >> 16) & 0xFFFF;
            const new_vfp: u32 = @min(base_vfp + @as(u32, vfp_extra), 2048);
            hw.write32(PV_VERTB, (new_vfp << 16) | base_vact);
            hw.dsb();
        }
        freesync_enabled = true;
        freesync_vfp_extra = vfp_extra;
    } else {
        // Restore exact original 50.00 Hz PV_VERTB cleanly at VSync
        if (orig_pv_vertb != 0) {
            _ = waitVSync();
            hw.write32(PV_VERTB, orig_pv_vertb);
            hw.dsb();
        }
        freesync_enabled = false;
        freesync_vfp_extra = 0;
    }
    return true;
}

const uhd = @import("uhd.zig");

// HDMI0 is firmware display 2 on BCM2836. The timing ABI uses kHz.
fn timingRequest(tag: u32, mode: *uhd.Timing) bool {
    lockMbox();
    defer unlockMbox();
    const n = @sizeOf(uhd.Timing);
    mbox_buf[2] = tag;
    mbox_buf[3] = n;
    mbox_buf[4] = n;
    const payload = std.mem.sliceAsBytes(mbox_buf[5..][0 .. n / 4]);
    @memcpy(payload, std.mem.asBytes(mode));
    mbox_buf[5 + n / 4] = 0;
    if (!callProp(6 + n / 4) or mbox_buf[4] & 0x80000000 == 0) return false;
    @memcpy(std.mem.asBytes(mode), payload);
    return true;
}

pub fn readTiming() ?uhd.Timing {
    var mode: uhd.Timing = std.mem.zeroes(uhd.Timing);
    mode.display = 2;
    if (!timingRequest(0x00040017, &mode) or mode.khz == 0 or mode.w == 0 or mode.h == 0) return null;
    return mode;
}

pub fn matchesTiming(mode: uhd.Timing) bool {
    const ha = hw.read32(PV_HORZA);
    const hb = hw.read32(PV_HORZB);
    const va = hw.read32(PV_VERTA);
    const vb = hw.read32(PV_VERTB);
    return hb & 0xffff == mode.w and vb & 0xffff == mode.h and
        (hb & 0xffff) + (hb >> 16) + (ha & 0xffff) + (ha >> 16) == mode.ht and
        (vb & 0xffff) + (vb >> 16) + (va & 0xffff) + (va >> 16) == mode.vt;
}

pub fn applyTiming(mode: uhd.Timing) bool {
    var request = mode;
    _ = timingRequest(0x00048017, &request);
    const start = hw.nowUs();
    while (hw.nowUs() -% start < 300_000) {
        if (matchesTiming(mode)) return true;
        hw.delayUs(1000);
    }
    return false;
}

// Supply an independent scanout layer when the legacy firmware refuses
// framebuffer allocations above its configured maximum. A zero plane
// count detaches this layer. The driver owns the memory and pitch.
pub fn uhdPlane(visible: bool) bool {
    return setUhdPlane(visible, uhd.base, uhd.pitch);
}

/// Hardware-scale ANY source buffer (e.g. 960x540, 1280x720, 1920x1080, or 1:1 3840x2160)
/// directly onto the full edge-to-edge active HDMI scanout (1080p60 or 4K30) via VideoCore IV HVS (0.00 ms CPU!).
pub fn setUhdPlaneScaled(addr: usize, src_w: u32, src_h: u32, src_pitch: u32) bool {
    const dst = scanoutSize();
    const dst_w: u32 = if (dst[0] >= 640 and dst[0] <= uhd.width) dst[0] else uhd.width;
    const dst_h: u32 = if (dst[1] >= 480 and dst[1] <= uhd.height) dst[1] else uhd.height;
    lockMbox();
    defer unlockMbox();
    const plane = mbox_buf[5..20];
    @memset(plane, 0);
    mbox_buf[2] = 0x00048015;
    mbox_buf[3] = 60;
    mbox_buf[4] = 60;
    plane[0] = 2 | (1 << 8) | (44 << 16) | (64 << 24); // HDMI0, overlay 1, VC_IMAGE_XRGB8888, layer 64
    plane[1] = src_w | (src_h << 16);
    plane[2] = src_pitch;
    plane[5] = src_w << 16;
    plane[6] = src_h << 16;
    plane[8] = dst_w | (dst_h << 16); // Full edge-to-edge active HDMI scanout (1920x1080p60 or 3840x2160p30)!
    plane[9] = 255 | (1 << 8);
    plane[10] = hw.toBusUncached(addr);
    mbox_buf[20] = 0;
    return callProp(21) and mbox_buf[4] & 0x80000000 != 0;
}

/// Tear-free VSync-latched scaled HVS plane flip: queues the new page and waits for the HVS
/// frame counter to advance so the previous page is 100% off-screen before CPU/GPU overwrites it!
pub fn flipUhdScaled(addr: usize, src_w: u32, src_h: u32, src_pitch: u32) bool {
    const start_frame = currentHvsFrame();
    if (!setUhdPlaneScaled(addr, src_w, src_h, src_pitch)) return false;
    if (start_frame) |sf| {
        const t0 = hw.nowUs();
        while ((hw.nowUs() -% t0) < 55_000) {
            if (currentHvsFrame()) |now| {
                if (now != sf) {
                    vsync_hw_count +%= 1;
                    return true;
                }
            }
            asm volatile ("nop");
        }
    }
    return true;
}

fn setUhdPlane(visible: bool, addr: usize, pitch: u32) bool {
    lockMbox();
    defer unlockMbox();
    const plane = mbox_buf[5..20];
    @memset(plane, 0);
    mbox_buf[2] = 0x00048015;
    mbox_buf[3] = 60;
    mbox_buf[4] = 60;
    plane[0] = 2 | (1 << 8); // HDMI0, overlay 1
    if (visible) {
        plane[0] |= (44 << 16) | (64 << 24); // VC_IMAGE_XRGB8888, layer 64
        plane[1] = uhd.width | (uhd.height << 16);
        plane[2] = pitch;
        plane[5] = uhd.width << 16;
        plane[6] = uhd.height << 16;
        plane[8] = plane[1];
        plane[9] = 255 | (1 << 8);
        plane[10] = hw.toBusUncached(addr);
    }
    mbox_buf[20] = 0;
    return callProp(21) and mbox_buf[4] & 0x80000000 != 0;
}

fn readEdid(index: u32) ?[128]u8 {
    lockMbox();
    defer unlockMbox();
    mbox_buf[2] = 0x00030020;
    mbox_buf[3] = 136;
    mbox_buf[4] = 4;
    mbox_buf[5] = index;
    @memset(mbox_buf[6..40], 0);
    if (!callProp(40) or mbox_buf[4] != 0x80000088 or mbox_buf[6] != 0) return null;
    const data = std.mem.sliceAsBytes(mbox_buf[7..39]);
    var sum: u8 = 0;
    for (data) |v| sum +%= v;
    return if (sum == 0) data[0..128].* else null;
}

const cta = @import("cta.zig");
fn displayCaps() cta.Caps {
    const block = readEdid(1) orelse return .{};
    return cta.parse(&block);
}

pub fn edidModes() u32 {
    return displayCaps().uhd_modes;
}

pub fn scanoutSize() [2]u32 {
    const ctrl = hw.read32(HVS_BASE + 0x50);
    return .{ (ctrl >> 12) & 4095, ctrl & 4095 };
}

// Verify actual 1:1 scanout. Some firmware applies the plane without
// returning a successful property response.
const Scanout = struct { addr: usize, pitch: u32 };
fn uhdScanout() ?Scanout {
    const at = hw.read32(HVS_BASE + 0x24) & 0xfff;
    if (at > 4096 - 7) return null;
    const list = HVS_BASE + 0x2000 + at * 4;
    if (hw.read32(list) & 0x40000010 != 0x40000010 or
        hw.read32(list + 8) & 0x0fff0fff != ((uhd.height << 16) | uhd.width)) return null;
    const addr = hw.busToArm(hw.read32(list + 16));
    const pitch = hw.read32(list + 24);
    if (pitch < uhd.pitch or pitch > uhd.stripStride(uhd.max_period) * 4) return null;
    if (addr == uhd.base and pitch == uhd.pitch or
        addr >= uhd.back and addr - uhd.back <= pitch - uhd.pitch) return .{ .addr = addr, .pitch = pitch };
    return null;
}

pub fn uhdActive() bool {
    return uhdScanout() != null;
}

pub fn uhdPrimary() bool {
    const page = uhdScanout() orelse return false;
    return page.addr == uhd.base;
}

pub fn flipUhd(second: bool) bool {
    return flipWindow(if (second) uhd.back else uhd.base, uhd.pitch);
}

pub fn panUhd(plan: uhd.Strip, x: u32) bool {
    if (x >= plan.period or x % 8 != 0 or plan.period > uhd.max_period or
        plan.pitch != uhd.stripStride(plan.period) * 4) return false;
    return flipWindow(uhd.back + x * 4, plan.pitch);
}

// Firmware schedules the plane replacement. Do not release the old
// page for rendering until both the frame and the scanout address change.
fn flipWindow(addr: usize, pitch: u32) bool {
    const frame = currentHvsFrame() orelse return false;
    const start = hw.nowUs();
    _ = setUhdPlane(true, addr, pitch);
    while (hw.nowUs() -% start < 80_000) {
        if (currentHvsFrame()) |now| {
            if (now != frame) {
                if (uhdScanout()) |page| {
                    if (page.addr == addr and page.pitch == pitch) {
                        vsync_hw_count +%= 1;
                        return true;
                    }
                }
            }
        }
        hw.delayUs(40);
    }
    return false;
}

pub fn nativeFramebuffer() Framebuffer {
    return .{ .width = uhd.width, .height = uhd.height, .virt_height = uhd.height, .pitch = uhd.pitch, .depth = 32, .pixel_order = 1, .bus_addr = hw.toBusUncached(uhd.base), .arm_addr = uhd.base, .size = uhd.page_bytes, .ok = true };
}
