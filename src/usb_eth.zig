//! Bare-metal BCM2835/2836/2837 DWC2 USB 2.0 Host driver:
//!   - High-Speed LAN9514 5-port USB 2.0 Hub (addr 1)
//!   - High-Speed SMSC9514 Ethernet on Hub Port 1 (addr 2, async Channel 1 RX)
//!   - Low/Full-Speed USB HID Boot-Protocol Keyboard & Mouse on Hub Ports 2..5
//!     using DWC2 Split Transactions (SSPLIT / CSPLIT)!

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const log_mod = @import("log.zig");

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
const HFNUM: u32 = USB + 0x408;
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
const HCCHAR_ODDFRM: u32 = 1 << 29;
const HCCHAR_LSPDDEV: u32 = 1 << 17;
const HCCHAR_EPDIR_IN: u32 = 1 << 15;

const HCSPLT_SPLTENA: u32 = 1 << 31;
const HCSPLT_COMPSPLT: u32 = 1 << 16;

const HCINT_XFERCOMPL: u32 = 1 << 0;
const HCINT_CHHLTD: u32 = 1 << 1;
const HCINT_STALL: u32 = 1 << 3;
const HCINT_NAK: u32 = 1 << 4;
const HCINT_ACK: u32 = 1 << 5;
const HCINT_NYET: u32 = 1 << 6;
const HCINT_FRMOVRUN: u32 = 1 << 9;

const PID_DATA0: u32 = 0;
const PID_DATA1: u32 = 2;
const PID_SETUP: u32 = 3;

const EPTYPE_CONTROL: u32 = 0;
const EPTYPE_BULK: u32 = 2;
const EPTYPE_INTR: u32 = 3;

// --- SMSC9514 Ethernet CSR registers ---
const SMSC_ID_REV: u16 = 0x00;
const SMSC_INT_STS: u16 = 0x08;
const SMSC_TX_CFG: u16 = 0x10;
const SMSC_HW_CFG: u16 = 0x14;
const SMSC_PM_CTRL: u16 = 0x20;
const SMSC_LED_GPIO_CFG: u16 = 0x24;
const SMSC_AFC_CFG: u16 = 0x2C;
const SMSC_BURST_CAP: u16 = 0x38;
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
var usb_ctrl_buf: [512]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_tx_buf: [2048]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_rx_buf: [2048]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_hid_buf: [64]u8 align(32) linksection(".dma_uncached") = undefined;
var usb_hid_out_buf: [64]u8 align(32) linksection(".dma_uncached") = undefined;

const RX_URB_LEN: u32 = 2048;

pub const UsbSpeed = enum(u8) { high, full, low };

pub const HidEndpoint = struct {
    present: bool = false,
    dev_addr: u8 = 0,
    hub_port: u8 = 0,
    speed: UsbSpeed = .low,
    ep_in: u8 = 1,
    mps: u16 = 8,
    pid: u32 = PID_DATA0,
    vid_pid: u32 = 0,
};

pub const GamepadEndpoint = struct {
    present: bool = false,
    is_dualsense: bool = false,
    dev_addr: u8 = 0,
    hub_port: u8 = 0,
    speed: UsbSpeed = .full,
    ep_in: u8 = 4,
    mps_in: u16 = 64,
    pid_in: u32 = PID_DATA0,
    ep_out: u8 = 0,
    mps_out: u16 = 64,
    pid_out: u32 = PID_DATA0,
    vid_pid: u32 = 0,
};

pub const PadBtn = struct {
    pub const SQUARE: u32 = 1 << 0;
    pub const CROSS: u32 = 1 << 1;
    pub const CIRCLE: u32 = 1 << 2;
    pub const TRIANGLE: u32 = 1 << 3;
    pub const L1: u32 = 1 << 4;
    pub const R1: u32 = 1 << 5;
    pub const L2_DIG: u32 = 1 << 6;
    pub const R2_DIG: u32 = 1 << 7;
    pub const CREATE: u32 = 1 << 8;
    pub const OPTIONS: u32 = 1 << 9;
    pub const L3: u32 = 1 << 10;
    pub const R3: u32 = 1 << 11;
    pub const PS: u32 = 1 << 12;
    pub const TOUCH_CLICK: u32 = 1 << 13;
    pub const MUTE: u32 = 1 << 14;
};

pub const GamepadState = extern struct {
    present: bool = false,
    is_dualsense: bool = false,
    dpad: u8 = 8, // 0=N,1=NE,2=E,3=SE,4=S,5=SW,6=W,7=NW,8=Neutral
    l2: u8 = 0,
    r2: u8 = 0,
    lx: i8 = 0, // -128..+127 (right positive)
    ly: i8 = 0, // -128..+127 (down positive)
    rx: i8 = 0,
    ry: i8 = 0,
    touch_active: bool = false,
    _pad0: u16 = 0,
    buttons: u32 = 0,
    gyro_pitch: i16 = 0,
    gyro_yaw: i16 = 0,
    gyro_roll: i16 = 0,
    touch_x: u16 = 0,
    touch_y: u16 = 0,
    _pad1: u16 = 0,
    packets: u32 = 0,
};

pub const DualSenseFeedback = struct {
    r: u8 = 0,
    g: u8 = 190,
    b: u8 = 255,
    player_leds: u8 = 0x1B, // 4 Four-Seasons LEDs lit!
    rumble_right: u8 = 0, // High-freq crisp haptic kick
    rumble_left: u8 = 0, // Low-freq heavy bass rumble
    r2_mode: u8 = 0, // 0=off, 1=continuous, 2=weapon click-wall, 6=vibration
    r2_p0: u8 = 0,
    r2_p1: u8 = 0,
    r2_p2: u8 = 0,
    l2_mode: u8 = 0,
    l2_p0: u8 = 0,
    l2_p1: u8 = 0,
    l2_p2: u8 = 0,
};

pub const HidEvent = extern struct {
    has_event: bool = false,
    key_pressed: u8 = 0, // USB HID usage code on key-down or repeat (0x2C = Space)
    key_repeat: bool = false,
    modifiers: u8 = 0, // Held modifier bits: 0x02/0x20=Shift, 0x01/0x10=Ctrl, 0x04/0x40=Alt
    mouse_dx: i8 = 0,
    mouse_dy: i8 = 0,
    mouse_click_left: bool = false,
    mouse_click_right: bool = false,
    mouse_click_mid: bool = false,
    mouse_buttons: u8 = 0,
};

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

    // Discovered USB HID Keyboard, Mouse & PS5 DualSense Gamepad on Hub Ports 2..5
    kbd: HidEndpoint = .{},
    mouse: HidEndpoint = .{},
    gamepad: GamepadEndpoint = .{},
    pad: GamepadState = .{},
    desktop_pad_mouse: bool = true,
    prev_touch_active: bool = false,
    prev_touch_x: u16 = 0,
    prev_touch_y: u16 = 0,
    prev_pad_btns: u32 = 0,
    last_pad_poll_us: u64 = 0,
    pad_fb: DualSenseFeedback = .{},
    pad_fb_seq: u32 = 0,
    pad_fb_sent: u32 = 0,
    pad_rumble_stop_us: u64 = 0,
    prev_keys: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
    prev_modifiers: u8 = 0,
    repeat_key: u8 = 0,
    repeat_next_us: u64 = 0,
    prev_mouse_btns: u8 = 0,
    last_hid_poll_us: u64 = 0,
    last_kbd_poll_us: u64 = 0,
    hid_kbd_events: u32 = 0,
    hid_mouse_events: u32 = 0,
    hid_pad_events: u32 = 0,

    pub fn shutdown(_: *UsbEth) void {
        if (hw.IS_ARMV7) stopWorkers();
        hw.write32(hcReg(2, HC_CHAR), HCCHAR_CHENA | HCCHAR_CHDIS);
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
        hw.write32(GRSTCTL, (0x10 << 6) | GRSTCTL_TXFFLSH);
        var t: u32 = 0;
        while ((hw.read32(GRSTCTL) & GRSTCTL_TXFFLSH) != 0 and t < 100_000) : (t += 1) {}
        hw.write32(GRSTCTL, GRSTCTL_RXFFLSH);
        t = 0;
        while ((hw.read32(GRSTCTL) & GRSTCTL_RXFFLSH) != 0 and t < 100_000) : (t += 1) {}
        hw.delayUs(100);
    }

    fn initDwc2Host(self: *UsbEth) bool {
        self.dwc2_id = hw.read32(GSNPSID);
        if ((self.dwc2_id & 0xFFFF_0000) != 0x4F54_0000) {
            self.stage = .no_dwc2;
            return false;
        }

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

        hw.delayMs(50);

        // Internal DMA mode with INCR4 bursts (global IRQ off - pure polling)
        hw.write32(GAHBCFG, (1 << 5) | (3 << 1));
        hw.write32(PCGCCTL, 0);
        // Set Host PHY clock to 30/60 MHz for HS/FS operation
        hw.write32(HCFG, hw.read32(HCFG) & ~@as(u32, 0x3));

        const ghwcfg2 = hw.read32(GHWCFG2);
        if ((ghwcfg2 & (1 << 19)) != 0) {
            hw.write32(GRXFSIZ, 1024);
            hw.write32(GNPTXFSIZ, (1024 << 16) | 1024);
            hw.write32(HPTXFSIZ, (1024 << 16) | 2048);
        }

        hw.write32(GOTGCTL, hw.read32(GOTGCTL) & ~@as(u32, 1 << 10));
        flushFifos();

        // Flush & halt all host channels cleanly (exact DWC2 two-pass sequence so CHDIS is never left latched!)
        var ch: u32 = 0;
        while (ch < 8) : (ch += 1) {
            var hcchar = hw.read32(hcReg(ch, HC_CHAR));
            hcchar &= ~@as(u32, HCCHAR_CHENA | HCCHAR_EPDIR_IN);
            hcchar |= HCCHAR_CHDIS;
            hw.write32(hcReg(ch, HC_CHAR), hcchar);
        }
        ch = 0;
        while (ch < 8) : (ch += 1) {
            var hcchar = hw.read32(hcReg(ch, HC_CHAR));
            hcchar &= ~@as(u32, HCCHAR_EPDIR_IN);
            hcchar |= HCCHAR_CHENA | HCCHAR_CHDIS;
            hw.write32(hcReg(ch, HC_CHAR), hcchar);
            var t: u32 = 0;
            while ((hw.read32(hcReg(ch, HC_CHAR)) & HCCHAR_CHENA) != 0 and t < 50_000) : (t += 1) {
                hw.delayUs(1);
            }
            hw.write32(hcReg(ch, HC_INT), 0x3FFF);
            hw.write32(hcReg(ch, HC_INTMSK), 0);
        }

        var hprt = hw.read32(HPRT0) & ~HPRT0_W1C_MASK;
        if ((hprt & HPRT0_PWR) == 0) {
            hw.write32(HPRT0, hprt | HPRT0_PWR);
            hw.delayMs(100);
        }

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

    /// Execute one low-level DWC2 chunk on a dedicated host channel (supports both High-Speed direct
    /// and Full/Low-Speed behind LAN9514 Hub via SSPLIT + CSPLIT!).
    fn channelChunk(
        self: *UsbEth,
        dev_addr: u8,
        ep: u8,
        ep_type: u32,
        is_in: bool,
        mps: u16,
        speed: UsbSpeed,
        hub_port: u8, // 0 = direct HS, 1..5 = behind Hub addr 1
        pid_in_out: *u32,
        dma_ptr: usize,
        len: u32,
        retry_nak: bool,
        timeout_ms: u32,
    ) struct { res: XferResult, actual: u32 } {
        const channel: u32 = if (ep_type == EPTYPE_INTR) 2 else 0;
        const do_split = (speed != .high and hub_port != 0);
        const start_us = hw.nowUs();
        const limit_us: u64 = @as(u64, timeout_ms) * 1000;

        var comp_split = false;
        var ssplit_frame: u32 = 0;

        while (true) {
            const pkts: u32 = if (len == 0) 1 else (len + mps - 1) / mps;
            var hcchar: u32 =
                (@as(u32, dev_addr) << 22) |
                (1 << 20) | // MULTICNT = 1
                (ep_type << 18) |
                (if (speed == .low) HCCHAR_LSPDDEV else 0) |
                (if (is_in) HCCHAR_EPDIR_IN else 0) |
                (@as(u32, ep) << 11) |
                @as(u32, mps);

            if (ep_type == EPTYPE_INTR) {
                if ((hw.read32(HFNUM) & 1) == 0) {
                    hcchar |= HCCHAR_ODDFRM;
                }
            }

            const hcsplt: u32 = if (do_split)
                HCSPLT_SPLTENA |
                    (if (comp_split) HCSPLT_COMPSPLT else 0) |
                    (@as(u32, 1) << 7) | // Hub addr = 1 (LAN9514)
                    @as(u32, hub_port)
            else
                0;

            hw.write32(hcReg(channel, HC_SPLT), hcsplt);
            hw.write32(hcReg(channel, HC_INT), 0x3FFF);
            hw.write32(hcReg(channel, HC_INTMSK), 0x3FFF);
            hw.write32(hcReg(channel, HC_TSIZ), (pid_in_out.* << 29) | (pkts << 19) | len);
            hw.write32(hcReg(channel, HC_DMA), hw.toBusUncached(dma_ptr));
            hw.dsb();
            hw.write32(hcReg(channel, HC_CHAR), hcchar | HCCHAR_CHENA);

            var hcint: u32 = 0;
            while (true) {
                hcint = hw.read32(hcReg(channel, HC_INT));
                if ((hcint & HCINT_CHHLTD) != 0) break;
                if (hw.nowUs() -% start_us > limit_us) {
                    hw.write32(hcReg(channel, HC_CHAR), hcchar | HCCHAR_CHENA | HCCHAR_CHDIS);
                    hw.delayUs(50);
                    return .{ .res = .timeout, .actual = 0 };
                }
            }

            const hctsiz = hw.read32(hcReg(channel, HC_TSIZ));
            const rem = hctsiz & 0x7FFFF;
            if (channel == 0) self.last_hcint = hcint;

            if (do_split) {
                if (!comp_split) {
                    if ((hcint & HCINT_ACK) != 0) {
                        ssplit_frame = hw.read32(HFNUM) & 0x3FFF;
                        comp_split = true;
                        continue;
                    }
                    if ((hcint & (HCINT_NAK | HCINT_NYET | HCINT_FRMOVRUN)) != 0) {
                        if (!retry_nak or hw.nowUs() -% start_us > limit_us) {
                            return .{ .res = .nak, .actual = 0 };
                        }
                        hw.delayUs(50);
                        continue;
                    }
                    return .{ .res = .err, .actual = 0 };
                } else {
                    // Complete-split phase
                    if ((hcint & HCINT_XFERCOMPL) != 0) {
                        pid_in_out.* = (hctsiz >> 29) & 3;
                        hw.dsb();
                        const actual = if (is_in and len >= rem) (len - rem) else len;
                        return .{ .res = .ok, .actual = actual };
                    }
                    if ((hcint & HCINT_NYET) != 0) {
                        const cur_frame = hw.read32(HFNUM) & 0x3FFF;
                        if (((cur_frame -% ssplit_frame) & 0x3FFF) > 8) {
                            comp_split = false; // Restart SSPLIT
                            if (!retry_nak) return .{ .res = .nak, .actual = 0 };
                        }
                        if (hw.nowUs() -% start_us > limit_us) {
                            return .{ .res = .timeout, .actual = 0 };
                        }
                        hw.delayUs(30);
                        continue;
                    }
                    if ((hcint & HCINT_STALL) != 0) return .{ .res = .stall, .actual = 0 };
                    if ((hcint & (HCINT_NAK | HCINT_FRMOVRUN)) != 0) {
                        comp_split = false;
                        if (!retry_nak) return .{ .res = .nak, .actual = 0 };
                        if (hw.nowUs() -% start_us > limit_us) return .{ .res = .timeout, .actual = 0 };
                        hw.delayUs(80);
                        continue;
                    }
                    return .{ .res = .err, .actual = 0 };
                }
            } else {
                // Direct High-Speed path
                pid_in_out.* = (hctsiz >> 29) & 3;
                if ((hcint & HCINT_XFERCOMPL) != 0) {
                    hw.dsb();
                    const actual = if (is_in and len >= rem) (len - rem) else len;
                    return .{ .res = .ok, .actual = actual };
                }
                if ((hcint & HCINT_STALL) != 0) return .{ .res = .stall, .actual = 0 };
                if ((hcint & (HCINT_NAK | HCINT_NYET | HCINT_FRMOVRUN)) != 0) {
                    if (!retry_nak) return .{ .res = .nak, .actual = 0 };
                    if (hw.nowUs() -% start_us > limit_us) return .{ .res = .timeout, .actual = 0 };
                    hw.delayUs(20);
                    continue;
                }
                return .{ .res = .err, .actual = 0 };
            }
        }
    }

    /// Standard 3-stage USB Control transfer supporting both HS direct and LS/FS split devices!
    fn controlTransferEx(
        self: *UsbEth,
        dev_addr: u8,
        mps: u16,
        speed: UsbSpeed,
        hub_port: u8,
        bm_req_type: u8,
        b_request: u8,
        w_value: u16,
        w_index: u16,
        data: ?[]u8,
    ) ?usize {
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
        const s_res = self.channelChunk(dev_addr, 0, EPTYPE_CONTROL, false, mps, speed, hub_port, &pid, @intFromPtr(&usb_setup_buf), 8, true, 400);
        if (s_res.res != .ok) return null;

        // 2. DATA stage (packetized by mps for LS/FS split transfers!)
        var total_done: usize = 0;
        if (data) |buf| {
            if (buf.len > 0) {
                if (!is_in) {
                    @memcpy(usb_ctrl_buf[0..buf.len], buf);
                    hw.dsb();
                }
                pid = PID_DATA1;
                const max_chunk: usize = if (speed == .high) buf.len else @as(usize, mps);
                while (total_done < buf.len) {
                    const chunk_len = @min(buf.len - total_done, max_chunk);
                    const d_res = self.channelChunk(
                        dev_addr,
                        0,
                        EPTYPE_CONTROL,
                        is_in,
                        mps,
                        speed,
                        hub_port,
                        &pid,
                        @intFromPtr(&usb_ctrl_buf[total_done]),
                        @intCast(chunk_len),
                        true,
                        400,
                    );
                    if (d_res.res != .ok) return null;
                    total_done += d_res.actual;
                    if (d_res.actual < chunk_len) break; // Short packet ends DATA stage
                }
                if (is_in) {
                    @memcpy(buf[0..total_done], usb_ctrl_buf[0..total_done]);
                }
            }
        }

        // 3. STATUS stage
        const status_in = if (w_len == 0) true else !is_in;
        pid = PID_DATA1;
        const st_res = self.channelChunk(dev_addr, 0, EPTYPE_CONTROL, status_in, mps, speed, hub_port, &pid, @intFromPtr(&usb_ctrl_buf), 0, true, 400);
        if (st_res.res != .ok) return null;
        return total_done;
    }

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
        return self.controlTransferEx(dev_addr, mps, .high, 0, bm_req_type, b_request, w_value, w_index, data) != null;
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
        const addr: u32 = (@as(u32, phy_id) << 11) | (@as(u32, idx) << 6) | 1;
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
        const addr: u32 = (@as(u32, phy_id) << 11) | (@as(u32, idx) << 6) | 2 | 1;
        _ = self.smscWriteReg(SMSC_MII_ADDR, addr);
        t = 0;
        while (t < 100) : (t += 1) {
            if (((self.smscReadReg(SMSC_MII_ADDR) orelse return) & 1) == 0) break;
            hw.delayUs(100);
        }
    }

    /// Probe LAN9514 Hub Ports 2..5 for USB HID Keyboard, Mouse & PS5 DualSense Gamepad.
    fn scanHidPorts(self: *UsbEth) void {
        self.scanHidPortsEx(false);
    }

    /// Hot-plug rescan for newly connected USB HID devices (e.g. PS5 DualSense after cable swap)
    /// without disturbing already-active Ethernet, keyboard, or mouse!
    pub fn rescanHidPorts(self: *UsbEth) bool {
        const had_pad = self.gamepad.present;
        self.scanHidPortsEx(true);
        if (!hid_online and (self.mouse.present or self.kbd.present or self.gamepad.present)) {
            if (hw.IS_ARMV7 and smp.isCoreOnline(1)) {
                @atomicStore(u32, &smp.input_period, smp.timer_freq_hz / 500, .release);
                hid_online = sched.spawn("usb-hid", hidWorker, @intFromPtr(self), 0, 1, true) != 0;
            }
        }
        return self.gamepad.present and !had_pad;
    }

    fn scanHidPortsEx(self: *UsbEth, skip_claimed: bool) void {
        var next_addr: u8 = if (skip_claimed) 7 else 3;
        var port: u8 = 2;
        while (port <= 5) : (port += 1) {
            if (skip_claimed) {
                if ((self.kbd.present and self.kbd.hub_port == port) or
                    (self.mouse.present and self.mouse.hub_port == port) or
                    (self.gamepad.present and self.gamepad.hub_port == port)) continue;
            }
            var st_buf: [4]u8 = .{ 0, 0, 0, 0 };
            if (!self.controlTransfer(1, 64, 0xA3, 0, 0, port, &st_buf)) {
                log_mod.logFmt("[USB-SCAN] port={d} GET_PORT_STATUS failed", .{port});
                continue;
            }
            const port_st = std.mem.readInt(u16, st_buf[0..2], .little);
            if ((port_st & 0x0001) == 0) {
                log_mod.logFmt("[USB-SCAN] port={d} empty (st=0x{X:0>4})", .{ port, port_st });
                continue;
            }

            // Reset port
            if (!self.controlTransfer(1, 64, 0x23, 3, 4, port, null)) continue;
            hw.delayMs(80);
            _ = self.controlTransfer(1, 64, 0x23, 1, 20, port, null);
            _ = self.controlTransfer(1, 64, 0x23, 1, 16, port, null);
            hw.delayMs(30);

            if (!self.controlTransfer(1, 64, 0xA3, 0, 0, port, &st_buf)) continue;
            const st2 = std.mem.readInt(u16, st_buf[0..2], .little);
            if ((st2 & 0x0002) == 0) {
                log_mod.logFmt("[USB-SCAN] port={d} reset not enabled (st1=0x{X:0>4} st2=0x{X:0>4})", .{ port, port_st, st2 });
                continue;
            }

            const speed: UsbSpeed = if ((st2 & 0x0200) != 0)
                .low
            else if ((st2 & 0x0400) != 0)
                .high
            else
                .full;

            // Read first 8 bytes of device descriptor to discover bMaxPacketSize0 (USB 2.0 HS mandates 64!)
            const init_mps: u16 = if (speed == .high) 64 else 8;
            var desc8: [8]u8 = @splat(0);
            if (self.controlTransferEx(0, init_mps, speed, port, 0x80, 6, 0x0100, 0, &desc8) == null) {
                log_mod.logFmt("[USB-SCAN] port={d} spd={s} st=0x{X:0>4} desc8 FAILED", .{ port, @tagName(speed), st2 });
                continue;
            }
            const mps: u16 = if (desc8[7] >= 8 and desc8[7] <= 64) desc8[7] else init_mps;

            const addr = next_addr;
            next_addr += 1;
            if (self.controlTransferEx(0, mps, speed, port, 0x00, 5, addr, 0, null) == null) {
                log_mod.logFmt("[USB-SCAN] port={d} spd={s} SET_ADDR({d}) FAILED", .{ port, @tagName(speed), addr });
                continue;
            }
            hw.delayMs(15);

            var dev_desc: [18]u8 = @splat(0);
            if (self.controlTransferEx(addr, mps, speed, port, 0x80, 6, 0x0100, 0, &dev_desc) == null) {
                log_mod.logFmt("[USB-SCAN] port={d} addr={d} GET_DEVDESC FAILED", .{ port, addr });
                continue;
            }
            const vid = std.mem.readInt(u16, dev_desc[8..10], .little);
            const pid = std.mem.readInt(u16, dev_desc[10..12], .little);
            const vid_pid = (@as(u32, vid) << 16) | pid;

            // Read configuration descriptor header + full tree (up to 512 bytes for composite audio+HID like PS5 DualSense!)
            var cfg_hdr: [9]u8 = @splat(0);
            if (self.controlTransferEx(addr, mps, speed, port, 0x80, 6, 0x0200, 0, &cfg_hdr) == null) {
                log_mod.logFmt("[USB-SCAN] port={d} VID:PID={X:0>4}:{X:0>4} spd={s} cfg_hdr FAILED", .{ port, vid, pid, @tagName(speed) });
                continue;
            }
            const cfg_val = cfg_hdr[5];
            const raw_total_len = std.mem.readInt(u16, cfg_hdr[2..4], .little);
            const total_len = @min(@as(usize, raw_total_len), 512);

            var cfg_buf: [512]u8 = @splat(0);
            const got = self.controlTransferEx(addr, mps, speed, port, 0x80, 6, 0x0200, 0, cfg_buf[0..total_len]) orelse {
                log_mod.logFmt("[USB-SCAN] port={d} VID:PID={X:0>4}:{X:0>4} spd={s} cfg({d}B) FAILED", .{ port, vid, pid, @tagName(speed), total_len });
                continue;
            };
            log_mod.logFmt("[USB-SCAN] port={d} addr={d} spd={s} VID:PID={X:0>4}:{X:0>4} cls={d} mps0={d} cfg={d}/{d}B", .{
                port, addr, @tagName(speed), vid, pid, dev_desc[4], mps, got, raw_total_len,
            });

            var found_hid = false;
            var found_gamepad = false;
            var cur_iface_class: u8 = 0;
            var cur_iface_proto: u8 = 0;
            var cur_iface_num: u8 = 0;
            var kbd_iface: ?u8 = null;
            var mouse_iface: ?u8 = null;
            var pad_iface: ?u8 = null;
            const is_dualsense = (vid == 0x054C and (pid == 0x0CE6 or pid == 0x0DF2));
            const is_known_pad = is_dualsense or
                (vid == 0x054C and (pid == 0x05C4 or pid == 0x09CC)) or
                vid == 0x045E or vid == 0x057E or vid == 0x2DC8;

            var off: usize = 0;
            while (off + 2 <= got) {
                const dlen = cfg_buf[off];
                const dtype = cfg_buf[off + 1];
                if (dlen < 2 or off + dlen > got) break;

                if (dtype == 4 and dlen >= 9) {
                    // Interface descriptor
                    cur_iface_num = cfg_buf[off + 2];
                    cur_iface_class = cfg_buf[off + 5];
                    cur_iface_proto = cfg_buf[off + 7];
                } else if (dtype == 5 and dlen >= 7) {
                    // Endpoint descriptor
                    const ep_addr = cfg_buf[off + 2];
                    const ep_attr = cfg_buf[off + 3] & 3;
                    const ep_mps = std.mem.readInt(u16, cfg_buf[off + 4 ..][0..2], .little) & 0x7FF;
                    if (cur_iface_class == 3 and ep_attr == 3) {
                        if ((ep_addr & 0x80) != 0) {
                            if (cur_iface_proto == 1 and !self.kbd.present) {
                                self.kbd = .{
                                    .present = true,
                                    .dev_addr = addr,
                                    .hub_port = port,
                                    .speed = speed,
                                    .ep_in = ep_addr & 0x0F,
                                    .mps = @max(@as(u16, 8), @min(ep_mps, 64)),
                                    .pid = PID_DATA0,
                                    .vid_pid = vid_pid,
                                };
                                kbd_iface = cur_iface_num;
                                found_hid = true;
                            } else if (cur_iface_proto == 2 and !self.mouse.present) {
                                self.mouse = .{
                                    .present = true,
                                    .dev_addr = addr,
                                    .hub_port = port,
                                    .speed = speed,
                                    .ep_in = ep_addr & 0x0F,
                                    .mps = @max(@as(u16, 4), @min(ep_mps, 64)),
                                    .pid = PID_DATA0,
                                    .vid_pid = vid_pid,
                                };
                                mouse_iface = cur_iface_num;
                                found_hid = true;
                            } else if (cur_iface_proto == 0 and (is_known_pad or (vid != 0x046D and ep_mps >= 32)) and (!self.gamepad.present or is_dualsense)) {
                                self.gamepad = .{
                                    .present = true,
                                    .is_dualsense = is_dualsense,
                                    .dev_addr = addr,
                                    .hub_port = port,
                                    .speed = speed,
                                    .ep_in = ep_addr & 0x0F,
                                    .mps_in = @max(@as(u16, 8), @min(ep_mps, 64)),
                                    .pid_in = PID_DATA0,
                                    .ep_out = self.gamepad.ep_out,
                                    .mps_out = self.gamepad.mps_out,
                                    .pid_out = PID_DATA0,
                                    .vid_pid = vid_pid,
                                };
                                self.pad.present = true;
                                self.pad.is_dualsense = is_dualsense;
                                pad_iface = cur_iface_num;
                                found_hid = true;
                                found_gamepad = true;
                            }
                        } else if (cur_iface_proto == 0 and (pad_iface == cur_iface_num or is_dualsense)) {
                            // Interrupt OUT endpoint for DualSense Haptics / Adaptive Triggers / RGB Lightbar!
                            self.gamepad.ep_out = ep_addr & 0x0F;
                            self.gamepad.mps_out = @max(@as(u16, 8), @min(ep_mps, 64));
                            self.gamepad.pid_out = PID_DATA0;
                        }
                    }
                }
                off += dlen;
            }

            if (found_hid) {
                _ = self.controlTransferEx(addr, mps, speed, port, 0x00, 9, cfg_val, 0, null); // SET_CONFIGURATION
                hw.delayMs(15);
                if (kbd_iface) |iface| {
                    _ = self.controlTransferEx(addr, mps, speed, port, 0x21, 0x0B, 0, iface, null); // SET_PROTOCOL(Boot)
                    _ = self.controlTransferEx(addr, mps, speed, port, 0x21, 0x0A, 0, iface, null); // SET_IDLE(0)
                }
                if (mouse_iface) |iface| {
                    _ = self.controlTransferEx(addr, mps, speed, port, 0x21, 0x0B, 0, iface, null); // SET_PROTOCOL(Boot)
                    _ = self.controlTransferEx(addr, mps, speed, port, 0x21, 0x0A, 0, iface, null); // SET_IDLE(0)
                }
                if (found_gamepad and pad_iface != null) {
                    if (is_dualsense) {
                        // Welcome feedback: REMOX OLED Cyan Lightbar + 4 Four-Seasons LEDs + crisp 60ms haptic pulse!
                        self.setDualSenseFeedback(.{
                            .r = 0,
                            .g = 195,
                            .b = 255,
                            .player_leds = 0x1B,
                            .rumble_right = 80,
                            .rumble_left = 40,
                        }, 60);
                    }
                }
            }
        }
    }

    /// Lock-free thread-safe DualSense Feedback trigger (RGB Lightbar, 4-Season LEDs, Haptics, R2/L2 Adaptive Triggers!)
    pub fn setDualSenseFeedback(self: *UsbEth, fb: DualSenseFeedback, rumble_ms: u32) void {
        if (!self.gamepad.present or !self.gamepad.is_dualsense or self.gamepad.ep_out == 0) return;
        self.pad_fb = fb;
        self.pad_rumble_stop_us = if ((fb.rumble_left != 0 or fb.rumble_right != 0) and rumble_ms > 0)
            hw.nowUs() + @as(u64, rumble_ms) * 1000
        else
            0;
        hw.dsb();
        _ = @atomicRmw(u32, &self.pad_fb_seq, .Add, 1, .release);
    }

    pub fn getGamepadState(self: *const UsbEth) GamepadState {
        return self.pad;
    }

    pub fn formatGamepadInfo(self: *const UsbEth, out: []u8) []const u8 {
        if (!self.gamepad.present) {
            return std.fmt.bufPrint(out, "Gamepad: none detected on LAN9514 USB ports 2..5\n", .{}) catch out[0..0];
        }
        const p = self.pad;
        return std.fmt.bufPrint(
            out,
            "Gamepad : {s} VID:PID={X:0>4}:{X:0>4} port={d} ep_in=0x{X:0>2}({d}B) ep_out=0x{X:0>2}({d}B) pkts={d}\n" ++
                "Sticks  : L=({d},{d}) R=({d},{d}) | Triggers: L2={d} R2={d} | DPad={d} Btns=0x{X:0>4}\n" ++
                "Gyro/TP : pitch={d} yaw={d} roll={d} | touch={s} ({d},{d})\n",
            .{
                if (self.gamepad.is_dualsense) "Sony PS5 DualSense" else "USB HID Gamepad",
                self.gamepad.vid_pid >> 16,
                self.gamepad.vid_pid & 0xFFFF,
                self.gamepad.hub_port,
                self.gamepad.ep_in | 0x80,
                self.gamepad.mps_in,
                self.gamepad.ep_out,
                self.gamepad.mps_out,
                p.packets,
                p.lx,
                p.ly,
                p.rx,
                p.ry,
                p.l2,
                p.r2,
                p.dpad,
                p.buttons,
                p.gyro_pitch,
                p.gyro_yaw,
                p.gyro_roll,
                if (p.touch_active) "DOWN" else "up",
                p.touch_x,
                p.touch_y,
            },
        ) catch out[0..0];
    }

    fn flushDualSenseOutput(self: *UsbEth) void {
        if (!self.gamepad.present or !self.gamepad.is_dualsense or self.gamepad.ep_out == 0) return;
        const fb = self.pad_fb;
        @memset(usb_hid_out_buf[0..48], 0);
        usb_hid_out_buf[0] = 0x02; // USB DualSense Output Report ID
        usb_hid_out_buf[1] = 0x0F; // valid_flag0: rumble (0x03) + R2 trigger (0x04) + L2 trigger (0x08)
        usb_hid_out_buf[2] = 0x15; // valid_flag1: lightbar (0x04) + player LEDs (0x10) + mic LED (0x01)
        usb_hid_out_buf[3] = fb.rumble_right;
        usb_hid_out_buf[4] = fb.rumble_left;
        // R2 Adaptive Trigger Effect (bytes 11..21)
        usb_hid_out_buf[11] = fb.r2_mode;
        usb_hid_out_buf[12] = fb.r2_p0;
        usb_hid_out_buf[13] = fb.r2_p1;
        usb_hid_out_buf[14] = fb.r2_p2;
        // L2 Adaptive Trigger Effect (bytes 22..32)
        usb_hid_out_buf[22] = fb.l2_mode;
        usb_hid_out_buf[23] = fb.l2_p0;
        usb_hid_out_buf[24] = fb.l2_p1;
        usb_hid_out_buf[25] = fb.l2_p2;
        // Lightbar Setup + Brightness + 4-Season Player LEDs + RGB Color
        usb_hid_out_buf[39] = 0x02; // valid_flag2: lightbar_setup valid
        usb_hid_out_buf[42] = 0x02; // disable LED fade-out (direct immediate RGB!)
        usb_hid_out_buf[43] = 0x00; // brightness = high
        usb_hid_out_buf[44] = fb.player_leds;
        usb_hid_out_buf[45] = fb.r;
        usb_hid_out_buf[46] = fb.g;
        usb_hid_out_buf[47] = fb.b;
        hw.dsb();

        _ = self.channelChunk(
            self.gamepad.dev_addr,
            self.gamepad.ep_out,
            EPTYPE_INTR,
            false,
            self.gamepad.mps_out,
            self.gamepad.speed,
            self.gamepad.hub_port,
            &self.gamepad.pid_out,
            @intFromPtr(&usb_hid_out_buf),
            48,
            true,
            10,
        );
    }

    /// Non-blocking high-rate poll of USB HID Mouse (500 Hz), Gamepad (250 Hz) & Keyboard (~83 Hz)!
    pub fn pollHid(self: *UsbEth) HidEvent {
        if (!hw.IS_ARMV7 or !hid_online) return self.readHid();
        const item = hid_queue.peek() orelse return .{};
        const ev = item.*;
        hid_queue.consume();
        return ev;
    }

    fn readHid(self: *UsbEth) HidEvent {
        var ev: HidEvent = .{
            .modifiers = self.prev_modifiers,
            .mouse_buttons = self.prev_mouse_btns,
        };
        if (!self.kbd.present and !self.mouse.present and !self.gamepad.present) return ev;

        const now = hw.nowUs();
        const poll_mouse = self.mouse.present and (now -% self.last_hid_poll_us >= 2_000);
        const poll_pad = self.gamepad.present and (now -% self.last_pad_poll_us >= 4_000);
        const poll_kbd = self.kbd.present and (now -% self.last_kbd_poll_us >= 12_000);
        if (!poll_mouse and !poll_pad and !poll_kbd) return ev;

        // 1. Poll Mouse FIRST at up to 500 Hz (2 ms) for silky-smooth cursor tracking!
        if (poll_mouse) {
            self.last_hid_poll_us = now;
            const len: u32 = @min(self.mouse.mps, 8);
            const r = self.channelChunk(
                self.mouse.dev_addr,
                self.mouse.ep_in,
                EPTYPE_INTR,
                true,
                self.mouse.mps,
                self.mouse.speed,
                self.mouse.hub_port,
                &self.mouse.pid,
                @intFromPtr(&usb_hid_buf),
                len,
                false, // Non-blocking: return immediately on NAK!
                2,
            );
            if (r.res == .ok and r.actual >= 3) {
                self.hid_mouse_events +%= 1;
                const btns = usb_hid_buf[0];
                const rising = btns & ~self.prev_mouse_btns;
                const changed = (btns != self.prev_mouse_btns);
                ev.mouse_buttons = btns;
                ev.mouse_click_left = (rising & 1) != 0;
                ev.mouse_click_right = (rising & 2) != 0;
                ev.mouse_click_mid = (rising & 4) != 0;
                ev.mouse_dx = @bitCast(usb_hid_buf[1]);
                ev.mouse_dy = @bitCast(usb_hid_buf[2]);
                if (changed or ev.mouse_dx != 0 or ev.mouse_dy != 0) {
                    ev.has_event = true;
                }
                self.prev_mouse_btns = btns;
            }
        }

        // 2. Poll Keyboard independently at ~83 Hz (12 ms) so low-speed KBD never stalls mouse!
        if (poll_kbd) {
            self.last_kbd_poll_us = now;
            const len: u32 = @min(self.kbd.mps, 8);
            const r = self.channelChunk(
                self.kbd.dev_addr,
                self.kbd.ep_in,
                EPTYPE_INTR,
                true,
                self.kbd.mps,
                self.kbd.speed,
                self.kbd.hub_port,
                &self.kbd.pid,
                @intFromPtr(&usb_hid_buf),
                len,
                false, // Non-blocking: return immediately on NAK!
                2,
            );
            if (r.res == .ok and r.actual >= 8) {
                self.hid_kbd_events +%= 1;
                self.prev_modifiers = usb_hid_buf[0];
                ev.modifiers = self.prev_modifiers;
                const keys = usb_hid_buf[2..8];
                for (keys) |k| {
                    if (k == 0 or k == 1) continue;
                    var was_down = false;
                    for (self.prev_keys) |pk| {
                        if (pk == k) {
                            was_down = true;
                            break;
                        }
                    }
                    if (!was_down and ev.key_pressed == 0) {
                        ev.key_pressed = k;
                        ev.has_event = true;
                        self.repeat_key = k;
                        self.repeat_next_us = now + 320_000;
                    }
                }
                if (self.repeat_key != 0) {
                    var still_down = false;
                    for (keys) |k| {
                        if (k == self.repeat_key) {
                            still_down = true;
                            break;
                        }
                    }
                    if (!still_down) self.repeat_key = 0;
                }
                @memcpy(&self.prev_keys, keys);
            } else if (self.repeat_key != 0 and now >= self.repeat_next_us) {
                ev.key_pressed = self.repeat_key;
                ev.key_repeat = true;
                ev.has_event = true;
                self.repeat_next_us = now + 35_000;
            }
        }

        // 3. Poll PS5 DualSense / USB Gamepad at 250 Hz (4 ms) + flush queued LED/Haptic/Adaptive Trigger reports!
        if (poll_pad) {
            self.last_pad_poll_us = now;

            // Auto-stop timed haptic pulses cleanly
            if (self.pad_rumble_stop_us != 0 and now >= self.pad_rumble_stop_us) {
                self.pad_rumble_stop_us = 0;
                self.pad_fb.rumble_left = 0;
                self.pad_fb.rumble_right = 0;
                self.pad_fb_seq +%= 1;
            }
            const want_seq = @atomicLoad(u32, &self.pad_fb_seq, .acquire);
            if (want_seq != self.pad_fb_sent) {
                self.pad_fb_sent = want_seq;
                self.flushDualSenseOutput();
            }

            const len: u32 = @min(self.gamepad.mps_in, 64);
            const r = self.channelChunk(
                self.gamepad.dev_addr,
                self.gamepad.ep_in,
                EPTYPE_INTR,
                true,
                self.gamepad.mps_in,
                self.gamepad.speed,
                self.gamepad.hub_port,
                &self.gamepad.pid_in,
                @intFromPtr(&usb_hid_buf),
                len,
                false, // Non-blocking on NAK
                3,
            );
            if (r.res == .ok and r.actual >= 11 and usb_hid_buf[0] == 0x01) {
                self.hid_pad_events +%= 1;
                var st = self.pad;
                st.present = true;
                st.is_dualsense = self.gamepad.is_dualsense;
                st.lx = @intCast(@as(i32, usb_hid_buf[1]) - 128);
                st.ly = @intCast(@as(i32, usb_hid_buf[2]) - 128);
                st.rx = @intCast(@as(i32, usb_hid_buf[3]) - 128);
                st.ry = @intCast(@as(i32, usb_hid_buf[4]) - 128);
                st.l2 = usb_hid_buf[5];
                st.r2 = usb_hid_buf[6];
                const b0 = usb_hid_buf[8];
                const b1 = usb_hid_buf[9];
                const b2 = usb_hid_buf[10];
                st.dpad = b0 & 0x0F;
                var btns: u32 = 0;
                if ((b0 & 0x10) != 0) btns |= PadBtn.SQUARE;
                if ((b0 & 0x20) != 0) btns |= PadBtn.CROSS;
                if ((b0 & 0x40) != 0) btns |= PadBtn.CIRCLE;
                if ((b0 & 0x80) != 0) btns |= PadBtn.TRIANGLE;
                if ((b1 & 0x01) != 0) btns |= PadBtn.L1;
                if ((b1 & 0x02) != 0) btns |= PadBtn.R1;
                if ((b1 & 0x04) != 0) btns |= PadBtn.L2_DIG;
                if ((b1 & 0x08) != 0) btns |= PadBtn.R2_DIG;
                if ((b1 & 0x10) != 0) btns |= PadBtn.CREATE;
                if ((b1 & 0x20) != 0) btns |= PadBtn.OPTIONS;
                if ((b1 & 0x40) != 0) btns |= PadBtn.L3;
                if ((b1 & 0x80) != 0) btns |= PadBtn.R3;
                if ((b2 & 0x01) != 0) btns |= PadBtn.PS;
                if ((b2 & 0x02) != 0) btns |= PadBtn.TOUCH_CLICK;
                if ((b2 & 0x04) != 0) btns |= PadBtn.MUTE;
                st.buttons = btns;

                if (r.actual >= 22) {
                    st.gyro_pitch = std.mem.readInt(i16, usb_hid_buf[16..18], .little);
                    st.gyro_yaw = std.mem.readInt(i16, usb_hid_buf[18..20], .little);
                    st.gyro_roll = std.mem.readInt(i16, usb_hid_buf[20..22], .little);
                }
                if (r.actual >= 37) {
                    const tp_active = (usb_hid_buf[33] & 0x80) == 0;
                    const tx: u16 = @as(u16, usb_hid_buf[34]) | (@as(u16, usb_hid_buf[35] & 0x0F) << 8);
                    const ty: u16 = (@as(u16, usb_hid_buf[35] & 0xF0) >> 4) | (@as(u16, usb_hid_buf[36]) << 4);
                    st.touch_active = tp_active;
                    st.touch_x = tx;
                    st.touch_y = ty;

                    // On 4K Desktop / Demos: Capacitive Touchpad + Left Stick drive the cursor directly!
                    if (self.desktop_pad_mouse) {
                        var dx: i32 = 0;
                        var dy: i32 = 0;
                        if (tp_active and self.prev_touch_active) {
                            dx += @divTrunc(@as(i32, tx) - @as(i32, self.prev_touch_x), 2);
                            dy += @divTrunc(@as(i32, ty) - @as(i32, self.prev_touch_y), 2);
                        }
                        if (@abs(st.lx) > 18) dx += @divTrunc(@as(i32, st.lx), 14);
                        if (@abs(st.ly) > 18) dy += @divTrunc(@as(i32, st.ly), 14);
                        const cdx: i8 = @intCast(std.math.clamp(dx, -120, 120));
                        const cdy: i8 = @intCast(std.math.clamp(dy, -120, 120));

                        const rising_pad = btns & ~self.prev_pad_btns;
                        const pad_lbtn = (btns & (PadBtn.CROSS | PadBtn.TOUCH_CLICK | PadBtn.R2_DIG)) != 0;
                        const pad_rbtn = (btns & PadBtn.CIRCLE) != 0;
                        const prev_lbtn = (self.prev_pad_btns & (PadBtn.CROSS | PadBtn.TOUCH_CLICK | PadBtn.R2_DIG)) != 0;
                        const prev_rbtn = (self.prev_pad_btns & PadBtn.CIRCLE) != 0;

                        if (cdx != 0 or cdy != 0 or (pad_lbtn != prev_lbtn) or (pad_rbtn != prev_rbtn)) {
                            ev.mouse_dx = @intCast(std.math.clamp(@as(i32, ev.mouse_dx) + cdx, -127, 127));
                            ev.mouse_dy = @intCast(std.math.clamp(@as(i32, ev.mouse_dy) + cdy, -127, 127));
                            if (pad_lbtn) ev.mouse_buttons |= 1;
                            if (pad_rbtn) ev.mouse_buttons |= 2;
                            if (pad_lbtn and !prev_lbtn) ev.mouse_click_left = true;
                            if (pad_rbtn and !prev_rbtn) ev.mouse_click_right = true;
                            ev.has_event = true;
                        }
                        if ((rising_pad & PadBtn.PS) != 0 and ev.key_pressed == 0) {
                            ev.key_pressed = 0x29; // ESC
                            ev.has_event = true;
                        } else if ((rising_pad & PadBtn.OPTIONS) != 0 and ev.key_pressed == 0) {
                            ev.key_pressed = 0x28; // Enter
                            ev.has_event = true;
                        }
                    }
                    self.prev_touch_active = tp_active;
                    self.prev_touch_x = tx;
                    self.prev_touch_y = ty;
                }
                self.prev_pad_btns = btns;
                st.packets +%= 1;
                self.pad = st;
            }
        }

        return ev;
    }

    fn enumerateAndInitSmsc(self: *UsbEth) bool {
        var dev_desc: [18]u8 = undefined;
        if (!self.controlTransfer(0, 64, 0x80, 6, 0x0100, 0, &dev_desc)) {
            self.stage = .hub_enum_fail;
            return false;
        }
        const hub_vid = std.mem.readInt(u16, dev_desc[8..10], .little);
        const hub_pid = std.mem.readInt(u16, dev_desc[10..12], .little);
        self.hub_vid_pid = (@as(u32, hub_vid) << 16) | hub_pid;

        if (!self.controlTransfer(0, 64, 0x00, 5, 1, 0, null)) {
            self.stage = .hub_enum_fail;
            return false;
        }
        hw.delayMs(10);

        if (!self.controlTransfer(1, 64, 0x00, 9, 1, 0, null)) {
            self.stage = .hub_enum_fail;
            return false;
        }
        hw.delayMs(10);

        // Enable Pi 2B 1.2A USB high-current limit via GPIO 38 (AP2553 USB_LIMIT) so PS5 DualSense never browns out!
        if (hw.IS_ARMV7) {
            const gpfsel3 = hw.GPIO_BASE + 0x0C; // GPIO 30..39: pin 38 = bits [26:24]
            const gpset1 = hw.GPIO_BASE + 0x20; // GPIO 32..53: pin 38 = bit 6
            const cur_sel = hw.read32(gpfsel3);
            hw.write32(gpfsel3, (cur_sel & ~@as(u32, 7 << 24)) | (@as(u32, 1) << 24));
            hw.write32(gpset1, 1 << 6);
            hw.dsb();
        }
        // Power on all 5 LAN9514 Hub ports (Port 1 = Ethernet, Ports 2..5 = USB-A!)
        var p: u16 = 1;
        while (p <= 5) : (p += 1) {
            _ = self.controlTransfer(1, 64, 0x23, 3, 8, p, null);
        }
        hw.delayMs(300);

        // Reset Hub Port 1 (SMSC9514 Ethernet)
        if (!self.controlTransfer(1, 64, 0x23, 3, 4, 1, null)) {
            self.stage = .eth_port_fail;
            return false;
        }
        hw.delayMs(60);
        _ = self.controlTransfer(1, 64, 0x23, 1, 20, 1, null);
        _ = self.controlTransfer(1, 64, 0x23, 1, 16, 1, null);
        hw.delayMs(20);

        // Enumerate SMSC9514 Ethernet at addr 2
        if (!self.controlTransfer(0, 64, 0x80, 6, 0x0100, 0, &dev_desc)) {
            self.stage = .eth_enum_fail;
            // Still scan USB keyboard/mouse ports even if Ethernet failed!
            self.scanHidPorts();
            return false;
        }
        const eth_vid = std.mem.readInt(u16, dev_desc[8..10], .little);
        const eth_pid = std.mem.readInt(u16, dev_desc[10..12], .little);
        self.eth_vid_pid = (@as(u32, eth_vid) << 16) | eth_pid;

        if (!self.controlTransfer(0, 64, 0x00, 5, 2, 0, null)) {
            self.stage = .eth_enum_fail;
            self.scanHidPorts();
            return false;
        }
        hw.delayMs(10);

        if (!self.controlTransfer(2, 64, 0x00, 9, 1, 0, null)) {
            self.stage = .eth_enum_fail;
            self.scanHidPorts();
            return false;
        }
        hw.delayMs(10);

        // Scan Hub Ports 2..5 for USB Keyboard & Mouse right away!
        self.scanHidPorts();

        // Initialize SMSC9514 MAC & PHY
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

        // Single-frame Bulk-IN (BURST_CAP=0, HW_CFG_BIR=1)
        _ = self.smscWriteReg(SMSC_BURST_CAP, 0);
        _ = self.smscWriteReg(SMSC_BULK_IN_DLY, 0x0000_2000);
        var hw_cfg = self.smscReadReg(SMSC_HW_CFG) orelse 0;
        hw_cfg &= ~@as(u32, 0x0000_0622); // Clear RXDOFF, MEF, BCE
        hw_cfg |= 0x0000_1000; // HW_CFG_BIR_
        _ = self.smscWriteReg(SMSC_HW_CFG, hw_cfg);

        _ = self.smscWriteReg(SMSC_INT_STS, 0xFFFF_FFFF);
        _ = self.smscWriteReg(SMSC_LED_GPIO_CFG, 0x0111_0000);
        _ = self.smscWriteReg(SMSC_FLOW, 0);
        _ = self.smscWriteReg(SMSC_AFC_CFG, 0x00F8_30A1);
        _ = self.smscWriteReg(SMSC_VLAN1, 0x8100);
        _ = self.smscWriteReg(SMSC_COE_CR, 0);

        // Restart PHY Auto-Negotiation (Internal PHY ID = 1)
        self.smscMiiWrite(1, 0, 0x8000);
        hw.delayMs(20);
        self.smscMiiWrite(1, 4, 0x01E1);
        self.smscMiiWrite(1, 0, 0x1200);

        // Exact U-Boot order: MAC_CR |= TXEN -> TX_CFG = ON -> MAC_CR |= RXEN
        var mac_cr = self.smscReadReg(SMSC_MAC_CR) orelse 0;
        mac_cr |= 0x0008_0000 | 0x0000_0008; // MCPAS | TXEN
        mac_cr &= ~@as(u32, 0x0004_0800); // Clear PRMS, BCAST(disable)
        _ = self.smscWriteReg(SMSC_MAC_CR, mac_cr);
        _ = self.smscWriteReg(SMSC_TX_CFG, 0x0000_0004);
        mac_cr |= 0x0000_0004; // RXEN
        _ = self.smscWriteReg(SMSC_MAC_CR, mac_cr);

        // Wait up to 2.5s for Ethernet link-up (BMSR bit 2)
        var link_up = false;
        t = 0;
        while (t < 50) : (t += 1) {
            _ = self.smscMiiRead(1, 1);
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

        self.tx_pid = PID_DATA0;
        self.rx_pid = PID_DATA0;
        self.armRxChannel();
        self.stage = .ready;
        return true;
    }

    pub fn init(self: *UsbEth) bool {
        self.* = .{};
        const pwr_ok = mailbox.setPowerState(3, 3);
        hw.delayMs(50);
        self.dwc2_id = hw.read32(GSNPSID);
        if (!pwr_ok and (self.dwc2_id & 0xFFFF_0000) != 0x4F54_0000) {
            self.stage = .power_fail;
            return false;
        }
        if (!self.initDwc2Host()) return false;
        return self.enumerateAndInitSmsc();
    }

    fn armRxChannel(self: *UsbEth) void {
        const hcchar: u32 =
            (@as(u32, 2) << 22) |
            (1 << 20) |
            (EPTYPE_BULK << 18) |
            HCCHAR_EPDIR_IN |
            (@as(u32, self.ep_in) << 11) |
            512;

        hw.write32(hcReg(1, HC_SPLT), 0);
        hw.write32(hcReg(1, HC_INT), 0x3FFF);
        hw.write32(hcReg(1, HC_INTMSK), 0x3FFF);
        hw.write32(hcReg(1, HC_TSIZ), (self.rx_pid << 29) | ((RX_URB_LEN / 512) << 19) | RX_URB_LEN);
        hw.write32(hcReg(1, HC_DMA), hw.toBusUncached(@intFromPtr(&usb_rx_buf)));
        hw.dsb();
        hw.write32(hcReg(1, HC_CHAR), hcchar | HCCHAR_CHENA);
        self.rx_armed = true;
    }

    pub fn pollRx(self: *UsbEth, out_buf: []u8) ?[]const u8 {
        if (!hw.IS_ARMV7 or !lan_online) return self.readRx(out_buf);
        const packet = rx_queue.peek() orelse return null;
        const n = @min(out_buf.len, packet.len);
        @memcpy(out_buf[0..n], packet.bytes[0..n]);
        rx_queue.consume();
        self.rx_packets +%= 1;
        return out_buf[0..n];
    }

    fn readRx(self: *UsbEth, out_buf: []u8) ?[]const u8 {
        if (self.stage != .ready or !self.rx_armed) return null;

        const hcint = hw.read32(hcReg(1, HC_INT));
        if ((hcint & HCINT_CHHLTD) == 0) return null;

        const hctsiz = hw.read32(hcReg(1, HC_TSIZ));
        self.rx_pid = (hctsiz >> 29) & 3;
        const rem = hctsiz & 0x7FFFF;

        var frame_len: usize = 0;
        if ((hcint & HCINT_XFERCOMPL) != 0 and RX_URB_LEN >= rem) {
            hw.dsb();
            const urb_len: usize = @intCast(RX_URB_LEN - rem);
            if (urb_len >= 4) {
                const rx_sts = std.mem.readInt(u32, usb_rx_buf[0..4], .little);
                const fl: usize = @intCast((rx_sts >> 16) & 0x3FFF);
                const err_sum = (rx_sts & 0x8000) != 0;
                if (!err_sum and fl >= 14 and fl <= 1522 and 4 + fl <= urb_len) {
                    const payload_len = if (fl >= 18) fl - 4 else fl;
                    const copy_len = @min(payload_len, out_buf.len);
                    @memcpy(out_buf[0..copy_len], usb_rx_buf[4 .. 4 + copy_len]);
                    frame_len = copy_len;
                    if (!lan_online) self.rx_packets +%= 1;
                } else {
                    self.rx_errors +%= 1;
                }
            }
        } else if ((hcint & HCINT_NAK) == 0) {
            self.rx_errors +%= 1;
        }

        self.armRxChannel();

        if (frame_len > 0) return out_buf[0..frame_len];
        return null;
    }

    pub fn sendFrame(self: *UsbEth, frame: []const u8) bool {
        if (self.stage != .ready or frame.len == 0 or frame.len > 1518) return false;

        const tx_cmd_a: u32 = @as(u32, @intCast(frame.len)) | 0x0000_2000 | 0x0000_1000;
        const tx_cmd_b: u32 = @as(u32, @intCast(frame.len));
        std.mem.writeInt(u32, usb_tx_buf[0..4], tx_cmd_a, .little);
        std.mem.writeInt(u32, usb_tx_buf[4..8], tx_cmd_b, .little);
        @memcpy(usb_tx_buf[8 .. 8 + frame.len], frame);
        hw.dsb();

        const total_len: u32 = @intCast(8 + frame.len);
        const res = self.channelChunk(2, self.ep_out, EPTYPE_BULK, false, 512, .high, 0, &self.tx_pid, @intFromPtr(&usb_tx_buf), total_len, true, 100);
        if (res.res == .ok) {
            self.tx_packets +%= 1;
            return true;
        }
        return false;
    }
};

// Host channels are programmed by one owner each. Control/TX remain on
// core 0 (channel 0), RX uses 1 and both HID interrupt endpoints use 2.
const sched = @import("sched.zig");
const smp = @import("smp.zig");
const Queue = @import("io_queue.zig").Queue;
const Packet = struct { len: usize, bytes: [1536]u8 };
var rx_queue: Queue(Packet, 64) = .{};
var hid_queue: Queue(HidEvent, 512) = .{};
var hid_online = false;
var lan_online = false;
var stopping: u32 = 0;
var stopped: u32 = 0;
pub var hid_ticks: u32 = 0;
pub var hid_peak_us: u32 = 0;
pub var rx_ticks: u32 = 0;
pub var hid_events: u32 = 0;
pub var lan_rx_online: u32 align(4) = 0;
pub var last_rx_worker_ms: u32 align(4) = 0;

pub var active_dev: ?*UsbEth = null;

pub fn startWorkers(dev: *UsbEth) void {
    active_dev = dev;
    if (!hw.IS_ARMV7 or !smp.isCoreOnline(1)) return;
    if (dev.mouse.present or dev.kbd.present or dev.gamepad.present) {
        @atomicStore(u32, &smp.input_period, smp.timer_freq_hz / 500, .release);
        hid_online = sched.spawn("usb-hid", hidWorker, @intFromPtr(dev), 0, 1, true) != 0;
    }
    if (dev.stage == .ready) {
        lan_online = true;
        @atomicStore(u32, &last_rx_worker_ms, @truncate(hw.nowUs() / 1000), .release);
        @atomicStore(u32, &lan_rx_online, 1, .release);
        if (sched.spawn("lan9514-rx", lanWorker, @intFromPtr(dev), 2, 1, true) == 0) {
            lan_online = false;
            @atomicStore(u32, &lan_rx_online, 0, .release);
        }
    }
}

fn stopWorkers() void {
    @atomicStore(u32, &stopping, 1, .release);
    const mask = @as(u32, @intFromBool(hid_online)) | (@as(u32, @intFromBool(lan_online)) << 1);
    const start = hw.nowUs();
    while (@atomicLoad(u32, &stopped, .acquire) != mask and hw.nowUs() -% start < 150_000) hw.delayUs(100);
}

fn hidWorker(arg: usize) callconv(.c) void {
    const dev: *UsbEth = @ptrFromInt(arg);
    var last = hw.nowUs();
    while (@atomicLoad(u32, &stopping, .acquire) == 0) {
        if (smp.isParkRequested()) smp.enterParkStub(1);
        const now = hw.nowUs();
        const dt: u32 = @truncate(now -% last);
        last = now;
        _ = @atomicRmw(u32, &hid_peak_us, .Max, dt, .monotonic);
        _ = @atomicRmw(u32, &hid_ticks, .Add, 1, .monotonic);
        if (hid_queue.reserve()) |slot| {
            const ev = dev.readHid();
            if (ev.has_event) {
                @import("pointer.zig").move(ev.mouse_dx, ev.mouse_dy, ev.mouse_buttons);
                slot.* = ev;
                hid_queue.commit();
                _ = @atomicRmw(u32, &hid_events, .Add, 1, .monotonic);
            }
        }
        @import("pointer.zig").pump();
        sched.sleepWorker();
    }
    _ = @atomicRmw(u32, &stopped, .Or, 1, .release);
}

fn lanWorker(arg: usize) callconv(.c) void {
    const dev: *UsbEth = @ptrFromInt(arg);
    while (@atomicLoad(u32, &stopping, .acquire) == 0) {
        if (smp.isParkRequested()) smp.enterParkStub(1);
        @atomicStore(u32, &last_rx_worker_ms, @truncate(hw.nowUs() / 1000), .release);
        if (rx_queue.reserve()) |slot| {
            if (dev.readRx(&slot.bytes)) |bytes| {
                slot.len = bytes.len;
                rx_queue.commit();
                _ = @atomicRmw(u32, &rx_ticks, .Add, 1, .monotonic);
                continue;
            }
        }
        hw.delayUs(15);
        sched.posixYield();
    }
    _ = @atomicRmw(u32, &stopped, .Or, 2, .release);
}
