//! REMO-NET v3 bulk writes. A bitmap identifies lost fragments. Only a
//! CRC-checked complete record can advance the SD writer. Lost replies are safe.
const std = @import("std");
const rfs = @import("remoxfs.zig");
const v3 = rfs.v3;
const hw = @import("hw.zig");
const layout = @import("storage_layout.zig");
const services = @import("matrix_services.zig");
pub const migrate = 0x40;
pub const begin = 0x41;
pub const data = 0x42;
pub const flush = 0x43;
pub const finish = 0x44;
pub const stat = 0x45;
pub const cancel = 0x46;
pub const snaps = 0x47;
pub const read = 0x48;
pub const health = 0x49;
pub const gollum = 0x4a;
pub const scrub = 0x4b;
pub const hardware = 0x4c;
const fragment = 1400;
const fragments = (v3.record_size + fragment - 1) / fragment;
const Bitmap = [(fragments + 7) / 8]u8;
var seen: Bitmap = @splat(0);
var transfer: u32 = 0;
var last: u64 = 0;
const hold_us = 2_000_000;
pub fn busy() bool {
    return transfer != 0 and (hw.nowUs() -% last) < hold_us;
}
fn get(comptime T: type, b: []const u8) T {
    return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
}
fn put(comptime T: type, b: []u8, n: T) void {
    std.mem.writeInt(T, b[0..@sizeOf(T)], n, .little);
}
fn progress(v: *const rfs.Volume, out: []u8) usize {
    put(u64, out, v.offset);
    put(u32, out[8..], v.running.final());
    return 12;
}
pub fn handle(cmd: u8, b: []const u8, out: []u8, desktop: bool) !usize {
    if (!hw.IS_ARMV7) return error.Unsupported;
    if (cmd == hardware) return @import("board_status.zig").format(out).len;
    if (cmd == health) return @import("foundation.zig").formatQuorum(out).len;
    if (cmd == gollum) {
        if (b.len > 1 or (b.len == 1 and b[0] >= 4)) return error.BadRequest;
        return @import("gollum.zig").formatStatus(out, if (b.len == 0) null else @intCast(b[0])).len;
    }
    if (!desktop and cmd != snaps and cmd != stat and cmd != read) {
        const volume = if (rfs.live) |*p| p else return error.NotMounted;
        const name = switch (cmd) {
            begin => if (b.len >= 17) b[16..] else return error.BadRequest,
            data, flush, finish, cancel => volume.root.pending[0..volume.root.name_len],
            else => return error.DesktopRequired,
        };
        const uhd = @import("uhd.zig");
        if (services.roleFor(name) == null and !(uhd.active and std.mem.eql(u8, name, uhd.path))) return error.DesktopRequired;
    }
    if (cmd == scrub) {
        if (b.len != 1 or b[0] > 1 or rfs.live == null) return error.BadRequest;
        return rfs.scrubV3(out, b[0] != 0).len;
    }
    if (cmd == migrate) {
        if (b.len != 16 or !std.mem.eql(u8, b[0..8], "MIGRATE3")) return error.BadRequest;
        try rfs.migrate(get(u64, b[8..]));
        return rfs.listV3(out, "", false).len;
    }
    const v = if (rfs.live) |*p| p else return error.NotMounted;
    if (cmd == snaps) return rfs.listV3(out, "", true).len;
    if (cmd == stat) {
        const e = try v.lookup(b, false) orelse return error.NotFound;
        put(u64, out, e.size);
        put(u32, out[8..], e.crc);
        return 12;
    }
    if (cmd == read) {
        if (b.len < 11) return error.BadRequest;
        const len = get(u16, b[8..]);
        if (len > out.len) return error.BadRequest;
        const e = try v.lookup(b[10..], false) orelse return error.NotFound;
        try v.readAt(&e, get(u64, b), out[0..len]);
        return len;
    }
    // Cancel identifies a file by CRC, which is zero for an empty file.
    if (b.len < 4 or (cmd != cancel and get(u32, b) == 0)) return error.BadRequest;
    const token = get(u32, b);
    if (cmd == begin) {
        if (b.len < 17 or (busy() and token != transfer)) return error.Busy;
        const entry = try v3.Entry.init(b[16..], get(u64, b[4..]), get(u32, b[12..]), 0);
        try v.begin(entry);
        transfer = token;
        last = hw.nowUs();
        seen = @splat(0);
        return progress(v, out);
    }
    if (cmd == cancel) {
        if (v.root.name_len == 0 or token != v.root.expected_crc or !std.mem.eql(u8, b[4..], v.root.pending[0..v.root.name_len])) return error.WrongObject;
        try v.cancel();
        transfer = 0;
        return 0;
    }
    if (token != transfer or v.root.name_len == 0) return error.NoSession;
    last = hw.nowUs();
    if (cmd == finish) {
        services.verifyPending(v) catch |err| {
            if (err != error.Incomplete) {
                try v.cancel();
                transfer = 0;
            }
            return err;
        };
        const is_player = services.roleFor(v.root.pending[0..v.root.name_len]) == .nexus7;
        try v.finish(null);
        if (is_player) services.queuePlayer();
        transfer = 0;
        return 0;
    }
    if (b.len < 12) return error.BadRequest;
    const off = get(u64, b[4..]);
    if (off != v.offset or off >= v.root.expected) return progress(v, out);
    const n: usize = @intCast(@min(v3.record_size, v.root.expected - off));
    const buffer: [*]u8 = @ptrFromInt(layout.upload);
    if (cmd == data) {
        if (b.len < 15) return error.BadRequest;
        const id: usize = get(u16, b[12..]);
        const pos = id * fragment;
        if (pos >= n or b.len - 14 != @min(fragment, n - pos)) return error.BadRequest;
        @memcpy(buffer[pos..][0 .. b.len - 14], b[14..]);
        seen[id / 8] |= @as(u8, 1) << @intCast(id % 8);
        return 0;
    }
    if (cmd != flush or b.len != 16) return error.BadRequest;
    for (0..(n + fragment - 1) / fragment) |id| {
        if (seen[id / 8] & (@as(u8, 1) << @intCast(id % 8)) == 0) {
            @memcpy(out[0..seen.len], &seen);
            return seen.len;
        }
    }
    seen = @splat(0);
    try v.append(off, buffer[0..n], get(u32, b[12..]));
    return progress(v, out);
}
