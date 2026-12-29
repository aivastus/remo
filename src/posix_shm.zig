//! REMOX Phase C: Hardware-Isolated Bounded W^X Shared Memory (`shm_open` / `mmap` / `munmap`).
//! Maps 4 static 1 MiB shared-memory arenas (`0x0680_0000..0x06BF_FFFF`) onto ARMv7 MMU Domains 9..12.
//! Strictly W^X: both Stage-1 (`DESC_XN`) and Stage-2 (`S2_XN`) forbid execution; `PROT_EXEC` is rejected.
//! Only processes that explicitly `mmap()` a region have its domain bit enabled in CP15 `DACR`.
const std = @import("std");

pub const MAX_SHM_REGIONS: usize = 4;
pub const SHM_MB_START: u32 = 104; // 0x0680_0000 (right above the 8 x 1 MiB app sandboxes 96..103!)
pub const SHM_BASE_ADDR: usize = @as(usize, SHM_MB_START) << 20;
pub const SHM_STRIDE: usize = 0x0010_0000; // 1 MiB per hardware MMU Domain (Domains 9..12)
pub const SHM_DOMAIN_BASE: u8 = 9;

// POSIX mmap protection & flags
pub const PROT_NONE: u32 = 0;
pub const PROT_READ: u32 = 1;
pub const PROT_WRITE: u32 = 2;
pub const PROT_EXEC: u32 = 4;
pub const MAP_SHARED: u32 = 1;
pub const MAP_PRIVATE: u32 = 2;

pub const ShmRegion = struct {
    used: bool = false,
    size: u32 = SHM_STRIDE,
    ref_count: u32 = 0,
    name_len: u8 = 0,
    name: [32]u8 = @splat(0),

    pub fn nameSlice(self: *const ShmRegion) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *ShmRegion, s: []const u8) void {
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
        self.name_len = @intCast(n);
    }
};

pub const ShmTable = struct {
    regions: [MAX_SHM_REGIONS]ShmRegion = @splat(.{}),

    /// Open an existing named SHM region or create a new one (if `create` is true).
    /// Returns region index `0..3` or null if missing/full/invalid.
    pub fn open(self: *ShmTable, raw_name: []const u8, create: bool) ?usize {
        const name = std.mem.trim(u8, raw_name, "/");
        if (name.len == 0 or name.len > 32) return null;
        for (name) |c| {
            if (c < 0x21 or c > 0x7E or c == '/') return null;
        }
        for (&self.regions, 0..) |*r, idx| {
            if (r.used and std.mem.eql(u8, r.nameSlice(), name)) {
                r.ref_count +|= 1;
                return idx;
            }
        }
        if (!create) return null;
        for (&self.regions, 0..) |*r, idx| {
            if (!r.used) {
                r.* = .{ .used = true, .size = SHM_STRIDE, .ref_count = 1 };
                r.setName(name);
                return idx;
            }
        }
        return null;
    }

    pub fn release(self: *ShmTable, idx: usize) void {
        if (idx >= MAX_SHM_REGIONS or !self.regions[idx].used) return;
        if (self.regions[idx].ref_count > 1) {
            self.regions[idx].ref_count -= 1;
        } else {
            self.regions[idx] = .{};
        }
    }

    pub fn baseAddr(idx: usize) usize {
        return SHM_BASE_ADDR + idx * SHM_STRIDE;
    }

    pub fn slotForAddr(addr: usize) ?usize {
        if (addr < SHM_BASE_ADDR or addr >= SHM_BASE_ADDR + MAX_SHM_REGIONS * SHM_STRIDE) return null;
        if ((addr & (SHM_STRIDE - 1)) != 0) return null;
        return (addr - SHM_BASE_ADDR) >> 20;
    }

    /// Validate POSIX W^X mmap rules: strictly forbids PROT_EXEC on shared memory!
    pub fn validateMmap(prot: u32, len: usize) bool {
        if ((prot & PROT_EXEC) != 0) return false; // Strict W^X: SHM is NEVER executable!
        if (len == 0 or len > SHM_STRIDE) return false;
        return true;
    }
};

test "SHM open/reuse/release and strict W^X mmap rejection" {
    const t = std.testing;
    var tbl: ShmTable = .{};
    const s0 = tbl.open("/frame_ring", true).?;
    try t.expectEqual(@as(usize, 0), s0);
    try t.expectEqual(s0, tbl.open("frame_ring", false).?);
    try t.expectEqual(@as(u32, 2), tbl.regions[s0].ref_count);
    try t.expectEqual(@as(?usize, null), tbl.open("missing", false));
    try t.expectEqual(@as(?usize, null), tbl.open("../bad", true));

    // Strict W^X enforcement
    try t.expect(ShmTable.validateMmap(PROT_READ | PROT_WRITE, 4096));
    try t.expect(!ShmTable.validateMmap(PROT_READ | PROT_WRITE | PROT_EXEC, 4096));
    try t.expect(!ShmTable.validateMmap(PROT_EXEC, 4096));
    try t.expect(!ShmTable.validateMmap(PROT_READ, 0));
    try t.expect(!ShmTable.validateMmap(PROT_READ, SHM_STRIDE + 1));

    // Address mapping & release
    const addr = ShmTable.baseAddr(s0);
    try t.expectEqual(@as(?usize, 0), ShmTable.slotForAddr(addr));
    tbl.release(s0);
    try t.expect(tbl.regions[s0].used);
    tbl.release(s0);
    try t.expect(!tbl.regions[s0].used);
}
