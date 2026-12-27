const hw = @import("hw.zig");

const MBOX_READ: u32 = hw.MBOX_BASE + 0x00;
const MBOX_STATUS: u32 = hw.MBOX_BASE + 0x18;
const MBOX_WRITE: u32 = hw.MBOX_BASE + 0x20;

const MBOX_FULL: u32 = 0x8000_0000;
const MBOX_EMPTY: u32 = 0x4000_0000;
const CH_PROP: u32 = 8;

// 16-byte aligned mailbox buffer in uncached DMA RAM
var mbox_buf: [64]u32 align(16) linksection(".dma_uncached") = undefined;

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
    mbox_buf[2] = tag;
    mbox_buf[3] = 4;
    mbox_buf[4] = 0;
    mbox_buf[5] = 0;
    mbox_buf[6] = 0; // End tag
    if (!callProp(7)) return 0;
    return mbox_buf[5];
}

pub fn queryPairU32(tag: u32) [2]u32 {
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

pub const Framebuffer = struct {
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

pub fn initFramebuffer(width: u32, height: u32, double_buffer: bool) Framebuffer {
    const virt_h: u32 = if (double_buffer) height * 2 else height;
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

pub fn setVirtualOffset(x: u32, y: u32) bool {
    mbox_buf[2] = 0x0004_8009;
    mbox_buf[3] = 8;
    mbox_buf[4] = 8;
    mbox_buf[5] = x;
    mbox_buf[6] = y;
    mbox_buf[7] = 0;
    return callProp(8);
}
