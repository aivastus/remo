//! REMO-NET v1 authenticated datagrams. The inner REMO packet stays unchanged.
//! All counters are big endian. One fresh boot nonce per NetStack initialization.
//! Authentication only: packet contents are visible on the development LAN.
const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Tag = [Hmac.mac_length]u8;
const magic = "RN01";
pub const overhead = 16 + @sizeOf(Tag);
pub const Request = struct { header: [16]u8, body: []const u8 };

fn mac(key: *const [32]u8, domain: []const u8, prefix: []const u8, bytes: []const u8) Tag {
    var h = Hmac.init(key);
    h.update(domain);
    h.update(prefix);
    h.update(bytes);
    var tag: Tag = undefined;
    h.final(&tag);
    return tag;
}

const Window = struct {
    id: u32 = 0,
    top: u64 = 0,
    seen: u64 = 0,
    fn accept(self: *Window, seq: u64) bool {
        if (seq == 0) return false;
        if (seq > self.top) {
            const delta = seq - self.top;
            self.seen = if (delta >= 64) 0 else self.seen << @intCast(delta);
            self.top = seq;
        }
        const offset = self.top - seq;
        if (offset >= 64) return false;
        const bit = @as(u64, 1) << @intCast(offset);
        if (self.seen & bit != 0) return false;
        self.seen |= bit;
        return true;
    }
};

pub const Server = struct {
    key: [32]u8,
    boot: [16]u8,
    issued: u32 = 0,
    retired: u32 = 0,
    // Move the most recently active socket to the front. Only authenticated
    // requests may allocate slots, so discovery cannot evict a running transfer.
    clients: [8]Window = @splat(.{}),

    pub fn hello(self: *Server, packet: []const u8) ?[72]u8 {
        if (packet.len != 24 or !std.mem.eql(u8, packet[0..8], magic ++ "\x00\x00\x00\x00")) return null;
        if (self.issued == std.math.maxInt(u32)) return null;
        self.issued += 1;
        var reply: [72]u8 = undefined;
        @memcpy(reply[0..4], magic);
        std.mem.writeInt(u32, reply[4..8], self.issued, .big);
        @memcpy(reply[8..24], &self.boot);
        @memcpy(reply[24..40], packet[8..24]);
        reply[40..].* = mac(&self.key, "hello", "", reply[0..40]);
        return reply;
    }

    pub fn open(self: *Server, packet: []const u8) ?Request {
        if (packet.len < overhead + 8 or packet.len > 1472 or !std.mem.eql(u8, packet[0..4], magic)) return null;
        const id = std.mem.readInt(u32, packet[4..8], .big);
        const seq = std.mem.readInt(u64, packet[8..16], .big);
        if (id == 0 or id > self.issued or seq == 0) return null;
        const end = packet.len - @sizeOf(Tag);
        const expected = mac(&self.key, "request", &self.boot, packet[0..end]);
        if (!std.crypto.timing_safe.eql(Tag, expected, packet[end..][0..32].*)) return null;
        var index: usize = 0;
        while (index < self.clients.len and self.clients[index].id != id) index += 1;
        if (index == self.clients.len) {
            if (id <= self.retired) return null;
            index -= 1;
            self.retired = @max(self.retired, self.clients[index].id);
            self.clients[index] = .{ .id = id };
        }
        if (!self.clients[index].accept(seq)) return null;
        const current = self.clients[index];
        while (index != 0) : (index -= 1) self.clients[index] = self.clients[index - 1];
        self.clients[0] = current;
        return .{ .header = packet[0..16].*, .body = packet[16..end] };
    }

    pub fn replyTo(self: *const Server, request: Request, body: []const u8, out: *[1472]u8) []const u8 {
        const end = 16 + body.len;
        out[0..16].* = request.header;
        @memcpy(out[16..end], body);
        out[end..][0..32].* = mac(&self.key, "reply", &self.boot, out[0..end]);
        return out[0 .. end + 32];
    }
};

test "reordering, repeats, skipped packets and expiry" {
    var w = Window{};
    for ([_]u64{ 1, 4, 2, 3, 100, 37 }) |n| try std.testing.expect(w.accept(n));
    for ([_]u64{ 0, 1, 37, 36, 100 }) |n| try std.testing.expect(!w.accept(n));
}

test "Python interop, tampering, direction, boot changes and eviction" {
    const t = std.testing;
    var server = Server{ .key = @splat('k'), .boot = @splat('b') };
    const hello = "RN01\x00\x00\x00\x00cccccccccccccccc";
    const challenge = server.hello(hello).?;
    try t.expectEqualSlices(u8, "\x7c\x93\xc4\x9d\x00\x21\xea\x67\x9d\xc5\x86\x03\x67\xe7\xbb\xdc\x52\x51\x42\xb7\xd9\xfa\xc1\x9c\x39\x62\xb2\xd7\xf5\xd4\xa4\x1a", challenge[40..]);
    const packet = "RN01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x01REMO\x01\x01\x00\x00" ++ "\x69\x0a\x9e\x66\xf6\x4c\x30\x9f\xc8\xb1\xa0\x03\x71\x58\x7a\xb0\x76\x79\xd5\x5b\xb6\x25\x28\xaa\x0d\xe7\x72\xb0\xac\x95\x62\x4c";
    var bad: [packet.len]u8 = packet[0..packet.len].*;
    bad[20] ^= 1;
    try t.expect(server.open(&bad) == null);
    try t.expect(server.open(packet[16..24]) == null);
    const req = server.open(packet).?;
    try t.expect(server.open(packet) == null);
    var out: [1472]u8 = undefined;
    const reply = server.replyTo(req, req.body, &out);
    try t.expectEqualSlices(u8, "\xbb\xb2\x02\x32\xb9\x23\xf2\xb7\x73\xdf\xc0\x9a\x9c\xd5\xf5\x3b\xcb\xd6\xfb\x71\xb9\xf0\x6d\xc9\x1c\x0b\xf7\xf6\x44\xbe\x6a\x0f", reply[24..]);
    var other = Server{ .key = server.key, .boot = server.boot, .issued = 1 };
    try t.expect(other.open(reply) == null);
    other.boot[0] ^= 1;
    try t.expect(other.open(packet) == null);
    for (0..server.clients.len) |_| {
        const h = server.hello(hello).?;
        bad = packet[0..packet.len].*;
        @memcpy(bad[4..8], h[4..8]);
        bad[24..].* = mac(&server.key, "request", &server.boot, bad[0..24]);
        try t.expect(server.open(&bad) != null);
    }
    try t.expect(server.open(packet) == null);
}
