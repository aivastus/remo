//! Bare-Metal IPv6 + ICMPv6 Neighbor Discovery (NDP) + SLAAC + Echo Reply (ping6!).
//! Automatically configures EUI-64 Link-Local address `fe80::<mac-eui64>` from LAN9514 MAC
//! with zero DHCP required, plus learns global SLAAC prefixes from Router Advertisements!

const std = @import("std");
const hw = @import("hw.zig");

pub const ALL_NODES_MULTICAST: [16]u8 = .{ 0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
pub const MDNS_MULTICAST_V6: [16]u8 = .{ 0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFB };
pub const MDNS_MAC_V6: [6]u8 = .{ 0x33, 0x33, 0x00, 0x00, 0x00, 0xFB };

pub const PROTO_TCP: u8 = 6;
pub const PROTO_UDP: u8 = 17;
pub const PROTO_ICMPV6: u8 = 58;

pub const NeighborEntry = struct {
    valid: bool = false,
    ip: [16]u8 = @splat(0),
    mac: [6]u8 = @splat(0),
    last_seen_us: u64 = 0,
};

pub const Ipv6State = struct {
    mac: [6]u8 = @splat(0),
    link_local: [16]u8 = @splat(0),
    global_ip: [16]u8 = @splat(0),
    has_global: bool = false,
    neighbors: [8]NeighborEntry = @splat(.{}),

    pub fn init(self: *Ipv6State, mac: [6]u8) void {
        self.* = .{};
        self.mac = mac;
        // EUI-64 Link-Local: fe80::(mac0^2)mac1:mac2ff:femac3:mac4mac5
        self.link_local = .{
            0xFE,        0x80,        0x00,        0x00,
            0x00,        0x00,        0x00,        0x00,
            mac[0] ^ 2,  mac[1],      mac[2],      0xFF,
            0xFE,        mac[3],      mac[4],      mac[5],
        };
    }

    pub fn isMyAddr(self: *const Ipv6State, addr: *const [16]u8) bool {
        if (std.mem.eql(u8, addr, &self.link_local)) return true;
        if (self.has_global and std.mem.eql(u8, addr, &self.global_ip)) return true;
        return false;
    }

    pub fn isMySolicitedMulticast(self: *const Ipv6State, addr: *const [16]u8) bool {
        // ff02::1:ffXX:XXXX matching last 24 bits of link_local (same suffix as global_ip!)
        const prefix: [13]u8 = .{ 0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0xFF };
        if (!std.mem.eql(u8, addr[0..13], &prefix)) return false;
        return std.mem.eql(u8, addr[13..16], self.link_local[13..16]);
    }

    pub fn srcAddrFor(self: *const Ipv6State, dst: *const [16]u8) [16]u8 {
        if (dst[0] == 0xFE and (dst[1] & 0xC0) == 0x80) return self.link_local;
        if (dst[0] == 0xFF) return self.link_local;
        if (self.has_global) return self.global_ip;
        return self.link_local;
    }

    pub fn learnNeighbor(self: *Ipv6State, ip: [16]u8, mac: [6]u8) void {
        if (mac[0] == 0 and mac[1] == 0 and mac[2] == 0 and mac[3] == 0 and mac[4] == 0 and mac[5] == 0) return;
        const now = hw.nowUs();
        var oldest_idx: usize = 0;
        var oldest_ts: u64 = std.math.maxInt(u64);
        for (&self.neighbors, 0..) |*e, idx| {
            if (e.valid and std.mem.eql(u8, &e.ip, &ip)) {
                e.mac = mac;
                e.last_seen_us = now;
                return;
            }
            if (!e.valid) {
                e.* = .{ .valid = true, .ip = ip, .mac = mac, .last_seen_us = now };
                return;
            }
            if (e.last_seen_us < oldest_ts) {
                oldest_ts = e.last_seen_us;
                oldest_idx = idx;
            }
        }
        self.neighbors[oldest_idx] = .{ .valid = true, .ip = ip, .mac = mac, .last_seen_us = now };
    }

    pub fn lookupNeighbor(self: *const Ipv6State, ip: [16]u8) ?[6]u8 {
        if (ip[0] == 0xFF) {
            // IPv6 multicast Ethernet mapping: 33:33:ip[12..16]
            return .{ 0x33, 0x33, ip[12], ip[13], ip[14], ip[15] };
        }
        for (self.neighbors) |e| {
            if (e.valid and std.mem.eql(u8, &e.ip, &ip)) return e.mac;
        }
        return null;
    }

    pub fn formatLinkLocal(self: *const Ipv6State, buf: []u8) []const u8 {
        return formatAddr(self.link_local, buf);
    }
};

pub fn formatAddr(a: [16]u8, buf: []u8) []const u8 {
    if (a[0] == 0xFE and a[1] == 0x80 and a[2] == 0 and a[3] == 0 and a[4] == 0 and a[5] == 0 and a[6] == 0 and a[7] == 0) {
        return std.fmt.bufPrint(buf, "fe80::{x}:{x}:{x}:{x}", .{
            std.mem.readInt(u16, a[8..10], .big),
            std.mem.readInt(u16, a[10..12], .big),
            std.mem.readInt(u16, a[12..14], .big),
            std.mem.readInt(u16, a[14..16], .big),
        }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
        std.mem.readInt(u16, a[0..2], .big),
        std.mem.readInt(u16, a[2..4], .big),
        std.mem.readInt(u16, a[4..6], .big),
        std.mem.readInt(u16, a[6..8], .big),
        std.mem.readInt(u16, a[8..10], .big),
        std.mem.readInt(u16, a[10..12], .big),
        std.mem.readInt(u16, a[12..14], .big),
        std.mem.readInt(u16, a[14..16], .big),
    }) catch buf[0..0];
}

/// Standard 16-bit one's complement checksum over IPv6 pseudo-header + upper-layer payload.
pub fn pseudoChecksum(src: [16]u8, dst: [16]u8, next_hdr: u8, payload: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < 16) : (i += 2) {
        sum += (@as(u32, src[i]) << 8) | src[i + 1];
        sum += (@as(u32, dst[i]) << 8) | dst[i + 1];
    }
    const plen: u32 = @intCast(payload.len);
    sum += (plen >> 16) & 0xFFFF;
    sum += plen & 0xFFFF;
    sum += next_hdr;

    i = 0;
    while (i + 1 < payload.len) : (i += 2) {
        sum += (@as(u32, payload[i]) << 8) | payload[i + 1];
    }
    if (i < payload.len) {
        sum += @as(u32, payload[i]) << 8;
    }
    while ((sum >> 16) != 0) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    const res: u16 = @truncate(~sum);
    return res;
}

/// Build an Ethernet + IPv6 frame in `tx_buf`, returning slice length to transmit.
pub fn buildFrame(
    tx_buf: *[1536]u8,
    src_mac: [6]u8,
    dst_mac: [6]u8,
    src_ip: [16]u8,
    dst_ip: [16]u8,
    next_hdr: u8,
    hop_limit: u8,
    payload: []const u8,
) usize {
    if (payload.len > 1460) return 0;
    @memcpy(tx_buf[0..6], &dst_mac);
    @memcpy(tx_buf[6..12], &src_mac);
    tx_buf[12] = 0x86;
    tx_buf[13] = 0xDD; // EtherType IPv6

    const ip6 = tx_buf[14..54];
    ip6[0] = 0x60; // Version 6
    ip6[1] = 0x00;
    ip6[2] = 0x00;
    ip6[3] = 0x00;
    std.mem.writeInt(u16, ip6[4..6], @intCast(payload.len), .big);
    ip6[6] = next_hdr;
    ip6[7] = hop_limit;
    @memcpy(ip6[8..24], &src_ip);
    @memcpy(ip6[24..40], &dst_ip);

    @memcpy(tx_buf[54 .. 54 + payload.len], payload);
    var total = 54 + payload.len;
    if (total < 60) {
        @memset(tx_buf[total..60], 0);
        total = 60;
    }
    return total;
}

/// Handle an incoming ICMPv6 packet (NDP Neighbor Solicitation, Router Advertisement SLAAC, Echo Request).
/// Returns reply Ethernet frame length written into `tx_buf`, or 0 if no reply needed.
pub fn handleIcmpv6(
    st: *Ipv6State,
    src_mac: [6]u8,
    src_ip: [16]u8,
    icmp: []const u8,
    tx_buf: *[1536]u8,
) usize {
    if (icmp.len < 8) return 0;
    const icmp_type = icmp[0];

    switch (icmp_type) {
        128 => {
            // ICMPv6 Echo Request (ping6!) -> send Echo Reply (129)
            if (icmp.len > 1440) return 0;
            var rep: [1440]u8 = undefined;
            @memcpy(rep[0..icmp.len], icmp);
            rep[0] = 129; // Echo Reply
            rep[1] = 0;
            rep[2] = 0;
            rep[3] = 0;
            const my_src = st.srcAddrFor(&src_ip);
            const csum = pseudoChecksum(my_src, src_ip, PROTO_ICMPV6, rep[0..icmp.len]);
            std.mem.writeInt(u16, rep[2..4], csum, .big);
            return buildFrame(tx_buf, st.mac, src_mac, my_src, src_ip, PROTO_ICMPV6, 64, rep[0..icmp.len]);
        },
        135 => {
            // Neighbor Solicitation (NDP): target IP is at bytes [8..24]
            if (icmp.len < 24) return 0;
            const target: *const [16]u8 = icmp[8..24];
            if (!st.isMyAddr(target)) return 0;

            // Build 32-byte Neighbor Advertisement (Type 136) with Target Link-Layer Address option
            var na: [32]u8 = @splat(0);
            na[0] = 136; // Neighbor Advertisement
            na[1] = 0;
            // Flags: Solicited (0x40) | Override (0x20) = 0x60 (unless unspecified src :: -> DAD!)
            const is_unspec = std.mem.allEqual(u8, &src_ip, 0);
            na[4] = if (is_unspec) 0x20 else 0x60;
            @memcpy(na[8..24], target);
            // Option Type 2 = Target Link-Layer Address, Length 1 (= 8 bytes)
            na[24] = 2;
            na[25] = 1;
            @memcpy(na[26..32], &st.mac);

            const dst_ip = if (is_unspec) ALL_NODES_MULTICAST else src_ip;
            const dst_mac = if (is_unspec) [6]u8{ 0x33, 0x33, 0x00, 0x00, 0x00, 0x01 } else src_mac;
            const csum = pseudoChecksum(target.*, dst_ip, PROTO_ICMPV6, &na);
            std.mem.writeInt(u16, na[2..4], csum, .big);
            return buildFrame(tx_buf, st.mac, dst_mac, target.*, dst_ip, PROTO_ICMPV6, 255, &na);
        },
        134 => {
            // Router Advertisement (SLAAC): scan options starting at offset 16 for Prefix Information (type 3)
            if (icmp.len < 16) return 0;
            var off: usize = 16;
            while (off + 2 <= icmp.len) {
                const opt_type = icmp[off];
                const opt_len_8 = icmp[off + 1];
                if (opt_len_8 == 0) break;
                const opt_bytes = @as(usize, opt_len_8) * 8;
                if (off + opt_bytes > icmp.len) break;
                if (opt_type == 3 and opt_bytes >= 32) {
                    const prefix_len = icmp[off + 2];
                    const flags = icmp[off + 3];
                    // Autonomous flag (A=0x40) and /64 prefix
                    if (prefix_len == 64 and (flags & 0x40) != 0) {
                        @memcpy(st.global_ip[0..8], icmp[off + 16 .. off + 24]);
                        @memcpy(st.global_ip[8..16], st.link_local[8..16]);
                        st.has_global = true;
                    }
                }
                off += opt_bytes;
            }
            return 0;
        },
        else => return 0,
    }
}
