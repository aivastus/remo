//! Bare-metal BCM2835/2836/2837 DWC2 USB 2.0 Host + LAN9514 Hub + SMSC9514 Ethernet driver.
//! Uses Host Channel 0 for synchronous Control & Bulk-OUT (TX), and Host Channel 1
//! permanently armed for non-blocking Bulk-IN (RX) so 50 Hz rendering never stalls!

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");

// --- DWC2 USB OTG Host Controller registers (PERIPH_BASE + 0x980000) ---
const USB = hw.USB_BASE;
const GOTGCTL: u32 = USB + 0x000;
const GAHBCFG: u32 = USB + 0x008;
const GUSBCFG: u32 = USB + 0x00C;
const GRSTCTL: u32 = USB + 0x010;
const GRXFSIZ: u32 = USB + 0x024;
const GNPTXFSIZ: u32 = USB + 0x028;
const GSNPSID: u32 = USB + 0x040;
const GHWCFG2: u32 = USB + 0x048;
const HPTXFSIZ: u32 = USB + 0x100;
const HCFG: u32 = USB + 0x400;
const HPRT0: u32 = USB + 0x440;
const PCGCCTL: u32 = USB + 0xE00;

inline fn hcReg(ch: u32, off: u32) u32 {
    return USB + 0x500 + ch * 0x20 + off;
}
const HC_CHAR: u32 = 0x00;
const HC_SPLT: u32 = 0x04;
const HC_INT: u32 = 0x08;
const HC_INTMSK: u32 = 0x0C;
const HC_TSIZ: u32 = 0x10;
const HC_DMA: u32 = 0x14;

// DWC2 bitmasks
const GRSTCTL_AHBIDLE: u32 = 1 << 31;
const GRSTCTL_TXFFLSH: u32 = 1 << 5;
const GRSTCTL_RXFFLSH: u32 = 1 << 4;
const GRSTCTL_CSFTRST: u32 = 1 << 0;

const HPRT0_PWR: u32 = 1 << 12;
const HPRT0_RST: u32 = 1 << 8;
const HPRT0_ENA: u32 = 1 << 2;
const HPRT0_CONNDET: u32 = 1 << 1;
const HPRT0_CONNSTS: u32 = 1 << 0;
const HPRT0_W1C_MASK: u32 = (1 << 5) | (1 << 3) | HPRT0_ENA | HPRT0_CONNDET;

const HCCHAR_CHENA: u32 = 1 << 31;
const HCCHAR_CHDIS: u32 = 1 << 30;
const HCCHAR_EPDIR_IN: u32 = 1 << 15;

const HCINT_XFERCOMPL: u32 = 1 << 0;
const HCINT_CHHLTD: u32 = 1 << 1;
const HCINT_STALL: u32 = 1 << 3;
const HCINT_NAK: u32 = 1 << 4;
const HCINT_ACK: u32 = 1 << 5;
const HCINT_NYET: u32 = 1 << 6;
const HCINT_XACTERR: u32 = 1 << 7;
const HCINT_BBLERR: u32 = 1 << 8;
const HCINT_FRMOVRUN: u32 = 1 << 9;
const HCINT_DATATGLERR: u32 = 1 << 10;

const PID_DATA0: u32 = 0;
const PID_DATA1: u32 = 2;
const PID_SETUP: u32 = 3;

const EPTYPE_CONTROL: u32 = 0;
const EPTYPE_BULK: u32 = 2;

// --- SMSC9514 Ethernet CSR registers ---
const SMSC_ID_REV: u16 = 0x00;
const SMSC_INT_STS: u16 = 0x08;
const SMSC_TX_CFG: u16 = 0x10;
const SMSC_HW_CFG: u16 = 0x14;
const SMSC_PM_CTRL: u16 = 0x20;
const SMSC_LED_GPIO_CFG: u16 = 0x24;
const SMSC_AFC_CFG: u16 = 0x2C;
const SMSC_BURST_CAP: u16 = 0x38;
const SMSC_INT_EP_CTL: u16 = 0x68;
const SMSC_BULK_IN_DLY: u16 = 0x6C;
const SMSC_MAC_CR: u16 = 0x100;
const SMSC_ADDRH: u16 = 0x104;
const SMSC_ADDRL: u16 = 0x108;
const SMSC_MII_ADDR: u16 = 0x114;
const SMSC_MII_DATA: u16 = 0x118;
const SMSC_FLOW: u16 = 0x11C;
const SMSC_VLAN1: u16 = 0x120;
const SMSC_COE_CR: u16 = 0x130;

// Uncached DMA transfer buffers inside .dma_uncached (32-byte aligned, coherent!)
var usb_setup_buf: [64]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_ctrl_buf: [256]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_tx_buf: [2048]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_rx_buf: [2048]u8 align(32) linksection(".dma_uncached") = undefined;

const RX_URB_LEN: u32 = 2048; // 4 x 512-byte High-Speed packets (holds 1 full 1518B frame + 4B hdr)

pub const EthStage = enum {
    not_started,
    power_fail,
    no_dwc2,
    no_root_dev,
    hub_enum_fail,
    eth_port_fail,
    eth_enum_fail,
    smsc_init_fail,
    no_link,
    ready,
};

pub const UsbEth = struct {
    stage: EthStage = .not_started,
    dwc2_id: u32 = 0,
    hprt0: u32 = 0,
    hub_vid_pid: u32 = 0,
    eth_vid_pid: u32 = 0,
    smsc_id_rev: u32 = 0,
    phy_bmsr: u16 = 0,
    mac: [6]u8 = .{ 0xB8, 0x27, 0xEB, 0x52, 0x45, 0x4D },
    ep_in: u8 = 1,
    ep_out: u8 = 2,
    tx_pid: u32 = PID_DATA0,
    rx_pid: u32 = PID_DATA0,
    rx_armed: bool = false,
    rx_packets: u32 = 0,
    tx_packets: u32 = 0,
    rx_errors: u32 = 0,
    last_hcint: u32 = 0,

    pub fn shutdown(_: *UsbEth) void {
        // Halt active channels and soft-reset DWC2 before hot-reload
        hw.write32(hcReg(0, HC_CHAR), HCCHAR_CHENA | HCCHAR_CHDIS);
        hw.write32(hcReg(1, HC_CHAR), HCCHAR_CHENA | HCCHAR_CHDIS);
        hw.delayMs(2);
        hw.write32(GRSTCTL, GRSTCTL_CSFTRST);
        hw.delayMs(5);
    }

    fn coreReset() bool {
        var t: u32 = 0;
        while ((hw.read32(GRSTCTL) & GRSTCTL_AHBIDLE) == 0 and t < 100_000) : (t += 1) {}
        hw.write32(GRSTCTL, GRSTCTL_CSFTRST);
        t = 0;
        while ((hw.read32(GRSTCTL) & GRSTCTL_CSFTRST) != 0 and t < 100_000) : (t += 1) {}
        hw.delayMs(20);
        return t < 100_000;
    }

    fn flushFifos() void {
        // Flush all TX FIFOs
        hw.write32(GRSTCTL, (0x10 << 6) | GRSTCTL_TXFFLSH);
        var t: u32 = 0;
        while ((hw.read32(GRSTCTL) & GRSTCTL_TXFFLSH) != 0 and t < 100_000) : (t += 1) {}
        // Flush RX FIFO
        hw.write32(GRSTCTL, GRSTCTL_RXFFLSH);
        t = 0;
        while ((hw.read32(GRSTCTL) & GRSTCTL_RXFFLSH) != 0 and t < 100_000) : (t += 1) {}
        hw.delayUs(100);
    }

    fn initDwc2Host(self: *UsbEth) bool {
        self.dwc2_id = hw.read32(GSNPSID);
        // Valid Synopsys DWC2 core ID starts with 0x4F54xxxx ("OT..")
        if ((self.dwc2_id & 0xFFFF_0000) != 0x4F54_0000) {
            self.stage = .no_dwc2;
            return false;
        }

        // Disable external ULPI VBUS & TS D-line pulse, then soft reset
        var usbcfg = hw.read32(GUSBCFG);
        usbcfg &= ~@as(u32, (1 << 20) | (1 << 22));
        hw.write32(GUSBCFG, usbcfg);
        if (!coreReset()) return false;

        // BCM2835 uses UTMI+ 8-bit High-Speed PHY (ULPI_UTMI_SEL=0, PHYIF16=0)
        usbcfg = hw.read32(GUSBCFG);
        usbcfg &= ~@as(u32, (1 << 4) | (1 << 3) | (1 << 6) | (1 << 17) | (1 << 19));
        usbcfg |= (1 << 29); // Force Host Mode
        hw.write32(GUSBCFG, usbcfg);
        if (!coreReset()) return false;

        // Wait for host mode to settle
        hw.delayMs(50);

        // Internal DMA mode with INCR4 bursts (global IRQ off - pure polling)
        hw.write32(GAHBCFG, (1 << 5) | (3 << 1));

        // Restart PHY clock
        hw.write32(PCGCCTL, 0);

        // Configure dynamic FIFOs (RX=1024, NPTX=1024, PTX=1024 words)
        const ghwcfg2 = hw.read32(GHWCFG2);
        if ((ghwcfg2 & (1 << 19)) != 0) {
            hw.write32(GRXFSIZ, 1024);
            hw.write32(GNPTXFSIZ, (1024 << 16) | 1024);
            hw.write32(HPTXFSIZ, (1024 << 16) | 2048);
        }

        // Clear Host Set HNP Enable
        hw.write32(GOTGCTL, hw.read32(GOTGCTL) & ~@as(u32, 1 << 10));
        flushFifos();

        // Halt all host channels cleanly
        var ch: u32 = 0;
        while (ch < 8) : (ch += 1) {
            var hcchar = hw.read32(hcReg(ch, HC_CHAR));
            hcchar &= ~@as(u32, HCCHAR_CHENA | HCCHAR_EPDIR_IN);
            hcchar |= HCCHAR_CHDIS;
            hw.write32(hcReg(ch, HC_CHAR), hcchar);
            hw.write32(hcReg(ch, HC_INT), 0x3FFF);
            hw.write32(hcReg(ch, HC_INTMSK), 0);
        }

        // Power on root port (carefully preserving W1C bits!)
        var hprt = hw.read32(HPRT0) & ~HPRT0_W1C_MASK;
        if ((hprt & HPRT0_PWR) == 0) {
            hw.write32(HPRT0, hprt | HPRT0_PWR);
            hw.delayMs(100);
        }

        // Wait up to 350ms for LAN9514 root hub connection
        var ms: u32 = 0;
        while (ms < 350) : (ms += 1) {
            if ((hw.read32(HPRT0) & HPRT0_CONNSTS) != 0) break;
            hw.delayMs(1);
        }
        self.hprt0 = hw.read32(HPRT0);
        if ((self.hprt0 & HPRT0_CONNSTS) == 0) {
            self.stage = .no_root_dev;
            return false;
        }

        // Reset root port for 60ms so LAN9514 enumerates at High-Speed (480 Mbps)
        hprt = hw.read32(HPRT0) & ~HPRT0_W1C_MASK;
        hw.write32(HPRT0, hprt | HPRT0_RST);
        hw.delayMs(60);
        hprt = hw.read32(HPRT0) & ~HPRT0_W1C_MASK;
        hw.write32(HPRT0, hprt & ~HPRT0_RST);
        hw.delayMs(50);

        self.hprt0 = hw.read32(HPRT0);
        if ((self.hprt0 & HPRT0_ENA) == 0) {
            self.stage = .no_root_dev;
            return false;
        }
        return true;
    }

    const XferResult = enum { ok, nak, stall, err, timeout };

    /// Run one synchronous USB transaction chunk on Host Channel 0 (retries NAKs).
    fn ch0Transfer(
        self: *UsbEth,
        dev_addr: u8,
        ep: u8,
        ep_type: u32,
        is_in: bool,
        mps: u16,
        pid_in_out: *u32,
        dma_ptr: usize,
        len: u32,
        timeout_ms: u32,
    ) struct { res: XferResult, actual: u32 } {
        const start_us = hw.nowUs();
        const limit_us: u64 = @as(u64, timeout_ms) * 1000;

        while (true) {
            const pkts: u32 = if (len == 0) 1 else (len + mps - 1) / mps;
            const hcchar: u32 =
                (@as(u32, dev_addr) << 22) |
                (1 << 20) | // MULTICNT = 1
                (ep_type << 18) |
                (if (is_in) HCCHAR_EPDIR_IN else 0) |
                (@as(u32, ep) << 11) |
                @as(u32, mps);

            hw.write32(hcReg(0, HC_SPLT), 0);
            hw.write32(hcReg(0, HC_INT), 0x3FFF);
            hw.write32(hcReg(0, HC_INTMSK), 0x3FFF);
            hw.write32(hcReg(0, HC_TSIZ), (pid_in_out.* << 29) | (pkts << 19) | len);
            hw.write32(hcReg(0, HC_DMA), hw.toBusUncached(dma_ptr));
            hw.dsb();
            hw.write32(hcReg(0, HC_CHAR), hcchar | HCCHAR_CHENA);

            // Poll until channel halts
            var hcint: u32 = 0;
            while (true) {
                hcint = hw.read32(hcReg(0, HC_INT));
                if ((hcint & HCINT_CHHLTD) != 0) break;
                if (hw.nowUs() -% start_us > limit_us) {
                    hw.write32(hcReg(0, HC_CHAR), hcchar | HCCHAR_CHENA | HCCHAR_CHDIS);
                    hw.delayUs(50);
                    return .{ .res = .timeout, .actual = 0 };
                }
            }

            const hctsiz = hw.read32(hcReg(0, HC_TSIZ));
            pid_in_out.* = (hctsiz >> 29) & 3;
            const rem = hctsiz & 0x7FFFF;
            self.last_hcint = hcint;

            if ((hcint & HCINT_XFERCOMPL) != 0) {
                hw.dsb();
                const actual = if (is_in and len >= rem) (len - rem) else len;
                return .{ .res = .ok, .actual = actual };
            }
            if ((hcint & HCINT_STALL) != 0) {
                return .{ .res = .stall, .actual = 0 };
            }
            if ((hcint & (HCINT_NAK | HCINT_NYET | HCINT_FRMOVRUN)) != 0) {
                if (hw.nowUs() -% start_us > limit_us) {
                    return .{ .res = .timeout, .actual = 0 };
                }
                hw.delayUs(20);
                continue;
            }
            return .{ .res = .err, .actual = 0 };
        }
    }

    /// Standard 3-stage USB Control transfer (SETUP -> optional DATA -> STATUS).
    fn controlTransfer(
        self: *UsbEth,
        dev_addr: u8,
        mps: u16,
        bm_req_type: u8,
        b_request: u8,
        w_value: u16,
        w_index: u16,
        data: ?[]u8,
    ) bool {
        const is_in = (bm_req_type & 0x80) != 0;
        const w_len: u16 = if (data) |d| @intCast(d.len) else 0;

        usb_setup_buf[0] = bm_req_type;
        usb_setup_buf[1] = b_request;
        usb_setup_buf[2] = @truncate(w_value & 0xFF);
        usb_setup_buf[3] = @truncate(w_value >> 8);
        usb_setup_buf[4] = @truncate(w_index & 0xFF);
        usb_setup_buf[5] = @truncate(w_index >> 8);
        usb_setup_buf[6] = @truncate(w_len & 0xFF);
        usb_setup_buf[7] = @truncate(w_len >> 8);
        hw.dsb();

        // 1. SETUP stage
        var pid: u32 = PID_SETUP;
        const s_res = self.ch0Transfer(dev_addr, 0, EPTYPE_CONTROL, false, mps, &pid, @intFromPtr(&usb_setup_buf), 8, 500);
        if (s_res.res != .ok) return false;

        // 2. Optional DATA stage
        if (data) |buf| {
            if (buf.len > 0) {
                if (!is_in) {
                    @memcpy(usb_ctrl_buf[0..buf.len], buf);
                    hw.dsb();
                }
                pid = PID_DATA1;
                const d_res = self.ch0Transfer(dev_addr, 0, EPTYPE_CONTROL, is_in, mps, &pid, @intFromPtr(&usb_ctrl_buf), @intCast(buf.len), 500);
                if (d_res.res != .ok) return false;
                if (is_in) {
                    @memcpy(buf[0..buf.len], usb_ctrl_buf[0..buf.len]);
                }
            }
        }

        // 3. STATUS stage (opposite direction of DATA, or IN if no DATA)
        const status_in = if (w_len == 0) true else !is_in;
        pid = PID_DATA1;
        const st_res = self.ch0Transfer(dev_addr, 0, EPTYPE_CONTROL, status_in, mps, &pid, @intFromPtr(&usb_ctrl_buf), 0, 500);
        return st_res.res == .ok;
    }

    // --- SMSC9514 Register & MII helpers ---
    fn smscWriteReg(self: *UsbEth, reg: u16, val: u32) bool {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, val, .little);
        return self.controlTransfer(2, 64, 0x40, 0xA0, 0, reg, &bytes);
    }

    fn smscReadReg(self: *UsbEth, reg: u16) ?u32 {
        var bytes: [4]u8 = .{ 0, 0, 0, 0 };
        if (!self.controlTransfer(2, 64, 0xC0, 0xA1, 0, reg, &bytes)) return null;
        return std.mem.readInt(u32, &bytes, .little);
    }

    fn smscMiiRead(self: *UsbEth, phy_id: u8, idx: u8) u16 {
        var t: u32 = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_MII_ADDR) orelse return 0) & 1) == 0) break;
            hw.delayUs(100);
        }
        const addr: u32 = (@as(u32, phy_id) << 11) | (@as(u32, idx) << 6) | 1; // READ + BUSY
        _ = self.smscWriteReg(SMSC_MII_ADDR, addr);
        t = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_MII_ADDR) orelse return 0) & 1) == 0) break;
            hw.delayUs(100);
        }
        return @truncate(self.smscReadReg(SMSC_MII_DATA) orelse 0);
    }

    fn smscMiiWrite(self: *UsbEth, phy_id: u8, idx: u8, val: u16) void {
        var t: u32 = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_MII_ADDR) orelse return) & 1) == 0) break;
            hw.delayUs(100);
        }
        _ = self.smscWriteReg(SMSC_MII_DATA, val);
        const addr: u32 = (@as(u32, phy_id) << 11) | (@as(u32, idx) << 6) | 2 | 1; // WRITE + BUSY
        _ = self.smscWriteReg(SMSC_MII_ADDR, addr);
        t = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_MII_ADDR) orelse return) & 1) == 0) break;
            hw.delayUs(100);
        }
    }

    fn enumerateAndInitSmsc(self: *UsbEth) bool {
        // 1. Read Root Hub (LAN9514 Hub) Device Descriptor at addr 0
        var dev_desc: [18]u8 = undefined;
        if (!self.controlTransfer(0, 64, 0x80, 6, 0x0100, 0, &dev_desc)) {
            self.stage = .hub_enum_fail;
            return false;
        }
        const hub_vid = std.mem.readInt(u16, dev_desc[8..10], .little);
        const hub_pid = std.mem.readInt(u16, dev_desc[10..12], .little);
        self.hub_vid_pid = (@as(u32, hub_vid) << 16) | hub_pid;

        // SET_ADDRESS(1) for LAN9514 Hub
        if (!self.controlTransfer(0, 64, 0x00, 5, 1, 0, null)) {
            self.stage = .hub_enum_fail;
            return false;
        }
        hw.delayMs(10);

        // SET_CONFIGURATION(1) for LAN9514 Hub
        if (!self.controlTransfer(1, 64, 0x00, 9, 1, 0, null)) {
            self.stage = .hub_enum_fail;
            return false;
        }
        hw.delayMs(10);

        // 2. Power on Hub Port 1 (internal SMSC9514 Ethernet port!)
        // Class request: SET_FEATURE(PORT_POWER=8) on port 1 (bmRequestType=0x23, bRequest=3)
        if (!self.controlTransfer(1, 64, 0x23, 3, 8, 1, null)) {
            self.stage = .eth_port_fail;
            return false;
        }
        hw.delayMs(100);

        // Reset Hub Port 1: SET_FEATURE(PORT_RESET=4) on port 1
        if (!self.controlTransfer(1, 64, 0x23, 3, 4, 1, null)) {
            self.stage = .eth_port_fail;
            return false;
        }
        hw.delayMs(60);

        // Clear C_PORT_RESET (20) & C_PORT_CONNECTION (16) on port 1
        _ = self.controlTransfer(1, 64, 0x23, 1, 20, 1, null);
        _ = self.controlTransfer(1, 64, 0x23, 1, 16, 1, null);
        hw.delayMs(20);

        // 3. Enumerate SMSC9514 Ethernet controller at addr 0 -> addr 2
        if (!self.controlTransfer(0, 64, 0x80, 6, 0x0100, 0, &dev_desc)) {
            self.stage = .eth_enum_fail;
            return false;
        }
        const eth_vid = std.mem.readInt(u16, dev_desc[8..10], .little);
        const eth_pid = std.mem.readInt(u16, dev_desc[10..12], .little);
        self.eth_vid_pid = (@as(u32, eth_vid) << 16) | eth_pid;

        // SET_ADDRESS(2)
        if (!self.controlTransfer(0, 64, 0x00, 5, 2, 0, null)) {
            self.stage = .eth_enum_fail;
            return false;
        }
        hw.delayMs(10);

        // SET_CONFIGURATION(1)
        if (!self.controlTransfer(2, 64, 0x00, 9, 1, 0, null)) {
            self.stage = .eth_enum_fail;
            return false;
        }
        hw.delayMs(10);

        // 4. Initialize SMSC9514 MAC & PHY
        self.smsc_id_rev = self.smscReadReg(SMSC_ID_REV) orelse {
            self.stage = .smsc_init_fail;
            return false;
        };

        // Lite Reset
        if (!self.smscWriteReg(SMSC_HW_CFG, 0x0000_0008)) {
            self.stage = .smsc_init_fail;
            return false;
        }
        var t: u32 = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_HW_CFG) orelse 0) & 0x08) == 0) break;
            hw.delayMs(5);
        }

        // PHY Reset
        _ = self.smscWriteReg(SMSC_PM_CTRL, 0x0000_0010);
        t = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_PM_CTRL) orelse 0) & 0x10) == 0) break;
            hw.delayMs(5);
        }

        // Program Raspberry Pi MAC address from Mailbox
        self.mac = mailbox.getBoardMac();
        const addrl: u32 = @as(u32, self.mac[0]) | (@as(u32, self.mac[1]) << 8) |
            (@as(u32, self.mac[2]) << 16) | (@as(u32, self.mac[3]) << 24);
        const addrh: u32 = @as(u32, self.mac[4]) | (@as(u32, self.mac[5]) << 8);
        _ = self.smscWriteReg(SMSC_ADDRL, addrl);
        _ = self.smscWriteReg(SMSC_ADDRH, addrh);

        // Single-frame Bulk-IN (BURST_CAP=0) + HW_CFG_BIR (0x1000: NAK when RX empty!)
        _ = self.smscWriteReg(SMSC_BURST_CAP, 0);
        _ = self.smscWriteReg(SMSC_BULK_IN_DLY, 0x0000_2000);
        var hw_cfg = self.smscReadReg(SMSC_HW_CFG) orelse 0;
        hw_cfg &= ~@as(u32, 0x0000_0622); // Clear RXDOFF, MEF, BCE
        hw_cfg |= 0x0000_1000; // HW_CFG_BIR_ = Bulk-In returns NAK when idle
        _ = self.smscWriteReg(SMSC_HW_CFG, hw_cfg);

        _ = self.smscWriteReg(SMSC_INT_STS, 0xFFFF_FFFF);
        // Enable Speed, Link, Full-Duplex LEDs on the RJ45 jack!
        _ = self.smscWriteReg(SMSC_LED_GPIO_CFG, 0x0111_0000);
        _ = self.smscWriteReg(SMSC_FLOW, 0);
        _ = self.smscWriteReg(SMSC_AFC_CFG, 0x00F8_30A1);
        _ = self.smscWriteReg(SMSC_VLAN1, 0x8100);
        _ = self.smscWriteReg(SMSC_COE_CR, 0); // Disable HW checksum offload

        // Restart PHY Auto-Negotiation (Internal PHY ID = 1)
        self.smscMiiWrite(1, 0, 0x8000); // BMCR reset
        hw.delayMs(20);
        self.smscMiiWrite(1, 4, 0x01E1); // Advertise 10/100 HD/FD + CSMA
        self.smscMiiWrite(1, 0, 0x1200); // Auto-Neg Enable + Restart

        // Enable TX & RX paths (pass multicast + own MAC + broadcast)
        _ = self.smscWriteReg(SMSC_TX_CFG, 0x0000_0004); // TX_CFG_ON_
        var mac_cr = self.smscReadReg(SMSC_MAC_CR) orelse 0;
        mac_cr |= 0x0008_0000 | 0x0000_0008 | 0x0000_0004; // MCPAS | TXEN | RXEN
        mac_cr &= ~@as(u32, 0x0004_0000); // No promiscuous needed
        _ = self.smscWriteReg(SMSC_MAC_CR, mac_cr);

        // Wait up to 2.5s for Ethernet link-up (BMSR bit 2)
        var link_up = false;
        t = 0;
        while (t < 50) : (t += 1) {
            _ = self.smscMiiRead(1, 1); // BMSR is latched-low; read twice
            self.phy_bmsr = self.smscMiiRead(1, 1);
            if ((self.phy_bmsr & 0x0004) != 0) {
                link_up = true;
                break;
            }
            hw.delayMs(50);
        }
        if (!link_up) {
            self.stage = .no_link;
            return false;
        }

        // Arm asynchronous Bulk-IN on Host Channel 1
        self.tx_pid = PID_DATA0;
        self.rx_pid = PID_DATA0;
        self.armRxChannel();
        self.stage = .ready;
        return true;
    }

    pub fn init(self: *UsbEth) bool {
        self.* = .{};
        // Power on BCM2835 USB HCD (device 3)
        if (!mailbox.setPowerState(3, 3)) {
            self.stage = .power_fail;
            return false;
        }
        hw.delayMs(50);

        if (!self.initDwc2Host()) return false;
        return self.enumerateAndInitSmsc();
    }

    fn armRxChannel(self: *UsbEth) void {
        const hcchar: u32 =
            (@as(u32, 2) << 22) | // dev_addr = 2 (SMSC9514)
            (1 << 20) | // MULTICNT = 1
            (EPTYPE_BULK << 18) |
            HCCHAR_EPDIR_IN |
            (@as(u32, self.ep_in) << 11) |
            512; // HS Bulk max packet size

        hw.write32(hcReg(1, HC_SPLT), 0);
        hw.write32(hcReg(1, HC_INT), 0x3FFF);
        hw.write32(hcReg(1, HC_INTMSK), 0x3FFF);
        hw.write32(hcReg(1, HC_TSIZ), (self.rx_pid << 29) | ((RX_URB_LEN / 512) << 19) | RX_URB_LEN);
        hw.write32(hcReg(1, HC_DMA), hw.toBusUncached(@intFromPtr(&usb_rx_buf)));
        hw.dsb();
        hw.write32(hcReg(1, HC_CHAR), hcchar | HCCHAR_CHENA);
        self.rx_armed = true;
    }

    /// Non-blocking poll for one received Ethernet frame (returns slice into usb_rx_buf, or null).
    /// Takes ~50 nanoseconds when idle!
    pub fn pollRx(self: *UsbEth, out_buf: []u8) ?[]const u8 {
        if (self.stage != .ready or !self.rx_armed) return null;

        const hcint = hw.read32(hcReg(1, HC_INT));
        if ((hcint & HCINT_CHHLTD) == 0) return null;

        const hctsiz = hw.read32(hcReg(1, HC_TSIZ));
        self.rx_pid = (hctsiz >> 29) & 3;
        const rem = hctsiz & 0x7FFFF;
        self.last_hcint = hcint;

        var frame_len: usize = 0;
        if ((hcint & HCINT_XFERCOMPL) != 0 and RX_URB_LEN >= rem) {
            hw.dsb();
            const urb_len: usize = @intCast(RX_URB_LEN - rem);
            if (urb_len >= 4) {
                const rx_sts = std.mem.readInt(u32, usb_rx_buf[0..4], .little);
                const fl: usize = @intCast((rx_sts >> 16) & 0x3FFF);
                const err_sum = (rx_sts & 0x8000) != 0;
                if (!err_sum and fl >= 14 and fl <= 1522 and 4 + fl <= urb_len) {
                    // Strip trailing 4-byte Ethernet FCS if included
                    const payload_len = if (fl >= 18) fl - 4 else fl;
                    const copy_len = @min(payload_len, out_buf.len);
                    @memcpy(out_buf[0..copy_len], usb_rx_buf[4 .. 4 + copy_len]);
                    frame_len = copy_len;
                    self.rx_packets +%= 1;
                } else {
                    self.rx_errors +%= 1;
                }
            }
        } else if ((hcint & HCINT_NAK) == 0) {
            self.rx_errors +%= 1;
        }

        // Immediately re-arm Host Channel 1 for next packet
        self.armRxChannel();

        if (frame_len > 0) return out_buf[0..frame_len];
        return null;
    }

    /// Transmit one raw Ethernet frame (up to 1518 bytes) synchronously over Bulk-OUT EP 2.
    pub fn sendFrame(self: *UsbEth, frame: []const u8) bool {
        if (self.stage != .ready or frame.len == 0 or frame.len > 1518) return false;

        const tx_cmd_a: u32 = @as(u32, @intCast(frame.len)) | 0x0000_2000 | 0x0000_1000; // FIRST_SEG | LAST_SEG
        const tx_cmd_b: u32 = @as(u32, @intCast(frame.len));
        std.mem.writeInt(u32, usb_tx_buf[0..4], tx_cmd_a, .little);
        std.mem.writeInt(u32, usb_tx_buf[4..8], tx_cmd_b, .little);
        @memcpy(usb_tx_buf[8 .. 8 + frame.len], frame);
        hw.dsb();

        const total_len: u32 = @intCast(8 + frame.len);
        const res = self.ch0Transfer(2, self.ep_out, EPTYPE_BULK, false, 512, &self.tx_pid, @intFromPtr(&usb_tx_buf), total_len, 100);
        if (res.res == .ok) {
            self.tx_packets +%= 1;
            return true;
        }
        return false;
    }
};
