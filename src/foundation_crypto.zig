//! Tiny, pure-32-bit GPR-only SHA-256 & HMAC-SHA256 for The Foundation (PL2 Hyp).
//! Zero VFP/NEON, zero heap allocation, zero indirect calls, strictly 32-bit aligned words.
//! Used inside Stage-2 sealed EL2 memory for measured service execution and sealed key-vault attestation.
const std = @import("std");

const K = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

const H0 = [8]u32{
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
};

inline fn rotr(x: u32, comptime n: u5) u32 {
    return (x >> n) | (x << (@as(u5, 0) -% n));
}

pub const Sha256State = struct {
    h: [8]u32 = H0,
    block: [16]u32 = @splat(0),
    block_bytes: u32 = 0,
    total_bytes: u64 = 0,

    pub fn init() Sha256State {
        return .{};
    }

    fn compress(self: *Sha256State) void {
        var w: [64]u32 = undefined;
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            w[i] = self.block[i];
        }
        while (i < 64) : (i += 1) {
            const s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
            const s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] +% s0 +% w[i - 7] +% s1;
        }

        var a = self.h[0];
        var b = self.h[1];
        var c = self.h[2];
        var d = self.h[3];
        var e = self.h[4];
        var f = self.h[5];
        var g = self.h[6];
        var hh = self.h[7];

        i = 0;
        while (i < 64) : (i += 1) {
            const S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
            const ch = (e & f) ^ ((~e) & g);
            const t1 = hh +% S1 +% ch +% K[i] +% w[i];
            const S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
            const maj = (a & b) ^ (a & c) ^ (b & c);
            const t2 = S0 +% maj;

            hh = g;
            g = f;
            f = e;
            e = d +% t1;
            d = c;
            c = b;
            b = a;
            a = t1 +% t2;
        }

        self.h[0] +%= a;
        self.h[1] +%= b;
        self.h[2] +%= c;
        self.h[3] +%= d;
        self.h[4] +%= e;
        self.h[5] +%= f;
        self.h[6] +%= g;
        self.h[7] +%= hh;
    }

    pub fn updateByte(self: *Sha256State, byte: u8) void {
        const widx: usize = self.block_bytes >> 2;
        const shift: u5 = @intCast((3 - (self.block_bytes & 3)) * 8);
        if ((self.block_bytes & 3) == 0) {
            self.block[widx] = @as(u32, byte) << 24;
        } else {
            self.block[widx] |= @as(u32, byte) << shift;
        }
        self.block_bytes += 1;
        self.total_bytes += 1;
        if (self.block_bytes == 64) {
            self.compress();
            self.block_bytes = 0;
        }
    }

    /// Feed a big-endian 32-bit word (fast path when block_bytes is word-aligned!).
    pub fn updateBe32(self: *Sha256State, val: u32) void {
        if ((self.block_bytes & 3) == 0) {
            self.block[self.block_bytes >> 2] = val;
            self.block_bytes += 4;
            self.total_bytes += 4;
            if (self.block_bytes == 64) {
                self.compress();
                self.block_bytes = 0;
            }
            return;
        }
        self.updateByte(@truncate(val >> 24));
        self.updateByte(@truncate(val >> 16));
        self.updateByte(@truncate(val >> 8));
        self.updateByte(@truncate(val));
    }

    /// Feed a little-endian 32-bit word in its raw memory byte order (matches byte-wise SHA-256!).
    pub fn updateLe32Raw(self: *Sha256State, val: u32) void {
        self.updateBe32(@byteSwap(val));
    }

    /// Hash a 32-bit word-aligned physical memory region directly (Strongly-Ordered EL2 safe!).
    pub fn updatePhysWords(self: *Sha256State, base_addr: u32, word_count: u32) void {
        const ptr: [*]const volatile u32 = @ptrFromInt(base_addr);
        var i: u32 = 0;
        while (i < word_count) : (i += 1) {
            self.updateLe32Raw(ptr[i]);
        }
    }

    pub fn updateBytes(self: *Sha256State, data: []const u8) void {
        var i: usize = 0;
        while (i < data.len) : (i += 1) {
            self.updateByte(data[i]);
        }
    }

    pub fn final(self: *Sha256State, out: *[8]u32) void {
        const total_bits: u64 = self.total_bytes * 8;
        self.updateByte(0x80);
        while (self.block_bytes != 56) {
            self.updateByte(0);
        }
        self.updateBe32(@truncate(total_bits >> 32));
        self.updateBe32(@truncate(total_bits));
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            out[i] = self.h[i];
        }
    }
};

/// Pure-u32 HMAC-SHA256 keyed with an 8-word (32-byte) secret key.
/// Message is provided as an array of raw little-endian 32-bit words (in memory byte order).
pub fn hmacSha256Words(key: *const [8]u32, msg_words: []const u32, out: *[8]u32) void {
    var inner = Sha256State.init();
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const kw: u32 = if (i < 8) @byteSwap(key[i]) else 0;
        inner.updateBe32(kw ^ 0x3636_3636);
    }
    i = 0;
    while (i < msg_words.len) : (i += 1) {
        inner.updateLe32Raw(msg_words[i]);
    }
    var inner_hash: [8]u32 = undefined;
    inner.final(&inner_hash);

    var outer = Sha256State.init();
    i = 0;
    while (i < 16) : (i += 1) {
        const kw: u32 = if (i < 8) @byteSwap(key[i]) else 0;
        outer.updateBe32(kw ^ 0x5C5C_5C5C);
    }
    i = 0;
    while (i < 8) : (i += 1) {
        outer.updateBe32(inner_hash[i]);
    }
    outer.final(out);
}

fn wordsToBytes(words: *const [8]u32) [32]u8 {
    var out: [32]u8 = undefined;
    for (words, 0..) |w, i| {
        std.mem.writeInt(u32, out[i * 4 ..][0..4], w, .big);
    }
    return out;
}

test "SHA-256 matches FIPS 180-4 and std.crypto.hash.sha2.Sha256" {
    const t = std.testing;
    inline for (.{ "", "abc", "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "REMOX THE FOUNDATION PL2" }) |msg| {
        var st = Sha256State.init();
        st.updateBytes(msg);
        var digest_w: [8]u32 = undefined;
        st.final(&digest_w);
        const got = wordsToBytes(&digest_w);
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(msg, &expected, .{});
        try t.expectEqualSlices(u8, &expected, &got);
    }
}

test "HMAC-SHA256 matches std.crypto.auth.hmac.sha2.HmacSha256" {
    const t = std.testing;
    const key_bytes = [_]u8{
        0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b,
        0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b,
        0x0b, 0x0b, 0x0b, 0x0b, 0x11, 0x22, 0x33, 0x44,
        0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc,
    };
    var key_w: [8]u32 = undefined;
    for (0..8) |i| key_w[i] = std.mem.readInt(u32, key_bytes[i * 4 ..][0..4], .little);

    const msg_bytes = "Hi ThereREMOX-FOUNDATION-V2-TEST"; // 32 bytes = 8 words
    var msg_w: [8]u32 = undefined;
    for (0..8) |i| msg_w[i] = std.mem.readInt(u32, msg_bytes[i * 4 ..][0..4], .little);

    var mac_w: [8]u32 = undefined;
    hmacSha256Words(&key_w, &msg_w, &mac_w);
    const got = wordsToBytes(&mac_w);

    var expected: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, msg_bytes, &key_bytes);
    try t.expectEqualSlices(u8, &expected, &got);
}
