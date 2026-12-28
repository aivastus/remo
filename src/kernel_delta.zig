//! A delta is the bytewise difference (XOR) against the last staged image,
//! zero-extended or truncated to the target length, then LZ4-compressed.
//! Reconstruct into separate scratch so an invalid update cannot destroy
//! the last known base. Digests provide identity, not sender authorization.
const std = @import("std");

pub fn matches(bytes: []const u8, expected: *const [32]u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.mem.eql(u8, &digest, expected);
}

pub fn restore(base: []const u8, delta: []u8, expected: *const [32]u8) bool {
    const n = @min(base.len, delta.len);
    for (delta[0..n], base[0..n]) |*out, b| out.* ^= b;
    return matches(delta, expected);
}

test "delta handles longer and shorter images, rejects damage and leaves the base intact" {
    const base = "old-contents";
    for ([_][]const u8{ "new", base, "more content here" }) |next| {
        var data: [64]u8 = undefined;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(next, &digest, .{});
        const bytes = data[0..next.len];
        for (next, 0..) |b, i| bytes[i] = b ^ (if (i < base.len) base[i] else 0);
        const first = bytes[0];
        bytes[0] ^= 1;
        try std.testing.expect(!restore(base, bytes, &digest));
        for (next, 0..) |b, i| bytes[i] = b ^ (if (i < base.len) base[i] else 0);
        try std.testing.expectEqual(first, bytes[0]);
        try std.testing.expect(restore(base, bytes, &digest));
        try std.testing.expectEqualSlices(u8, next, bytes);
    }
}
