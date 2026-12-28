//! First CTA-861 extension, after the mailbox has verified its checksum.
//! These are sink advertisements. They do not describe the active signal.
const std = @import("std");

pub const Caps = struct {
    uhd_modes: u32 = 0,
    allm: bool = false,
    vrr_min: u8 = 0,
    vrr_max: u16 = 0,
    amd_min: u8 = 0,
    amd_max: u8 = 0,

    fn forum(self: *Caps, data: []const u8) void {
        if (data.len >= 5) self.allm = data[4] & 2 != 0;
        if (data.len >= 7) {
            self.vrr_min = data[5] & 63;
            self.vrr_max = (@as(u16, data[5] & 0xc0) << 2) | data[6];
        }
    }
};

pub fn parse(cta: *const [128]u8) Caps {
    var caps: Caps = .{};
    if (cta[0] != 2 or cta[2] > 127) return caps;
    var at: usize = 4;
    while (at < cta[2]) {
        const tag = cta[at];
        const end = at + 1 + (tag & 31);
        if (end > cta[2]) break;
        const data = cta[at + 1 .. end];
        switch (tag >> 5) {
            2 => for (data) |vic| {
                if (vic >= 93 and vic <= 97) caps.uhd_modes |= @as(u32, 1) << @intCast(vic - 93);
            },
            3 => if (data.len >= 3) {
                switch (std.mem.readInt(u24, data[0..3], .little)) {
                    0xc45dd8 => caps.forum(data[3..]),
                    0x00001a => if (data.len >= 7) {
                        caps.amd_min = data[5];
                        caps.amd_max = data[6];
                    },
                    else => {},
                }
            },
            7 => if (data.len >= 3 and data[0] == 0x79) caps.forum(data[3..]),
            else => {},
        }
        at = end;
    }
    return caps;
}

test "read CTA video, HDMI Forum and AMD blocks independently" {
    const data = [_]u8{ 0x42, 93, 95, 0x6a, 0xd8, 0x5d, 0xc4, 1, 0, 0, 0, 2, 40, 120, 0x67, 26, 0, 0, 1, 1, 48, 60 };
    var block = [_]u8{ 2, 3, 4 + data.len, 0 } ++ data ++ @as([124 - data.len]u8, @splat(0));
    try std.testing.expectEqualDeep(Caps{ .uhd_modes = 5, .allm = true, .vrr_min = 40, .vrr_max = 120, .amd_min = 48, .amd_max = 60 }, parse(&block));
    block[7..11].* = .{ 0xea, 0x79, 0, 0 };
    block[16] = 0x40 | 40;
    try std.testing.expectEqual(376, parse(&block).vrr_max);
    block[2] = 17;
    try std.testing.expectEqualDeep(Caps{ .uhd_modes = 5 }, parse(&block));
}
