//! Bare-Metal Dual-Stack (IPv4 + IPv6) RFC 793 TCP Server Stack!
//! Supports 4 concurrent connections with 8 KB RX/TX buffers, MSS negotiation,
//! sliding window ACK tracking, automatic retransmission, and clean FIN/RST teardown.

const std = @import("std");
const hw = @import("hw.zig");
const usb_eth = @import("usb_eth.zig");
const ipv6 = @import("ipv6.zig");

pub const MAX_CONNS: usize = 6;
pub const BUF_SIZE: usize = 32768;
pub const MAX_SEG_DATA: usize = 1360;
pub const SSH_PORT: u16 = 22;
pub const HTTP_PORT: u16 = 80;

const FLAG_FIN: u8 = 0x01;
const FLAG_SYN: u8 = 0x02;
const FLAG_RST: u8 = 0x04;
const FLAG_PSH: u8 = 0x08;
const FLAG_ACK: u8 = 0x10;

pub const TcpState = enum {
    closed,
    syn_rcvd,
    established,
    fin_wait_1,
    close_wait,
    last_ack,
};

pub const TcpConn = struct {
    state: TcpState = .closed,
    is_v6: bool = false,
    remote_mac: [6]u8 = @splat(0),
    remote_ip4: [4]u8 = @splat(0),
    remote_ip6: [16]u8 = @splat(0),
    local_ip6: [16]u8 = @splat(0),
    local_port: u16 = 0,
    remote_port: u16 = 0,

    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    rcv_nxt: u32 = 0,

    rx_buf: [BUF_SIZE]u8 = undefined,
    rx_len: usize = 0,

    tx_buf: [BUF_SIZE]u8 = undefined,
    tx_len: usize = 0,
    tx_sent: usize = 0,

    fin_queued: bool = false,
    just_accepted: bool = false,
    last_tx_us: u64 = 0,
    last_rx_us: u64 = 0,
    rtx_count: u8 = 0,

    pub fn rxSlice(self: *const TcpConn) []const u8 {
        return self.rx_buf[0..self.rx_len];
    }

    pub fn consumeRx(self: *TcpConn, n: usize) void {
        const k = @min(n, self.rx_len);
        if (k == 0) return;
        const rem = self.rx_len - k;
        if (rem > 0) std.mem.copyForwards(u8, self.rx_buf[0..rem], self.rx_buf[k..self.rx_len]);
        self.rx_len = rem;
    }

    pub fn txFree(self: *const TcpConn) usize {
        return BUF_SIZE - self.tx_len;
    }

    pub fn writeTx(self: *TcpConn, data: []const u8) usize {
        const n = @min(data.len, BUF_SIZE - self.tx_len);
        if (n > 0) {
            @memcpy(self.tx_buf[self.tx_len .. self.tx_len + n], data[0..n]);
            self.tx_len += n;
        }
        return n;
    }

    pub fn close(self: *TcpConn) void {
        self.fin_queued = true;
    }

    pub fn reset(self: *TcpConn) void {
        self.state = .closed;
        self.rx_len = 0;
        self.tx_len = 0;
        self.tx_sent = 0;
        self.fin_queued = false;
        self.just_accepted = false;
    }
};

pub const TcpStack = struct {
    conns: [MAX_CONNS]TcpConn = @splat(.{}),
    ip_id: u16 = 0x4000,
    tx_frame: [1536]u8 = undefined,

    /// Zero-bloat runtime initializer so `var tcp_stack: TcpStack = undefined` lives in .bss (saves 790 KB in kernel.img!).
    pub fn init(self: *TcpStack) void {
        self.ip_id = 0x4000;
        for (&self.conns) |*c| {
            c.state = .closed;
            c.is_v6 = false;
            @memset(&c.remote_mac, 0);
            @memset(&c.remote_ip4, 0);
            @memset(&c.remote_ip6, 0);
            @memset(&c.local_ip6, 0);
            c.local_port = 0;
            c.remote_port = 0;
            c.snd_una = 0;
            c.snd_nxt = 0;
            c.rcv_nxt = 0;
            c.rx_len = 0;
            c.tx_len = 0;
            c.tx_sent = 0;
            c.fin_queued = false;
            c.just_accepted = false;
            c.last_tx_us = 0;
            c.last_rx_us = 0;
            c.rtx_count = 0;
        }
    }

    fn ipv4Checksum(hdr: []const u8) u16 {
        var sum: u32 = 0;
        var i: usize = 0;
        while (i + 1 < hdr.len) : (i += 2) {
            sum += (@as(u32, hdr[i]) << 8) | hdr[i + 1];
        }
        while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        return @truncate(~sum);
    }

    fn tcpChecksumV4(src: [4]u8, dst: [4]u8, seg: []const u8) u16 {
        var sum: u32 = 0;
        sum += (@as(u32, src[0]) << 8) | src[1];
        sum += (@as(u32, src[2]) << 8) | src[3];
        sum += (@as(u32, dst[0]) << 8) | dst[1];
        sum += (@as(u32, dst[2]) << 8) | dst[3];
        sum += 6; // TCP protocol
        sum += @as(u32, @intCast(seg.len));
        var i: usize = 0;
        while (i + 1 < seg.len) : (i += 2) {
            sum += (@as(u32, seg[i]) << 8) | seg[i + 1];
        }
        if (i < seg.len) sum += @as(u32, seg[i]) << 8;
        while ((sum >> 16) != 0) sum = (sum & 0xFFFF) + (sum >> 16);
        return @truncate(~sum);
    }

    fn sendSegment(
        self: *TcpStack,
        eth: *usb_eth.UsbEth,
        my_ip4: [4]u8,
        v6: *const ipv6.Ipv6State,
        c: *const TcpConn,
        seq: u32,
        ack: u32,
        flags: u8,
        payload: []const u8,
    ) void {
        const include_mss = (flags & FLAG_SYN) != 0;
        const tcp_hdr_len: usize = if (include_mss) 24 else 20;
        const seg_len: usize = tcp_hdr_len + payload.len;
        if (seg_len > 1440) return;

        var seg: [1440]u8 = undefined;
        std.mem.writeInt(u16, seg[0..2], c.local_port, .big);
        std.mem.writeInt(u16, seg[2..4], c.remote_port, .big);
        std.mem.writeInt(u32, seg[4..8], seq, .big);
        std.mem.writeInt(u32, seg[8..12], ack, .big);
        seg[12] = @as(u8, @intCast(tcp_hdr_len / 4)) << 4;
        seg[13] = flags;
        const win: u16 = @intCast(@min(BUF_SIZE - c.rx_len, 65535));
        std.mem.writeInt(u16, seg[14..16], win, .big);
        seg[16] = 0;
        seg[17] = 0;
        seg[18] = 0;
        seg[19] = 0;
        if (include_mss) {
            seg[20] = 2; // MSS option
            seg[21] = 4;
            std.mem.writeInt(u16, seg[22..24], MAX_SEG_DATA, .big);
        }
        if (payload.len > 0) {
            @memcpy(seg[tcp_hdr_len .. tcp_hdr_len + payload.len], payload);
        }

        if (c.is_v6) {
            const csum = ipv6.pseudoChecksum(c.local_ip6, c.remote_ip6, ipv6.PROTO_TCP, seg[0..seg_len]);
            std.mem.writeInt(u16, seg[16..18], csum, .big);
            const flen = ipv6.buildFrame(&self.tx_frame, v6.mac, c.remote_mac, c.local_ip6, c.remote_ip6, ipv6.PROTO_TCP, 64, seg[0..seg_len]);
            if (flen > 0) _ = eth.sendFrame(self.tx_frame[0..flen]);
        } else {
            const csum = tcpChecksumV4(my_ip4, c.remote_ip4, seg[0..seg_len]);
            std.mem.writeInt(u16, seg[16..18], csum, .big);

            @memcpy(self.tx_frame[0..6], &c.remote_mac);
            @memcpy(self.tx_frame[6..12], &eth.mac);
            self.tx_frame[12] = 0x08;
            self.tx_frame[13] = 0x00;

            const ip_len: u16 = @intCast(20 + seg_len);
            const ip = self.tx_frame[14..34];
            ip[0] = 0x45;
            ip[1] = 0x00;
            std.mem.writeInt(u16, ip[2..4], ip_len, .big);
            std.mem.writeInt(u16, ip[4..6], self.ip_id, .big);
            self.ip_id +%= 1;
            ip[6] = 0x40;
            ip[7] = 0x00;
            ip[8] = 64;
            ip[9] = 6; // TCP
            ip[10] = 0;
            ip[11] = 0;
            @memcpy(ip[12..16], &my_ip4);
            @memcpy(ip[16..20], &c.remote_ip4);
            std.mem.writeInt(u16, ip[10..12], ipv4Checksum(ip), .big);

            @memcpy(self.tx_frame[34 .. 34 + seg_len], seg[0..seg_len]);
            var total = 34 + seg_len;
            if (total < 60) {
                @memset(self.tx_frame[total..60], 0);
                total = 60;
            }
            _ = eth.sendFrame(self.tx_frame[0..total]);
        }
    }

    fn findConn(
        self: *TcpStack,
        is_v6: bool,
        src_ip4: [4]u8,
        src_ip6: [16]u8,
        src_port: u16,
        dst_port: u16,
    ) ?usize {
        for (&self.conns, 0..) |*c, idx| {
            if (c.state == .closed) continue;
            if (c.is_v6 != is_v6 or c.remote_port != src_port or c.local_port != dst_port) continue;
            if (is_v6) {
                if (std.mem.eql(u8, &c.remote_ip6, &src_ip6)) return idx;
            } else {
                if (std.mem.eql(u8, &c.remote_ip4, &src_ip4)) return idx;
            }
        }
        return null;
    }

    fn allocConn(self: *TcpStack) ?usize {
        for (&self.conns, 0..) |*c, idx| {
            if (c.state == .closed) return idx;
        }
        return null;
    }

    pub fn handleIncoming(
        self: *TcpStack,
        eth: *usb_eth.UsbEth,
        my_ip4: [4]u8,
        v6: *const ipv6.Ipv6State,
        is_v6: bool,
        src_mac: [6]u8,
        src_ip4: [4]u8,
        src_ip6: [16]u8,
        dst_ip6: [16]u8,
        tcp_seg: []const u8,
    ) void {
        if (tcp_seg.len < 20) return;
        const src_port = std.mem.readInt(u16, tcp_seg[0..2], .big);
        const dst_port = std.mem.readInt(u16, tcp_seg[2..4], .big);
        const seq = std.mem.readInt(u32, tcp_seg[4..8], .big);
        const ack = std.mem.readInt(u32, tcp_seg[8..12], .big);
        const hdr_len: usize = @as(usize, tcp_seg[12] >> 4) * 4;
        const flags = tcp_seg[13];
        if (hdr_len < 20 or hdr_len > tcp_seg.len) return;
        const data = tcp_seg[hdr_len..];

        const now = hw.nowUs();

        if (self.findConn(is_v6, src_ip4, src_ip6, src_port, dst_port)) |idx| {
            const c = &self.conns[idx];
            c.remote_mac = src_mac;
            c.last_rx_us = now;

            if ((flags & FLAG_RST) != 0) {
                c.reset();
                return;
            }

            // Duplicate SYN on existing SYN_RCVD -> re-send SYN|ACK
            if ((flags & FLAG_SYN) != 0 and c.state == .syn_rcvd) {
                self.sendSegment(eth, my_ip4, v6, c, c.snd_una, c.rcv_nxt, FLAG_SYN | FLAG_ACK, &.{});
                c.last_tx_us = now;
                return;
            }

            // Process ACK
            if ((flags & FLAG_ACK) != 0) {
                if (c.state == .syn_rcvd and ack == c.snd_nxt) {
                    c.snd_una = ack;
                    c.state = .established;
                    c.just_accepted = true;
                    c.rtx_count = 0;
                } else if (c.state == .established or c.state == .fin_wait_1 or c.state == .close_wait or c.state == .last_ack) {
                    const acked = ack -% c.snd_una;
                    if (acked > 0 and acked <= @as(u32, @intCast(c.tx_sent + 1))) {
                        const data_acked: usize = @min(@as(usize, acked), c.tx_sent);
                        if (data_acked > 0) {
                            const rem = c.tx_len - data_acked;
                            if (rem > 0) std.mem.copyForwards(u8, c.tx_buf[0..rem], c.tx_buf[data_acked..c.tx_len]);
                            c.tx_len = rem;
                            c.tx_sent -= data_acked;
                            c.snd_una +%= @intCast(data_acked);
                            c.rtx_count = 0;
                        }
                        if ((c.state == .fin_wait_1 or c.state == .last_ack) and ack == c.snd_nxt) {
                            c.snd_una = ack;
                            c.reset();
                            return;
                        }
                    }
                }
            }

            // Process in-order payload bytes
            var need_ack = false;
            if (data.len > 0 and (c.state == .established or c.state == .fin_wait_1)) {
                if (seq == c.rcv_nxt) {
                    const space = BUF_SIZE - c.rx_len;
                    const take = @min(data.len, space);
                    if (take > 0) {
                        @memcpy(c.rx_buf[c.rx_len .. c.rx_len + take], data[0..take]);
                        c.rx_len += take;
                        c.rcv_nxt +%= @intCast(take);
                    }
                    need_ack = true;
                } else {
                    // Out-of-order or duplicate -> send immediate duplicate ACK
                    need_ack = true;
                }
            }

            // Process FIN
            if ((flags & FLAG_FIN) != 0) {
                if (seq +% @as(u32, @intCast(data.len)) == c.rcv_nxt) {
                    c.rcv_nxt +%= 1;
                    if (c.state == .fin_wait_1) {
                        self.sendSegment(eth, my_ip4, v6, c, c.snd_nxt, c.rcv_nxt, FLAG_ACK, &.{});
                        c.reset();
                        return;
                    } else {
                        c.state = .last_ack;
                        self.sendSegment(eth, my_ip4, v6, c, c.snd_nxt, c.rcv_nxt, FLAG_FIN | FLAG_ACK, &.{});
                        c.snd_nxt +%= 1;
                        c.last_tx_us = now;
                        return;
                    }
                }
            }

            if (need_ack) {
                self.sendSegment(eth, my_ip4, v6, c, c.snd_nxt, c.rcv_nxt, FLAG_ACK, &.{});
            }
            return;
        }

        // New incoming connection on listening ports (SSH Port 22 & Direct HTTP Stream Port 80!)
        if ((flags & FLAG_SYN) != 0 and (flags & FLAG_ACK) == 0 and (dst_port == SSH_PORT or dst_port == HTTP_PORT)) {
            const slot = self.allocConn() orelse return;
            const c = &self.conns[slot];
            c.reset();
            c.state = .syn_rcvd;
            c.is_v6 = is_v6;
            c.remote_mac = src_mac;
            c.remote_ip4 = src_ip4;
            c.remote_ip6 = src_ip6;
            c.local_ip6 = dst_ip6;
            c.local_port = dst_port;
            c.remote_port = src_port;
            c.rcv_nxt = seq +% 1;
            const isn: u32 = @truncate((now *% 2654435761) ^ (@as(u32, src_port) << 16));
            c.snd_una = isn;
            c.snd_nxt = isn +% 1;
            c.last_rx_us = now;
            c.last_tx_us = now;
            self.sendSegment(eth, my_ip4, v6, c, isn, c.rcv_nxt, FLAG_SYN | FLAG_ACK, &.{});
            return;
        }

        // Send RST for unknown non-RST packets
        if ((flags & FLAG_RST) == 0) {
            var tmp: TcpConn = .{
                .is_v6 = is_v6,
                .remote_mac = src_mac,
                .remote_ip4 = src_ip4,
                .remote_ip6 = src_ip6,
                .local_ip6 = dst_ip6,
                .local_port = dst_port,
                .remote_port = src_port,
            };
            if ((flags & FLAG_ACK) != 0) {
                self.sendSegment(eth, my_ip4, v6, &tmp, ack, 0, FLAG_RST, &.{});
            } else {
                const r_ack = seq +% @as(u32, @intCast(data.len)) +% @as(u32, if ((flags & (FLAG_SYN | FLAG_FIN)) != 0) 1 else 0);
                self.sendSegment(eth, my_ip4, v6, &tmp, 0, r_ack, FLAG_RST | FLAG_ACK, &.{});
            }
        }
    }

    /// Flush queued TX data, handle retransmissions & idle timeouts across all connections.
    pub fn flush(self: *TcpStack, eth: *usb_eth.UsbEth, my_ip4: [4]u8, v6: *const ipv6.Ipv6State) void {
        const now = hw.nowUs();
        for (&self.conns) |*c| {
            if (c.state == .closed) continue;

            // Idle timeout (15 minutes)
            if (now -% c.last_rx_us > 900_000_000) {
                c.reset();
                continue;
            }

            if (c.state == .established) {
                // Send any unsent buffered TX data (up to 8 MSS = 10.8 KB burst per poll for full line speed!)
                var burst: u32 = 0;
                while (c.tx_sent < c.tx_len and burst < 8) : (burst += 1) {
                    const chunk = @min(c.tx_len - c.tx_sent, MAX_SEG_DATA);
                    const seg_seq = c.snd_una +% @as(u32, @intCast(c.tx_sent));
                    self.sendSegment(eth, my_ip4, v6, c, seg_seq, c.rcv_nxt, FLAG_ACK | FLAG_PSH, c.tx_buf[c.tx_sent .. c.tx_sent + chunk]);
                    c.tx_sent += chunk;
                    c.snd_nxt = c.snd_una +% @as(u32, @intCast(c.tx_sent));
                    c.last_tx_us = now;
                }

                // Initiate FIN once all queued TX bytes are ACKed!
                if (c.fin_queued and c.tx_len == 0) {
                    c.state = .fin_wait_1;
                    self.sendSegment(eth, my_ip4, v6, c, c.snd_nxt, c.rcv_nxt, FLAG_FIN | FLAG_ACK, &.{});
                    c.snd_nxt +%= 1;
                    c.last_tx_us = now;
                    continue;
                }
            }

            // Retransmission timer (250 ms) for unACKed data or SYN/FIN
            const unacked = (c.state == .syn_rcvd or c.state == .fin_wait_1 or c.state == .last_ack or c.tx_sent > 0);
            if (unacked and (now -% c.last_tx_us) >= 250_000) {
                if (c.rtx_count >= 12) {
                    c.reset();
                    continue;
                }
                c.rtx_count += 1;
                c.last_tx_us = now;
                if (c.state == .syn_rcvd) {
                    self.sendSegment(eth, my_ip4, v6, c, c.snd_una, c.rcv_nxt, FLAG_SYN | FLAG_ACK, &.{});
                } else if (c.state == .fin_wait_1 or c.state == .last_ack) {
                    self.sendSegment(eth, my_ip4, v6, c, c.snd_una, c.rcv_nxt, FLAG_FIN | FLAG_ACK, &.{});
                } else if (c.tx_sent > 0) {
                    const chunk = @min(c.tx_sent, MAX_SEG_DATA);
                    self.sendSegment(eth, my_ip4, v6, c, c.snd_una, c.rcv_nxt, FLAG_ACK | FLAG_PSH, c.tx_buf[0..chunk]);
                }
            }
        }
    }
};
