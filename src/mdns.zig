//! Bare-Metal mDNS (RFC 6762) + DNS-SD (RFC 6763) Responder ("Zero-Config Bonjour/Avahi"!).
//! Automatically advertises:
//!   - `remox.local`       -> A (IPv4) & AAAA (IPv6 link-local + SLAAC)
//!   - `_ssh._tcp.local`   -> PTR -> `remox._ssh._tcp.local` (SRV port 22 + TXT + A/AAAA)
//! Works out of the box on macOS, Linux (Avahi), and Windows — just run `ssh remox@remox.local`!

const std = @import("std");
const ipv6 = @import("ipv6.zig");

pub const MDNS_PORT: u16 = 5353;
pub const MDNS_IP_V4: [4]u8 = .{ 224, 0, 0, 251 };
pub const MDNS_MAC_V4: [6]u8 = .{ 0x01, 0x00, 0x5E, 0x00, 0x00, 0xFB };

const TYPE_A: u16 = 1;
const TYPE_PTR: u16 = 12;
const TYPE_TXT: u16 = 16;
const TYPE_AAAA: u16 = 28;
const TYPE_SRV: u16 = 33;
const TYPE_ANY: u16 = 255;

const CLASS_IN: u16 = 1;
const CLASS_IN_FLUSH: u16 = 0x8001;

const TTL_SEC: u32 = 120;

const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    fn putU8(self: *Writer, v: u8) bool {
        if (self.pos + 1 > self.buf.len) return false;
        self.buf[self.pos] = v;
        self.pos += 1;
        return true;
    }

    fn putU16(self: *Writer, v: u16) bool {
        if (self.pos + 2 > self.buf.len) return false;
        std.mem.writeInt(u16, self.buf[self.pos..][0..2], v, .big);
        self.pos += 2;
        return true;
    }

    fn putU32(self: *Writer, v: u32) bool {
        if (self.pos + 4 > self.buf.len) return false;
        std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .big);
        self.pos += 4;
        return true;
    }

    fn putSlice(self: *Writer, s: []const u8) bool {
        if (self.pos + s.len > self.buf.len) return false;
        @memcpy(self.buf[self.pos .. self.pos + s.len], s);
        self.pos += s.len;
        return true;
    }

    fn putDnsName(self: *Writer, labels: []const []const u8) bool {
        for (labels) |lbl| {
            if (!self.putU8(@intCast(lbl.len))) return false;
            if (!self.putSlice(lbl)) return false;
        }
        return self.putU8(0);
    }

    fn putRecordHeader(self: *Writer, name: []const []const u8, rtype: u16, rclass: u16, ttl: u32, rdlen: u16) bool {
        if (!self.putDnsName(name)) return false;
        if (!self.putU16(rtype)) return false;
        if (!self.putU16(rclass)) return false;
        if (!self.putU32(ttl)) return false;
        return self.putU16(rdlen);
    }
};

const NAME_HOST = [_][]const u8{ "remox", "local" };
const NAME_SSH_SVC = [_][]const u8{ "_ssh", "_tcp", "local" };
const NAME_SSH_INST = [_][]const u8{ "remox", "_ssh", "_tcp", "local" };
const NAME_DNS_SD = [_][]const u8{ "_services", "_dns-sd", "_udp", "local" };

fn dnsNameWireLen(labels: []const []const u8) u16 {
    var total: u16 = 1; // trailing 0
    for (labels) |l| total += 1 + @as(u16, @intCast(l.len));
    return total;
}

fn appendA(w: *Writer, ipv4: [4]u8) u16 {
    if (ipv4[0] == 0) return 0;
    if (!w.putRecordHeader(&NAME_HOST, TYPE_A, CLASS_IN_FLUSH, TTL_SEC, 4)) return 0;
    if (!w.putSlice(&ipv4)) return 0;
    return 1;
}

fn appendAAAA(w: *Writer, v6: *const ipv6.Ipv6State) u16 {
    var cnt: u16 = 0;
    if (w.putRecordHeader(&NAME_HOST, TYPE_AAAA, CLASS_IN_FLUSH, TTL_SEC, 16) and w.putSlice(&v6.link_local)) {
        cnt += 1;
    }
    if (v6.has_global) {
        if (w.putRecordHeader(&NAME_HOST, TYPE_AAAA, CLASS_IN_FLUSH, TTL_SEC, 16) and w.putSlice(&v6.global_ip)) {
            cnt += 1;
        }
    }
    return cnt;
}

fn appendSshPtr(w: *Writer) u16 {
    const rlen = dnsNameWireLen(&NAME_SSH_INST);
    if (!w.putRecordHeader(&NAME_SSH_SVC, TYPE_PTR, CLASS_IN, TTL_SEC, rlen)) return 0;
    if (!w.putDnsName(&NAME_SSH_INST)) return 0;
    return 1;
}

fn appendServicesPtr(w: *Writer) u16 {
    const rlen = dnsNameWireLen(&NAME_SSH_SVC);
    if (!w.putRecordHeader(&NAME_DNS_SD, TYPE_PTR, CLASS_IN, TTL_SEC, rlen)) return 0;
    if (!w.putDnsName(&NAME_SSH_SVC)) return 0;
    return 1;
}

fn appendSshSrv(w: *Writer) u16 {
    const rlen: u16 = 6 + dnsNameWireLen(&NAME_HOST);
    if (!w.putRecordHeader(&NAME_SSH_INST, TYPE_SRV, CLASS_IN_FLUSH, TTL_SEC, rlen)) return 0;
    if (!w.putU16(0)) return 0; // priority
    if (!w.putU16(0)) return 0; // weight
    if (!w.putU16(22)) return 0; // SSH port 22!
    if (!w.putDnsName(&NAME_HOST)) return 0;
    return 1;
}

fn appendSshTxt(w: *Writer) u16 {
    const txt = "os=REMOX";
    if (!w.putRecordHeader(&NAME_SSH_INST, TYPE_TXT, CLASS_IN_FLUSH, TTL_SEC, 1 + txt.len)) return 0;
    if (!w.putU8(txt.len)) return 0;
    if (!w.putSlice(txt)) return 0;
    return 1;
}

/// Decode a DNS name (supporting compression pointers!) into lowercase dot-separated ASCII in `out`.
fn decodeDnsName(pkt: []const u8, start_off: usize, out: []u8) ?struct { name: []const u8, next_off: usize } {
    var off = start_off;
    var next_off: ?usize = null;
    var out_pos: usize = 0;
    var jumps: u32 = 0;

    while (off < pkt.len and jumps < 16) {
        const len = pkt[off];
        if (len == 0) {
            if (next_off == null) next_off = off + 1;
            return .{ .name = out[0..out_pos], .next_off = next_off.? };
        }
        if ((len & 0xC0) == 0xC0) {
            if (off + 1 >= pkt.len) return null;
            if (next_off == null) next_off = off + 2;
            const ptr: usize = (@as(usize, len & 0x3F) << 8) | pkt[off + 1];
            if (ptr >= pkt.len) return null;
            off = ptr;
            jumps += 1;
            continue;
        }
        off += 1;
        if (off + len > pkt.len) return null;
        if (out_pos > 0) {
            if (out_pos >= out.len) return null;
            out[out_pos] = '.';
            out_pos += 1;
        }
        if (out_pos + len > out.len) return null;
        for (pkt[off .. off + len]) |c| {
            out[out_pos] = std.ascii.toLower(c);
            out_pos += 1;
        }
        off += len;
    }
    return null;
}

/// Build an unsolicited gratuitous mDNS announcement advertising `remox.local` (A + AAAA) & `_ssh._tcp.local`!
pub fn buildAnnouncement(out: []u8, ipv4: [4]u8, v6: *const ipv6.Ipv6State) []const u8 {
    if (out.len < 64) return out[0..0];
    var w: Writer = .{ .buf = out, .pos = 12 };
    var ancount: u16 = 0;
    ancount += appendA(&w, ipv4);
    ancount += appendAAAA(&w, v6);
    ancount += appendSshPtr(&w);
    ancount += appendSshSrv(&w);
    ancount += appendSshTxt(&w);

    // DNS Header: ID=0, Flags=0x8400 (QR=1, AA=1), QD=0, AN=ancount, NS=0, AR=0
    @memset(out[0..12], 0);
    std.mem.writeInt(u16, out[2..4], 0x8400, .big);
    std.mem.writeInt(u16, out[6..8], ancount, .big);
    return out[0..w.pos];
}

pub const MdnsReply = struct {
    payload: []const u8 = &.{},
    unicast: bool = false,
};

/// Parse an incoming mDNS query on UDP port 5353 and construct a standards-compliant RFC 6762 reply!
pub fn handleQuery(
    pkt: []const u8,
    src_port: u16,
    ipv4: [4]u8,
    v6: *const ipv6.Ipv6State,
    out: []u8,
) MdnsReply {
    if (pkt.len < 12 or out.len < 512) return .{};
    const flags = std.mem.readInt(u16, pkt[2..4], .big);
    if ((flags & 0x8000) != 0) return .{}; // Ignore responses, only handle queries!

    const qdcount = std.mem.readInt(u16, pkt[4..6], .big);
    if (qdcount == 0 or qdcount > 16) return .{};

    var want_a = false;
    var want_aaaa = false;
    var want_ssh_ptr = false;
    var want_srv_ptr = false;
    var want_ssh_srv = false;
    var want_ssh_txt = false;
    var want_unicast = (src_port != MDNS_PORT);

    var off: usize = 12;
    var q: u16 = 0;
    var name_buf: [128]u8 = undefined;
    while (q < qdcount and off < pkt.len) : (q += 1) {
        const dec = decodeDnsName(pkt, off, &name_buf) orelse break;
        off = dec.next_off;
        if (off + 4 > pkt.len) break;
        const qtype = std.mem.readInt(u16, pkt[off..][0..2], .big);
        const qclass = std.mem.readInt(u16, pkt[off + 2 ..][0..2], .big);
        off += 4;

        if ((qclass & 0x8000) != 0) want_unicast = true;

        if (std.mem.eql(u8, dec.name, "remox.local")) {
            if (qtype == TYPE_A or qtype == TYPE_ANY) want_a = true;
            if (qtype == TYPE_AAAA or qtype == TYPE_ANY) want_aaaa = true;
        } else if (std.mem.eql(u8, dec.name, "_ssh._tcp.local")) {
            if (qtype == TYPE_PTR or qtype == TYPE_ANY) {
                want_ssh_ptr = true;
                want_ssh_srv = true;
                want_ssh_txt = true;
                want_a = true;
                want_aaaa = true;
            }
        } else if (std.mem.eql(u8, dec.name, "_services._dns-sd._udp.local")) {
            if (qtype == TYPE_PTR or qtype == TYPE_ANY) want_srv_ptr = true;
        } else if (std.mem.eql(u8, dec.name, "remox._ssh._tcp.local")) {
            if (qtype == TYPE_SRV or qtype == TYPE_ANY) {
                want_ssh_srv = true;
                want_a = true;
                want_aaaa = true;
            }
            if (qtype == TYPE_TXT or qtype == TYPE_ANY) want_ssh_txt = true;
        }
    }

    if (!want_a and !want_aaaa and !want_ssh_ptr and !want_srv_ptr and !want_ssh_srv and !want_ssh_txt) {
        return .{};
    }

    var w: Writer = .{ .buf = out, .pos = 12 };
    var ancount: u16 = 0;
    if (want_a) ancount += appendA(&w, ipv4);
    if (want_aaaa) ancount += appendAAAA(&w, v6);
    if (want_ssh_ptr) ancount += appendSshPtr(&w);
    if (want_srv_ptr) ancount += appendServicesPtr(&w);
    if (want_ssh_srv) ancount += appendSshSrv(&w);
    if (want_ssh_txt) ancount += appendSshTxt(&w);
    if (ancount == 0) return .{};

    @memset(out[0..12], 0);
    // For legacy unicast queries (non-5353 port), echo Transaction ID; for mDNS use 0
    if (src_port != MDNS_PORT) {
        out[0] = pkt[0];
        out[1] = pkt[1];
    }
    std.mem.writeInt(u16, out[2..4], 0x8400, .big); // QR=1, AA=1
    std.mem.writeInt(u16, out[6..8], ancount, .big);
    return .{ .payload = out[0..w.pos], .unicast = want_unicast };
}
