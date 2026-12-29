//! Signed ARMv7 code/data envelope. Fixed destinations come from the ABI,
//! never from the filesystem. Check the complete envelope before publication.
const std = @import("std");
const abi = @import("service_abi.zig");
const Ed25519 = std.crypto.sign.Ed25519;
const header = 32;
const sig_len = 64;
const magic = "RMXSVC01";
const version = 1;

fn word(data: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .little);
}

pub const Image = struct {
    text: []const u8,
    constants: []const u8,
    data: []const u8,
    workspace: usize,
};

const state_at = @offsetOf(abi.Player, "state") / @sizeOf(usize) * 4;
const state_end = state_at + 20 + 64;

pub fn sceneAddress(constants: []const u8, code: usize) ?u32 {
    if (constants.len < state_end + 12 or !std.mem.eql(u8, constants[state_end..][0..8], abi.scene_magic_bytes)) return null;
    const ptr = word(constants, state_end + 8);
    const base = abi.Role.nexus7.text();
    if (ptr % 4 != 0 or ptr < base or ptr - base >= code) return null;
    return ptr;
}

pub fn verify(role: abi.Role, image: []const u8, key: [32]u8) !Image {
    if (image.len < header + sig_len or image.len > abi.max_image) return error.BadLength;
    const body = image[0 .. image.len - sig_len];
    if (!std.mem.eql(u8, body[0..8], magic) or word(body, 8) != version or word(body, 12) != @backingInt(role)) return error.BadService;
    const code = word(body, 16);
    const ro = word(body, 20);
    const data = word(body, 24);
    const workspace = word(body, 28);
    if (code == 0 or code % 4 != 0 or @as(u64, code) + ro + data != body.len - header or
        workspace < data or workspace > role.capacity()) return error.BadLayout;
    const api_len: usize = 4 * (@as(usize, switch (role) {
        .quickjs => @sizeOf(abi.Javascript),
        .nexus7 => @offsetOf(abi.Player, "state"),
        .tvcal => @sizeOf(abi.TvCal),
        .scenes => @sizeOf(abi.Scenes),
        .desktop => @sizeOf(@import("desktop_api.zig").Api),
        .quake => @sizeOf(abi.Quake),
        .doom3 => @sizeOf(abi.Doom3),
    }) / @sizeOf(usize));
    if (ro < api_len) return error.BadTable;
    const constants = body[header + code ..][0..ro];
    for (0..api_len / 4) |i| {
        const address = word(constants, i * 4);
        if (address % 4 != 0 or address < role.text() or address - role.text() >= code) return error.BadTable;
    }
    const signature = Ed25519.Signature.fromBytes(image[body.len..][0..sig_len].*);
    signature.verify(body, try Ed25519.PublicKey.fromBytes(key)) catch return error.BadSignature;
    return .{ .text = body[header..][0..code], .constants = constants, .data = body[header + code + ro ..], .workspace = workspace };
}

// Only services with an explicit compatible state contract may change
// underneath a running player. Earlier v1 binaries still work on launch.
pub fn resumable(old: []const u8, next: Image) bool {
    const at = state_at;
    const end = state_end;
    if (old.len < end or next.constants.len < end or next.data.len != 0) return false;
    const tag = next.constants[at..end];
    return std.mem.eql(u8, tag[0..8], "N7STATE1") and
        word(tag, 8) != 0 and word(tag, 12) == next.workspace and
        word(tag, 16) == abi.Role.nexus7.data() and
        std.mem.eql(u8, tag[20..], @import("nexus7_layout.zig").sha256) and
        std.mem.eql(u8, old[at..end], tag);
}

test "wrong role, stale signature, invalid function pointer and oversized workspace fail before use" {
    const t = std.testing;
    const role = abi.Role.quickjs;
    const pair = try Ed25519.KeyPair.generateDeterministic(@splat(1));
    const key = pair.public_key.toBytes();
    var image: [header + 4 + @sizeOf(abi.Javascript) + sig_len]u8 = @splat(0);
    @memcpy(image[0..8], magic);
    std.mem.writeInt(u32, image[8..12], version, .little);
    std.mem.writeInt(u32, image[16..20], 4, .little);
    std.mem.writeInt(u32, image[20..24], @sizeOf(abi.Javascript), .little);
    const body = image[0 .. image.len - sig_len];
    for (0..@sizeOf(abi.Javascript) / 4) |i| std.mem.writeInt(u32, body[header + 4 + 4 * i ..][0..4], @intCast(role.text()), .little);
    image[body.len..].* = (try pair.sign(body, null)).toBytes();
    _ = try verify(role, &image, key);
    try t.expectError(error.BadService, verify(.nexus7, &image, key));
    try t.expectError(error.BadLength, verify(role, image[0..30], key));
    image[header] ^= 1;
    try t.expectError(error.BadSignature, verify(role, &image, key));
    image[header + 4] ^= 1;
    try t.expectError(error.BadTable, verify(role, &image, key));
    image[31] = 0xff;
    try t.expectError(error.BadLayout, verify(role, &image, key));
}

test "live player replacement requires the same state and asset contract" {
    const t = std.testing;
    const at = @offsetOf(abi.Player, "state") / @sizeOf(usize) * 4;
    var old: [at + 84]u8 = @splat(0);
    const tag = old[at..];
    @memcpy(tag[0..8], "N7STATE1");
    std.mem.writeInt(u32, tag[8..12], 1, .little);
    std.mem.writeInt(u32, tag[12..16], 1234, .little);
    std.mem.writeInt(u32, tag[16..20], @intCast(abi.Role.nexus7.data()), .little);
    @memcpy(tag[20..], @import("nexus7_layout.zig").sha256);
    var copy = old;
    var next: Image = .{ .text = "", .constants = &copy, .data = "", .workspace = 1234 };
    try t.expect(resumable(&old, next));
    try t.expect(!resumable(old[0..at], next));
    for ([_]usize{ 0, 8, 12, 16, 20, 83 }) |offset| {
        copy[at + offset] ^= 2;
        try t.expect(!resumable(&old, next));
        copy[at + offset] ^= 2;
    }
    next.workspace += 1;
    try t.expect(!resumable(&old, next));
    next.workspace -= 1;
    next.data = "init";
    try t.expect(!resumable(&old, next));
    next.data = "";
    next.constants = copy[0 .. copy.len - 1];
    try t.expect(!resumable(&old, next));
}

test "optional scene callback must be inside signed ARM code" {
    const t = std.testing;
    const base: u32 = @intCast(abi.Role.nexus7.text());
    var table: [state_end + 12]u8 = @splat(0);
    @memcpy(table[state_end..][0..8], abi.scene_magic_bytes);
    const addr = table[state_end + 8 ..];
    std.mem.writeInt(u32, addr, base + 4, .little);
    try t.expectEqual(@as(?u32, base + 4), sceneAddress(&table, 8));
    try t.expectEqual(null, sceneAddress(table[0 .. table.len - 1], 8));
    try t.expectEqual(null, sceneAddress(&table, 4));
    table[state_end] ^= 1;
    try t.expectEqual(null, sceneAddress(&table, 8));
    table[state_end] ^= 1;
    for ([_]u32{ base - 4, base + 2, base + 8 }) |invalid| {
        std.mem.writeInt(u32, addr, invalid, .little);
        try t.expectEqual(null, sceneAddress(&table, 8));
    }
}

test "every RMS role has separate aligned code constants and writable storage" {
    const t = std.testing;
    const roles = std.enums.values(abi.Role);
    for (roles, 0..) |role, i| {
        const parts = [_]usize{ role.text(), role.constants(), role.data() };
        for (parts, 0..) |a, k| {
            const len = if (k == 2) role.capacity() else abi.block;
            try t.expect(a % abi.block == 0);
            try t.expect(a + len <= abi.staging or a >= @import("uhd.zig").required);
            for (roles[0 .. i + 1]) |other| {
                for ([_]usize{ other.text(), other.constants(), other.data() }, 0..) |b, j| {
                    if (other == role and j == k) continue;
                    const size = if (j == 2) other.capacity() else abi.block;
                    try t.expect(a + len <= b or b + size <= a);
                }
            }
        }
    }
}
