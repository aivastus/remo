//! Bare-Metal BCM2835/2836 Arasan SDHCI (EMMC) SD-Card Block Driver.
//! Zero Linux, zero DMA quirks — polled 512-byte sector I/O tested on both
//! QEMU `-M raspi2b -sd` and real Raspberry Pi 2B hardware!

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const smp = @import("smp.zig");
const log_mod = @import("log.zig");

// BCM2835/2836 Arasan EMMC registers (PERIPH_BASE + 0x0030_0000)
const EMMC_ARG2: u32 = hw.EMMC_BASE + 0x00;
const EMMC_BLKSIZECNT: u32 = hw.EMMC_BASE + 0x04;
const EMMC_ARG1: u32 = hw.EMMC_BASE + 0x08;
const EMMC_CMDTM: u32 = hw.EMMC_BASE + 0x0C;
const EMMC_RESP0: u32 = hw.EMMC_BASE + 0x10;
const EMMC_RESP1: u32 = hw.EMMC_BASE + 0x14;
const EMMC_RESP2: u32 = hw.EMMC_BASE + 0x18;
const EMMC_RESP3: u32 = hw.EMMC_BASE + 0x1C;
const EMMC_DATA: u32 = hw.EMMC_BASE + 0x20;
const EMMC_STATUS: u32 = hw.EMMC_BASE + 0x24;
const EMMC_CONTROL0: u32 = hw.EMMC_BASE + 0x28;
const EMMC_CONTROL1: u32 = hw.EMMC_BASE + 0x2C;
const EMMC_INTERRUPT: u32 = hw.EMMC_BASE + 0x30;
const EMMC_IRPT_MASK: u32 = hw.EMMC_BASE + 0x34;
const EMMC_IRPT_EN: u32 = hw.EMMC_BASE + 0x38;
const EMMC_CONTROL2: u32 = hw.EMMC_BASE + 0x3C;
const EMMC_SLOTISR_VER: u32 = hw.EMMC_BASE + 0xFC;

// GPIO registers for routing pins 48..53 to ALT3 (Arasan EMMC)
const GPFSEL4: u32 = hw.GPIO_BASE + 0x10;
const GPFSEL5: u32 = hw.GPIO_BASE + 0x14;
const GPPUD: u32 = hw.GPIO_BASE + 0x94;
const GPPUDCLK1: u32 = hw.GPIO_BASE + 0x9C;

// STATUS bits
const SR_CMD_INHIBIT: u32 = 1 << 0;
const SR_DAT_INHIBIT: u32 = 1 << 1;

// CONTROL0 bits
const C0_HCTL_DWIDTH: u32 = 1 << 1; // 4-bit SD bus width
const C0_HCTL_HS_EN: u32 = 1 << 2; // High-Speed mode

// CONTROL1 bits
const C1_CLK_INTLEN: u32 = 1 << 0;
const C1_CLK_STABLE: u32 = 1 << 1;
const C1_CLK_EN: u32 = 1 << 2;
const C1_CLK_GENSEL: u32 = 1 << 5;
const C1_SRST_HC: u32 = 1 << 24;
const C1_SRST_CMD: u32 = 1 << 25;
const C1_SRST_DATA: u32 = 1 << 26;

// INTERRUPT bits
const INT_CMD_DONE: u32 = 1 << 0;
const INT_DATA_DONE: u32 = 1 << 1;
const INT_WRITE_RDY: u32 = 1 << 4;
const INT_READ_RDY: u32 = 1 << 5;
const INT_ERR: u32 = 1 << 15;
const INT_ERROR_MASK: u32 = 0xFFFF_8000;

// CMDTM flags
const CMD_RSPNS_NONE: u32 = 0 << 16;
const CMD_RSPNS_136: u32 = 1 << 16;
const CMD_RSPNS_48: u32 = 2 << 16;
const CMD_RSPNS_48B: u32 = 3 << 16;
const CMD_CRCCHK_EN: u32 = 1 << 19;
const CMD_IXCHK_EN: u32 = 1 << 20;
const CMD_ISDATA: u32 = 1 << 21;
const TM_BLKCNT_EN: u32 = 1 << 1;
const TM_AUTO_CMD12: u32 = 1 << 2;
const TM_DAT_DIR_READ: u32 = 1 << 4;
const TM_DAT_DIR_WRITE: u32 = 0 << 4;
const TM_MULTI_BLOCK: u32 = 1 << 5;

fn makeCmd(idx: u32, flags: u32) u32 {
    return (idx << 24) | flags;
}

const CMD0_GO_IDLE = makeCmd(0, CMD_RSPNS_NONE);
const CMD2_ALL_SEND_CID = makeCmd(2, CMD_RSPNS_136 | CMD_CRCCHK_EN);
const CMD3_SEND_REL_ADDR = makeCmd(3, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const CMD7_SELECT_CARD = makeCmd(7, CMD_RSPNS_48B | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const CMD8_SEND_IF_COND = makeCmd(8, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const CMD9_SEND_CSD = makeCmd(9, CMD_RSPNS_136 | CMD_CRCCHK_EN);
const CMD12_STOP_TRANS = makeCmd(12, CMD_RSPNS_48B | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const CMD13_SEND_STATUS = makeCmd(13, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const CMD16_SET_BLOCKLEN = makeCmd(16, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const CMD17_READ_SINGLE = makeCmd(17, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN | CMD_ISDATA | TM_DAT_DIR_READ | TM_BLKCNT_EN);
const CMD18_READ_MULTI = makeCmd(18, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN | CMD_ISDATA | TM_DAT_DIR_READ | TM_BLKCNT_EN | TM_MULTI_BLOCK | TM_AUTO_CMD12);
const CMD24_WRITE_SINGLE = makeCmd(24, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN | CMD_ISDATA | TM_DAT_DIR_WRITE | TM_BLKCNT_EN);
const CMD25_WRITE_MULTI = makeCmd(25, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN | CMD_ISDATA | TM_DAT_DIR_WRITE | TM_BLKCNT_EN | TM_MULTI_BLOCK | TM_AUTO_CMD12);
const CMD55_APP_CMD = makeCmd(55, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const ACMD6_SET_BUS_WIDTH = makeCmd(6, CMD_RSPNS_48 | CMD_CRCCHK_EN | CMD_IXCHK_EN);
const ACMD41_SD_SEND_OP = makeCmd(41, CMD_RSPNS_48);

pub const CardInfo = struct {
    ready: bool = false,
    is_sdhc: bool = false,
    bus_width: u8 = 1,
    sdhci_ver: u8 = 0,
    rca: u32 = 0,
    ocr: u32 = 0,
    base_clk_hz: u32 = 0,
    sd_clk_hz: u32 = 0,
    total_sectors: u64 = 0,
    reads: u32 = 0,
    writes: u32 = 0,
    cid: [4]u32 = .{ 0, 0, 0, 0 },
    product_name: [5]u8 = .{ '?', '?', '?', '?', '?' },
    last_stage: []const u8 = "uninit",
    last_irpt: u32 = 0,
};

pub var card: CardInfo = .{};
var lock: smp.SpinLock = .{};

fn gpioDelayCycles(count: u32) void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        asm volatile ("nop");
    }
}

/// Route GPIO 48..53 (microSD slot on Pi 1/2/3) to ALT3 = Arasan EMMC with pull-ups on CMD/DAT0..3.
fn configureSdGpio() void {
    // GPIO 48 (bits 24..26) & GPIO 49 (bits 27..29) in GPFSEL4 -> 0b111 (ALT3)
    var sel4 = hw.read32(GPFSEL4);
    sel4 |= (@as(u32, 0b111) << 24) | (@as(u32, 0b111) << 27);
    hw.write32(GPFSEL4, sel4);

    // GPIO 50..53 (bits 0..11) in GPFSEL5 -> 0b111 (ALT3)
    var sel5 = hw.read32(GPFSEL5);
    sel5 |= (@as(u32, 0b111) << 0) | (@as(u32, 0b111) << 3) | (@as(u32, 0b111) << 6) | (@as(u32, 0b111) << 9);
    hw.write32(GPFSEL5, sel5);

    // Disable pull on GPIO 48 (SD_CLK)
    hw.write32(GPPUD, 0);
    gpioDelayCycles(200);
    hw.write32(GPPUDCLK1, 1 << (48 - 32));
    gpioDelayCycles(200);
    hw.write32(GPPUD, 0);
    hw.write32(GPPUDCLK1, 0);

    // Enable pull-up on GPIO 49..53 (CMD + DAT0..3)
    hw.write32(GPPUD, 2);
    gpioDelayCycles(200);
    hw.write32(GPPUDCLK1, (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 21));
    gpioDelayCycles(200);
    hw.write32(GPPUD, 0);
    hw.write32(GPPUDCLK1, 0);
    hw.dsb();
}

fn setClock(target_hz: u32) bool {
    const t0 = hw.nowUs();
    while ((hw.read32(EMMC_STATUS) & (SR_CMD_INHIBIT | SR_DAT_INHIBIT)) != 0) {
        if (hw.nowUs() -% t0 > 200_000) return false;
    }

    // Disable SD clock before changing divider
    var c1 = hw.read32(EMMC_CONTROL1);
    c1 &= ~C1_CLK_EN;
    hw.write32(EMMC_CONTROL1, c1);
    hw.delayUs(2000);

    const base = if (card.base_clk_hz > 0) card.base_clk_hz else 250_000_000;
    var div: u32 = 1;
    if (target_hz > 0 and base > target_hz) {
        // SDHCI v3 divided clock mode: freq = base / (2 * div), div in [1..1023]
        div = (base + (2 * target_hz) - 1) / (2 * target_hz);
        if (div == 0) div = 1;
        if (div > 0x3FF) div = 0x3FF;
    }

    const freq_lo: u32 = (div & 0xFF) << 8;
    const freq_hi: u32 = ((div >> 8) & 0x03) << 6;

    c1 &= ~@as(u32, 0xFFE0); // clear divider + gensel
    c1 |= freq_lo | freq_hi | C1_CLK_INTLEN | (0xE << 16);
    c1 &= ~C1_CLK_GENSEL;
    hw.write32(EMMC_CONTROL1, c1);
    hw.delayUs(2000);

    // Wait for internal clock stable
    const t1 = hw.nowUs();
    while ((hw.read32(EMMC_CONTROL1) & C1_CLK_STABLE) == 0) {
        if (hw.nowUs() -% t1 > 200_000) return false;
    }

    // Enable SD clock
    hw.write32(EMMC_CONTROL1, c1 | C1_CLK_EN);
    hw.delayUs(2000);
    card.sd_clk_hz = base / (2 * div);
    return true;
}

fn waitInterrupt(mask: u32, timeout_us: u64) u32 {
    const t0 = hw.nowUs();
    while (true) {
        const irpt = hw.read32(EMMC_INTERRUPT);
        if ((irpt & (mask | INT_ERR)) != 0) {
            return irpt;
        }
        if (hw.nowUs() -% t0 > timeout_us) {
            return irpt | 0x8000_0000; // synthetic timeout marker
        }
    }
}

fn resetCmdDat() void {
    const c1 = hw.read32(EMMC_CONTROL1);
    hw.write32(EMMC_CONTROL1, c1 | C1_SRST_CMD | C1_SRST_DATA);
    const t0 = hw.nowUs();
    while ((hw.read32(EMMC_CONTROL1) & (C1_SRST_CMD | C1_SRST_DATA)) != 0) {
        if (hw.nowUs() -% t0 > 50_000) break;
    }
    hw.write32(EMMC_INTERRUPT, 0xFFFF_FFFF);
}

fn issueCmd(cmdtm: u32, arg: u32) bool {
    const t0 = hw.nowUs();
    while ((hw.read32(EMMC_STATUS) & SR_CMD_INHIBIT) != 0) {
        if (hw.nowUs() -% t0 > 200_000) {
            card.last_irpt = 0xDEAD_0001;
            return false;
        }
    }
    if ((cmdtm & CMD_ISDATA) != 0 or ((cmdtm & (3 << 16)) == CMD_RSPNS_48B)) {
        const t1 = hw.nowUs();
        while ((hw.read32(EMMC_STATUS) & SR_DAT_INHIBIT) != 0) {
            if (hw.nowUs() -% t1 > 500_000) {
                card.last_irpt = 0xDEAD_0002;
                return false;
            }
        }
    }

    hw.write32(EMMC_INTERRUPT, 0xFFFF_FFFF);
    hw.write32(EMMC_ARG1, arg);
    hw.write32(EMMC_CMDTM, cmdtm);
    hw.dsb();

    const irpt = waitInterrupt(INT_CMD_DONE, 300_000);
    card.last_irpt = irpt;
    if ((irpt & INT_ERROR_MASK) != 0 or (irpt & INT_CMD_DONE) == 0) {
        resetCmdDat();
        return false;
    }
    hw.write32(EMMC_INTERRUPT, INT_CMD_DONE);

    // For R1b commands (e.g. CMD7), wait briefly for DATA_DONE / busy release
    if ((cmdtm & (3 << 16)) == CMD_RSPNS_48B) {
        const irpt_b = waitInterrupt(INT_DATA_DONE, 300_000);
        hw.write32(EMMC_INTERRUPT, irpt_b & (INT_DATA_DONE | INT_ERROR_MASK));
    }
    return true;
}

fn issueAppCmd(acmdtm: u32, arg: u32) bool {
    if (!issueCmd(CMD55_APP_CMD, card.rca << 16)) return false;
    return issueCmd(acmdtm, arg);
}

/// Initialize the BCM2835/2836 Arasan EMMC controller and SD card.
pub fn init() bool {
    lock.lock();
    defer lock.unlock();

    card = .{};
    card.last_stage = "gpio";
    configureSdGpio();

    // Query EMMC base clock from VideoCore mailbox (clk_id 1 = EMMC, fallback 250 MHz)
    var base_clk = mailbox.getClockRate(1);
    if (base_clk < 1_000_000) base_clk = 250_000_000;
    card.base_clk_hz = base_clk;

    const ver_reg = hw.read32(EMMC_SLOTISR_VER);
    card.sdhci_ver = @truncate((ver_reg >> 16) & 0xFF);

    // 1. Reset host controller
    card.last_stage = "reset_hc";
    hw.write32(EMMC_CONTROL0, 0);
    hw.write32(EMMC_CONTROL2, 0);
    hw.write32(EMMC_CONTROL1, C1_SRST_HC);
    const t_rst = hw.nowUs();
    while ((hw.read32(EMMC_CONTROL1) & C1_SRST_HC) != 0) {
        if (hw.nowUs() -% t_rst > 300_000) return false;
    }

    // 2. Enable internal clock & configure 400 kHz identification clock
    card.last_stage = "clk_400k";
    hw.write32(EMMC_CONTROL1, C1_CLK_INTLEN | (0xE << 16));
    hw.delayMs(2);
    if (!setClock(400_000)) return false;

    // Polled interrupt mode: mask=all so flags latch in INTERRUPT, en=0 so no CPU IRQ fires
    hw.write32(EMMC_IRPT_EN, 0);
    hw.write32(EMMC_IRPT_MASK, 0xFFFF_FFFF);
    hw.write32(EMMC_INTERRUPT, 0xFFFF_FFFF);
    hw.delayMs(5);

    // 3. CMD0: Reset card to idle
    card.last_stage = "cmd0";
    if (!issueCmd(CMD0_GO_IDLE, 0)) return false;
    hw.delayMs(2);

    // 4. CMD8: Check SD v2.0 voltage range (echo pattern 0x1AA)
    card.last_stage = "cmd8";
    var sd_v2 = false;
    if (issueCmd(CMD8_SEND_IF_COND, 0x0000_01AA)) {
        const r7 = hw.read32(EMMC_RESP0);
        if ((r7 & 0xFFF) == 0x1AA) sd_v2 = true;
    } else {
        // Old SD v1 card may ignore CMD8 — clear error and continue
        resetCmdDat();
    }

    // 5. ACMD41: Wait for card power-up + check SDHC/SDXC capacity bit (bit 30)
    card.last_stage = "acmd41";
    const hcs_flag: u32 = if (sd_v2) (1 << 30) else 0;
    const acmd41_arg: u32 = hcs_flag | 0x00FF_8000; // 2.7V..3.6V + HCS
    var ready = false;
    var tries: u32 = 0;
    while (tries < 150) : (tries += 1) {
        if (!issueAppCmd(ACMD41_SD_SEND_OP, acmd41_arg)) {
            hw.delayMs(10);
            continue;
        }
        const ocr = hw.read32(EMMC_RESP0);
        if ((ocr & (1 << 31)) != 0) {
            card.ocr = ocr;
            card.is_sdhc = (ocr & (1 << 30)) != 0;
            ready = true;
            break;
        }
        hw.delayMs(10);
    }
    if (!ready) return false;

    // 6. CMD2: Read 128-bit Card Identification (CID)
    card.last_stage = "cmd2";
    if (!issueCmd(CMD2_ALL_SEND_CID, 0)) return false;
    card.cid = .{
        hw.read32(EMMC_RESP0),
        hw.read32(EMMC_RESP1),
        hw.read32(EMMC_RESP2),
        hw.read32(EMMC_RESP3),
    };
    // Extract 5-char ASCII product name from shifted R2 CID (bits 103..64 raw => 95..56 in RESP)
    const pnm: [5]u8 = .{
        @truncate((card.cid[2] >> 24) & 0xFF),
        @truncate((card.cid[2] >> 16) & 0xFF),
        @truncate((card.cid[2] >> 8) & 0xFF),
        @truncate(card.cid[2] & 0xFF),
        @truncate((card.cid[1] >> 24) & 0xFF),
    };
    for (pnm, 0..) |ch, idx| {
        card.product_name[idx] = if (ch >= 0x20 and ch < 0x7F) ch else '?';
    }

    // 7. CMD3: Publish Relative Card Address (RCA)
    card.last_stage = "cmd3";
    if (!issueCmd(CMD3_SEND_REL_ADDR, 0)) return false;
    card.rca = hw.read32(EMMC_RESP0) >> 16;

    // 8. CMD9: Read Card-Specific Data (CSD) to compute total 512-byte sector capacity
    card.last_stage = "cmd9";
    if (issueCmd(CMD9_SEND_CSD, card.rca << 16)) {
        const r1 = hw.read32(EMMC_RESP1);
        const r2 = hw.read32(EMMC_RESP2);
        const r3 = hw.read32(EMMC_RESP3);
        // SDHCI R2 shifts raw CSD right by 8 bits:
        // CSD_STRUCTURE is raw [127:126] -> RESP3 [23:22]
        const csd_struct = (r3 >> 22) & 0x3;
        if (csd_struct == 1) {
            // CSD v2.0 (SDHC/SDXC): C_SIZE = raw [69:48] -> shifted [61:40] = RESP1[29:8] | RESP2[..]?
            // Specifically: RESP0 = raw[39:8], RESP1 = raw[71:40], RESP2 = raw[103:72], RESP3 = raw[127:104]
            const c_size: u64 = (r1 >> 8) & 0x3F_FFFF;
            card.total_sectors = (c_size + 1) * 1024;
        } else {
            // CSD v1.0 (SDSC)
            const read_bl_len: u6 = @truncate((r2 >> 8) & 0xF);
            const c_size: u64 = ((@as(u64, r2 & 0x3) << 10) | (@as(u64, r1 >> 22) & 0x3FF));
            const c_size_mult: u6 = @truncate((r1 >> 7) & 0x7);
            const block_nr = (c_size + 1) << (c_size_mult + 2);
            const bytes = block_nr << read_bl_len;
            card.total_sectors = bytes / 512;
        }
    }

    // 9. CMD7: Select card into Transfer state
    card.last_stage = "cmd7";
    if (!issueCmd(CMD7_SELECT_CARD, card.rca << 16)) return false;

    // 10. CMD16: Ensure 512-byte block length (mandatory for SDSC, harmless on SDHC)
    card.last_stage = "cmd16";
    if (!card.is_sdhc) {
        if (!issueCmd(CMD16_SET_BLOCKLEN, 512)) return false;
    }

    // 11. Upgrade to 4-bit wide SD bus (ACMD6 arg=2 -> 4x throughput!) with automatic 1-bit fallback
    card.last_stage = "bus_4bit";
    card.bus_width = 1;
    if (issueAppCmd(ACMD6_SET_BUS_WIDTH, 2)) {
        const c0 = hw.read32(EMMC_CONTROL0);
        hw.write32(EMMC_CONTROL0, c0 | C0_HCTL_DWIDTH);
        hw.dsb();
        card.bus_width = 4;
    }

    // 12. Bump SD clock to 25 MHz (standard full SD 25MHz x 4-bit = 12.5 MB/s bus!)
    card.last_stage = "clk_fast";
    if (!setClock(25_000_000)) {
        _ = setClock(12_500_000);
    }

    card.ready = true;
    card.last_stage = "ok";
    log_mod.logFmt("EMMC: {s} ({s}) '{s}' {d} MB ({d} sectors) {d}-bit @ {d}MHz", .{
        if (card.is_sdhc) "SDHC/XC" else "SDSC",
        card.last_stage,
        &card.product_name,
        (card.total_sectors * 512) / (1024 * 1024),
        card.total_sectors,
        card.bus_width,
        card.sd_clk_hz / 1_000_000,
    });
    return true;
}

fn readBlockUnlocked(lba: u32, buf: *[512]u8) bool {
    if (!card.ready) return false;
    const addr: u32 = if (card.is_sdhc) lba else lba * 512;

    hw.write32(EMMC_BLKSIZECNT, (1 << 16) | 512);
    if (!issueCmd(CMD17_READ_SINGLE, addr)) return false;

    const irpt = waitInterrupt(INT_READ_RDY, 500_000);
    card.last_irpt = irpt;
    if ((irpt & INT_ERROR_MASK) != 0 or (irpt & INT_READ_RDY) == 0) {
        resetCmdDat();
        return false;
    }
    hw.write32(EMMC_INTERRUPT, INT_READ_RDY);

    var i: usize = 0;
    while (i < 128) : (i += 1) {
        const w = hw.read32(EMMC_DATA);
        std.mem.writeInt(u32, buf[i * 4 ..][0..4], w, .little);
    }

    const irpt2 = waitInterrupt(INT_DATA_DONE, 500_000);
    card.last_irpt = irpt2;
    hw.write32(EMMC_INTERRUPT, INT_DATA_DONE | INT_ERROR_MASK);
    if ((irpt2 & INT_ERROR_MASK) != 0) {
        resetCmdDat();
        return false;
    }

    card.reads +%= 1;
    return true;
}

fn writeBlockUnlocked(lba: u32, buf: *const [512]u8) bool {
    if (!card.ready) return false;
    const addr: u32 = if (card.is_sdhc) lba else lba * 512;

    hw.write32(EMMC_BLKSIZECNT, (1 << 16) | 512);
    if (!issueCmd(CMD24_WRITE_SINGLE, addr)) return false;

    const irpt = waitInterrupt(INT_WRITE_RDY, 500_000);
    card.last_irpt = irpt;
    if ((irpt & INT_ERROR_MASK) != 0 or (irpt & INT_WRITE_RDY) == 0) {
        resetCmdDat();
        return false;
    }
    hw.write32(EMMC_INTERRUPT, INT_WRITE_RDY);

    var i: usize = 0;
    while (i < 128) : (i += 1) {
        const w = std.mem.readInt(u32, buf[i * 4 ..][0..4], .little);
        hw.write32(EMMC_DATA, w);
    }
    hw.dsb();

    const irpt2 = waitInterrupt(INT_DATA_DONE, 1_000_000);
    card.last_irpt = irpt2;
    hw.write32(EMMC_INTERRUPT, INT_DATA_DONE | INT_ERROR_MASK);
    if ((irpt2 & INT_ERROR_MASK) != 0 or (irpt2 & INT_DATA_DONE) == 0) {
        resetCmdDat();
        return false;
    }

    // Wait for card internal flash programming to finish (CMD13 READY_FOR_DATA bit 8)
    var tries: u32 = 0;
    while (tries < 500) : (tries += 1) {
        if (issueCmd(CMD13_SEND_STATUS, card.rca << 16)) {
            const st = hw.read32(EMMC_RESP0);
            if ((st & (1 << 8)) != 0 and ((st >> 9) & 0xF) == 4) break; // tran + ready
        }
        hw.delayUs(500);
    }

    card.writes +%= 1;
    return true;
}

pub fn readBlock(lba: u32, buf: *[512]u8) bool {
    lock.lock();
    defer lock.unlock();
    var attempt: u32 = 0;
    while (attempt < 3) : (attempt += 1) {
        if (readBlockUnlocked(lba, buf)) return true;
        hw.delayMs(5);
    }
    return false;
}

pub fn writeBlock(lba: u32, buf: *const [512]u8) bool {
    lock.lock();
    defer lock.unlock();
    var attempt: u32 = 0;
    while (attempt < 2) : (attempt += 1) {
        if (writeBlockUnlocked(lba, buf)) return true;
        hw.delayMs(5);
    }
    return false;
}

fn waitCardReady() void {
    var tries: u32 = 0;
    while (tries < 600) : (tries += 1) {
        if (issueCmd(CMD13_SEND_STATUS, card.rca << 16)) {
            const st = hw.read32(EMMC_RESP0);
            if ((st & (1 << 8)) != 0 and ((st >> 9) & 0xF) == 4) break; // tran + ready
        }
        hw.delayUs(400);
    }
}

/// High-speed Multi-Block Read (`CMD18` + hardware `AUTO_CMD12`, up to 32 sectors = 16 KB per burst!).
fn readMultiUnlocked(start_lba: u32, dst: []u8) bool {
    if (!card.ready) return false;
    const count: u32 = @intCast(dst.len / 512);
    if (count == 0) return true;
    if (count == 1) return readBlockUnlocked(start_lba, dst[0..512]);
    const addr: u32 = if (card.is_sdhc) start_lba else start_lba * 512;

    hw.write32(EMMC_BLKSIZECNT, (count << 16) | 512);
    if (!issueCmd(CMD18_READ_MULTI, addr)) return false;

    var blk: u32 = 0;
    while (blk < count) : (blk += 1) {
        const irpt = waitInterrupt(INT_READ_RDY, 500_000);
        card.last_irpt = irpt;
        if ((irpt & INT_ERROR_MASK) != 0 or (irpt & INT_READ_RDY) == 0) {
            _ = issueCmd(CMD12_STOP_TRANS, 0);
            resetCmdDat();
            return false;
        }
        hw.write32(EMMC_INTERRUPT, INT_READ_RDY);
        const boff: usize = @as(usize, blk) * 512;
        var i: usize = 0;
        while (i < 128) : (i += 1) {
            const w = hw.read32(EMMC_DATA);
            std.mem.writeInt(u32, dst[boff + i * 4 ..][0..4], w, .little);
        }
    }

    const irpt2 = waitInterrupt(INT_DATA_DONE, 500_000);
    card.last_irpt = irpt2;
    hw.write32(EMMC_INTERRUPT, INT_DATA_DONE | INT_ERROR_MASK);
    if ((irpt2 & INT_ERROR_MASK) != 0) {
        _ = issueCmd(CMD12_STOP_TRANS, 0);
        resetCmdDat();
        return false;
    }

    card.reads +%= count;
    return true;
}

/// High-speed Multi-Block Write (`CMD25` + hardware `AUTO_CMD12`, up to 32 sectors = 16 KB per burst!).
fn writeMultiUnlocked(start_lba: u32, src: []const u8) bool {
    if (!card.ready) return false;
    const count: u32 = @intCast(src.len / 512);
    if (count == 0) return true;
    if (count == 1) return writeBlockUnlocked(start_lba, src[0..512]);
    const addr: u32 = if (card.is_sdhc) start_lba else start_lba * 512;

    hw.write32(EMMC_BLKSIZECNT, (count << 16) | 512);
    if (!issueCmd(CMD25_WRITE_MULTI, addr)) return false;

    var blk: u32 = 0;
    while (blk < count) : (blk += 1) {
        const irpt = waitInterrupt(INT_WRITE_RDY, 500_000);
        card.last_irpt = irpt;
        if ((irpt & INT_ERROR_MASK) != 0 or (irpt & INT_WRITE_RDY) == 0) {
            _ = issueCmd(CMD12_STOP_TRANS, 0);
            resetCmdDat();
            return false;
        }
        hw.write32(EMMC_INTERRUPT, INT_WRITE_RDY);
        const boff: usize = @as(usize, blk) * 512;
        var i: usize = 0;
        while (i < 128) : (i += 1) {
            const w = std.mem.readInt(u32, src[boff + i * 4 ..][0..4], .little);
            hw.write32(EMMC_DATA, w);
        }
        hw.dsb();
    }

    const irpt2 = waitInterrupt(INT_DATA_DONE, 1_500_000);
    card.last_irpt = irpt2;
    hw.write32(EMMC_INTERRUPT, INT_DATA_DONE | INT_ERROR_MASK);
    if ((irpt2 & INT_ERROR_MASK) != 0 or (irpt2 & INT_DATA_DONE) == 0) {
        _ = issueCmd(CMD12_STOP_TRANS, 0);
        resetCmdDat();
        return false;
    }

    waitCardReady();
    card.writes +%= count;
    return true;
}

pub fn readBlocks(start_lba: u32, dst: []u8) bool {
    if ((dst.len % 512) != 0) return false;
    const total = dst.len / 512;
    var done: usize = 0;
    while (done < total) {
        const chunk: usize = @min(@as(usize, 32), total - done);
        const slice = dst[done * 512 .. (done + chunk) * 512];
        const lba = start_lba + @as(u32, @intCast(done));

        lock.lock();
        const ok = readMultiUnlocked(lba, slice);
        lock.unlock();
        if (ok) {
            done += chunk;
            continue;
        }
        // Safe automatic single-block fallback
        var k: usize = 0;
        while (k < chunk) : (k += 1) {
            if (!readBlock(lba + @as(u32, @intCast(k)), slice[k * 512 ..][0..512])) return false;
        }
        done += chunk;
    }
    return true;
}

pub fn writeBlocks(start_lba: u32, src: []const u8) bool {
    if ((src.len % 512) != 0) return false;
    const total = src.len / 512;
    var done: usize = 0;
    while (done < total) {
        const chunk: usize = @min(@as(usize, 32), total - done);
        const slice = src[done * 512 .. (done + chunk) * 512];
        const lba = start_lba + @as(u32, @intCast(done));

        lock.lock();
        const ok = writeMultiUnlocked(lba, slice);
        lock.unlock();
        if (ok) {
            done += chunk;
            continue;
        }
        // Safe automatic single-block fallback
        var k: usize = 0;
        while (k < chunk) : (k += 1) {
            if (!writeBlock(lba + @as(u32, @intCast(k)), slice[k * 512 ..][0..512])) return false;
        }
        done += chunk;
    }
    return true;
}
