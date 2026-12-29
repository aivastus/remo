//! REMOX Package 1. Uses a caller-owned bounded workspace on ARMv7.
//! Each member has independent XZ streams so reads never require all assets.
const std = @import("std");
const crc = @import("remoxfs3.zig").Crc.hash;
pub const header_len = 64;
const entry_len = 128;
const chunk_len = 24;
const chunk_limit = 256 * 1024;
const max_files = 4096;
const max_chunks = 65536;

fn int(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
}
pub const Header = struct {
    files: usize,
    chunks: usize,
    index_crc: u32,
    size: u64,
    pub fn parse(b: []const u8, size: u64) !Header {
        if (b.len != header_len or !std.mem.eql(u8, b[0..8], "RMXRPG01") or int(u32, b[8..]) != chunk_limit or
            crc(b[0..40]) != int(u32, b[40..]) or !std.mem.allEqual(u8, b[44..], 0)) return error.BadHeader;
        const h = Header{ .files = int(u32, b[12..]), .chunks = int(u32, b[16..]), .index_crc = int(u32, b[20..]), .size = int(u64, b[32..]) };
        if (h.files == 0 or h.files > max_files or h.chunks > max_chunks or h.size != size or size < header_len + h.indexSize()) return error.BadHeader;
        return h;
    }
    pub fn indexSize(h: Header) usize {
        return entry_len * h.files + chunk_len * h.chunks;
    }
    pub fn find(h: Header, index: []const u8, path: []const u8) !Member {
        if (index.len != h.indexSize() or crc(index) != h.index_crc) return error.BadIndex;
        for (0..h.files) |i| {
            const b = index[i * entry_len ..][0..entry_len];
            const name = std.mem.sliceTo(b[0..112], 0);
            if (!std.mem.eql(u8, name, path)) continue;
            const size = int(u64, b[112..]);
            const start = int(u32, b[120..]);
            const count = int(u32, b[124..]);
            if (start > h.chunks or count > h.chunks - start or count != size / chunk_limit + @as(u64, @intFromBool(size % chunk_limit != 0))) return error.BadMember;
            return .{ .size = size, .table = index[h.files * entry_len + start * chunk_len ..][0 .. count * chunk_len], .header = h };
        }
        return error.MissingMember;
    }
};
pub const Member = struct {
    size: u64,
    table: []const u8,
    header: Header,
    pub fn chunk(m: Member, i: usize) !Chunk {
        if (i >= m.table.len / chunk_len) return error.BadChunk;
        const b = m.table[i * chunk_len ..];
        const c = Chunk{ .offset = int(u64, b), .stored = int(u32, b[8..]), .raw = int(u32, b[12..]), .packed_crc = int(u32, b[16..]), .raw_crc = int(u32, b[20..]) };
        if (c.offset < header_len + m.header.indexSize() or c.offset > m.header.size or c.stored > m.header.size - c.offset or
            c.stored == 0 or c.stored > c.raw or c.raw != @min(chunk_limit, m.size - @as(u64, i) * chunk_limit)) return error.BadChunk;
        return c;
    }
};
pub const Chunk = struct {
    offset: u64,
    stored: usize,
    raw: usize,
    packed_crc: u32,
    raw_crc: u32,
    pub fn unpack(c: Chunk, packed_bytes: []const u8, out: []u8, scratch: []u8) !void {
        if (packed_bytes.len != c.stored or out.len != c.raw or crc(packed_bytes) != c.packed_crc) return error.BadPayload;
        if (c.stored == c.raw) {
            @memcpy(out, packed_bytes);
        } else {
            if (c.stored < 32 or packed_bytes[6] != 0 or packed_bytes[7] != 1) return error.BadXZ;
            var alloc = std.heap.FixedBufferAllocator.init(scratch);
            var input: std.Io.Reader = .fixed(packed_bytes);
            var d = try std.compress.xz.Decompress.init(&input, alloc.allocator(), &.{});
            defer d.deinit();
            try d.reader.readSliceAll(out);
            if (d.reader.takeByte()) |_| return error.ExcessOutput else |err| if (err != error.EndOfStream) return err;
            if (input.bufferedLen() != 0 or d.err != null) return error.BadXZ;
        }
        if (crc(out) != c.raw_crc) return error.BadDecodedCRC;
    }
};

// A PRG describes a registered service and an exact package dependency.
// It contains no executable addresses or native code.
pub const Program = struct {
    pub const bytes = 272;
    package: []const u8,
    member: []const u8,
    size: u64,
    index_crc: u32,
    pub fn parse(b: []const u8) !Program {
        if (b.len != bytes or !std.mem.eql(u8, b[0..8], "RMXPRG01") or !std.mem.eql(u8, b[8..24], "p2d3.corridor.v1") or
            crc(b[0..268]) != int(u32, b[268..])) return error.BadProgram;
        const path = std.mem.sliceTo(b[36..156], 0);
        const member = std.mem.sliceTo(b[156..268], 0);
        if (path.len == 0 or path.len >= 120 or member.len == 0 or member.len >= 112) return error.BadProgram;
        return .{ .package = path, .member = member, .size = int(u64, b[24..]), .index_crc = int(u32, b[32..]) };
    }
};

pub fn loadMember(package_path: []const u8, member_name: []const u8, workspace: []u8, dst: []u8) ![]const u8 {
    const fs = @import("remoxfs.zig");
    const v = if (fs.live) |*p| p else return error.RequiresV3;
    const file = try v.lookup(package_path, false) orelse return error.MissingPackage;
    var header: [header_len]u8 = undefined;
    try v.readAt(&file, 0, &header);
    const h = try Header.parse(&header, file.size);
    if (workspace.len < h.indexSize() + chunk_limit) return error.NoWorkspace;
    const index = workspace[0..h.indexSize()];
    try v.readAt(&file, header_len, index);
    const m = try h.find(index, member_name);
    if (m.size == 0 or m.size > dst.len) return error.BadMember;
    const wire = workspace[index.len..][0..chunk_limit];
    const arena = workspace[index.len + wire.len ..];
    for (0..m.table.len / chunk_len) |i| {
        const mk = @import("multikernel.zig");
        const net_mod = @import("net.zig");
        const hw_mod = @import("hw.zig");
        mk.beat(0);
        @atomicStore(u32, &net_mod.last_net_poll_ms, @truncate(hw_mod.nowUs() / 1000), .release);
        const c = try m.chunk(i);
        try v.readAt(&file, c.offset, wire[0..c.stored]);
        try c.unpack(wire[0..c.stored], dst[i * chunk_limit ..][0..c.raw], arena);
    }
    return dst[0..@intCast(m.size)];
}

pub fn loadProgram(path: []const u8, workspace: []u8, dst: []u8) ![]const u8 {
    const fs = @import("remoxfs.zig");
    const v = if (fs.live) |*p| p else return error.RequiresV3;
    var prg: [Program.bytes]u8 = undefined;
    const n = fs.readFile(path, &prg) orelse return error.MissingProgram;
    const program = try Program.parse(prg[0..n]);
    const file = try v.lookup(program.package, false) orelse return error.MissingPackage;
    if (file.size != program.size) return error.WrongPackage;
    var header: [header_len]u8 = undefined;
    try v.readAt(&file, 0, &header);
    const h = try Header.parse(&header, file.size);
    if (h.index_crc != program.index_crc) return error.WrongPackage;
    if (workspace.len < h.indexSize() + chunk_limit) return error.NoWorkspace;
    const index = workspace[0..h.indexSize()];
    try v.readAt(&file, header_len, index);
    const m = try h.find(index, program.member);
    if (m.size == 0 or m.size > dst.len) return error.BadMember;
    const wire = workspace[index.len..][0..chunk_limit];
    const arena = workspace[index.len + wire.len ..];
    for (0..m.table.len / chunk_len) |i| {
        const mk = @import("multikernel.zig");
        const net_mod = @import("net.zig");
        const hw_mod = @import("hw.zig");
        mk.beat(0);
        @atomicStore(u32, &net_mod.last_net_poll_ms, @truncate(hw_mod.nowUs() / 1000), .release);
        const c = try m.chunk(i);
        try v.readAt(&file, c.offset, wire[0..c.stored]);
        try c.unpack(wire[0..c.stored], dst[i * chunk_limit ..][0..c.raw], arena);
    }
    return dst[0..@intCast(m.size)];
}

test "descriptor requires the registered service, checksum and both paths" {
    var b: [Program.bytes]u8 = @splat(0);
    @memcpy(b[0..8], "RMXPRG01");
    @memcpy(b[8..24], "p2d3.corridor.v1");
    b[36] = 'a';
    std.mem.writeInt(u32, b[268..], crc(b[0..268]), .little);
    try std.testing.expectError(error.BadProgram, Program.parse(&b));
    b[156] = 'b';
    std.mem.writeInt(u32, b[268..], crc(b[0..268]), .little);
    const program = try Program.parse(&b);
    try std.testing.expectEqualStrings("a", program.package);
    try std.testing.expectEqualStrings("b", program.member);
    b[24] ^= 1;
    try std.testing.expectError(error.BadProgram, Program.parse(&b));
    b[8] ^= 1;
    std.mem.writeInt(u32, b[268..], crc(b[0..268]), .little);
    try std.testing.expectError(error.BadProgram, Program.parse(&b));
}

test "index bounds and stored chunk corruption" {
    const n = header_len + entry_len + chunk_len;
    var index: [entry_len + chunk_len]u8 = @splat(0);
    index[0] = 'a';
    std.mem.writeInt(u64, index[112..120], 3, .little);
    std.mem.writeInt(u32, index[124..128], 1, .little);
    std.mem.writeInt(u64, index[128..136], n, .little);
    std.mem.writeInt(u32, index[136..140], 3, .little);
    std.mem.writeInt(u32, index[140..144], 3, .little);
    std.mem.writeInt(u32, index[144..148], crc("abc"), .little);
    std.mem.writeInt(u32, index[148..152], crc("abc"), .little);
    var h = Header{ .chunks = 1, .files = 1, .index_crc = crc(&index), .size = n + 3 };
    const m = try h.find(&index, "a");
    const c = try m.chunk(0);
    var bytes: [3]u8 = undefined;
    try c.unpack("abc", &bytes, &.{});
    try std.testing.expectError(error.BadPayload, c.unpack("abd", &bytes, &.{}));
    try std.testing.expectError(error.BadChunk, m.chunk(1));
    index[128] ^= 1;
    try std.testing.expectError(error.BadIndex, h.find(&index, "a"));
    h.index_crc = crc(&index);
    const bad = try h.find(&index, "a");
    try std.testing.expectError(error.BadChunk, bad.chunk(0));
}
