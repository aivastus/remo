//! Bare-Metal OpenSSH-Compatible SSH-2 Server (`SSH-2.0-REMOX_1.5`)!
//! Uses 100% pure freestanding Zig `std.crypto` (zero Linux, zero OpenSSL, zero libc):
//!   - Key Exchange : curve25519-sha256 (X25519 + SHA-256)
//!   - Host Key     : ssh-ed25519 (hardware entropy, retained on a v3 volume)
//!   - Transport    : chacha20-poly1305@openssh.com (OpenSSH's #1 preferred AEAD cipher!)
//!   - Auth & Shell : Ed25519 public key login -> interactive ANSI `remox> ` shell & `exec` one-liners!

const builtin = @import("builtin");
const std = @import("std");
const hw = if (builtin.is_test) struct {} else @import("hw.zig");
const tcp = if (builtin.is_test) struct {
    pub const MAX_CONNS = 1;
    pub const SSH_PORT = 22;
    pub const TcpConn = struct {
        state: enum { closed, established } = .closed,
        just_accepted: bool = false,
        local_port: u16 = 22,
        pub fn writeTx(_: *@This(), _: []const u8) usize {
            return 0;
        }
        pub fn rxSlice(_: *@This()) []const u8 {
            return &.{};
        }
        pub fn consumeRx(_: *@This(), _: usize) void {}
        pub fn close(_: *@This()) void {}
    };
    pub const TcpStack = struct { conns: [1]TcpConn = .{.{}} };
} else @import("tcp.zig");
const shell = if (builtin.is_test) struct {
    pub const ShellCtx = struct {};
    pub const ShellEffect = union(enum) { none, reboot, exit_session, crash_core0, set_app: u8 };
    pub fn banner(_: *const ShellCtx, _: []u8) []const u8 {
        return "";
    }
    pub fn execute(_: []const u8, _: *const ShellCtx, _: []u8) struct { text: []const u8, effect: ShellEffect } {
        return .{ .text = "", .effect = .none };
    }
} else @import("shell.zig");
const log_mod = if (builtin.is_test) struct {
    pub fn logFmt(comptime _: []const u8, _: anytype) void {}
} else @import("log.zig");

const X25519 = std.crypto.dh.X25519;
const Ed25519 = std.crypto.sign.Ed25519;
const ChaCha20IETF = std.crypto.stream.chacha.ChaCha20IETF;
const Poly1305 = std.crypto.onetimeauth.Poly1305;
const Sha256 = std.crypto.hash.sha2.Sha256;

const SERVER_BANNER = "SSH-2.0-REMOX_1.5";

// SSH-2 Message Numbers
const MSG_DISCONNECT: u8 = 1;
const MSG_IGNORE: u8 = 2;
const MSG_DEBUG: u8 = 4;
const MSG_SERVICE_REQUEST: u8 = 5;
const MSG_SERVICE_ACCEPT: u8 = 6;
const MSG_KEXINIT: u8 = 20;
const MSG_NEWKEYS: u8 = 21;
const MSG_KEX_ECDH_INIT: u8 = 30;
const MSG_KEX_ECDH_REPLY: u8 = 31;
const MSG_USERAUTH_REQUEST: u8 = 50;
const MSG_USERAUTH_FAILURE: u8 = 51;
const MSG_USERAUTH_SUCCESS: u8 = 52;
const MSG_USERAUTH_PK_OK: u8 = 60;
const MSG_CHANNEL_OPEN: u8 = 90;
const MSG_CHANNEL_OPEN_CONFIRMATION: u8 = 91;
const MSG_CHANNEL_WINDOW_ADJUST: u8 = 93;
const MSG_CHANNEL_DATA: u8 = 94;
const MSG_CHANNEL_EOF: u8 = 96;
const MSG_CHANNEL_CLOSE: u8 = 97;
const MSG_CHANNEL_REQUEST: u8 = 98;
const MSG_CHANNEL_SUCCESS: u8 = 99;
const MSG_CHANNEL_FAILURE: u8 = 100;

const SshPhase = enum {
    idle,
    wait_banner,
    kex,
    established,
};

const BufWriter = struct {
    buf: []u8,
    pos: usize = 0,

    fn putU8(self: *BufWriter, v: u8) void {
        if (self.pos + 1 <= self.buf.len) {
            self.buf[self.pos] = v;
            self.pos += 1;
        }
    }

    fn putU32(self: *BufWriter, v: u32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .big);
            self.pos += 4;
        }
    }

    fn putBytes(self: *BufWriter, s: []const u8) void {
        if (self.pos + s.len <= self.buf.len) {
            @memcpy(self.buf[self.pos .. self.pos + s.len], s);
            self.pos += s.len;
        }
    }

    fn putStr(self: *BufWriter, s: []const u8) void {
        self.putU32(@intCast(s.len));
        self.putBytes(s);
    }

    fn slice(self: *const BufWriter) []const u8 {
        return self.buf[0..self.pos];
    }
};

const BufReader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn readU8(self: *BufReader) ?u8 {
        if (self.pos + 1 > self.buf.len) return null;
        const v = self.buf[self.pos];
        self.pos += 1;
        return v;
    }

    fn readU32(self: *BufReader) ?u32 {
        if (self.pos + 4 > self.buf.len) return null;
        const v = std.mem.readInt(u32, self.buf[self.pos..][0..4], .big);
        self.pos += 4;
        return v;
    }

    fn readStr(self: *BufReader) ?[]const u8 {
        const len = self.readU32() orelse return null;
        if (len > self.buf.len - self.pos) return null;
        const s = self.buf[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }
};

fn makeOpenSshNonce(seq: u32) [12]u8 {
    // OpenSSH chacha20-poly1305@openssh.com uses 64-bit counter + 64-bit big-endian seqno.
    // For block counters 0 and 1, this is bit-for-bit identical to IETF ChaCha20 with
    // 12-byte nonce = 0x00000000 || be64(seqno)!
    var n: [12]u8 = @splat(0);
    std.mem.writeInt(u64, n[4..12], seq, .big);
    return n;
}

fn sha256UpdateStr(h: *Sha256, s: []const u8) void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(s.len), .big);
    h.update(&len_be);
    h.update(s);
}

fn encodeMpint(raw: *const [32]u8, out: *[37]u8) []const u8 {
    var start: usize = 0;
    while (start < 32 and raw[start] == 0) : (start += 1) {}
    const rem = raw[start..32];
    const need_zero = (rem.len > 0 and (rem[0] & 0x80) != 0);
    const body_len: usize = rem.len + @as(usize, if (need_zero) 1 else 0);
    std.mem.writeInt(u32, out[0..4], @intCast(body_len), .big);
    var pos: usize = 4;
    if (need_zero) {
        out[pos] = 0;
        pos += 1;
    }
    @memcpy(out[pos .. pos + rem.len], rem);
    return out[0 .. pos + rem.len];
}

fn deriveKey64(mpint_k: []const u8, h_val: *const [32]u8, letter: u8, session_id: *const [32]u8) [64]u8 {
    var k1: [32]u8 = undefined;
    var h1 = Sha256.init(.{});
    h1.update(mpint_k);
    h1.update(h_val);
    h1.update(&[_]u8{letter});
    h1.update(session_id);
    h1.final(&k1);

    var k2: [32]u8 = undefined;
    var h2 = Sha256.init(.{});
    h2.update(mpint_k);
    h2.update(h_val);
    h2.update(&k1);
    h2.final(&k2);

    var out: [64]u8 = undefined;
    @memcpy(out[0..32], &k1);
    @memcpy(out[32..64], &k2);
    return out;
}

/// Parse a single OpenSSH `authorized_keys` line (`ssh-ed25519 <base64-blob> [comment]`)
/// and return the raw 32-byte Ed25519 public key, or null if invalid/non-Ed25519.
pub fn parseAuthorizedEd25519Line(line: []const u8) ?[32]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const alg = it.next() orelse return null;
    if (!std.mem.eql(u8, alg, "ssh-ed25519")) return null;
    const b64 = it.next() orelse return null;
    var blob_buf: [128]u8 = undefined;
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return null;
    if (dec_len == 0 or dec_len > blob_buf.len) return null;
    std.base64.standard.Decoder.decode(blob_buf[0..dec_len], b64) catch return null;
    return extractEd25519KeyFromBlob(blob_buf[0..dec_len]);
}

/// Extract raw 32-byte Ed25519 public key from an SSH wire key blob (`string "ssh-ed25519" || string key32`).
pub fn extractEd25519KeyFromBlob(blob: []const u8) ?[32]u8 {
    var r: BufReader = .{ .buf = blob };
    const alg = r.readStr() orelse return null;
    if (!std.mem.eql(u8, alg, "ssh-ed25519")) return null;
    const key_bytes = r.readStr() orelse return null;
    if (key_bytes.len != 32 or r.pos != blob.len) return null;
    return key_bytes[0..32].*;
}

/// Check if `key` appears in an OpenSSH `authorized_keys` file buffer; also returns total valid keys found.
pub fn checkAuthorizedKeys(auth_file: []const u8, candidate: *const [32]u8) struct { any_keys: bool, matched: bool } {
    var any_keys = false;
    var it = std.mem.splitScalar(u8, auth_file, '\n');
    while (it.next()) |line| {
        if (parseAuthorizedEd25519Line(line)) |k| {
            any_keys = true;
            if (std.crypto.timing_safe.eql([32]u8, k, candidate.*)) {
                return .{ .any_keys = true, .matched = true };
            }
        }
    }
    return .{ .any_keys = any_keys, .matched = false };
}

/// Verify an RFC 4252 §7 SSH-2 `publickey` Ed25519 userauth signature over:
///   string session_id || byte 50 || string user || string service || string "publickey"
///   || boolean TRUE || string "ssh-ed25519" || string pubkey_blob
pub fn verifyPublicKeyProof(
    session_id: *const [32]u8,
    user: []const u8,
    service: []const u8,
    pubkey_blob: []const u8,
    sig_blob: []const u8,
) bool {
    const raw_key = extractEd25519KeyFromBlob(pubkey_blob) orelse return false;
    var sr: BufReader = .{ .buf = sig_blob };
    const sig_alg = sr.readStr() orelse return false;
    if (!std.mem.eql(u8, sig_alg, "ssh-ed25519")) return false;
    const sig_bytes = sr.readStr() orelse return false;
    if (sig_bytes.len != 64 or sr.pos != sig_blob.len) return false;

    var signed_buf: [512]u8 = undefined;
    var w: BufWriter = .{ .buf = &signed_buf };
    w.putStr(session_id);
    w.putU8(MSG_USERAUTH_REQUEST);
    w.putStr(user);
    w.putStr(service);
    w.putStr("publickey");
    w.putU8(1);
    w.putStr("ssh-ed25519");
    w.putStr(pubkey_blob);
    if (w.pos >= signed_buf.len) return false;

    const pk = Ed25519.PublicKey.fromBytes(raw_key) catch return false;
    const sig = Ed25519.Signature.fromBytes(sig_bytes[0..64].*);
    sig.verify(w.slice(), pk) catch return false;
    return true;
}

const dev_lan = if (builtin.is_test) false else @import("build_config").dev_lan;

fn loadAuthorizedKeysFile(out: []u8) !?[]const u8 {
    if (builtin.is_test) return null;
    const storage = @import("remoxfs.zig");
    if (dev_lan and storage.live == null) return null;
    const n = try storage.readOptional("etc/authorized_keys", out) orelse return null;
    return out[0..n];
}

fn allowDevelopmentLogin(enabled: bool, file: anyerror!?[]const u8) bool {
    const keys = file catch return false;
    return enabled and keys == null;
}

test "only explicit development builds with absent keys allow development login" {
    const t = std.testing;
    try t.expect(allowDevelopmentLogin(true, null));
    try t.expect(!allowDevelopmentLogin(false, null));
    try t.expect(!allowDevelopmentLogin(true, error.BadRecord));
    try t.expect(!allowDevelopmentLogin(true, ""));
    try t.expect(!allowDevelopmentLogin(true, "bad key"));
}

pub const SshSession = struct {
    phase: SshPhase = .idle,
    rx_seq: u32 = 0,
    tx_seq: u32 = 0,
    rx_encrypted: bool = false,
    tx_encrypted: bool = false,

    // OpenSSH chacha20-poly1305@openssh.com keys (64 bytes each: [0..32]=K_main, [32..64]=K_header)
    k_c2s: [64]u8 = @splat(0),
    k_s2c: [64]u8 = @splat(0),
    session_id: [32]u8 = @splat(0),
    has_session_id: bool = false,

    // Handshake transcript buffers for Exchange Hash H (OpenSSH 10+ PQ KEXINIT is ~1700 bytes!)
    v_c: [128]u8 = undefined,
    v_c_len: usize = 0,
    i_c: [4096]u8 = undefined,
    i_c_len: usize = 0,
    i_s: [512]u8 = undefined,
    i_s_len: usize = 0,

    // Channel + interactive shell line state
    authed: bool = false,
    chan_open: bool = false,
    client_chan: u32 = 0,
    has_pty: bool = false,
    line_buf: [256]u8 = undefined,
    line_len: usize = 0,

    pub fn reset(self: *SshSession) void {
        self.phase = .idle;
        self.rx_seq = 0;
        self.tx_seq = 0;
        self.rx_encrypted = false;
        self.tx_encrypted = false;
        self.has_session_id = false;
        self.v_c_len = 0;
        self.i_c_len = 0;
        self.i_s_len = 0;
        self.authed = false;
        self.chan_open = false;
        self.client_chan = 0;
        self.has_pty = false;
        self.line_len = 0;
    }

    fn sendPacket(self: *SshSession, conn: *tcp.TcpConn, payload: []const u8) void {
        if (payload.len > 3600) return;

        var pkt: [3700]u8 = undefined;
        if (!self.tx_encrypted) {
            // Plaintext SSH-2 packet: (4 + 1 + payload.len + pad_len) % 8 == 0, pad_len >= 4
            var pad_len: usize = 8 - ((5 + payload.len) % 8);
            if (pad_len < 4) pad_len += 8;
            const packet_len: u32 = @intCast(1 + payload.len + pad_len);
            std.mem.writeInt(u32, pkt[0..4], packet_len, .big);
            pkt[4] = @intCast(pad_len);
            @memcpy(pkt[5 .. 5 + payload.len], payload);
            @memset(pkt[5 + payload.len .. 5 + payload.len + pad_len], 0);
            _ = conn.writeTx(pkt[0 .. 4 + packet_len]);
        } else {
            // OpenSSH chacha20-poly1305@openssh.com: (1 + payload.len + pad_len) % 8 == 0, pad_len >= 4
            var pad_len: usize = 8 - ((1 + payload.len) % 8);
            if (pad_len < 4) pad_len += 8;
            const packet_len: u32 = @intCast(1 + payload.len + pad_len);

            const nonce = makeOpenSshNonce(self.tx_seq);
            const k_main: [32]u8 = self.k_s2c[0..32].*;
            const k_hdr: [32]u8 = self.k_s2c[32..64].*;

            // 1. Generate 32-byte Poly1305 one-time key from counter=0 of K_main
            const zeros32: [32]u8 = @splat(0);
            var poly_key: [32]u8 = undefined;
            ChaCha20IETF.xor(&poly_key, &zeros32, 0, k_main, nonce);

            // 2. Encrypt 4-byte packet_length with counter=0 of K_header
            var len_plain: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_plain, packet_len, .big);
            var len_enc: [4]u8 = undefined;
            ChaCha20IETF.xor(&len_enc, &len_plain, 0, k_hdr, nonce);
            @memcpy(pkt[0..4], &len_enc);

            // 3. Encrypt body (pad_len || payload || padding) with counter=1 of K_main
            var plain_body: [3680]u8 = undefined;
            plain_body[0] = @intCast(pad_len);
            @memcpy(plain_body[1 .. 1 + payload.len], payload);
            @memset(plain_body[1 + payload.len .. packet_len], 0);
            ChaCha20IETF.xor(pkt[4 .. 4 + packet_len], plain_body[0..packet_len], 1, k_main, nonce);

            // 4. Poly1305 MAC over (enc_len || enc_body)
            var tag: [16]u8 = undefined;
            Poly1305.create(&tag, pkt[0 .. 4 + packet_len], &poly_key);
            @memcpy(pkt[4 + packet_len .. 4 + packet_len + 16], &tag);

            _ = conn.writeTx(pkt[0 .. 4 + packet_len + 16]);
        }
        self.tx_seq +%= 1;
    }

    fn sendKexInit(self: *SshSession, conn: *tcp.TcpConn) void {
        var w: BufWriter = .{ .buf = &self.i_s };
        w.putU8(MSG_KEXINIT);
        var cookie: [16]u8 = undefined;
        if (!@import("entropy.zig").fill(&cookie)) {
            conn.close();
            return;
        }
        w.putBytes(&cookie);

        w.putStr("curve25519-sha256,curve25519-sha256@libssh.org"); // kex_algorithms
        w.putStr("ssh-ed25519"); // server_host_key_algorithms
        w.putStr("chacha20-poly1305@openssh.com"); // enc c2s
        w.putStr("chacha20-poly1305@openssh.com"); // enc s2c
        w.putStr("hmac-sha2-256"); // mac c2s (ignored by AEAD)
        w.putStr("hmac-sha2-256"); // mac s2c
        w.putStr("none"); // comp c2s
        w.putStr("none"); // comp s2c
        w.putStr(""); // lang c2s
        w.putStr(""); // lang s2c
        w.putU8(0); // first_kex_packet_follows = false
        w.putU32(0); // reserved

        self.i_s_len = w.pos;
        self.sendPacket(conn, self.i_s[0..self.i_s_len]);
    }

    fn sendChannelData(self: *SshSession, conn: *tcp.TcpConn, data: []const u8) void {
        if (!self.chan_open or data.len == 0) return;
        // Split into <= 1024B chunks so each encrypted packet fits comfortably in TCP TX buffer
        var off: usize = 0;
        while (off < data.len) {
            const chunk = @min(@as(usize, 1024), data.len - off);
            var buf: [1040]u8 = undefined;
            var w: BufWriter = .{ .buf = &buf };
            w.putU8(MSG_CHANNEL_DATA);
            w.putU32(self.client_chan);
            w.putStr(data[off .. off + chunk]);
            self.sendPacket(conn, w.slice());
            off += chunk;
        }
    }

    /// Send text converting `\n` -> `\r\n` when a PTY is active so terminal columns stay aligned!
    fn sendChannelText(self: *SshSession, conn: *tcp.TcpConn, text: []const u8) void {
        if (!self.has_pty) {
            self.sendChannelData(conn, text);
            return;
        }
        var out: [2048]u8 = undefined;
        var pos: usize = 0;
        var prev: u8 = 0;
        for (text) |c| {
            if (pos + 2 >= out.len) {
                self.sendChannelData(conn, out[0..pos]);
                pos = 0;
            }
            if (c == '\n' and prev != '\r') {
                out[pos] = '\r';
                pos += 1;
            }
            out[pos] = c;
            pos += 1;
            prev = c;
        }
        if (pos > 0) self.sendChannelData(conn, out[0..pos]);
    }

    fn sendPrompt(self: *SshSession, conn: *tcp.TcpConn) void {
        self.sendChannelData(conn, "\x1b[1;32mremox>\x1b[0m ");
    }

    fn closeChannelClean(self: *SshSession, conn: *tcp.TcpConn, exit_code: u32) void {
        if (!self.chan_open) return;
        var buf: [64]u8 = undefined;
        // exit-status request
        var w1: BufWriter = .{ .buf = &buf };
        w1.putU8(MSG_CHANNEL_REQUEST);
        w1.putU32(self.client_chan);
        w1.putStr("exit-status");
        w1.putU8(0); // want_reply = false
        w1.putU32(exit_code);
        self.sendPacket(conn, w1.slice());

        // EOF + CLOSE
        var w2: BufWriter = .{ .buf = &buf };
        w2.putU8(MSG_CHANNEL_EOF);
        w2.putU32(self.client_chan);
        self.sendPacket(conn, w2.slice());

        var w3: BufWriter = .{ .buf = &buf };
        w3.putU8(MSG_CHANNEL_CLOSE);
        w3.putU32(self.client_chan);
        self.sendPacket(conn, w3.slice());

        self.chan_open = false;
        conn.close();
    }

    fn handleKexEcdhInit(self: *SshSession, conn: *tcp.TcpConn, host_kp: *const Ed25519.KeyPair, body: []const u8) bool {
        var r: BufReader = .{ .buf = body };
        const q_c = r.readStr() orelse return false;
        if (q_c.len != 32) return false;

        var seed: [32]u8 = undefined;
        if (!@import("entropy.zig").fill(&seed)) return false;
        defer std.crypto.secureZero(u8, &seed);
        const eph = X25519.KeyPair.generateDeterministic(seed);

        const shared = X25519.scalarmult(eph.secret_key, q_c[0..32].*) catch return false;

        // Build K_S = string("ssh-ed25519") || string(ed25519_pub[32])
        var ks_buf: [64]u8 = undefined;
        var ksw: BufWriter = .{ .buf = &ks_buf };
        ksw.putStr("ssh-ed25519");
        ksw.putStr(&host_kp.public_key.bytes);
        const ks = ksw.slice();

        // Encode shared secret K as SSH mpint
        var mpint_buf: [37]u8 = undefined;
        const mpint_k = encodeMpint(&shared, &mpint_buf);

        // Compute Exchange Hash H = SHA256(V_C || V_S || I_C || I_S || K_S || Q_C || Q_S || mpint(K))
        var h_val: [32]u8 = undefined;
        var hh = Sha256.init(.{});
        sha256UpdateStr(&hh, self.v_c[0..self.v_c_len]);
        sha256UpdateStr(&hh, SERVER_BANNER);
        sha256UpdateStr(&hh, self.i_c[0..self.i_c_len]);
        sha256UpdateStr(&hh, self.i_s[0..self.i_s_len]);
        sha256UpdateStr(&hh, ks);
        sha256UpdateStr(&hh, q_c);
        sha256UpdateStr(&hh, &eph.public_key);
        hh.update(mpint_k);
        hh.final(&h_val);

        if (!self.has_session_id) {
            self.session_id = h_val;
            self.has_session_id = true;
        }

        // Sign Exchange Hash H with Ed25519 host key
        const sig = host_kp.sign(&h_val, null) catch return false;
        const sig_raw = sig.toBytes();
        var sig_blob_buf: [96]u8 = undefined;
        var sbw: BufWriter = .{ .buf = &sig_blob_buf };
        sbw.putStr("ssh-ed25519");
        sbw.putStr(&sig_raw);
        const sig_blob = sbw.slice();

        // Send SSH_MSG_KEX_ECDH_REPLY (31)
        var rep_buf: [256]u8 = undefined;
        var rw: BufWriter = .{ .buf = &rep_buf };
        rw.putU8(MSG_KEX_ECDH_REPLY);
        rw.putStr(ks);
        rw.putStr(&eph.public_key);
        rw.putStr(sig_blob);
        self.sendPacket(conn, rw.slice());

        // Send SSH_MSG_NEWKEYS (21)
        self.sendPacket(conn, &[_]u8{MSG_NEWKEYS});

        // Derive 64-byte OpenSSH chacha20-poly1305 keys ('C' = c2s, 'D' = s2c)
        self.k_c2s = deriveKey64(mpint_k, &h_val, 'C', &self.session_id);
        self.k_s2c = deriveKey64(mpint_k, &h_val, 'D', &self.session_id);
        self.tx_encrypted = true;
        return true;
    }

    fn handlePayload(
        self: *SshSession,
        conn: *tcp.TcpConn,
        host_kp: *const Ed25519.KeyPair,
        sctx: *const shell.ShellCtx,
        payload: []const u8,
    ) shell.ShellEffect {
        if (payload.len == 0) return .none;
        const msg = payload[0];
        const body = payload[1..];

        switch (msg) {
            MSG_DISCONNECT => {
                conn.close();
                return .none;
            },
            MSG_IGNORE, MSG_DEBUG, MSG_CHANNEL_WINDOW_ADJUST => return .none,
            MSG_KEXINIT => {
                const n = @min(payload.len, self.i_c.len);
                @memcpy(self.i_c[0..n], payload[0..n]);
                self.i_c_len = n;
                if (self.i_s_len == 0) self.sendKexInit(conn);
                return .none;
            },
            MSG_KEX_ECDH_INIT => {
                if (!self.handleKexEcdhInit(conn, host_kp, body)) {
                    conn.close();
                }
                return .none;
            },
            MSG_NEWKEYS => {
                if (!self.has_session_id or !self.tx_encrypted) {
                    conn.close();
                    return .none;
                }
                self.rx_encrypted = true;
                self.phase = .established;
                log_mod.logFmt("SSH: encrypted session established (chacha20-poly1305)", .{});
                return .none;
            },
            MSG_SERVICE_REQUEST => {
                var r: BufReader = .{ .buf = body };
                const svc = r.readStr() orelse return .none;
                if (!self.rx_encrypted or !std.mem.eql(u8, svc, "ssh-userauth")) {
                    conn.close();
                    return .none;
                }
                var buf: [64]u8 = undefined;
                var w: BufWriter = .{ .buf = &buf };
                w.putU8(MSG_SERVICE_ACCEPT);
                w.putStr(svc);
                self.sendPacket(conn, w.slice());
                return .none;
            },
            MSG_USERAUTH_REQUEST => {
                var r: BufReader = .{ .buf = body };
                const user = r.readStr() orelse return .none;
                const svc = r.readStr() orelse return .none;
                const method = r.readStr() orelse return .none;

                if (!self.rx_encrypted or !self.tx_encrypted or !self.has_session_id or
                    !std.mem.eql(u8, svc, "ssh-connection") or !std.mem.eql(u8, user, "remox"))
                {
                    conn.close();
                    return .none;
                }
                var ak_buf: [2048]u8 = undefined;
                const keys = loadAuthorizedKeysFile(&ak_buf);
                if (allowDevelopmentLogin(dev_lan, keys)) {
                    self.authed = true;
                    log_mod.logFmt("SSH: dev-LAN auth accepted for '{s}' (install /etc/authorized_keys to enforce ssh-ed25519)", .{user});
                    self.sendPacket(conn, &[_]u8{MSG_USERAUTH_SUCCESS});
                    return .none;
                }

                const ak_opt = keys catch null;
                // Strict RFC 4252 §7 `ssh-ed25519` publickey enforcement!
                if (ak_opt != null and std.mem.eql(u8, method, "publickey")) {
                    const has_sig = (r.readU8() orelse 0) != 0;
                    const alg = r.readStr() orelse "";
                    const blob = r.readStr() orelse "";
                    if (std.mem.eql(u8, alg, "ssh-ed25519")) {
                        if (extractEd25519KeyFromBlob(blob)) |raw_key| {
                            if (checkAuthorizedKeys(ak_opt.?, &raw_key).matched) {
                                if (!has_sig) {
                                    // Probe succeeded -> tell client to sign with private key (SSH_MSG_USERAUTH_PK_OK)
                                    var pk_buf: [160]u8 = undefined;
                                    var pw: BufWriter = .{ .buf = &pk_buf };
                                    pw.putU8(MSG_USERAUTH_PK_OK);
                                    pw.putStr(alg);
                                    pw.putStr(blob);
                                    self.sendPacket(conn, pw.slice());
                                    return .none;
                                }
                                const sig_blob = r.readStr() orelse "";
                                if (self.has_session_id and verifyPublicKeyProof(&self.session_id, user, svc, blob, sig_blob)) {
                                    self.authed = true;
                                    log_mod.logFmt("SSH: Ed25519 publickey auth verified for '{s}'", .{user});
                                    self.sendPacket(conn, &[_]u8{MSG_USERAUTH_SUCCESS});
                                    return .none;
                                }
                            }
                        }
                    }
                }
                // Reject unauthenticated / invalid signature with SSH_MSG_USERAUTH_FAILURE ("publickey")
                var fail_buf: [32]u8 = undefined;
                var fw: BufWriter = .{ .buf = &fail_buf };
                fw.putU8(MSG_USERAUTH_FAILURE);
                fw.putStr("publickey");
                fw.putU8(0); // partial_success = false
                self.sendPacket(conn, fw.slice());
                return .none;
            },
            MSG_CHANNEL_OPEN => {
                if (!self.authed) {
                    conn.close();
                    return .none;
                }
                var r: BufReader = .{ .buf = body };
                _ = r.readStr() orelse return .none; // "session"
                const sender_chan = r.readU32() orelse return .none;
                self.client_chan = sender_chan;
                self.chan_open = true;

                var buf: [32]u8 = undefined;
                var w: BufWriter = .{ .buf = &buf };
                w.putU8(MSG_CHANNEL_OPEN_CONFIRMATION);
                w.putU32(sender_chan);
                w.putU32(0); // server channel 0
                w.putU32(0x0010_0000); // 1 MB window
                w.putU32(4096); // max packet
                self.sendPacket(conn, w.slice());
                return .none;
            },
            MSG_CHANNEL_REQUEST => {
                if (!self.authed) {
                    conn.close();
                    return .none;
                }
                var r: BufReader = .{ .buf = body };
                _ = r.readU32() orelse return .none; // recipient channel
                const req_type = r.readStr() orelse return .none;
                const want_reply = (r.readU8() orelse 0) != 0;

                if (std.mem.eql(u8, req_type, "pty-req")) {
                    self.has_pty = true;
                    if (want_reply) self.sendChanReply(conn, true);
                } else if (std.mem.eql(u8, req_type, "shell")) {
                    if (want_reply) self.sendChanReply(conn, true);
                    var bbuf: [512]u8 = undefined;
                    const ban = shell.banner(sctx, &bbuf);
                    self.sendChannelData(conn, ban);
                    self.sendPrompt(conn);
                } else if (std.mem.eql(u8, req_type, "exec")) {
                    const cmd = r.readStr() orelse "";
                    if (want_reply) self.sendChanReply(conn, true);
                    var out_buf: [2048]u8 = undefined;
                    const res = shell.execute(cmd, sctx, &out_buf);
                    if (res.text.len > 0) self.sendChannelText(conn, res.text);
                    self.closeChannelClean(conn, 0);
                    return res.effect;
                } else if (std.mem.eql(u8, req_type, "env") or std.mem.eql(u8, req_type, "window-change")) {
                    if (want_reply) self.sendChanReply(conn, true);
                } else {
                    if (want_reply) self.sendChanReply(conn, false);
                }
                return .none;
            },
            MSG_CHANNEL_DATA => {
                if (!self.authed) {
                    conn.close();
                    return .none;
                }
                var r: BufReader = .{ .buf = body };
                _ = r.readU32() orelse return .none;
                const data = r.readStr() orelse return .none;
                return self.handleShellInput(conn, sctx, data);
            },
            MSG_CHANNEL_EOF, MSG_CHANNEL_CLOSE => {
                self.closeChannelClean(conn, 0);
                return .none;
            },
            else => return .none,
        }
    }

    fn sendChanReply(self: *SshSession, conn: *tcp.TcpConn, ok: bool) void {
        var buf: [8]u8 = undefined;
        var w: BufWriter = .{ .buf = &buf };
        w.putU8(if (ok) MSG_CHANNEL_SUCCESS else MSG_CHANNEL_FAILURE);
        w.putU32(self.client_chan);
        self.sendPacket(conn, w.slice());
    }

    fn handleShellInput(self: *SshSession, conn: *tcp.TcpConn, sctx: *const shell.ShellCtx, data: []const u8) shell.ShellEffect {
        for (data) |c| {
            if (c == 0x03) {
                // Ctrl-C
                self.line_len = 0;
                self.sendChannelData(conn, "^C\r\n");
                self.sendPrompt(conn);
            } else if (c == 0x04 and self.line_len == 0) {
                // Ctrl-D on empty line -> clean disconnect
                self.sendChannelData(conn, "logout\r\n");
                self.closeChannelClean(conn, 0);
                return .none;
            } else if (c == 0x7F or c == 0x08) {
                // Backspace
                if (self.line_len > 0) {
                    self.line_len -= 1;
                    if (self.has_pty) self.sendChannelData(conn, "\x08 \x08");
                }
            } else if (c == '\r' or c == '\n') {
                if (self.has_pty) self.sendChannelData(conn, "\r\n");
                var out_buf: [2048]u8 = undefined;
                const res = shell.execute(self.line_buf[0..self.line_len], sctx, &out_buf);
                self.line_len = 0;
                if (res.text.len > 0) self.sendChannelText(conn, res.text);
                switch (res.effect) {
                    .exit_session => {
                        self.closeChannelClean(conn, 0);
                        return .none;
                    },
                    .reboot => {
                        self.closeChannelClean(conn, 0);
                        return .reboot;
                    },
                    .crash_core0 => {
                        self.closeChannelClean(conn, 0);
                        return .crash_core0;
                    },
                    .set_app => |m| {
                        self.sendPrompt(conn);
                        return .{ .set_app = m };
                    },
                    .none => self.sendPrompt(conn),
                }
            } else if (c >= 0x20 and c < 0x7F) {
                if (self.line_len < self.line_buf.len) {
                    self.line_buf[self.line_len] = c;
                    self.line_len += 1;
                    if (self.has_pty) self.sendChannelData(conn, &[_]u8{c});
                }
            }
        }
        return .none;
    }

    /// Process available RX bytes on a TCP connection.
    pub fn poll(
        self: *SshSession,
        conn: *tcp.TcpConn,
        host_kp: *const Ed25519.KeyPair,
        sctx: *const shell.ShellCtx,
    ) shell.ShellEffect {
        if (conn.state == .closed) {
            if (self.phase != .idle) self.reset();
            return .none;
        }
        if (conn.just_accepted) {
            conn.just_accepted = false;
            self.reset();
            self.phase = .wait_banner;
            _ = conn.writeTx(SERVER_BANNER ++ "\r\n");
        }
        if (self.phase == .idle) return .none;

        // Phase 1: Receive client SSH-2.0-... banner line
        if (self.phase == .wait_banner) {
            const rx = conn.rxSlice();
            if (std.mem.indexOfScalar(u8, rx, '\n')) |nl| {
                var end = nl;
                if (end > 0 and rx[end - 1] == '\r') end -= 1;
                const line = rx[0..end];
                if (line.len >= 4 and std.mem.eql(u8, line[0..4], "SSH-")) {
                    const n = @min(line.len, self.v_c.len);
                    @memcpy(self.v_c[0..n], line[0..n]);
                    self.v_c_len = n;
                    conn.consumeRx(nl + 1);
                    self.phase = .kex;
                    self.sendKexInit(conn);
                } else {
                    conn.consumeRx(nl + 1);
                    return .none;
                }
            } else {
                return .none;
            }
        }

        // Phase 2+: Parse complete SSH-2 binary packets (plaintext or ChaCha20-Poly1305!)
        var loops: u32 = 0;
        while (loops < 8 and conn.state == .established) : (loops += 1) {
            const rx = conn.rxSlice();
            if (!self.rx_encrypted) {
                if (rx.len < 5) break;
                const plen = std.mem.readInt(u32, rx[0..4], .big);
                if (plen < 2 or plen > 4096) {
                    conn.close();
                    break;
                }
                if (rx.len < 4 + plen) break;
                const pad_len = rx[4];
                if (@as(usize, pad_len) + 1 > plen) {
                    conn.close();
                    break;
                }
                var payload_copy: [4096]u8 = undefined;
                const pay_len: usize = plen - 1 - pad_len;
                @memcpy(payload_copy[0..pay_len], rx[5 .. 5 + pay_len]);
                conn.consumeRx(4 + plen);
                self.rx_seq +%= 1;

                const eff = self.handlePayload(conn, host_kp, sctx, payload_copy[0..pay_len]);
                if (eff != .none) return eff;
            } else {
                if (rx.len < 20) break;
                const nonce = makeOpenSshNonce(self.rx_seq);
                const k_main: [32]u8 = self.k_c2s[0..32].*;
                const k_hdr: [32]u8 = self.k_c2s[32..64].*;

                // Decrypt 4-byte packet length with K_header counter=0
                var len_dec: [4]u8 = undefined;
                ChaCha20IETF.xor(&len_dec, rx[0..4], 0, k_hdr, nonce);
                const plen = std.mem.readInt(u32, &len_dec, .big);
                if (plen < 2 or plen > 4096) {
                    conn.close();
                    break;
                }
                const wire_len: usize = 4 + plen + 16;
                if (rx.len < wire_len) break;

                // Verify Poly1305 MAC over (enc_len || enc_body)
                const zeros32: [32]u8 = @splat(0);
                var poly_key: [32]u8 = undefined;
                ChaCha20IETF.xor(&poly_key, &zeros32, 0, k_main, nonce);
                var expected_tag: [16]u8 = undefined;
                Poly1305.create(&expected_tag, rx[0 .. 4 + plen], &poly_key);
                if (!std.crypto.timing_safe.eql([16]u8, expected_tag, rx[4 + plen ..][0..16].*)) {
                    log_mod.logFmt("SSH: Poly1305 MAC verification failed (seq={d})", .{self.rx_seq});
                    conn.close();
                    break;
                }

                // Decrypt body with K_main counter=1
                var plain: [4096]u8 = undefined;
                ChaCha20IETF.xor(plain[0..plen], rx[4 .. 4 + plen], 1, k_main, nonce);
                const pad_len = plain[0];
                if (@as(usize, pad_len) + 1 > plen) {
                    conn.close();
                    break;
                }
                const pay_len: usize = plen - 1 - pad_len;
                conn.consumeRx(wire_len);
                self.rx_seq +%= 1;

                const eff = self.handlePayload(conn, host_kp, sctx, plain[1 .. 1 + pay_len]);
                if (eff != .none) return eff;
            }
        }
        return .none;
    }
};

pub const SshServer = struct {
    host_kp: Ed25519.KeyPair = undefined,
    ready: bool = false,
    sessions: [tcp.MAX_CONNS]SshSession = @splat(.{}),

    pub fn init(self: *SshServer) !void {
        const entropy = @import("entropy.zig");
        const storage = @import("remoxfs.zig");
        var seed: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        if (!entropy.probe()) return error.EntropyUnavailable;
        const volume = if (storage.live) |*v| v else null;
        const provisioned = if (volume) |v| try v.loadIdentity(&seed) else false;
        if (!provisioned) {
            var input: [64]u8 = undefined;
            defer std.crypto.secureZero(u8, &input);
            if (!entropy.fill(&input)) return error.EntropyUnavailable;
            Sha256.hash(&input, &seed, .{});
            if (volume) |v| try v.installIdentity(&seed);
        }
        self.host_kp = try Ed25519.KeyPair.generateDeterministic(seed);
        var blob: [51]u8 = undefined;
        var writer: BufWriter = .{ .buf = &blob };
        writer.putStr("ssh-ed25519");
        writer.putStr(&self.host_kp.public_key.bytes);
        var digest: [32]u8 = undefined;
        Sha256.hash(writer.slice(), &digest, .{});
        var fingerprint: [43]u8 = undefined;
        _ = std.base64.standard_no_pad.Encoder.encode(&fingerprint, &digest);
        log_mod.logFmt("SSH Ed25519 SHA256:{s} ({s})", .{ &fingerprint, if (volume != null) @as([]const u8, "REMOXFS v3") else "temporary" });
        self.ready = true;
    }

    pub fn pollAll(self: *SshServer, tcp_stack: *tcp.TcpStack, sctx: *const shell.ShellCtx) shell.ShellEffect {
        if (!self.ready) return .none;
        for (&tcp_stack.conns, 0..) |*conn, idx| {
            if (conn.state != .closed and conn.local_port != tcp.SSH_PORT) continue;
            const eff = self.sessions[idx].poll(conn, &self.host_kp, sctx);
            if (eff != .none) return eff;
        }
        return .none;
    }
};

test "SSH RFC 4252 Ed25519 authorized_keys parsing and publickey proof verification" {
    const t = std.testing;
    const seed: [32]u8 = @splat(0x37);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    var blob_buf: [64]u8 = undefined;
    var bw: BufWriter = .{ .buf = &blob_buf };
    bw.putStr("ssh-ed25519");
    bw.putStr(&kp.public_key.bytes);
    const pub_blob = bw.slice();

    // Format as standard OpenSSH `authorized_keys` line
    var b64_buf: [128]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, pub_blob);
    var ak_line: [200]u8 = undefined;
    const ak = try std.fmt.bufPrint(&ak_line, "# comment\nssh-ed25519 {s} remox@test\n", .{b64});

    const chk_ok = checkAuthorizedKeys(ak, &kp.public_key.bytes);
    try t.expect(chk_ok.any_keys and chk_ok.matched);
    var wrong_key = kp.public_key.bytes;
    wrong_key[0] ^= 0xFF;
    const chk_bad = checkAuthorizedKeys(ak, &wrong_key);
    try t.expect(chk_bad.any_keys and !chk_bad.matched);

    // Construct valid RFC 4252 §7 signed payload & Ed25519 signature
    const sid: [32]u8 = @splat(0x5A);
    var msg_buf: [256]u8 = undefined;
    var mw: BufWriter = .{ .buf = &msg_buf };
    mw.putStr(&sid);
    mw.putU8(MSG_USERAUTH_REQUEST);
    mw.putStr("remox");
    mw.putStr("ssh-connection");
    mw.putStr("publickey");
    mw.putU8(1);
    mw.putStr("ssh-ed25519");
    mw.putStr(pub_blob);
    const sig = try kp.sign(mw.slice(), null);

    var sig_buf: [96]u8 = undefined;
    var sw: BufWriter = .{ .buf = &sig_buf };
    sw.putStr("ssh-ed25519");
    sw.putStr(&sig.toBytes());
    try t.expect(verifyPublicKeyProof(&sid, "remox", "ssh-connection", pub_blob, sw.slice()));

    // Tamper 1 bit in signature -> must reject!
    sig_buf[sw.pos - 1] ^= 0x01;
    try t.expect(!verifyPublicKeyProof(&sid, "remox", "ssh-connection", pub_blob, sig_buf[0..sw.pos]));
}
