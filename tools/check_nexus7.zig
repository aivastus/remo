//! Exercise the Pi 2 player's mapped-resource path on a little-endian host.
//! Supply the local RMXPAK01 archive on stdin. No frames or audio are saved.
const std = @import("std");
const engine = @import("engine");
const layout = @import("layout");

var store: [layout.size]u8 align(4) = undefined;
var player: engine.DemoEngine = undefined;
const width = 320;
const height = 256;
var screen: [width * height]u32 = undefined;

pub const nexus7_bank = struct {
    pub fn entry(comptime name: []const u8) layout.Entry {
        @setEvalBranchQuota(10000);
        for (layout.files) |e| if (std.mem.eql(u8, e.name, name)) return e;
        @compileError(name);
    }

    pub fn address(comptime name: []const u8) *const [entry(name).len]u8 {
        const e = entry(name);
        return store[e.offset..][0..e.len];
    }
};

extern "c" fn read(fd: c_int, ptr: [*]u8, len: usize) isize;

pub fn main() !void {
    var pos: usize = 0;
    while (pos < store.len) {
        const n = read(0, store[pos..].ptr, store.len - pos);
        if (n <= 0) return error.MissingPack;
        pos += @intCast(n);
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&store, &digest, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), layout.sha256)) return error.WrongPack;

    // CRC32s of the three selected frames per stage from the original
    // embedded player at nexus7 revision 3d46179, in REMOX menu order.
    const expected = [_]u32{
        0x3bab0ee8, 0x29c0590b, 0xc04087fa, 0x12d24e2a, 0x10d9468c, 0xc75b0fa0,
        0xa37d4453, 0x4eeca716, 0x0dcfbcf7, 0x980bbff9, 0x8c5543ed, 0xe48262c2,
        0xa6cce50e, 0x0511f84f, 0xfe316e42, 0x50932240, 0x82234583, 0xc1c1d83b,
    };
    player.initInPlace();
    for (expected, 1..) |want, selection| {
        // Perception and Ball are alternate entry points within two stages.
        switch (selection) {
            10 => player.jumpToPerception(),
            14 => player.jumpToBall(),
            else => {
                const earlier = @as(usize, @intFromBool(selection > 10)) + @as(usize, @intFromBool(selection > 14));
                player.jumpToStage(@fromBackingInt(@intCast(selection - 1 - earlier)));
            },
        }
        var crc = std.hash.crc.@"CRC-32/ISO-HDLC".init();
        for (1..161) |frame| {
            player.stepVbl();
            if (frame == 5 or frame == 52 or frame == 160) {
                @memset(&screen, 0);
                player.render(&screen, width, height);
                crc.update(std.mem.sliceAsBytes(&screen));
            }
        }
        if (crc.final() != want) {
            std.debug.print("Nexus 7 selection {d} expected {x}, got {x}\n", .{ selection, want, crc.final() });
            return error.FrameMismatch;
        }
    }
    std.debug.print("Verified 54 frame samples across 18 selections.\n", .{});
}
