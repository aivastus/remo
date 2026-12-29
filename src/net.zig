//! Bare-metal Ethernet / ARP / IPv4 / UDP / DHCP + REMO Live Control & Hot-Reload stack.

const std = @import("std");
const hw = @import("hw.zig");
const usb_eth = @import("usb_eth.zig");
const hotload = @import("hotload.zig");
const delta = @import("kernel_delta.zig");
const log_mod = @import("log.zig");
const sched = @import("sched.zig");
const smp = @import("smp.zig");
const app_loader = @import("app_loader.zig");
const js_runtime = @import("js_runtime.zig");
const mailbox = @import("mailbox.zig");
const fat32 = @import("fat32.zig");
const v3d = @import("v3d.zig");
const bulk = @import("fs_transfer.zig");
const remoxfs = @import("remoxfs.zig");
const lz4 = @import("lz4.zig");
const ipv6 = @import("ipv6.zig");
const mdns = @import("mdns.zig");
const tcp = @import("tcp.zig");
const ssh = @import("ssh.zig");
const http_stream = @import("http_stream.zig");
const shell = @import("shell.zig");
const multikernel = @import("multikernel.zig");

// Network Deadman Switch timestamps (ms, 32-bit atomic for ARMv6/ARMv7!)
pub var last_net_poll_ms: u32 align(4) = 0;
pub var net_online: u32 align(4) = 0;

pub inline fn touchNetAlive() void {
    @atomicStore(u32, &last_net_poll_ms, @truncate(hw.nowUs() / 1000), .release);
}

// Keep large TCP/SSH/HTTP buffers strictly in zero-cost .bss (saves 790 KB from kernel.img!)
var tcp_stack: tcp.TcpStack = undefined;
var ssh_srv: ssh.SshServer = .{};
var http_srv: http_stream.HttpServer = .{};

pub const REMO_UDP_PORT: u16 = 7777;
pub const REMO_BEACON_PORT: u16 = 7778;
const DHCP_CLIENT_PORT: u16 = 68;
const DHCP_SERVER_PORT: u16 = 67;

const BROADCAST_MAC: [6]u8 = .{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
const BROADCAST_IP: [4]u8 = .{ 255, 255, 255, 255 };

pub const ControlAction = union(enum) {
    none,
    jump_stage: u8, // 1..18
    set_config: struct { hud: u8, wide: u8, paused: u8 }, // 0xFF = keep current
    set_testcard: bool,
    set_app: u8, // 0=desktop, 1=nexus7, 2=testcard
    set_calib: struct { left: i16, right: i16, top: i16, bottom: i16 },
    reboot,
    crash_core0,
    exec_hotload: usize, // verified image_size ready at 0x02000000
};

pub const LiveStats = struct {
    arm_mhz: u32 = 0,
    fps_x10: u32 = 0,
    page_flips: u32 = 0,
    ren_us: u32 = 0,
    blt_us: u32 = 0,
    vbl: u64 = 0,
    sync_word: u16 = 0,
    hdmi_status: []const u8 = "none",
    hdmi_chunks: u32 = 0,
    hud_on: bool = true,
    wide_on: bool = true,
    paused: bool = false,
    testcard_on: bool = false,
    cal_left: i32 = 16,
    cal_right: i32 = 16,
    cal_top: i32 = 10,
    cal_bottom: i32 = 10,
    cal_vis_w: u32 = 1888,
    cal_vis_h: u32 = 1060,
    // Active framebuffer descriptor for remote screenshot capture & JS double-buffered gfx
    fb_base_addr: usize = 0,
    fb_arm_addr: usize = 0,
    fb_width: u32 = 0,
    fb_height: u32 = 0,
    fb_virt_height: u32 = 0,
    fb_pitch: u32 = 0,
    stage_label: []const u8 = "",
    desktop: bool = false,
};

pub const UploadState = struct {
    active: bool = false,
    is_lz4: bool = false,
    base_size: u32 = 0,
    target_digest: [32]u8 = @splat(0),
    total_size: u32 = 0, // Wire payload size (compressed if is_lz4)
    expected_crc: u32 = 0, // Wire CRC32
    raw_size: u32 = 0, // Decompressed final kernel size (when is_lz4)
    raw_crc: u32 = 0, // Decompressed final kernel CRC32 (when is_lz4)
    bytes_written: u32 = 0,
    chunks_rx: u32 = 0,
    last_rx_us: u64 = 0,
};

pub const DhcpState = enum {
    idle,
    discover_sent,
    request_sent,
    bound,
};

/// Start SSH only after the v3 volume is mounted. A damaged host
/// identity leaves SSH off and does not cause silent reprovisioning.
pub fn startSsh() void {
    ssh_srv.init() catch |err| log_mod.logFmt("SSH disabled ({s})", .{@errorName(err)});
}

pub const NetStack = struct {
    eth: usb_eth.UsbEth = .{},
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    subnet: [4]u8 = .{ 255, 255, 255, 0 },
    gateway: [4]u8 = .{ 0, 0, 0, 0 },
    dhcp_server: [4]u8 = .{ 0, 0, 0, 0 },
    dhcp_offered_ip: [4]u8 = .{ 0, 0, 0, 0 },
    dhcp_state: DhcpState = .idle,
    dhcp_xid: u32 = 0x5245_4D01,
    last_dhcp_us: u64 = 0,
    last_beacon_us: u64 = 0,
    last_mdns_us: u64 = 0,
    mdns_announced: bool = false,
    v6: ipv6.Ipv6State = .{},
    ip_id: u16 = 1,
    udp_rx_count: u32 = 0,
    upload: UploadState = .{},
    app_upload: UploadState = .{},
    file_upload: UploadState = .{},

    rx_frame_buf: [1536]u8 = undefined,
    tx_frame_buf: [1536]u8 = undefined,

    pub fn init(self: *NetStack, max_dhcp_wait_ms: u32) bool {
        self.* = .{};
        @import("entropy.zig").init();
        if (!self.eth.init()) return false;

        // Derive unique DHCP XID from MAC + initialize IPv6 EUI-64 & SSH-2 Ed25519 Host Key!
        self.dhcp_xid = 0x5245_0000 | (@as(u32, self.eth.mac[4]) << 8) | self.eth.mac[5];
        self.v6.init(self.eth.mac);
        tcp_stack.init();
        http_srv = .{};

        // Start DHCP handshake and wait briefly during boot so IP prints on screen
        self.sendDhcp(1); // DHCPDISCOVER
        self.dhcp_state = .discover_sent;
        self.last_dhcp_us = hw.nowUs();

        const start_us = hw.nowUs();
        const limit_us: u64 = @as(u64, max_dhcp_wait_ms) * 1000;
        var dummy_stats: LiveStats = .{};

        while (self.dhcp_state != .bound and (hw.nowUs() -% start_us) < limit_us) {
            _ = self.poll(&dummy_stats);
            hw.delayUs(200);
        }
        return true;
    }

    pub fn isReady(self: *const NetStack) bool {
        return self.eth.stage == .ready;
    }

    pub fn hasIp(self: *const NetStack) bool {
        return self.dhcp_state == .bound and self.ip[0] != 0;
    }

    fn ipv4Checksum(hdr: []const u8) u16 {
        var sum: u32 = 0;
        var i: usize = 0;
        while (i + 1 < hdr.len) : (i += 2) {
            sum += (@as(u32, hdr[i]) << 8) | hdr[i + 1];
        }
        while ((sum >> 16) != 0) {
            sum = (sum & 0xFFFF) + (sum >> 16);
        }
        return @truncate(~sum);
    }

    fn sendUdp(
        self: *NetStack,
        dst_mac: [6]u8,
        src_ip: [4]u8,
        dst_ip: [4]u8,
        src_port: u16,
        dst_port: u16,
        payload: []const u8,
    ) void {
        if (payload.len > 1472) return;
        const udp_len: u16 = @intCast(8 + payload.len);
        const ip_len: u16 = 20 + udp_len;
        const total_len: usize = 14 + ip_len;

        // Ethernet header
        @memcpy(self.tx_frame_buf[0..6], &dst_mac);
        @memcpy(self.tx_frame_buf[6..12], &self.eth.mac);
        self.tx_frame_buf[12] = 0x08;
        self.tx_frame_buf[13] = 0x00;

        // IPv4 header (20 bytes)
        const ip = self.tx_frame_buf[14..34];
        ip[0] = 0x45;
        ip[1] = 0x00;
        std.mem.writeInt(u16, ip[2..4], ip_len, .big);
        std.mem.writeInt(u16, ip[4..6], self.ip_id, .big);
        self.ip_id +%= 1;
        ip[6] = 0x40; // Don't fragment
        ip[7] = 0x00;
        ip[8] = 64; // TTL
        ip[9] = 17; // UDP
        ip[10] = 0;
        ip[11] = 0;
        @memcpy(ip[12..16], &src_ip);
        @memcpy(ip[16..20], &dst_ip);
        const csum = ipv4Checksum(ip);
        std.mem.writeInt(u16, ip[10..12], csum, .big);

        // UDP header (8 bytes, checksum 0 = optional in IPv4)
        const udp = self.tx_frame_buf[34..42];
        std.mem.writeInt(u16, udp[0..2], src_port, .big);
        std.mem.writeInt(u16, udp[2..4], dst_port, .big);
        std.mem.writeInt(u16, udp[4..6], udp_len, .big);
        udp[6] = 0;
        udp[7] = 0;

        @memcpy(self.tx_frame_buf[42 .. 42 + payload.len], payload);

        // Pad to minimum Ethernet frame size (60 bytes without FCS)
        var send_len = total_len;
        if (send_len < 60) {
            @memset(self.tx_frame_buf[send_len..60], 0);
            send_len = 60;
        }
        _ = self.eth.sendFrame(self.tx_frame_buf[0..send_len]);
    }

    fn sendArpReply(self: *NetStack, target_mac: [6]u8, target_ip: [4]u8) void {
        if (!self.hasIp()) return;
        @memcpy(self.tx_frame_buf[0..6], &target_mac);
        @memcpy(self.tx_frame_buf[6..12], &self.eth.mac);
        self.tx_frame_buf[12] = 0x08;
        self.tx_frame_buf[13] = 0x06; // ARP

        const arp = self.tx_frame_buf[14..42];
        std.mem.writeInt(u16, arp[0..2], 1, .big); // Ethernet
        std.mem.writeInt(u16, arp[2..4], 0x0800, .big); // IPv4
        arp[4] = 6;
        arp[5] = 4;
        std.mem.writeInt(u16, arp[6..8], 2, .big); // Reply
        @memcpy(arp[8..14], &self.eth.mac);
        @memcpy(arp[14..18], &self.ip);
        @memcpy(arp[18..24], &target_mac);
        @memcpy(arp[24..28], &target_ip);

        @memset(self.tx_frame_buf[42..60], 0);
        _ = self.eth.sendFrame(self.tx_frame_buf[0..60]);
    }

    fn sendDhcp(self: *NetStack, msg_type: u8) void {
        var pkt: [300]u8 = undefined;
        @memset(&pkt, 0);
        pkt[0] = 1; // BOOTREQUEST
        pkt[1] = 1; // Ethernet
        pkt[2] = 6; // MAC len
        std.mem.writeInt(u32, pkt[4..8], self.dhcp_xid, .big);
        std.mem.writeInt(u16, pkt[10..12], 0x8000, .big); // Broadcast flag
        @memcpy(pkt[28..34], &self.eth.mac);

        // Magic cookie 99.130.83.99
        pkt[236] = 99;
        pkt[237] = 130;
        pkt[238] = 83;
        pkt[239] = 99;

        var o: usize = 240;
        // Option 53: DHCP Message Type (1=DISCOVER, 3=REQUEST)
        pkt[o] = 53;
        pkt[o + 1] = 1;
        pkt[o + 2] = msg_type;
        o += 3;

        // Option 12: Hostname "remo"
        pkt[o] = 12;
        pkt[o + 1] = 4;
        @memcpy(pkt[o + 2 .. o + 6], "remo");
        o += 6;

        if (msg_type == 3) {
            // Option 50: Requested IP
            pkt[o] = 50;
            pkt[o + 1] = 4;
            @memcpy(pkt[o + 2 .. o + 6], &self.dhcp_offered_ip);
            o += 6;
            // Option 54: Server Identifier
            pkt[o] = 54;
            pkt[o + 1] = 4;
            @memcpy(pkt[o + 2 .. o + 6], &self.dhcp_server);
            o += 6;
        }

        // Option 55: Parameter Request List (Subnet, Router)
        pkt[o] = 55;
        pkt[o + 1] = 2;
        pkt[o + 2] = 1;
        pkt[o + 3] = 3;
        o += 4;

        pkt[o] = 255; // End
        o += 1;

        self.sendUdp(BROADCAST_MAC, .{ 0, 0, 0, 0 }, BROADCAST_IP, DHCP_CLIENT_PORT, DHCP_SERVER_PORT, pkt[0..300]);
    }

    fn handleDhcpReply(self: *NetStack, payload: []const u8) void {
        if (payload.len < 244) return;
        if (payload[0] != 2) return; // BOOTREPLY
        const xid = std.mem.readInt(u32, payload[4..8], .big);
        if (xid != self.dhcp_xid) return;
        if (payload[236] != 99 or payload[237] != 130 or payload[238] != 83 or payload[239] != 99) return;

        var msg_type: u8 = 0;
        var srv_id: [4]u8 = .{ 0, 0, 0, 0 };
        var mask: [4]u8 = .{ 255, 255, 255, 0 };
        var gw: [4]u8 = .{ 0, 0, 0, 0 };

        var i: usize = 240;
        while (i < payload.len) {
            const opt = payload[i];
            if (opt == 255) break;
            if (opt == 0) {
                i += 1;
                continue;
            }
            if (i + 1 >= payload.len) break;
            const len = payload[i + 1];
            if (i + 2 + len > payload.len) break;
            const val = payload[i + 2 .. i + 2 + len];
            switch (opt) {
                53 => if (len >= 1) {
                    msg_type = val[0];
                },
                54 => if (len >= 4) @memcpy(&srv_id, val[0..4]),
                1 => if (len >= 4) @memcpy(&mask, val[0..4]),
                3 => if (len >= 4) @memcpy(&gw, val[0..4]),
                else => {},
            }
            i += 2 + len;
        }

        if (msg_type == 2 and self.dhcp_state == .discover_sent) {
            // DHCPOFFER -> send DHCPREQUEST
            @memcpy(&self.dhcp_offered_ip, payload[16..20]);
            self.dhcp_server = srv_id;
            self.sendDhcp(3);
            self.dhcp_state = .request_sent;
            self.last_dhcp_us = hw.nowUs();
        } else if (msg_type == 5 and (self.dhcp_state == .request_sent or self.dhcp_state == .discover_sent)) {
            // DHCPACK -> bound!
            @memcpy(&self.ip, payload[16..20]);
            self.subnet = mask;
            self.gateway = gw;
            self.dhcp_state = .bound;
        }
    }

    fn formatStatusPayload(self: *const NetStack, stats: *const LiveStats, buf: []u8) []const u8 {
        return std.fmt.bufPrint(
            buf,
            "ip={d}.{d}.{d}.{d} mac={X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2}:{X:0>2} arm={d} fps={d}.{d} ren_us={d} blt_us={d} vbl={d} flips={d} sync={X:0>4} hdmi={s} ch={d} wide={d} hud={d} pause={d} tc={d} cal={d},{d},{d},{d} vis={d}x{d} stage={s}",
            .{
                self.ip[0],                           self.ip[1],                          self.ip[2],                          self.ip[3],
                self.eth.mac[0],                      self.eth.mac[1],                     self.eth.mac[2],                     self.eth.mac[3],
                self.eth.mac[4],                      self.eth.mac[5],                     stats.arm_mhz,                       stats.fps_x10 / 10,
                stats.fps_x10 % 10,                   stats.ren_us,                        stats.blt_us,                        stats.vbl,
                stats.page_flips,                     stats.sync_word,                     stats.hdmi_status,                   stats.hdmi_chunks,
                @as(u8, @intFromBool(stats.wide_on)), @as(u8, @intFromBool(stats.hud_on)), @as(u8, @intFromBool(stats.paused)), @as(u8, @intFromBool(stats.testcard_on)),
                stats.cal_left,                       stats.cal_right,                     stats.cal_top,                       stats.cal_bottom,
                stats.cal_vis_w,                      stats.cal_vis_h,                     stats.stage_label,
            },
        ) catch buf[0..0];
    }

    fn handleRemoUdp(
        self: *NetStack,
        src_mac: [6]u8,
        src_ip: [4]u8,
        src_port: u16,
        payload: []const u8,
        stats: *const LiveStats,
    ) ControlAction {
        if (payload.len < 8) return .none;
        if (!std.mem.eql(u8, payload[0..4], "REMO")) return .none;

        self.udp_rx_count +%= 1;
        const cmd = payload[4];
        const seq_lo = payload[5];
        const seq_hi = payload[6];
        const body = payload[8..];

        var reply: [1420]u8 = undefined;
        @memcpy(reply[0..4], "REMO");
        reply[5] = seq_lo;
        reply[6] = seq_hi;
        reply[7] = 0;

        switch (cmd) {
            0x01 => {
                // PING / STATUS
                reply[4] = 0x81;
                const txt = self.formatStatusPayload(stats, reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x02 => {
                // SET_STAGE <1..18>
                if (body.len < 1) return .none;
                reply[4] = 0x82;
                reply[8] = body[0];
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..9]);
                return .{ .jump_stage = body[0] };
            },
            0x03 => {
                // SET_CONFIG <hud> <wide> <paused> (0xFF = unchanged)
                if (body.len < 3) return .none;
                reply[4] = 0x83;
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                return .{ .set_config = .{ .hud = body[0], .wide = body[1], .paused = body[2] } };
            },
            0x04 => {
                // GET_LOG <offset:u32> -> 0x84 <total:u32> <bytes...>
                const off: usize = if (body.len >= 4) std.mem.readInt(u32, body[0..4], .little) else 0;
                const res = log_mod.readChunk(off, reply[12..1212]);
                reply[4] = 0x84;
                std.mem.writeInt(u32, reply[8..12], @intCast(res.total), .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 12 + res.copied]);
                return .none;
            },
            0x05 => {
                // SCREEN_GRAB <y:u16> <x_start:u16> <count:u16> <step:u16>
                // y == 0xFFFF returns FB info [w:u16, h:u16]
                if (body.len < 8) return .none;
                const req_y = std.mem.readInt(u16, body[0..2], .little);
                const req_x = std.mem.readInt(u16, body[2..4], .little);
                const req_cnt = std.mem.readInt(u16, body[4..6], .little);
                const req_step = @max(@as(u16, 1), std.mem.readInt(u16, body[6..8], .little));
                reply[4] = 0x85;
                if (req_y == 0xFFFF or stats.fb_arm_addr == 0) {
                    std.mem.writeInt(u16, reply[8..10], @truncate(stats.fb_width), .little);
                    std.mem.writeInt(u16, reply[10..12], @truncate(stats.fb_height), .little);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                    return .none;
                }
                const max_px: usize = @min(@as(usize, req_cnt), 450); // 450 * 3 = 1350 bytes
                std.mem.writeInt(u16, reply[8..10], req_y, .little);
                std.mem.writeInt(u16, reply[10..12], req_x, .little);
                var out_i: usize = 12;
                if (req_y < stats.fb_height) {
                    const row_ptr: [*]const u32 = @ptrFromInt(stats.fb_arm_addr + @as(usize, req_y) * @as(usize, stats.fb_pitch));
                    var k: usize = 0;
                    while (k < max_px) : (k += 1) {
                        const sx = @as(usize, req_x) + k * @as(usize, req_step);
                        if (sx >= stats.fb_width) break;
                        const px = row_ptr[sx];
                        reply[out_i] = @truncate((px >> 16) & 0xFF); // R
                        reply[out_i + 1] = @truncate((px >> 8) & 0xFF); // G
                        reply[out_i + 2] = @truncate(px & 0xFF); // B
                        out_i += 3;
                    }
                }
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..out_i]);
                return .none;
            },
            0x06 => {
                // SET_TESTCARD <0|1>
                if (body.len < 1) return .none;
                reply[4] = 0x86;
                reply[8] = body[0];
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..9]);
                return .{ .set_testcard = (body[0] != 0) };
            },
            0x07 => {
                // SET_CALIB <left:i16> <right:i16> <top:i16> <bottom:i16>
                if (body.len < 8) return .none;
                reply[4] = 0x87;
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                return .{ .set_calib = .{
                    .left = std.mem.readInt(i16, body[0..2], .little),
                    .right = std.mem.readInt(i16, body[2..4], .little),
                    .top = std.mem.readInt(i16, body[4..6], .little),
                    .bottom = std.mem.readInt(i16, body[6..8], .little),
                } };
            },
            0x08 => {
                // SET_APP <0=desktop, 1=nexus7, 2=testcard, 3=js, 4=rex, 5=v3d>
                if (body.len < 1) return .none;
                if (bulk.busy()) {
                    reply[4] = 0x88;
                    reply[7] = 1;
                    @memcpy(reply[8..12], "Busy");
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                    return .none;
                }
                // Modes 8..10 request a display lease for a disk process.
                if (body[0] >= 8 and body[0] <= 10) {
                    const uhd = @import("uhd.zig");
                    if ((!stats.desktop and !uhd.active) or body.len < 3 or !uhd.prepare(body[2..], body[1])) {
                        reply[4] = 0x88;
                        reply[7] = 1;
                        const msg = "Select desktop and supply a .rapp path";
                        @memcpy(reply[8..][0..msg.len], msg);
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + msg.len]);
                        return .none;
                    }
                }
                if ((body[0] == 6 or body[0] == 7) and stats.desktop) {
                    v3d.loadProgram(v3d.default_program) catch |err| {
                        reply[4] = 0x88;
                        reply[7] = 1;
                        const msg = @errorName(err);
                        @memcpy(reply[8..][0..msg.len], msg);
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + msg.len]);
                        return .none;
                    };
                }
                reply[4] = 0x88;
                reply[8] = body[0];
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..9]);
                return .{ .set_app = body[0] };
            },
            0x09 => {
                // CORE 3 HD RLE16 LIVE VIDEO STREAMER <start_chunk:u16> [<count:u16>]
                // start_chunk == 0xFFFF: latches triple-buffered snapshot & returns [w:u16, h:u16, seq:u32, cap_us:u32, byte_len:u32, flags:u16]
                // start_chunk 0..N-1: bursts up to 16 chunks of 1360 bytes each (21.7 KB/RTT -> ~15-30 FPS 640x360 HD!)
                multikernel.touchVideoStream();
                const req_chunk: u16 = if (body.len >= 2) std.mem.readInt(u16, body[0..2], .little) else 0xFFFF;
                reply[4] = 0x89;
                if (req_chunk == 0xFFFF) {
                    if (@atomicLoad(u32, &multikernel.stream_frame_seq, .acquire) == 0) {
                        multikernel.captureStreamFrameOnCore3();
                    }
                    const tx_slot = multikernel.latchStreamTxSlot();
                    const blen = @atomicLoad(u32, &multikernel.stream_rle_bytes[tx_slot], .acquire);
                    const sw = @atomicLoad(u32, &multikernel.stream_slot_w[tx_slot], .acquire);
                    const sh = @atomicLoad(u32, &multikernel.stream_slot_h[tx_slot], .acquire);
                    std.mem.writeInt(u16, reply[8..10], @truncate(sw), .little);
                    std.mem.writeInt(u16, reply[10..12], @truncate(sh), .little);
                    std.mem.writeInt(u32, reply[12..16], @atomicLoad(u32, &multikernel.stream_frame_seq, .acquire), .little);
                    std.mem.writeInt(u32, reply[16..20], @atomicLoad(u32, &multikernel.stream_capture_us, .monotonic), .little);
                    std.mem.writeInt(u32, reply[20..24], blen, .little);
                    std.mem.writeInt(u16, reply[24..26], 1, .little); // flags=1 -> RLE16!
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..26]);
                    return .none;
                }
                const tx_slot: usize = @atomicLoad(u32, &multikernel.stream_tx_idx, .acquire) % 3;
                const total_bytes: usize = @atomicLoad(u32, &multikernel.stream_rle_bytes[tx_slot], .acquire);
                const chunk_sz: usize = 1360;
                const total_chunks: u16 = @intCast((total_bytes + chunk_sz - 1) / chunk_sz);
                const burst_cnt: u16 = if (body.len >= 4) @min(@as(u16, 16), @max(@as(u16, 1), std.mem.readInt(u16, body[2..4], .little))) else 1;
                const fseq: u16 = @truncate(@atomicLoad(u32, &multikernel.stream_frame_seq, .acquire));
                const src_bytes: [*]const u8 = @ptrCast(multikernel.streamSlotPtr(tx_slot));
                var ci: u16 = 0;
                while (ci < burst_cnt) : (ci += 1) {
                    const ch = req_chunk + ci;
                    if (ch >= total_chunks) break;
                    const off: usize = @as(usize, ch) * chunk_sz;
                    const take: usize = @min(chunk_sz, total_bytes - off);
                    std.mem.writeInt(u16, reply[8..10], ch, .little);
                    std.mem.writeInt(u16, reply[10..12], fseq, .little);
                    @memcpy(reply[12 .. 12 + take], src_bytes[off .. off + take]);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 12 + take]);
                }
                return .none;
            },
            0x0F => {
                // REBOOT via hardware watchdog back to golden SD ROM
                reply[4] = 0x8F;
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                return .reboot;
            },
            0x10 => {
                // UPLOAD_BEGIN <total_size:u32> <crc32:u32>
                if (body.len < 8) return .none;
                const total_size = std.mem.readInt(u32, body[0..4], .little);
                const exp_crc = std.mem.readInt(u32, body[4..8], .little);
                if (total_size == 0 or total_size > hotload.MAX_IMAGE_SIZE) {
                    reply[4] = 0x9F;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                    return .none;
                }
                self.upload = .{
                    .active = true,
                    .is_lz4 = false,
                    .total_size = total_size,
                    .expected_crc = exp_crc,
                    .raw_size = total_size,
                    .raw_crc = exp_crc,
                    .bytes_written = 0,
                    .chunks_rx = 0,
                    .last_rx_us = hw.nowUs(),
                };
                reply[4] = 0x90;
                std.mem.writeInt(u32, reply[8..12], total_size, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x14, 0x15 => {
                // UPLOAD_BEGIN_LZ4 <comp_size:u32> <comp_crc:u32> <raw_size:u32> <raw_crc:u32>
                // Express LZ4-compressed hot-swap (~2.5x smaller wire payload, ~5ms decompress!)
                if (body.len < 16) return .none;
                const comp_size = std.mem.readInt(u32, body[0..4], .little);
                const comp_crc = std.mem.readInt(u32, body[4..8], .little);
                const raw_size = std.mem.readInt(u32, body[8..12], .little);
                const raw_crc = std.mem.readInt(u32, body[12..16], .little);
                if (comp_size == 0 or comp_size > hotload.MAX_IMAGE_SIZE or raw_size == 0 or raw_size > hotload.MAX_IMAGE_SIZE) {
                    reply[4] = 0x9F;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                    return .none;
                }
                // Delta uploads additionally carry base length and both SHA-256 digests.
                var base_size: u32 = 0;
                if (cmd == 0x15) {
                    if (body.len != 84) return .none;
                    base_size = std.mem.readInt(u32, body[16..20], .little);
                    if (!hw.IS_ARMV7 or !stats.desktop or base_size == 0 or base_size > hotload.MAX_IMAGE_SIZE or
                        !delta.matches(hotload.stageSlice(base_size), body[20..52]))
                    {
                        reply[4] = 0x9F;
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                        return .none;
                    }
                }
                self.upload = .{
                    .active = true,
                    .is_lz4 = true,
                    .base_size = base_size,
                    .target_digest = if (base_size != 0) body[52..84].* else @splat(0),
                    .total_size = comp_size,
                    .expected_crc = comp_crc,
                    .raw_size = raw_size,
                    .raw_crc = raw_crc,
                    .bytes_written = 0,
                    .chunks_rx = 0,
                    .last_rx_us = hw.nowUs(),
                };
                reply[4] = if (base_size != 0) 0x95 else 0x94;
                std.mem.writeInt(u32, reply[8..12], comp_size, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x11 => {
                // UPLOAD_CHUNK <offset:u32> <bytes...>
                if (!self.upload.active or body.len < 4) return .none;
                const off = std.mem.readInt(u32, body[0..4], .little);
                const chunk = body[4..];
                if (@as(u64, off) + chunk.len <= self.upload.total_size) {
                    const dst = if (self.upload.is_lz4)
                        hotload.stageCompSlice(self.upload.total_size)
                    else
                        hotload.stageSlice(self.upload.total_size);
                    @memcpy(dst[off .. off + chunk.len], chunk);
                    const end_off: u32 = off + @as(u32, @intCast(chunk.len));
                    if (end_off > self.upload.bytes_written) self.upload.bytes_written = end_off;
                    self.upload.chunks_rx +%= 1;
                    self.upload.last_rx_us = hw.nowUs();
                }
                reply[4] = 0x91;
                std.mem.writeInt(u32, reply[8..12], off, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x12 => {
                // UPLOAD_EXEC — verify wire CRC32, decompress LZ4 if enabled, verify raw CRC32, and chainload!
                if (!self.upload.active) return .none;
                const wire_buf = if (self.upload.is_lz4)
                    hotload.stageCompSlice(self.upload.total_size)
                else
                    hotload.stageSlice(self.upload.total_size);
                const actual_wire_crc = hotload.crc32(wire_buf);
                if (actual_wire_crc != self.upload.expected_crc) {
                    reply[4] = 0x9F;
                    std.mem.writeInt(u32, reply[8..12], actual_wire_crc, .little);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                    self.upload.active = false;
                    return .none;
                }
                var final_sz: usize = self.upload.total_size;
                var final_crc: u32 = actual_wire_crc;
                if (self.upload.is_lz4) {
                    const patch = self.upload.base_size != 0;
                    const destination = hotload.stageSlice(self.upload.raw_size);
                    const raw_dst = if (patch) hotload.deltaScratch(self.upload.raw_size) else destination;
                    const dec_len = lz4.decompress(wire_buf, raw_dst) orelse {
                        reply[4] = 0x9F;
                        std.mem.writeInt(u32, reply[8..12], 0xBAD0_1240, .little);
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                        self.upload.active = false;
                        return .none;
                    };
                    const valid = !patch or (dec_len == raw_dst.len and delta.restore(hotload.stageSlice(self.upload.base_size), raw_dst, &self.upload.target_digest));
                    final_crc = hotload.crc32(raw_dst[0..dec_len]);
                    if (!valid or dec_len != self.upload.raw_size or final_crc != self.upload.raw_crc) {
                        reply[4] = 0x9F;
                        std.mem.writeInt(u32, reply[8..12], final_crc, .little);
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                        self.upload.active = false;
                        return .none;
                    }
                    if (patch) @memcpy(destination, raw_dst);
                    final_sz = dec_len;
                }
                reply[4] = 0x92;
                std.mem.writeInt(u32, reply[8..12], final_crc, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                self.upload.active = false;
                return .{ .exec_hotload = final_sz };
            },
            0x13 => {
                // UPLOAD_ABORT
                self.upload.active = false;
                reply[4] = 0x93;
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                return .none;
            },
            0x20 => {
                // REMOX PS: Dinosaur-book process table + 4-core SMP utilization!
                reply[4] = 0xA0;
                const txt = sched.formatPs(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x21 => {
                // REMOX APPS: List installed live-updatable .rapp apps in RAM registry
                reply[4] = 0xA1;
                const txt = app_loader.formatAppList(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x22 => {
                // REMOX RUN <app_name_or_slot>: Spawn installed .rapp on SMP Cores 1..3
                reply[4] = 0xA2;
                const pid = app_loader.launchByName(body);
                std.mem.writeInt(u32, reply[8..12], pid, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x23 => {
                // REMOX KILL <pid:u32>: Terminate process cleanly
                if (body.len < 4) return .none;
                const pid = std.mem.readInt(u32, body[0..4], .little);
                const ok = sched.killPid(pid);
                reply[4] = 0xA3;
                reply[8] = if (ok) 1 else 0;
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..9]);
                return .none;
            },
            0x24 => {
                // RAPP_BEGIN <total_size:u32> <crc32:u32> (live app install — ZERO reboot!)
                if (body.len < 8) return .none;
                const total_size = std.mem.readInt(u32, body[0..4], .little);
                const exp_crc = std.mem.readInt(u32, body[4..8], .little);
                if (total_size < 64 or total_size > app_loader.MAX_APP_SIZE) {
                    reply[4] = 0xAF;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                    return .none;
                }
                self.app_upload = .{
                    .active = true,
                    .total_size = total_size,
                    .expected_crc = exp_crc,
                    .bytes_written = 0,
                    .chunks_rx = 0,
                    .last_rx_us = hw.nowUs(),
                };
                reply[4] = 0xA4;
                std.mem.writeInt(u32, reply[8..12], total_size, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x25 => {
                // RAPP_CHUNK <offset:u32> <bytes...>
                if (!self.app_upload.active or body.len < 4) return .none;
                const off = std.mem.readInt(u32, body[0..4], .little);
                const chunk = body[4..];
                if (@as(u64, off) + chunk.len <= self.app_upload.total_size) {
                    const dst = app_loader.stageSlice(self.app_upload.total_size);
                    @memcpy(dst[off .. off + chunk.len], chunk);
                    const end_off: u32 = off + @as(u32, @intCast(chunk.len));
                    if (end_off > self.app_upload.bytes_written) self.app_upload.bytes_written = end_off;
                    self.app_upload.chunks_rx +%= 1;
                    self.app_upload.last_rx_us = hw.nowUs();
                }
                reply[4] = 0xA5;
                std.mem.writeInt(u32, reply[8..12], off, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x26 => {
                // RAPP_COMMIT — verify CRC32 & hot-install into RAM App Registry (NO REBOOT!)
                if (!self.app_upload.active) return .none;
                const staged = app_loader.stageSlice(self.app_upload.total_size);
                const actual_crc = hotload.crc32(staged);
                self.app_upload.active = false;
                if (actual_crc != self.app_upload.expected_crc) {
                    reply[4] = 0xAF;
                    std.mem.writeInt(u32, reply[8..12], actual_crc, .little);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                    return .none;
                }
                if (app_loader.installFromBytes(staged)) |slot| {
                    reply[4] = 0xA6;
                    reply[8] = @truncate(slot);
                    reply[9] = @truncate(app_loader.apps[slot].version);
                    const nm = app_loader.apps[slot].nameSlice();
                    @memcpy(reply[10 .. 10 + nm.len], nm);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 10 + nm.len]);
                } else {
                    reply[4] = 0xAE; // Invalid RAPP header
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                }
                return .none;
            },
            0x28 => {
                // REMOX_JS_EVAL <js_utf8_source>: Evaluate live ES2023 JavaScript via QuickJS!
                js_runtime.bindFramebuffer(stats.fb_base_addr, stats.fb_arm_addr, stats.fb_width, stats.fb_height, stats.fb_virt_height, stats.fb_pitch);
                reply[4] = 0xA8;
                const txt = js_runtime.eval(body, reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x29 => {
                // OSDI '26 Xkernel: Live kernel tuning (`quantum_ms <1..50>`, `policy <0|1>`)
                reply[4] = 0xA9;
                if (body.len >= 2) {
                    const knob = body[0];
                    const val = body[1];
                    if (knob == 1) smp.setQuantumMs(val);
                    if (knob == 2) sched.setFair(val != 0);
                }
                const txt = std.fmt.bufPrint(reply[8..], "Xkernel tuned: quantum={d}ms policy={s}\n", .{
                    smp.quantum_ms, if (sched.isFair()) "fair_rr" else "prio_rr",
                }) catch reply[8..8];
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x2A => {
                // OSDI '26 kSTEP: Deterministic scheduler trace ring!
                reply[4] = 0xAA;
                const txt = sched.formatTrace(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x2B => {
                // Live HVS + PixelValve2 + HDMI Packet RAM Inspector!
                reply[4] = 0xAB;
                const txt = mailbox.formatDisplayRegs(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x2C => {
                // Experimental AMD FreeSync over HDMI 1.4: <en:u8> <vfp_extra:u16> <min_hz:u8> <max_hz:u8>
                reply[4] = 0xAC;
                if (body.len >= 5) {
                    const en = (body[0] != 0);
                    const vfp_ex = std.mem.readInt(u16, body[1..3], .little);
                    const mn = body[3];
                    const mx = body[4];
                    _ = mailbox.setFreeSync(en, vfp_ex, mn, mx);
                }
                const txt = mailbox.formatDisplayRegs(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            bulk.migrate...bulk.hardware => {
                reply[4] = cmd | 0x80;
                const len = bulk.handle(cmd, body, reply[8..], stats.desktop) catch |err| blk: {
                    reply[7] = 1;
                    const text = @errorName(err);
                    @memcpy(reply[8..][0..text.len], text);
                    break :blk text.len;
                };
                if (cmd != bulk.data) self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + len]);
                return .none;
            },
            0x30 => {
                // SD_INFO: EMMC + MBR + FAT32 + REMOXFS telemetry
                reply[4] = 0xB0;
                const txt = remoxfs.formatInfo(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x31 => {
                // FAT_LS: List files on FAT32 Boot Partition
                reply[4] = 0xB1;
                const txt = fat32.listRoot(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x32 => {
                // FAT_CAT <offset:u32> <name...> -> 0xB2 <total_size:u32> <bytes...>
                if (body.len < 5) return .none;
                const off: usize = std.mem.readInt(u32, body[0..4], .little);
                const fname = body[4..];
                const stage = fat32.stageSlice(fat32.MAX_STAGE_SIZE);
                const total = fat32.readFile(fname, stage) orelse {
                    reply[4] = 0xBF;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                    return .none;
                };
                reply[4] = 0xB2;
                std.mem.writeInt(u32, reply[8..12], @intCast(total), .little);
                var copied: usize = 0;
                if (off < total) {
                    copied = @min(@as(usize, 1300), total - off);
                    @memcpy(reply[12 .. 12 + copied], stage[off .. off + copied]);
                }
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 12 + copied]);
                return .none;
            },
            0x33 => {
                // FILE_PUT_BEGIN <total_size:u32> <crc32:u32>
                if (body.len < 8) return .none;
                const total_size = std.mem.readInt(u32, body[0..4], .little);
                const exp_crc = std.mem.readInt(u32, body[4..8], .little);
                if (total_size > fat32.MAX_STAGE_SIZE) {
                    reply[4] = 0xBF;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                    return .none;
                }
                self.file_upload = .{
                    .active = true,
                    .total_size = total_size,
                    .expected_crc = exp_crc,
                    .bytes_written = 0,
                    .chunks_rx = 0,
                    .last_rx_us = hw.nowUs(),
                };
                reply[4] = 0xB3;
                std.mem.writeInt(u32, reply[8..12], total_size, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x34 => {
                // FILE_PUT_CHUNK <offset:u32> <bytes...>
                if (!self.file_upload.active or body.len < 4) return .none;
                const off = std.mem.readInt(u32, body[0..4], .little);
                const chunk = body[4..];
                if (@as(u64, off) + chunk.len <= self.file_upload.total_size) {
                    const dst = fat32.stageSlice(self.file_upload.total_size);
                    @memcpy(dst[off .. off + chunk.len], chunk);
                    const end_off: u32 = off + @as(u32, @intCast(chunk.len));
                    if (end_off > self.file_upload.bytes_written) self.file_upload.bytes_written = end_off;
                    self.file_upload.chunks_rx +%= 1;
                    self.file_upload.last_rx_us = hw.nowUs();
                }
                reply[4] = 0xB4;
                std.mem.writeInt(u32, reply[8..12], off, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            0x35 => {
                // FAT_PUT_COMMIT <name...> -> verify CRC32 & dispatch CoW write to Core 2 (non-blocking on SMP!)
                if (!self.file_upload.active or body.len < 1) return .none;
                const staged = fat32.stageSlice(self.file_upload.total_size);
                const actual_crc = hotload.crc32(staged);
                self.file_upload.active = false;
                if (actual_crc != self.file_upload.expected_crc) {
                    reply[4] = 0xBF;
                    std.mem.writeInt(u32, reply[8..12], actual_crc, .little);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                    return .none;
                }
                if (hw.IS_ARMV7 and smp.isCoreOnline(2)) {
                    // Dispatch asynchronously to Physical Core 2 (OS-2: AUDIO/VAULT) -> ZERO freeze on Core 0 mouse/UI!
                    const queued = fat32.startAsyncWrite(body, staged.len, actual_crc);
                    reply[4] = 0xB5;
                    reply[8] = if (queued) 2 else 0; // 2 = async in progress on Core 2!
                    std.mem.writeInt(u32, reply[9..13], actual_crc, .little);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..13]);
                    return .none;
                }
                const ok = fat32.writeFile(body, staged);
                multikernel.beat(0);
                reply[4] = 0xB5;
                reply[8] = if (ok) 1 else 0;
                std.mem.writeInt(u32, reply[9..13], actual_crc, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..13]);
                return .none;
            },
            0x3C => {
                // SD_JOB_STATUS -> poll Core 2 non-blocking background SD flash progress!
                reply[4] = 0xBC;
                reply[8] = @atomicLoad(u8, &fat32.async_state, .acquire);
                std.mem.writeInt(u32, reply[9..13], @atomicLoad(u32, &fat32.async_done_sectors, .acquire), .little);
                std.mem.writeInt(u32, reply[13..17], @atomicLoad(u32, &fat32.async_total_sectors, .acquire), .little);
                std.mem.writeInt(u32, reply[17..21], @atomicLoad(u32, &fat32.async_crc, .acquire), .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..21]);
                return .none;
            },
            0x36 => {
                // RFS_FORMAT <size_mb:u16>
                const sz_mb: u32 = if (body.len >= 2) std.mem.readInt(u16, body[0..2], .little) else 8;
                const ok = remoxfs.format(if (sz_mb == 0) 8 else sz_mb);
                reply[4] = 0xB6;
                reply[8] = if (ok) 1 else 0;
                const txt = remoxfs.formatInfo(reply[9..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 9 + txt.len]);
                return .none;
            },
            0x37 => {
                // RFS_LS: List REMOXFS v1 Copy-on-Write files with txg, version, CRC32 & author!
                reply[4] = 0xB7;
                const txt = remoxfs.formatLs(reply[8..]);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + txt.len]);
                return .none;
            },
            0x38 => {
                // RFS_CAT <offset:u32> <name...> -> 0xB8 <total_size:u32> <bytes...>
                if (body.len < 5) return .none;
                const off: usize = std.mem.readInt(u32, body[0..4], .little);
                const fname = body[4..];
                const stage = fat32.stageSlice(fat32.MAX_STAGE_SIZE);
                const total = remoxfs.readFile(fname, stage) orelse {
                    reply[4] = 0xBF;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                    return .none;
                };
                reply[4] = 0xB8;
                std.mem.writeInt(u32, reply[8..12], @intCast(total), .little);
                var copied: usize = 0;
                if (off < total) {
                    copied = @min(@as(usize, 1300), total - off);
                    @memcpy(reply[12 .. 12 + copied], stage[off .. off + copied]);
                }
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 12 + copied]);
                return .none;
            },
            0x39 => {
                // RFS_PUT_COMMIT <kind:u8> <name...> -> Atomic CoW commit to REMOXFS!
                if (!self.file_upload.active or body.len < 2) return .none;
                const staged = fat32.stageSlice(self.file_upload.total_size);
                const actual_crc = hotload.crc32(staged);
                self.file_upload.active = false;
                if (actual_crc != self.file_upload.expected_crc) {
                    reply[4] = 0xBF;
                    std.mem.writeInt(u32, reply[8..12], actual_crc, .little);
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                    return .none;
                }
                const kind: remoxfs.FileKind = switch (body[0]) {
                    1 => .text,
                    2 => .rapp,
                    3 => .js,
                    4 => .rex,
                    5 => .cfg,
                    else => .raw,
                };
                const ok = remoxfs.writeFile(body[1..], staged, kind, "remo-net");
                reply[4] = 0xB9;
                reply[8] = if (ok) 1 else 0;
                std.mem.writeInt(u32, reply[9..13], @truncate(remoxfs.currentTxg()), .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..13]);
                return .none;
            },
            0x3A => {
                // RFS_RM <name...>
                const ok = remoxfs.deleteFile(body);
                reply[4] = 0xBA;
                reply[8] = if (ok) 1 else 0;
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..9]);
                return .none;
            },
            0x3B => {
                if (std.mem.endsWith(u8, body, ".prg")) {
                    reply[4] = 0xBB;
                    if (!stats.desktop or bulk.busy()) {
                        reply[7] = 1;
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..8]);
                        return .none;
                    }
                    v3d.loadProgram(body) catch |err| {
                        reply[7] = 1;
                        const msg = @errorName(err);
                        @memcpy(reply[8..][0..msg.len], msg);
                        self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0 .. 8 + msg.len]);
                        return .none;
                    };
                    reply[8] = 6;
                    self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..9]);
                    return .{ .set_app = 6 };
                }
                // RFS_RUN <name...> -> Load persistent .rapp from REMOXFS & spawn on SMP Cores 1..3!
                const stage = fat32.stageSlice(app_loader.MAX_APP_SIZE);
                var pid: u32 = 0;
                if (remoxfs.readFile(body, stage)) |sz| {
                    if (app_loader.installFromBytes(stage[0..sz])) |slot| {
                        pid = app_loader.launchSlot(slot);
                    }
                }
                reply[4] = 0xBB;
                std.mem.writeInt(u32, reply[8..12], pid, .little);
                self.sendUdp(src_mac, self.ip, src_ip, REMO_UDP_PORT, src_port, reply[0..12]);
                return .none;
            },
            else => return .none,
        }
    }

    fn sendBeacon(self: *NetStack, stats: *const LiveStats) void {
        if (!self.hasIp()) return;
        var pkt: [320]u8 = undefined;
        @memcpy(pkt[0..4], "REMO");
        pkt[4] = 0xB0; // Beacon
        pkt[5] = 0;
        pkt[6] = 0;
        pkt[7] = 0;
        const txt = self.formatStatusPayload(stats, pkt[8..]);
        self.sendUdp(BROADCAST_MAC, self.ip, BROADCAST_IP, REMO_UDP_PORT, REMO_BEACON_PORT, pkt[0 .. 8 + txt.len]);
    }

    fn sendUdpV6(
        self: *NetStack,
        dst_mac: [6]u8,
        src_ip: [16]u8,
        dst_ip: [16]u8,
        src_port: u16,
        dst_port: u16,
        payload: []const u8,
    ) void {
        if (payload.len > 1440) return;
        const udp_len: u16 = @intCast(8 + payload.len);
        var udp: [1448]u8 = undefined;
        std.mem.writeInt(u16, udp[0..2], src_port, .big);
        std.mem.writeInt(u16, udp[2..4], dst_port, .big);
        std.mem.writeInt(u16, udp[4..6], udp_len, .big);
        udp[6] = 0;
        udp[7] = 0;
        @memcpy(udp[8 .. 8 + payload.len], payload);
        var csum = ipv6.pseudoChecksum(src_ip, dst_ip, ipv6.PROTO_UDP, udp[0..udp_len]);
        if (csum == 0) csum = 0xFFFF; // RFC 8200: 0 checksum transmitted as 0xFFFF in UDPv6
        std.mem.writeInt(u16, udp[6..8], csum, .big);
        const flen = ipv6.buildFrame(&self.tx_frame_buf, self.eth.mac, dst_mac, src_ip, dst_ip, ipv6.PROTO_UDP, 255, udp[0..udp_len]);
        if (flen > 0) _ = self.eth.sendFrame(self.tx_frame_buf[0..flen]);
    }

    fn sendIcmpv4Reply(self: *NetStack, dst_mac: [6]u8, dst_ip: [4]u8, icmp_req: []const u8) void {
        if (icmp_req.len < 8 or icmp_req.len > 1460 or icmp_req[0] != 8) return;
        const ip_len: u16 = @intCast(20 + icmp_req.len);
        @memcpy(self.tx_frame_buf[0..6], &dst_mac);
        @memcpy(self.tx_frame_buf[6..12], &self.eth.mac);
        self.tx_frame_buf[12] = 0x08;
        self.tx_frame_buf[13] = 0x00;

        const ip = self.tx_frame_buf[14..34];
        ip[0] = 0x45;
        ip[1] = 0x00;
        std.mem.writeInt(u16, ip[2..4], ip_len, .big);
        std.mem.writeInt(u16, ip[4..6], self.ip_id, .big);
        self.ip_id +%= 1;
        ip[6] = 0x40;
        ip[7] = 0x00;
        ip[8] = 64;
        ip[9] = 1; // ICMP
        ip[10] = 0;
        ip[11] = 0;
        @memcpy(ip[12..16], &self.ip);
        @memcpy(ip[16..20], &dst_ip);
        std.mem.writeInt(u16, ip[10..12], ipv4Checksum(ip), .big);

        const icmp = self.tx_frame_buf[34 .. 34 + icmp_req.len];
        @memcpy(icmp, icmp_req);
        icmp[0] = 0; // Echo Reply
        icmp[1] = 0;
        icmp[2] = 0;
        icmp[3] = 0;
        var sum: u32 = 0;
        var i: usize = 0;
        while (i + 1 < icmp.len) : (i += 2) sum += (@as(u32, icmp[i]) << 8) | icmp[i + 1];
        if (i < icmp.len) sum += @as(u32, icmp[i]) << 8;
        while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        std.mem.writeInt(u16, icmp[2..4], @truncate(~sum), .big);

        var total = 34 + icmp_req.len;
        if (total < 60) {
            @memset(self.tx_frame_buf[total..60], 0);
            total = 60;
        }
        _ = self.eth.sendFrame(self.tx_frame_buf[0..total]);
    }

    fn sendMdnsAnnouncement(self: *NetStack) void {
        var buf: [512]u8 = undefined;
        const pkt = mdns.buildAnnouncement(&buf, self.ip, &self.v6);
        if (pkt.len == 0) return;
        if (self.hasIp()) {
            self.sendUdp(mdns.MDNS_MAC_V4, self.ip, mdns.MDNS_IP_V4, mdns.MDNS_PORT, mdns.MDNS_PORT, pkt);
        }
        self.sendUdpV6(ipv6.MDNS_MAC_V6, self.v6.link_local, ipv6.MDNS_MULTICAST_V6, mdns.MDNS_PORT, mdns.MDNS_PORT, pkt);
    }

    /// Non-blocking poll: drains pending RX packets, handles ARP/IPv4/IPv6/NDP/mDNS/TCP/SSH-2/DHCP/REMO UDP.
    pub fn poll(self: *NetStack, stats: *const LiveStats) ControlAction {
        if (!self.isReady()) return .none;

        const now = hw.nowUs();
        @atomicStore(u32, &last_net_poll_ms, @truncate(now / 1000), .release);
        if (self.hasIp()) @atomicStore(u32, &net_online, 1, .release);
        // Retry DHCP every 1.2s until bound
        if (self.dhcp_state != .bound and (now -% self.last_dhcp_us) >= 1_200_000) {
            self.sendDhcp(1);
            self.dhcp_state = .discover_sent;
            self.last_dhcp_us = now;
        }
        // Broadcast discovery beacon every 2.5s once IP is bound (skip during upload)
        if (self.hasIp() and !self.upload.active and (now -% self.last_beacon_us) >= 2_500_000) {
            self.last_beacon_us = now;
            self.sendBeacon(stats);
        }
        // Gratuitous mDNS announcement (remox.local + _ssh._tcp.local) on first IP bind + every 20s
        if (self.hasIp() and !self.upload.active and (!self.mdns_announced or (now -% self.last_mdns_us) >= 20_000_000)) {
            self.mdns_announced = true;
            self.last_mdns_us = now;
            self.sendMdnsAnnouncement();
        }
        // Abort stalled upload after 6 seconds of silence
        if (self.upload.active and (now -% self.upload.last_rx_us) >= 6_000_000) {
            self.upload.active = false;
        }

        // Process up to 16 queued Ethernet frames per poll
        var n: u32 = 0;
        while (n < 16) : (n += 1) {
            const frame = self.eth.pollRx(&self.rx_frame_buf) orelse break;
            if (frame.len < 14) continue;
            const ethertype = std.mem.readInt(u16, frame[12..14], .big);

            if (ethertype == 0x0806 and frame.len >= 42) {
                // ARP
                const arp = frame[14..42];
                const op = std.mem.readInt(u16, arp[6..8], .big);
                if (op == 1 and self.hasIp() and std.mem.eql(u8, arp[24..28], &self.ip)) {
                    var req_mac: [6]u8 = undefined;
                    var req_ip: [4]u8 = undefined;
                    @memcpy(&req_mac, arp[8..14]);
                    @memcpy(&req_ip, arp[14..18]);
                    self.sendArpReply(req_mac, req_ip);
                }
            } else if (ethertype == 0x0800 and frame.len >= 34) {
                // IPv4 (clamp to exact IPv4 total_len so Ethernet trailer padding doesn't pollute TCP/ICMP!)
                const ihl: usize = @as(usize, frame[14] & 0x0F) * 4;
                const ip_total: usize = std.mem.readInt(u16, frame[16..18], .big);
                if (ihl < 20 or ip_total < ihl or 14 + ip_total > frame.len) continue;
                const proto = frame[14 + 9];
                var src_mac: [6]u8 = undefined;
                var src_ip: [4]u8 = undefined;
                var dst_ip: [4]u8 = undefined;
                @memcpy(&src_mac, frame[6..12]);
                @memcpy(&src_ip, frame[14 + 12 .. 14 + 16]);
                @memcpy(&dst_ip, frame[14 + 16 .. 14 + 20]);
                const l4 = frame[14 + ihl .. 14 + ip_total];

                if (proto == 1) {
                    // ICMPv4 Echo Request (ping remox.local!)
                    if (self.hasIp() and std.mem.eql(u8, &dst_ip, &self.ip)) {
                        self.sendIcmpv4Reply(src_mac, src_ip, l4);
                    }
                } else if (proto == 6) {
                    // TCPv4 (SSH-2 port 22!)
                    if (self.hasIp() and std.mem.eql(u8, &dst_ip, &self.ip)) {
                        const z16: [16]u8 = @splat(0);
                        tcp_stack.handleIncoming(&self.eth, self.ip, &self.v6, false, src_mac, src_ip, z16, z16, l4);
                    }
                } else if (proto == 17 and l4.len >= 8) {
                    // UDPv4
                    const src_port = std.mem.readInt(u16, l4[0..2], .big);
                    const dst_port = std.mem.readInt(u16, l4[2..4], .big);
                    const udp_len = std.mem.readInt(u16, l4[4..6], .big);
                    if (udp_len < 8 or udp_len > l4.len) continue;
                    const payload = l4[8..udp_len];

                    if (dst_port == DHCP_CLIENT_PORT) {
                        self.handleDhcpReply(payload);
                    } else if (dst_port == REMO_UDP_PORT) {
                        const act = self.handleRemoUdp(src_mac, src_ip, src_port, payload, stats);
                        if (act != .none) return act;
                    } else if (dst_port == mdns.MDNS_PORT and self.hasIp()) {
                        var mbuf: [512]u8 = undefined;
                        const rep = mdns.handleQuery(payload, src_port, self.ip, &self.v6, &mbuf);
                        if (rep.payload.len > 0) {
                            if (rep.unicast) {
                                self.sendUdp(src_mac, self.ip, src_ip, mdns.MDNS_PORT, src_port, rep.payload);
                            } else {
                                self.sendUdp(mdns.MDNS_MAC_V4, self.ip, mdns.MDNS_IP_V4, mdns.MDNS_PORT, mdns.MDNS_PORT, rep.payload);
                            }
                        }
                    }
                }
            } else if (ethertype == 0x86DD and frame.len >= 54) {
                // IPv6 (Link-Local EUI-64 + SLAAC + NDP + ping6 + mDNSv6 + TCPv6 SSH-2!)
                if ((frame[14] >> 4) != 6) continue;
                const plen: usize = std.mem.readInt(u16, frame[18..20], .big);
                if (54 + plen > frame.len) continue;
                const next_hdr = frame[20];
                var src_mac: [6]u8 = undefined;
                var src_ip6: [16]u8 = undefined;
                var dst_ip6: [16]u8 = undefined;
                @memcpy(&src_mac, frame[6..12]);
                @memcpy(&src_ip6, frame[22..38]);
                @memcpy(&dst_ip6, frame[38..54]);
                const l4 = frame[54 .. 54 + plen];

                const for_me = self.v6.isMyAddr(&dst_ip6) or
                    self.v6.isMySolicitedMulticast(&dst_ip6) or
                    std.mem.eql(u8, &dst_ip6, &ipv6.ALL_NODES_MULTICAST) or
                    std.mem.eql(u8, &dst_ip6, &ipv6.MDNS_MULTICAST_V6);
                if (!for_me) continue;

                self.v6.learnNeighbor(src_ip6, src_mac);

                if (next_hdr == ipv6.PROTO_ICMPV6) {
                    const flen = ipv6.handleIcmpv6(&self.v6, src_mac, src_ip6, l4, &self.tx_frame_buf);
                    if (flen > 0) _ = self.eth.sendFrame(self.tx_frame_buf[0..flen]);
                } else if (next_hdr == ipv6.PROTO_TCP and self.v6.isMyAddr(&dst_ip6)) {
                    const z4: [4]u8 = @splat(0);
                    tcp_stack.handleIncoming(&self.eth, self.ip, &self.v6, true, src_mac, z4, src_ip6, dst_ip6, l4);
                } else if (next_hdr == ipv6.PROTO_UDP and l4.len >= 8) {
                    const src_port = std.mem.readInt(u16, l4[0..2], .big);
                    const dst_port = std.mem.readInt(u16, l4[2..4], .big);
                    const udp_len = std.mem.readInt(u16, l4[4..6], .big);
                    if (udp_len < 8 or udp_len > l4.len) continue;
                    const payload = l4[8..udp_len];
                    if (dst_port == mdns.MDNS_PORT) {
                        var mbuf: [512]u8 = undefined;
                        const rep = mdns.handleQuery(payload, src_port, self.ip, &self.v6, &mbuf);
                        if (rep.payload.len > 0) {
                            if (rep.unicast) {
                                self.sendUdpV6(src_mac, self.v6.srcAddrFor(&src_ip6), src_ip6, mdns.MDNS_PORT, src_port, rep.payload);
                            } else {
                                self.sendUdpV6(ipv6.MDNS_MAC_V6, self.v6.link_local, ipv6.MDNS_MULTICAST_V6, mdns.MDNS_PORT, mdns.MDNS_PORT, rep.payload);
                            }
                        }
                    }
                }
            }
        }

        // Poll SSH-2 sessions & flush dual-stack TCP segments!
        const sctx: shell.ShellCtx = .{
            .ip4 = self.ip,
            .v6 = &self.v6,
            .arm_mhz = stats.arm_mhz,
            .fb_base_addr = stats.fb_base_addr,
            .fb_arm_addr = stats.fb_arm_addr,
            .fb_width = stats.fb_width,
            .fb_height = stats.fb_height,
            .fb_virt_height = stats.fb_virt_height,
            .fb_pitch = stats.fb_pitch,
        };
        const eff_ssh = ssh_srv.pollAll(&tcp_stack, &sctx);
        const eff_http = http_srv.pollAll(&tcp_stack);
        tcp_stack.flush(&self.eth, self.ip, &self.v6);

        const eff = if (eff_ssh != .none) eff_ssh else eff_http;
        return switch (eff) {
            .reboot => .reboot,
            .crash_core0 => .crash_core0,
            .set_app => |m| .{ .set_app = m },
            else => .none,
        };
    }
};
