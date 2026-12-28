//! Castagnoli CRC for word-aligned, uncached Hyp reports. The lookup table
//! removes 32 conditional iterations per telemetry word on Cortex-A7.
const table = blk: {
    @setEvalBranchQuota(5000);
    var values: [256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = i;
        for (0..8) |_| c = (c >> 1) ^ (if (c & 1 != 0) @as(u32, 0x82f63b78) else 0);
        values[i] = c;
    }
    break :blk values;
};

inline fn advance(c: u32) u32 {
    return table[c & 255] ^ (c >> 8);
}

pub inline fn word(crc: u32, input: u32) u32 {
    var c = crc ^ input;
    inline for (0..4) |_| c = advance(c);
    return c;
}

pub fn hash(data: []const u8) u32 {
    var c: u32 = 0xffffffff;
    for (data) |b| c = advance(c ^ b);
    return ~c;
}

test "little-endian words agree with CRC32C check vector" {
    const t = @import("std").testing;
    try t.expectEqual(@as(u32, 0xe3069283), hash("123456789"));
    const c = word(word(0xffffffff, 0x34333231), 0x38373635);
    try t.expectEqual(hash("12345678"), ~c);
    try t.expectEqual(hash("123456789"), ~advance(c ^ '9'));
}
