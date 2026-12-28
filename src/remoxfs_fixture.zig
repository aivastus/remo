// In-memory SD adapter for the v2 -> v3 migration test.
const std = @import("std");
pub const IS_ARMV7 = true;
pub const MAX_STAGE_SIZE = 16 << 20;
pub var async_state: u8 = 0;
pub var card = struct { ready: bool = true, total_sectors: u64 = 131072 }{};
const Part = struct { part_type: u8 = 0x52, num_sectors: u32 = 131000, lba_start: u32 = 32 };
pub var vol = struct { mounted: bool = false, parts: [1]Part = .{.{}} }{};
const Ext = struct { start_lba: u32, num_sectors: u32 };
pub fn findContiguousExtent(_: []const u8) ?Ext {
    return null;
}
pub fn createContiguousContainer(_: []const u8, _: u32) ?Ext {
    return null;
}
var data: [64 << 20]u8 = undefined;
var stage: [MAX_STAGE_SIZE]u8 = undefined;
pub var buffers: @import("remoxfs3.zig").Buffers = undefined;
pub var cut: ?u32 = null;
pub fn stageSlice(n: usize) []u8 {
    return stage[0..n];
}
pub fn readBlocks(lba: u32, out: []u8) bool {
    @memcpy(out, data[lba * 512 ..][0..out.len]);
    return true;
}
pub const readBlock = readBlocks;
pub fn writeBlocks(lba: u32, in: []const u8) bool {
    if (cut == lba) return false;
    @memcpy(data[lba * 512 ..][0..in.len], in);
    return true;
}
pub const writeBlock = writeBlocks;
pub fn nowUs() u64 {
    return 1;
}
pub fn beat(_: usize) void {}
pub fn logFmt(comptime _: []const u8, _: anytype) void {}
pub fn crc32(b: []const u8) u32 {
    return std.hash.crc.@"CRC-32/ISO-HDLC".hash(b);
}
