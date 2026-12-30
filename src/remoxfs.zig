//! REMOXFS v3 — Native 64-Bit Transactional Copy-on-Write Filesystem Driver for REMOX OS!
//! Legacy REMOXFS v1/v2 has been retired. Volumes are pure REMOXFS v3 (`remoxfs3.zig`)
//! with alternating 512-byte roots, 256 KiB CRC32 records, zero-copy snapshots,
//! online background scrubbing, and resumable multi-GB transfers.

const std = @import("std");
const test_disk = @import("remoxfs_fixture.zig");
const hw = if (@import("builtin").is_test) test_disk else @import("hw.zig");
const emmc = if (@import("builtin").is_test) test_disk else @import("emmc.zig");
const fat32 = if (@import("builtin").is_test) test_disk else @import("fat32.zig");
const log_mod = if (@import("builtin").is_test) test_disk else @import("log.zig");

pub const v3 = @import("remoxfs3.zig");
pub const MBR_TYPE_REMOXFS: u8 = 0x52; // 'R' for REMOXFS!

pub const FileKind = enum(u8) {
    raw = 0,
    text = 1,
    rapp = 2,
    js = 3,
    rex = 4,
    cfg = 5,
};

pub const BackingMode = enum { none, partition };

pub const RemoxFsState = struct {
    mounted: bool = false,
    backing: BackingMode = .none,
    base_lba: u32 = 0,
    total_sectors: u64 = 0,
};

pub var fs: RemoxFsState = .{};

const SdRange = struct {
    base: u32,
    sectors: u64,
    fn lba(d: SdRange, sector: u64, len: usize) ?u32 {
        if (len % 512 != 0 or sector >= d.sectors or len / 512 > d.sectors - sector or d.sectors > 0x100000000 - @as(u64, d.base)) return null;
        return @intCast(d.base + sector);
    }
    pub fn read(d: SdRange, sector: u64, out: []u8) bool {
        const pos = d.lba(sector, out.len) orelse return false;
        return emmc.readBlocks(pos, out);
    }
    pub fn write(d: SdRange, sector: u64, data: []const u8) bool {
        const pos = d.lba(sector, data.len) orelse return false;
        return emmc.writeBlocks(pos, data);
    }
};

pub const Volume = v3.Volume(SdRange);
pub var live: ?Volume = null;

const FsLock = if (@import("builtin").is_test) struct {
    pub fn lockIrqSave(_: *@This()) u32 {
        return 0;
    }
    pub fn unlockIrqRestore(_: *@This(), _: u32) void {}
} else @import("smp.zig").SpinLock;
var posix_fs_lock: FsLock = .{};

fn buffers() *v3.Buffers {
    if (@import("builtin").is_test) return &test_disk.buffers;
    return @ptrFromInt(@import("storage_layout.zig").record_buffers);
}

/// Minimal read-only locator for SD cards that previously migrated in-place via `RMXBRG03`.
/// Reads only the bridge offset/length and hands the sector range straight to REMOXFS v3.
fn locateBridgedV3(part_lba: u32, part_sectors: u32) ?SdRange {
    var sec0: [512]u8 = undefined;
    var sec1: [512]u8 = undefined;
    const ok0 = emmc.readBlock(part_lba, &sec0) and std.mem.eql(u8, sec0[0..8], "REMOXFS1") and
        v3.Crc.hash(sec0[0..508]) == std.mem.readInt(u32, sec0[508..512], .little);
    const ok1 = emmc.readBlock(part_lba + 1, &sec1) and std.mem.eql(u8, sec1[0..8], "REMOXFS1") and
        v3.Crc.hash(sec1[0..508]) == std.mem.readInt(u32, sec1[508..512], .little);
    if (!ok0 and !ok1) return null;
    const txg0 = if (ok0) std.mem.readInt(u64, sec0[24..32], .little) else 0;
    const txg1 = if (ok1) std.mem.readInt(u64, sec1[24..32], .little) else 0;
    const sb = if (ok1 and (!ok0 or txg1 > txg0)) &sec1 else &sec0;
    const total_blocks = std.mem.readInt(u32, sb[16..20], .little);
    const cat_blk = std.mem.readInt(u32, sb[20..24], .little);
    if (cat_blk == 0 or cat_blk >= total_blocks or total_blocks > part_sectors / 8) return null;

    var cat: [4096]u8 = undefined;
    if (!emmc.readBlocks(part_lba + cat_blk * 8, &cat) or !std.mem.eql(u8, cat[0..8], "RMXCAT01")) return null;
    const anchor = "sys/remoxfs.v3";
    var i: usize = 0;
    while (i < 31) : (i += 1) {
        const off = 64 + i * 128;
        if (cat[off] == 0 or cat[off + 2] != 0x80 or cat[off + 3] != anchor.len) continue;
        if (!std.mem.eql(u8, cat[off + 4 ..][0..anchor.len], anchor)) continue;
        const start_blk = std.mem.readInt(u32, cat[off + 56 ..][0..4], .little);
        const blk_cnt = std.mem.readInt(u32, cat[off + 60 ..][0..4], .little);
        const crc = std.mem.readInt(u32, cat[off + 64 ..][0..4], .little);
        if (start_blk == 0 or blk_cnt < 2 or start_blk + blk_cnt > total_blocks) return null;
        var marker: [4096]u8 = undefined;
        if (!emmc.readBlocks(part_lba + start_blk * 8, &marker)) return null;
        if (!std.mem.eql(u8, marker[0..8], "RMXBRG03") or v3.Crc.hash(&marker) != crc) return null;
        const base = std.mem.readInt(u32, marker[8..12], .little);
        const sectors = std.mem.readInt(u64, marker[16..24], .little);
        if (base != part_lba + (start_blk + 1) * 8 or sectors != @as(u64, blk_cnt - 1) * 8) return null;
        return .{ .base = base, .sectors = sectors };
    }
    return null;
}

fn openRange(disk: SdRange) bool {
    const vol = Volume.open(disk, buffers()) catch return false;
    live = vol;
    fs = .{
        .mounted = true,
        .backing = .partition,
        .base_lba = disk.base,
        .total_sectors = disk.sectors,
    };
    log_mod.logFmt("REMOXFS v3: mounted LBA={d} sectors={d} txg={d} files={d} snaps={d}", .{
        disk.base, disk.sectors, vol.root.txg, vol.root.files.count, vol.root.snaps.count,
    });
    return true;
}

pub fn mount() bool {
    scan = null;
    scan_error = null;
    scan_complete = false;
    live = null;
    fs = .{};
    if (!emmc.card.ready) return false;

    for (fat32.vol.parts) |p| {
        if (p.part_type == MBR_TYPE_REMOXFS and p.num_sectors >= 64) {
            // 1. Native REMOXFS v3 directly at partition start
            if (openRange(.{ .base = p.lba_start, .sectors = p.num_sectors })) return true;
            // 2. Previously migrated v3 volume located via RMXBRG03 bridge
            if (locateBridgedV3(p.lba_start, p.num_sectors)) |bridged| {
                if (openRange(bridged)) return true;
            }
        }
    }
    return false;
}

/// Format MBR partition type 0x52 as a pure native REMOXFS v3 volume (no v2 superblock).
pub fn format(_: u32) bool {
    if (!emmc.card.ready) return false;
    scan = null;
    scan_error = null;
    scan_complete = false;
    live = null;
    fs = .{};

    for (fat32.vol.parts) |p| {
        if (p.part_type == MBR_TYPE_REMOXFS and p.num_sectors >= 1024) {
            const disk: SdRange = .{ .base = p.lba_start, .sectors = p.num_sectors };
            const vol = Volume.create(disk, buffers(), 1) catch return false;
            live = vol;
            fs = .{
                .mounted = true,
                .backing = .partition,
                .base_lba = disk.base,
                .total_sectors = disk.sectors,
            };
            log_mod.logFmt("REMOXFS v3: formatted native partition LBA={d} ({d} MiB)", .{
                disk.base, (disk.sectors * 512) / (1024 * 1024),
            });
            return true;
        }
    }
    return false;
}

/// Claim unallocated SD card space after the last MBR partition as a native REMOXFS v3 partition (type 0x52)!
pub fn claimFreePartition(out: []u8) []const u8 {
    if (!emmc.card.ready) return "EMMC not ready\n";
    for (fat32.vol.parts) |p| {
        if (p.part_type == MBR_TYPE_REMOXFS and p.num_sectors >= 64) {
            return std.fmt.bufPrint(out, "REMOXFS partition already exists at LBA {d} ({d} MB)\n", .{
                p.lba_start, (p.num_sectors * 512) / (1024 * 1024),
            }) catch out[0..0];
        }
    }

    var mbr: [512]u8 = undefined;
    if (!emmc.readBlock(0, &mbr) or mbr[510] != 0x55 or mbr[511] != 0xAA) return "Invalid MBR\n";

    var max_end: u64 = 2048;
    var free_slot: ?usize = null;
    for (0..4) |i| {
        const off = 446 + i * 16;
        const ptype = mbr[off + 4];
        const lba = std.mem.readInt(u32, mbr[off + 8 ..][0..4], .little);
        const cnt = std.mem.readInt(u32, mbr[off + 12 ..][0..4], .little);
        if (ptype == 0 or cnt == 0) {
            if (free_slot == null) free_slot = i;
        } else {
            const end = @as(u64, lba) + @as(u64, cnt);
            if (end > max_end) max_end = end;
        }
    }
    const slot = free_slot orelse return "No free MBR partition slot\n";
    const start_lba: u64 = (max_end + 2047) & ~@as(u64, 2047);
    if (emmc.card.total_sectors <= start_lba + 4096) return "No free space after MBR partitions\n";
    const raw_len: u64 = @min(emmc.card.total_sectors - start_lba, 0xFFFF_FFFF);
    const num_sec: u32 = @intCast(raw_len & ~@as(u64, 7));

    const off = 446 + slot * 16;
    @memset(mbr[off .. off + 16], 0);
    mbr[off + 4] = MBR_TYPE_REMOXFS;
    std.mem.writeInt(u32, mbr[off + 8 ..][0..4], @intCast(start_lba), .little);
    std.mem.writeInt(u32, mbr[off + 12 ..][0..4], num_sec, .little);
    if (!emmc.writeBlock(0, &mbr)) return "Failed to write MBR\n";
    _ = fat32.mount();
    if (!format(0)) return "Created partition but REMOXFS v3 format failed\n";
    return std.fmt.bufPrint(out, "Claimed MBR slot {d} as REMOXFS v3 (LBA={d}, {d} MB)!\n", .{
        slot + 1, start_lba, (@as(u64, num_sec) * 512) / (1024 * 1024),
    }) catch out[0..0];
}

pub fn currentTxg() u64 {
    return if (live) |*v| v.root.txg else 0;
}

pub fn fileCount() u64 {
    return if (live) |*v| v.root.files.count else 0;
}

pub const FileMeta = struct {
    size: u32 = 0,
    crc: u32 = 0,
    txg: u64 = 0,

    pub fn eql(a: FileMeta, b: FileMeta) bool {
        return a.size == b.size and a.crc == b.crc and a.txg == b.txg;
    }
};

/// Return size, CRC32, and committing transaction group of a file on REMOXFS v3, or null if absent.
pub fn statFileMeta(name: []const u8) ?FileMeta {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return null;
    const e = (v.lookup(name, false) catch return null) orelse return null;
    return .{
        .size = @intCast(@min(e.size, 0xFFFF_FFFF)),
        .crc = e.crc,
        .txg = e.txg,
    };
}

/// Return the byte size of a file on REMOXFS v3, or null if absent.
pub fn statFileSize(name: []const u8) ?u32 {
    return if (statFileMeta(name)) |m| m.size else null;
}

/// Read up to `dst.len` bytes starting at `offset` from a REMOXFS v3 file.
pub fn readRange(name: []const u8, offset: u64, dst: []u8) ?usize {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return null;
    const e = (v.lookup(name, false) catch return null) orelse return null;
    if (offset >= e.size) return 0;
    const avail: usize = @intCast(@min(e.size - offset, @as(u64, dst.len)));
    if (avail == 0) return 0;
    v.readAt(&e, offset, dst[0..avail]) catch return null;
    return avail;
}

pub fn readFile(name: []const u8, dst: []u8) ?usize {
    return readOptional(name, dst) catch null;
}

/// Preserve the distinction between absent files and unreadable content.
pub fn readOptional(name: []const u8, dst: []u8) !?usize {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return error.NoVolume;
    const e = try v.lookup(name, false) orelse return null;
    if (e.size > dst.len) return error.TooLarge;
    try v.readAt(&e, 0, dst[0..@intCast(e.size)]);
    return @intCast(e.size);
}

pub fn writeFile(name: []const u8, data: []const u8, kind: FileKind, author: []const u8) bool {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return false;
    var e = v3.Entry.init(name, data.len, v3.Crc.hash(data), @intFromEnum(kind)) catch return false;
    const n = @min(author.len, e.author.len);
    @memcpy(e.author[0..n], author[0..n]);
    e.mtime_us = hw.nowUs();
    v.put(e, data) catch return false;
    return true;
}

pub fn deleteFile(name: []const u8) bool {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return false;
    v.remove(name) catch return false;
    return true;
}

pub fn createSnapshot(name: []const u8) bool {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return false;
    v.createSnapshot(name, v.root.txg) catch return false;
    return true;
}

pub fn rollbackSnapshot(name: []const u8) bool {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return false;
    v.rollback(name) catch return false;
    return true;
}

pub fn deleteSnapshot(name: []const u8) bool {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return false;
    v.deleteSnapshot(name) catch return false;
    return true;
}

/// Run crash-safe two-phase CoW space reclamation on the mounted REMOXFS v3 volume.
pub fn reclaimSpace(out: []u8) []const u8 {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    const v = if (live) |*vol| vol else return "REMOXFS v3 not mounted\n";
    const st = v.reclaim() catch |err| {
        return std.fmt.bufPrint(out, "REMOXFS v3 reclaim failed: {s} (hint: prune snapshots via fs-rmsnap first)\n", .{@errorName(err)}) catch out[0..0];
    };
    return std.fmt.bufPrint(out, "REMOXFS v3 reclaimed {d} KiB ({d} -> {d} KiB used, {d} live files, txg={d})\n", .{
        st.reclaimed_sectors / 2, st.before_sectors / 2, st.after_sectors / 2, st.live_files, v.root.txg,
    }) catch out[0..0];
}

pub fn seedUnixHierarchy() bool {
    if (live == null) return false;
    var ok = true;
    ok = writeFile("etc/hostname", "remox\n", .cfg, "sys") and ok;
    ok = writeFile("etc/motd", "REMOX OS — The Foundation (Four Seasons) + The Matrix + REMOXFS v3\n", .text, "sys") and ok;
    return ok;
}

var scan: ?v3.Scrub = null;
var scan_error: ?anyerror = null;
var scan_complete = false;

pub fn scrubPump() void {
    if (scan_complete or scan_error != null) return;
    if (scan) |*s| {
        const v = if (live) |*root| root else return;
        scan_complete = s.step(v) catch |err| {
            scan_error = err;
            return;
        };
    }
}

pub fn scrubV3(out: []u8, start: bool) []const u8 {
    const v = if (live) |*root| root else return "No v3 volume\n";
    if (start and (scan == null or scan_complete or scan_error != null)) {
        if (v.root.name_len != 0) return "BUSY pending transfer\n";
        scan = v3.Scrub.init(&v.root);
        scan_complete = false;
        scan_error = null;
    }
    const s = if (scan) |*item| item else return "IDLE\n";
    const state: []const u8 = if (scan_error != null) "ERROR" else if (scan_complete) "OK" else "SCANNING";
    return std.fmt.bufPrint(out, "{s} txg={d} file versions={d} bytes={d} {s} {s}\n", .{
        state,                              s.txg,                                         s.checked, s.bytes,
        if (s.entry) |*e| e.name() else "", if (scan_error) |err| @errorName(err) else "",
    }) catch return "ERROR output too small\n";
}

pub fn scrub(out: []u8) []const u8 {
    return scrubV3(out, false);
}

pub fn listV3(out: []u8, dir: []const u8, snaps: bool) []const u8 {
    const v = if (live) |*vol| vol else return "REMOXFS v3 not mounted\n";
    var chain = if (snaps) v.root.snaps else v.root.files;
    const prefix = std.mem.trim(u8, dir, " \r\n\t/");
    var pos: usize = (std.fmt.bufPrint(out, "REMOXFS v3 txg={d} files={d} snapshots={d} used={d}/{d} KiB pending={d}\n", .{
        v.root.txg, v.root.files.count, v.root.snaps.count, v.root.next / 2, v.root.sectors / 2, v.offset,
    }) catch return "").len;
    while (v.pop(&chain) catch return "REMOXFS v3 catalog error\n") |e| {
        const path = e.name();
        if (!std.mem.startsWith(u8, path, prefix) or (prefix.len > 0 and path.len > prefix.len and path[prefix.len] != '/')) continue;
        const line = std.fmt.bufPrint(out[pos..], "{s}{s} {d} B v{d} txg={d} {X:0>8}\n", .{
            if (snaps) @as([]const u8, "@") else "/", path, e.size, e.version, e.txg, e.crc,
        }) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

pub fn formatLs(out: []u8) []const u8 {
    return listV3(out, "", false);
}

pub fn formatLsDir(dir: []const u8, out: []u8) []const u8 {
    return listV3(out, dir, false);
}

pub fn formatTree(out: []u8) []const u8 {
    return listV3(out, "", false);
}

pub fn formatSnaps(out: []u8) []const u8 {
    return listV3(out, "", true);
}

pub fn formatInfo(out: []u8) []const u8 {
    const v = if (live) |*vol| vol else return "REMOXFS v3: not mounted\n";
    return std.fmt.bufPrint(
        out,
        "REMOXFS v3 (native 64-bit CoW)\n" ++
            "  LBA={d}  capacity={d} MiB  used={d} KiB\n" ++
            "  txg={d}  files={d}  snapshots={d}  pending={d}\n",
        .{
            fs.base_lba,
            (v.root.sectors * 512) / (1024 * 1024),
            v.root.next / 2,
            v.root.txg,
            v.root.files.count,
            v.root.snaps.count,
            v.offset,
        },
    ) catch out[0..0];
}

test "pure REMOXFS v3 native format, write, remount, read, snapshot, and rollback" {
    const t = std.testing;
    try t.expect(format(0));
    const earlier = &@as([1200]u8, @splat(1));
    const later = &@as([1200]u8, @splat(2));
    try t.expect(writeFile("etc/a", earlier, .text, "me"));
    const m1 = statFileMeta("etc/a").?;
    try t.expect(createSnapshot("prior"));
    try t.expect(writeFile("etc/a", later, .text, "me"));
    const m2 = statFileMeta("etc/a").?;
    try t.expectEqual(m1.size, m2.size);
    try t.expect(!m1.eql(m2)); // Same-size replacement MUST change CRC32 & txg for cache invalidation!
    try t.expect(mount());
    try t.expect(live != null);
    var dst: [2048]u8 = undefined;
    try t.expectEqual(@as(?usize, null), try readOptional("missing", &dst));
    try t.expectError(error.TooLarge, readOptional("etc/a", dst[0..1024]));
    try t.expectEqualStrings(later, dst[0..readFile("etc/a", &dst).?]);
    try t.expectEqual(@as(?u32, 1200), statFileSize("etc/a"));
    try t.expect(rollbackSnapshot("prior"));
    try t.expectEqualStrings(earlier, dst[0..readFile("etc/a", &dst).?]);
}
