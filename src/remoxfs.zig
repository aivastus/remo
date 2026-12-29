//! REMOXFS v2 — Mini-ZFS Clean-Room Copy-on-Write Filesystem for REMOX OS!
//! All 5 ZFS Superpowers Built In (100% backward-compatible with v1 volumes!):
//!  1. Merkle-Tree Parent Checksums (parent FileEntry & Uberblock store child block CRC32s)
//!  2. `ditto` Self-Healing Copies (copies=2 far-apart blocks for catalog + files; silently heals SD bit-rot!)
//!  3. Instant Zero-Copy CoW Snapshots & Rollbacks (`fs-snap`, `fs-snaps`, `fs-rollback`, <1 ms!)
//!  4. Transparent Inline LZ4 Compression (`src/lz4.zig` — 2-3x faster & more capacity!)
//!  5. RAM ARC Cache (64 x 4 KB = 256 KB Adaptive Replacement Cache tracking recency + frequency!)

const std = @import("std");
const test_disk = @import("remoxfs_fixture.zig");
const hw = if (@import("builtin").is_test) test_disk else @import("hw.zig");
const emmc = if (@import("builtin").is_test) test_disk else @import("emmc.zig");
const fat32 = if (@import("builtin").is_test) test_disk else @import("fat32.zig");
const hotload = if (@import("builtin").is_test) test_disk else @import("hotload.zig");
const lz4 = @import("lz4.zig");
const log_mod = if (@import("builtin").is_test) test_disk else @import("log.zig");

pub const MAGIC_SUPER = "REMOXFS1".*;
pub const MAGIC_CAT = "RMXCAT01".*;
pub const BLOCK_SIZE: u32 = 4096;
pub const SECTORS_PER_BLOCK: u32 = 8;
pub const MAX_FILES: usize = 31;
pub const MAX_SNAPSHOTS: usize = 8;
pub const MBR_TYPE_REMOXFS: u8 = 0x52; // 'R' for REMOXFS!

pub const FLAG_LZ4: u8 = 0x01; // On-disk data is transparently LZ4-compressed!
pub const FLAG_DITTO: u8 = 0x02; // Dual far-apart `copies=2` self-healing blocks!

pub const FileKind = enum(u8) {
    raw = 0,
    text = 1,
    rapp = 2,
    js = 3,
    rex = 4,
    cfg = 5,
};

pub const SnapshotSlot = extern struct {
    active: u8,
    name_len: u8,
    pad: u16,
    name: [20]u8,
    txg: u64,
    catalog_block: u32,
    catalog_crc32: u32,

    pub fn nameSlice(self: *const SnapshotSlot) []const u8 {
        return self.name[0..@min(@as(usize, self.name_len), self.name.len)];
    }
};

pub const Superblock = extern struct {
    magic: [8]u8,
    version: u32,
    block_size: u32,
    total_blocks: u32,
    catalog_block: u32,
    txg: u64,
    file_count: u32,
    used_blocks: u32,
    created_us: u64,
    last_commit_us: u64,
    catalog_crc32: u32,
    next_alloc_hint: u32,
    label: [32]u8,
    // REMOXFS v2 ZFS extensions (occupies exact 412 bytes previously reserved!)
    ditto_catalog_block: u32,
    heals_count: u32,
    scrub_count: u32,
    snap_count: u32,
    snapshots: [MAX_SNAPSHOTS]SnapshotSlot, // 8 x 40 = 320 bytes
    reserved_tail: [76]u8,
    super_crc32: u32,
};

pub const FileEntry = extern struct {
    active: u8,
    kind: u8,
    flags: u8, // FLAG_LZ4 | FLAG_DITTO
    name_len: u8,
    name: [48]u8,
    size: u32, // Uncompressed logical file size
    start_block: u32,
    block_count: u32,
    data_crc32: u32, // End-to-end uncompressed logical CRC32
    version: u32,
    txg_modified: u64,
    mtime_us: u64,
    author: [16]u8,
    // REMOXFS v2 ZFS Merkle + LZ4 + ditto fields (exact 24 bytes previously pad!)
    disk_size: u32, // On-disk compressed byte size (0 => v1 uncompressed `size`)
    ditto_start_block: u32, // Second far-apart copy for self-healing!
    disk_crc32: u32, // Parent Merkle checksum of on-disk bytes!
    pad: [12]u8,

    pub fn nameSlice(self: *const FileEntry) []const u8 {
        const n = @min(@as(usize, self.name_len), self.name.len);
        return self.name[0..n];
    }

    pub fn authorSlice(self: *const FileEntry) []const u8 {
        var n: usize = 0;
        while (n < self.author.len and self.author[n] != 0) : (n += 1) {}
        return self.author[0..n];
    }

    pub fn effectiveDiskSize(self: *const FileEntry) u32 {
        return if (self.disk_size != 0) self.disk_size else self.size;
    }
};

pub const CatalogBlock = extern struct {
    magic: [8]u8,
    txg: u64,
    count: u32,
    reserved: [44]u8,
    entries: [MAX_FILES]FileEntry,
    tail_pad: [64]u8,
};

comptime {
    if (@sizeOf(SnapshotSlot) != 40) @compileError("SnapshotSlot must be 40 bytes");
    if (@sizeOf(Superblock) != 512) @compileError("Superblock must be 512 bytes");
    if (@sizeOf(FileEntry) != 128) @compileError("FileEntry must be 128 bytes");
    if (@sizeOf(CatalogBlock) != 4096) @compileError("CatalogBlock must be 4096 bytes");
}

// ============================================================================
// ZFS-Style RAM ARC (Adaptive Replacement Cache: 64 x 4 KB = 256 KB!)
// Tracks both recency (`last_tick`) and frequency (`hits`, promoting T1 -> T2)
// ============================================================================
const ARC_SLOTS: usize = 64;
const ArcEntry = struct {
    valid: bool = false,
    blk: u32 = 0,
    hits: u32 = 0, // 1 = T1 (recent), >=2 = T2 (frequent!)
    last_tick: u32 = 0,
    data: [4096]u8 = undefined,
};
var arc_cache: [ARC_SLOTS]ArcEntry align(32) = @splat(.{});
var arc_clock: u32 = 0;
pub var arc_hits: u32 = 0;
pub var arc_misses: u32 = 0;

// Static LZ4 scratch buffer (256 KB, zero stack pressure!)
const LZ4_SCRATCH_MAX: usize = 256 * 1024;
var lz4_buf: [LZ4_SCRATCH_MAX]u8 align(32) = undefined;

fn arcReset() void {
    for (&arc_cache) |*e| e.valid = false;
    arc_clock = 0;
    arc_hits = 0;
    arc_misses = 0;
}

fn arcInvalidate(blk: u32) void {
    for (&arc_cache) |*e| {
        if (e.valid and e.blk == blk) e.valid = false;
    }
}

fn arcInsert(blk: u32, src: *const [4096]u8) void {
    arc_clock +%= 1;
    // Update in place if already cached
    for (&arc_cache) |*e| {
        if (e.valid and e.blk == blk) {
            @memcpy(&e.data, src);
            e.hits +|= 1;
            e.last_tick = arc_clock;
            return;
        }
    }
    // Find free slot or evict lowest ARC score (favors keeping T2 frequent blocks over T1 one-hit wonders!)
    var victim: usize = 0;
    var best_score: u64 = std.math.maxInt(u64);
    for (&arc_cache, 0..) |*e, idx| {
        if (!e.valid) {
            victim = idx;
            break;
        }
        const freq_bonus: u64 = if (e.hits >= 2) 10_000 + @as(u64, e.hits) * 16 else 0;
        const score: u64 = @as(u64, e.last_tick) + freq_bonus;
        if (score < best_score) {
            best_score = score;
            victim = idx;
        }
    }
    arc_cache[victim].valid = true;
    arc_cache[victim].blk = blk;
    arc_cache[victim].hits = 1;
    arc_cache[victim].last_tick = arc_clock;
    @memcpy(&arc_cache[victim].data, src);
}

pub const BackingMode = enum { none, partition, container };

pub const RemoxFsState = struct {
    mounted: bool = false,
    backing: BackingMode = .none,
    base_lba: u32 = 0,
    total_sectors: u32 = 0,
    active_slot: u8 = 0, // 0 or 1
    sb: Superblock = std.mem.zeroes(Superblock),
    cat: CatalogBlock = std.mem.zeroes(CatalogBlock),
};

pub var fs: RemoxFsState = .{};

fn superCrc(sb: *const Superblock) u32 {
    const bytes: [*]const u8 = @ptrCast(sb);
    return hotload.crc32(bytes[0..508]);
}

fn catalogCrc(cat: *const CatalogBlock) u32 {
    const bytes: [*]const u8 = @ptrCast(cat);
    return hotload.crc32(bytes[0..4096]);
}

fn readBlock4kRaw(base_lba: u32, blk: u32, dst: *[4096]u8) bool {
    return emmc.readBlocks(base_lba + blk * SECTORS_PER_BLOCK, dst);
}

fn readBlock4k(base_lba: u32, blk: u32, dst: *[4096]u8) bool {
    // Check RAM ARC cache first!
    for (&arc_cache) |*e| {
        if (e.valid and e.blk == blk) {
            arc_clock +%= 1;
            e.hits +|= 1;
            e.last_tick = arc_clock;
            arc_hits +%= 1;
            @memcpy(dst, &e.data);
            return true;
        }
    }
    arc_misses +%= 1;
    if (!readBlock4kRaw(base_lba, blk, dst)) return false;
    arcInsert(blk, dst);
    return true;
}

fn writeBlock4k(base_lba: u32, blk: u32, src: *const [4096]u8) bool {
    if (!emmc.writeBlocks(base_lba + blk * SECTORS_PER_BLOCK, src)) return false;
    arcInsert(blk, src);
    return true;
}

fn readSuperSlot(base_lba: u32, slot: u32, out: *Superblock) bool {
    var sec: [512]u8 = undefined;
    if (!emmc.readBlock(base_lba + slot, &sec)) return false;
    const dst: [*]u8 = @ptrCast(out);
    @memcpy(dst[0..512], &sec);
    if (!std.mem.eql(u8, &out.magic, &MAGIC_SUPER)) return false;
    if (out.version != 1 or out.block_size != BLOCK_SIZE) return false;
    return superCrc(out) == out.super_crc32;
}

fn writeSuperSlot(base_lba: u32, slot: u32, sb: *Superblock) bool {
    sb.super_crc32 = superCrc(sb);
    var sec: [512]u8 = undefined;
    const src: [*]const u8 = @ptrCast(sb);
    @memcpy(&sec, src[0..512]);
    return emmc.writeBlock(base_lba + slot, &sec);
}

fn loadCatalogWithDittoHeal(base_lba: u32, sb: *Superblock, out_cat: *[4096]u8) bool {
    if (sb.catalog_block == 0 or sb.catalog_block >= sb.total_blocks) return false;
    if (readBlock4k(base_lba, sb.catalog_block, out_cat) and hotload.crc32(out_cat) == sb.catalog_crc32) {
        return true;
    }
    // Primary catalog failed Merkle CRC -> try far-apart `ditto` copy and SILENTLY HEAL!
    if (sb.ditto_catalog_block > 0 and sb.ditto_catalog_block < sb.total_blocks) {
        if (readBlock4kRaw(base_lba, sb.ditto_catalog_block, out_cat) and hotload.crc32(out_cat) == sb.catalog_crc32) {
            _ = writeBlock4k(base_lba, sb.catalog_block, out_cat);
            sb.heals_count +%= 1;
            log_mod.logFmt("REMOXFS ZFS-HEAL: Catalog blk={d} bit-rot healed from ditto blk={d}!", .{
                sb.catalog_block, sb.ditto_catalog_block,
            });
            return true;
        }
    }
    return false;
}

fn tryMountAt(base_lba: u32, total_sectors: u32, mode: BackingMode) bool {
    arcReset();
    var sb0: Superblock = undefined;
    var sb1: Superblock = undefined;
    const ok0 = readSuperSlot(base_lba, 0, &sb0);
    const ok1 = readSuperSlot(base_lba, 1, &sb1);
    if (!ok0 and !ok1) return false;

    const use1 = (ok1 and (!ok0 or sb1.txg > sb0.txg));
    var best_sb = if (use1) sb1 else sb0;
    const best_slot: u8 = if (use1) 1 else 0;

    var cat_raw: [4096]u8 = undefined;
    if (!loadCatalogWithDittoHeal(base_lba, &best_sb, &cat_raw)) {
        const alt_ok = if (use1) ok0 else ok1;
        if (!alt_ok) return false;
        var alt_sb = if (use1) sb0 else sb1;
        if (!loadCatalogWithDittoHeal(base_lba, &alt_sb, &cat_raw)) return false;
        fs.sb = alt_sb;
        fs.active_slot = 1 - best_slot;
    } else {
        fs.sb = best_sb;
        fs.active_slot = best_slot;
    }

    const cat_dst: [*]u8 = @ptrCast(&fs.cat);
    @memcpy(cat_dst[0..4096], &cat_raw);
    if (!std.mem.eql(u8, &fs.cat.magic, &MAGIC_CAT)) return false;

    fs.base_lba = base_lba;
    fs.total_sectors = total_sectors;
    fs.backing = mode;
    fs.mounted = true;

    log_mod.logFmt("REMOXFS v2: mounted ({s}) LBA={d} blocks={d} txg={d} snaps={d} heals={d} files={d}", .{
        @tagName(mode), base_lba, fs.sb.total_blocks, fs.sb.txg, fs.sb.snap_count, fs.sb.heals_count, fs.sb.file_count,
    });
    return true;
}

pub fn mount() bool {
    scan = null;
    live = null;
    fs = .{};
    if (!emmc.card.ready) return false;

    for (fat32.vol.parts) |p| {
        if (p.part_type == MBR_TYPE_REMOXFS and p.num_sectors >= 64) {
            if (tryMountAt(p.lba_start, p.num_sectors, .partition)) {
                mountV3() catch {
                    fs.mounted = false;
                    return false;
                };
                return true;
            }
        }
    }
    if (fat32.vol.mounted) {
        if (fat32.findContiguousExtent("REMOXFS.IMG")) |ext| {
            if (tryMountAt(ext.start_lba, ext.num_sectors, .container)) return true;
        }
    }
    return false;
}

pub fn format(size_mb: u32) bool {
    if (live != null) return false;
    if (!emmc.card.ready) return false;

    var base_lba: u32 = 0;
    var num_sectors: u32 = 0;
    var mode: BackingMode = .none;

    for (fat32.vol.parts) |p| {
        if (p.part_type == MBR_TYPE_REMOXFS and p.num_sectors >= 64) {
            base_lba = p.lba_start;
            num_sectors = p.num_sectors;
            mode = .partition;
            break;
        }
    }
    if (mode == .none) {
        if (!fat32.vol.mounted) return false;
        const clamped_mb: u32 = @min(@max(size_mb, 1), 64);
        const bytes: u32 = clamped_mb * 1024 * 1024;
        const ext = fat32.createContiguousContainer("REMOXFS.IMG", bytes) orelse return false;
        base_lba = ext.start_lba;
        num_sectors = ext.num_sectors;
        mode = .container;
    }

    const total_blocks = num_sectors / SECTORS_PER_BLOCK;
    if (total_blocks < 16) return false;

    arcReset();
    var cat = std.mem.zeroes(CatalogBlock);
    cat.magic = MAGIC_CAT;
    cat.txg = 1;
    const cat_crc = catalogCrc(&cat);
    const ditto_cat = total_blocks / 2;
    const cat_bytes: *const [4096]u8 = @ptrCast(&cat);
    if (!writeBlock4k(base_lba, 1, cat_bytes)) return false;
    _ = writeBlock4k(base_lba, ditto_cat, cat_bytes);

    var sb = std.mem.zeroes(Superblock);
    sb.magic = MAGIC_SUPER;
    sb.version = 1;
    sb.block_size = BLOCK_SIZE;
    sb.total_blocks = total_blocks;
    sb.catalog_block = 1;
    sb.ditto_catalog_block = ditto_cat;
    sb.txg = 1;
    sb.used_blocks = 3;
    sb.created_us = hw.nowUs();
    sb.last_commit_us = sb.created_us;
    sb.catalog_crc32 = cat_crc;
    sb.next_alloc_hint = 2;
    const lbl = "REMOX-ZFS-DINO";
    @memcpy(sb.label[0..lbl.len], lbl);

    if (!writeSuperSlot(base_lba, 0, &sb)) return false;
    if (!writeSuperSlot(base_lba, 1, &sb)) return false;
    if (!tryMountAt(base_lba, num_sectors, mode)) return false;

    const welcome =
        "REMOXFS v2 - Mini-ZFS Bare-Metal Copy-on-Write Filesystem\n" ++
        "Merkle Checksums + Ditto Self-Healing (copies=2) + Inline LZ4 + Zero-Copy Snapshots + RAM ARC!\n";
    _ = writeFile("README.txt", welcome, .text, "remox-zfs");
    return true;
}

fn isBlockUsedInCatalog(blk: u32, cat: *const CatalogBlock) bool {
    for (cat.entries) |e| {
        if (e.active != 0 and e.block_count > 0) {
            if (blk >= e.start_block and blk < e.start_block + e.block_count) return true;
            if ((e.flags & FLAG_DITTO) != 0 and e.ditto_start_block > 0) {
                if (blk >= e.ditto_start_block and blk < e.ditto_start_block + e.block_count) return true;
            }
        }
    }
    return false;
}

/// Check if `blk` is live in the active catalog OR pinned by ANY zero-copy CoW snapshot!
fn isBlockProtected(blk: u32) bool {
    if (blk == 0 or blk == fs.sb.catalog_block or (fs.sb.ditto_catalog_block > 0 and blk == fs.sb.ditto_catalog_block)) {
        return true;
    }
    if (isBlockUsedInCatalog(blk, &fs.cat)) return true;

    // Protect EVERY catalog & data block pinned by active ZFS snapshots!
    for (fs.sb.snapshots) |snap| {
        if (snap.active == 0) continue;
        if (blk == snap.catalog_block) return true;
        var sraw: [4096]u8 = undefined;
        if (readBlock4k(fs.base_lba, snap.catalog_block, &sraw)) {
            const scat: *const CatalogBlock = @ptrCast(@alignCast(&sraw));
            if (isBlockUsedInCatalog(blk, scat)) return true;
        }
    }
    return false;
}

/// Allocate `count` contiguous free blocks starting near `start_hint` (lets `ditto` copies land far apart!).
fn allocCoWRunAt(count: u32, start_hint: u32, excl1_s: u32, excl1_n: u32, excl2_s: u32, excl2_n: u32) ?u32 {
    if (count == 0 or count >= fs.sb.total_blocks) return null;
    const total = fs.sb.total_blocks;
    const hint = if (start_hint >= 1 and start_hint < total) start_hint else 1;

    var pass: u32 = 0;
    while (pass < 2) : (pass += 1) {
        const start_b: u32 = if (pass == 0) hint else 1;
        const end_b: u32 = if (pass == 0) total else @min(hint + count, total);
        var run_start: u32 = start_b;
        var run_len: u32 = 0;

        var b: u32 = start_b;
        while (b < end_b) : (b += 1) {
            const in1 = (excl1_n > 0 and b >= excl1_s and b < excl1_s + excl1_n);
            const in2 = (excl2_n > 0 and b >= excl2_s and b < excl2_s + excl2_n);
            if (!in1 and !in2 and !isBlockProtected(b)) {
                if (run_len == 0) run_start = b;
                run_len += 1;
                if (run_len == count) return run_start;
            } else {
                run_len = 0;
            }
        }
    }
    return null;
}

pub fn findEntryIndex(name: []const u8) ?usize {
    if (!fs.mounted) return null;
    const trimmed = std.mem.trim(u8, name, " \r\n\t/");
    if (trimmed.len == 0) return null;
    for (fs.cat.entries, 0..) |e, idx| {
        if (e.active != 0 and std.mem.eql(u8, e.nameSlice(), trimmed)) return idx;
    }
    return null;
}

fn writeExtent(start_blk: u32, blocks: u32, payload: []const u8) bool {
    var blk_buf: [4096]u8 = undefined;
    var b: u32 = 0;
    while (b < blocks) : (b += 1) {
        @memset(&blk_buf, 0);
        const off: usize = @as(usize, b) * BLOCK_SIZE;
        if (off < payload.len) {
            const n = @min(@as(usize, BLOCK_SIZE), payload.len - off);
            @memcpy(blk_buf[0..n], payload[off .. off + n]);
        }
        if (!writeBlock4k(fs.base_lba, start_blk + b, &blk_buf)) return false;
    }
    return true;
}

fn readExtentRaw(start_blk: u32, blocks: u32, dst: []u8, use_arc: bool) bool {
    var blk_buf: [4096]u8 = undefined;
    var copied: usize = 0;
    var b: u32 = 0;
    while (b < blocks and copied < dst.len) : (b += 1) {
        const ok = if (use_arc) readBlock4k(fs.base_lba, start_blk + b, &blk_buf) else readBlock4kRaw(fs.base_lba, start_blk + b, &blk_buf);
        if (!ok) return false;
        const n = @min(@as(usize, BLOCK_SIZE), dst.len - copied);
        @memcpy(dst[copied .. copied + n], blk_buf[0..n]);
        copied += n;
    }
    return true;
}

fn commitCatalog(next_cat: *CatalogBlock, next_sb: *Superblock, new_cat_blk: u32, new_ditto_cat: u32) bool {
    var fcount: u32 = 0;
    var used_blks: u32 = if (new_ditto_cat > 0) 3 else 2;
    for (next_cat.entries) |e| {
        if (e.active != 0) {
            fcount += 1;
            used_blks += e.block_count;
            if ((e.flags & FLAG_DITTO) != 0 and e.ditto_start_block > 0) used_blks += e.block_count;
        }
    }
    next_cat.count = fcount;

    const cat_bytes: *const [4096]u8 = @ptrCast(next_cat);
    if (!writeBlock4k(fs.base_lba, new_cat_blk, cat_bytes)) return false;
    if (new_ditto_cat > 0) {
        _ = writeBlock4k(fs.base_lba, new_ditto_cat, cat_bytes);
    }

    next_sb.catalog_block = new_cat_blk;
    next_sb.ditto_catalog_block = new_ditto_cat;
    next_sb.file_count = fcount;
    next_sb.used_blocks = used_blks;
    next_sb.last_commit_us = hw.nowUs();
    next_sb.catalog_crc32 = catalogCrc(next_cat);
    next_sb.next_alloc_hint = (new_cat_blk + 1) % next_sb.total_blocks;
    if (next_sb.next_alloc_hint == 0) next_sb.next_alloc_hint = 1;

    const next_slot: u32 = 1 - @as(u32, fs.active_slot);
    if (!writeSuperSlot(fs.base_lba, next_slot, next_sb)) return false;

    fs.sb = next_sb.*;
    fs.cat = next_cat.*;
    fs.active_slot = @truncate(next_slot);
    return true;
}

/// Atomic CoW write with Transparent Inline LZ4 + Merkle Parent CRC32 + Far-Apart `ditto` Self-Healing Copies!
pub fn writeFile(name: []const u8, data: []const u8, kind: FileKind, author: []const u8) bool {
    if (live) |*v| {
        var e = v3.Entry.init(name, data.len, v3.Crc.hash(data), @backingInt(kind)) catch return false;
        e.mtime_us = hw.nowUs();
        const n = @min(author.len, e.author.len);
        @memcpy(e.author[0..n], author[0..n]);
        v.put(e, data) catch return false;
        return true;
    }
    if (!fs.mounted) return false;
    const trimmed = std.mem.trim(u8, name, " \r\n\t/");
    if (trimmed.len == 0 or trimmed.len > 48) return false;

    var slot_idx: ?usize = findEntryIndex(trimmed);
    var prev_ver: u32 = 0;
    if (slot_idx) |idx| {
        prev_ver = fs.cat.entries[idx].version;
    } else {
        for (fs.cat.entries, 0..) |e, idx| {
            if (e.active == 0) {
                slot_idx = idx;
                break;
            }
        }
    }
    const idx = slot_idx orelse return false;

    // 1. Try transparent ZFS-style inline LZ4 compression!
    var flags: u8 = 0;
    var disk_payload: []const u8 = data;
    if (data.len >= 64 and data.len <= LZ4_SCRATCH_MAX) {
        if (lz4.compress(data, &lz4_buf)) |clen| {
            if (clen + 16 < data.len) {
                disk_payload = lz4_buf[0..clen];
                flags |= FLAG_LZ4;
            }
        }
    }

    const need_blocks: u32 = if (disk_payload.len == 0) 0 else @intCast((disk_payload.len + BLOCK_SIZE - 1) / BLOCK_SIZE);
    const data_crc = hotload.crc32(data);
    const disk_crc = hotload.crc32(disk_payload);

    // 2. Allocate primary CoW data blocks + far-apart `ditto` copy (copies=2 for all files <= 256 KB!)
    var new_data_blk: u32 = 0;
    var ditto_data_blk: u32 = 0;
    if (need_blocks > 0) {
        new_data_blk = allocCoWRunAt(need_blocks, fs.sb.next_alloc_hint, 0, 0, 0, 0) orelse return false;
        if (disk_payload.len <= LZ4_SCRATCH_MAX) {
            const far_hint = (new_data_blk + fs.sb.total_blocks / 2) % fs.sb.total_blocks;
            if (allocCoWRunAt(need_blocks, far_hint, new_data_blk, need_blocks, 0, 0)) |db| {
                ditto_data_blk = db;
                flags |= FLAG_DITTO;
            }
        }
    }

    // Allocate primary + far-apart `ditto` catalog blocks!
    const new_cat_blk = allocCoWRunAt(1, fs.sb.next_alloc_hint, new_data_blk, need_blocks, ditto_data_blk, need_blocks) orelse return false;
    const cat_far_hint = (new_cat_blk + fs.sb.total_blocks / 2) % fs.sb.total_blocks;
    const new_ditto_cat = allocCoWRunAt(1, cat_far_hint, new_data_blk, need_blocks, new_cat_blk, 1) orelse 0;

    // 3. Write primary + ditto extents & verify read-back Merkle CRC32 from raw SD!
    if (need_blocks > 0) {
        if (!writeExtent(new_data_blk, need_blocks, disk_payload)) return false;
        if (ditto_data_blk > 0) {
            if (!writeExtent(ditto_data_blk, need_blocks, disk_payload)) {
                ditto_data_blk = 0;
                flags &= ~FLAG_DITTO;
            }
        }
        // Raw SD read-back verify against Merkle `disk_crc`
        if (disk_payload.len <= LZ4_SCRATCH_MAX) {
            var chk_buf: [4096]u8 = undefined;
            var crc_chk: u32 = 0xFFFF_FFFF;
            var rem = disk_payload.len;
            var b: u32 = 0;
            while (b < need_blocks and rem > 0) : (b += 1) {
                if (!readBlock4kRaw(fs.base_lba, new_data_blk + b, &chk_buf)) return false;
                const n = @min(@as(usize, BLOCK_SIZE), rem);
                for (chk_buf[0..n]) |byte| {
                    crc_chk ^= @as(u32, byte);
                    var bit: u4 = 0;
                    while (bit < 8) : (bit += 1) {
                        crc_chk = if ((crc_chk & 1) != 0) (crc_chk >> 1) ^ 0xEDB8_8320 else (crc_chk >> 1);
                    }
                }
                rem -= n;
            }
            if ((~crc_chk) != disk_crc) return false;
        }
    }

    // 4. Commit CoW Catalog + Ping-Pong Uberblock!
    const new_txg = fs.sb.txg + 1;
    var next_cat = fs.cat;
    next_cat.txg = new_txg;

    var ent = std.mem.zeroes(FileEntry);
    ent.active = 1;
    ent.kind = @backingInt(kind);
    ent.flags = flags;
    ent.name_len = @intCast(trimmed.len);
    @memcpy(ent.name[0..trimmed.len], trimmed);
    ent.size = @intCast(data.len);
    ent.disk_size = @intCast(disk_payload.len);
    ent.start_block = new_data_blk;
    ent.ditto_start_block = ditto_data_blk;
    ent.block_count = need_blocks;
    ent.data_crc32 = data_crc;
    ent.disk_crc32 = disk_crc;
    ent.version = prev_ver + 1;
    ent.txg_modified = new_txg;
    ent.mtime_us = hw.nowUs();
    const auth_len = @min(author.len, ent.author.len);
    @memcpy(ent.author[0..auth_len], author[0..auth_len]);
    next_cat.entries[idx] = ent;

    var next_sb = fs.sb;
    next_sb.txg = new_txg;
    if (!commitCatalog(&next_cat, &next_sb, new_cat_blk, new_ditto_cat)) return false;

    log_mod.logFmt("REMOXFS v2: CoW '{s}' ({d}B->{d}B {s}{s}, v{d}, txg={d})", .{
        trimmed,
        data.len,
        disk_payload.len,
        if ((flags & FLAG_LZ4) != 0) "LZ4 " else "RAW ",
        if ((flags & FLAG_DITTO) != 0) "2xDITTO" else "1x",
        ent.version,
        new_txg,
    });
    return true;
}

pub fn deleteFile(name: []const u8) bool {
    if (live) |*v| {
        v.remove(name) catch return false;
        return true;
    }
    if (!fs.mounted) return false;
    const idx = findEntryIndex(name) orelse return false;

    const new_cat_blk = allocCoWRunAt(1, fs.sb.next_alloc_hint, 0, 0, 0, 0) orelse return false;
    const cat_far_hint = (new_cat_blk + fs.sb.total_blocks / 2) % fs.sb.total_blocks;
    const new_ditto_cat = allocCoWRunAt(1, cat_far_hint, new_cat_blk, 1, 0, 0) orelse 0;

    const new_txg = fs.sb.txg + 1;
    var next_cat = fs.cat;
    next_cat.txg = new_txg;
    next_cat.entries[idx] = std.mem.zeroes(FileEntry);

    var next_sb = fs.sb;
    next_sb.txg = new_txg;
    return commitCatalog(&next_cat, &next_sb, new_cat_blk, new_ditto_cat);
}

/// Read file with RAM ARC Cache + Merkle Checksum + Transparent LZ4 + Automatic `ditto` Bit-Rot Self-Healing!
var posix_fs_lock: @import("smp.zig").SpinLock = .{};

/// Return the byte size of a file on REMOXFS v3 or v2, or null if absent.
pub fn statFileSize(name: []const u8) ?u32 {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    if (live) |*v| {
        const e = (v.lookup(name, false) catch return null) orelse return null;
        return @intCast(@min(e.size, 0xFFFF_FFFF));
    }
    if (!fs.mounted) return null;
    const idx = findEntryIndex(name) orelse return null;
    return fs.cat.entries[idx].size;
}

/// Read up to `dst.len` bytes starting at `offset` from a REMOXFS v3/v2 file.
pub fn readRange(name: []const u8, offset: u64, dst: []u8) ?usize {
    const flags = posix_fs_lock.lockIrqSave();
    defer posix_fs_lock.unlockIrqRestore(flags);
    if (live) |*v| {
        const e = (v.lookup(name, false) catch return null) orelse return null;
        if (offset >= e.size) return 0;
        const avail: usize = @intCast(@min(e.size - offset, @as(u64, dst.len)));
        if (avail == 0) return 0;
        v.readAt(&e, offset, dst[0..avail]) catch return null;
        return avail;
    }
    if (!fs.mounted) return null;
    const idx = findEntryIndex(name) orelse return null;
    const ent = &fs.cat.entries[idx];
    if (offset >= ent.size) return 0;
    if (ent.size > 4096) return null;
    var tmp: [4096]u8 = undefined;
    const got = readFile(name, tmp[0..ent.size]) orelse return null;
    if (offset >= got) return 0;
    const avail: usize = @min(got - @as(usize, @intCast(offset)), dst.len);
    @memcpy(dst[0..avail], tmp[@intCast(offset)..][0..avail]);
    return avail;
}

pub fn readFile(name: []const u8, dst: []u8) ?usize {
    if (live) |*v| {
        const e = (v.lookup(name, false) catch return null) orelse return null;
        if (e.size > dst.len) return null;
        v.readAt(&e, 0, dst[0..@intCast(e.size)]) catch return null;
        return @intCast(e.size);
    }
    if (!fs.mounted) return null;
    const idx = findEntryIndex(name) orelse return null;
    const ent = &fs.cat.entries[idx];
    if (ent.size == 0) return 0;
    if (ent.size > dst.len) return null;

    const is_lz4 = (ent.flags & FLAG_LZ4) != 0;
    const has_ditto = (ent.flags & FLAG_DITTO) != 0 and ent.ditto_start_block > 0;
    const dsz: usize = ent.effectiveDiskSize();
    const exp_disk_crc: u32 = if (ent.disk_crc32 != 0) ent.disk_crc32 else ent.data_crc32;

    if (is_lz4 and dsz > LZ4_SCRATCH_MAX) return null;
    const raw_dst: []u8 = if (is_lz4) lz4_buf[0..dsz] else dst[0..dsz];

    // 1. Try Primary Copy (via RAM ARC!)
    var ok = readExtentRaw(ent.start_block, ent.block_count, raw_dst, true);
    if (ok and hotload.crc32(raw_dst) != exp_disk_crc) {
        ok = false;
    }

    // 2. If primary copy failed Merkle CRC -> SELF-HEAL from far-apart `ditto` copy!
    if (!ok and has_ditto) {
        if (readExtentRaw(ent.ditto_start_block, ent.block_count, raw_dst, false) and hotload.crc32(raw_dst) == exp_disk_crc) {
            // Silently heal the rotten primary blocks on SD card + update ARC + persist heal counter!
            _ = writeExtent(ent.start_block, ent.block_count, raw_dst);
            fs.sb.heals_count +%= 1;
            const next_slot: u32 = 1 - @as(u32, fs.active_slot);
            var nsb = fs.sb;
            nsb.txg += 1;
            if (writeSuperSlot(fs.base_lba, next_slot, &nsb)) {
                fs.sb = nsb;
                fs.active_slot = @truncate(next_slot);
            }
            log_mod.logFmt("REMOXFS ZFS-HEAL: '{s}' primary bit-rot SILENTLY HEALED from ditto blk={d} (heals={d})!", .{
                name, ent.ditto_start_block, fs.sb.heals_count,
            });
            ok = true;
        }
    }
    if (!ok) {
        log_mod.logFmt("REMOXFS: UNRECOVERABLE CRC mismatch reading '{s}'!", .{name});
        return null;
    }

    if (is_lz4) {
        const out_len = lz4.decompress(raw_dst, dst[0..ent.size]) orelse return null;
        if (out_len != ent.size or hotload.crc32(dst[0..out_len]) != ent.data_crc32) return null;
        return out_len;
    }
    return dsz;
}

/// ZFS Instant Zero-Copy CoW Snapshot (`<1 ms`, 0 bytes copied — pins current catalog_block!).
pub fn createSnapshot(name: []const u8) bool {
    if (live) |*v| {
        v.createSnapshot(name, v.root.txg) catch return false;
        return true;
    }
    if (!fs.mounted) return false;
    const trimmed = std.mem.trim(u8, name, " \r\n\t/");
    if (trimmed.len == 0 or trimmed.len > 20) return false;

    var next_sb = fs.sb;
    var slot: ?usize = null;
    for (&next_sb.snapshots, 0..) |*s, i| {
        if (s.active != 0 and std.mem.eql(u8, s.nameSlice(), trimmed)) {
            slot = i;
            break;
        }
    }
    if (slot == null) {
        for (&next_sb.snapshots, 0..) |*s, i| {
            if (s.active == 0) {
                slot = i;
                break;
            }
        }
    }
    const si = slot orelse return false;

    var sn = std.mem.zeroes(SnapshotSlot);
    sn.active = 1;
    sn.name_len = @intCast(trimmed.len);
    @memcpy(sn.name[0..trimmed.len], trimmed);
    sn.txg = fs.sb.txg;
    sn.catalog_block = fs.sb.catalog_block;
    sn.catalog_crc32 = fs.sb.catalog_crc32;
    next_sb.snapshots[si] = sn;

    var sc: u32 = 0;
    for (next_sb.snapshots) |s| {
        if (s.active != 0) sc += 1;
    }
    next_sb.snap_count = sc;
    next_sb.txg = fs.sb.txg + 1;
    next_sb.last_commit_us = hw.nowUs();

    const next_slot: u32 = 1 - @as(u32, fs.active_slot);
    if (!writeSuperSlot(fs.base_lba, next_slot, &next_sb)) return false;
    fs.sb = next_sb;
    fs.active_slot = @truncate(next_slot);
    log_mod.logFmt("REMOXFS SNAP: created zero-copy snapshot '@{s}' (txg={d}, cat_blk={d}, 0B copied!)", .{
        trimmed, sn.txg, sn.catalog_block,
    });
    return true;
}

/// ZFS Instant Zero-Copy Time-Travel Rollback (`<1 ms` atomic Uberblock pointer flip!).
pub fn rollbackSnapshot(name: []const u8) bool {
    if (live) |*v| {
        v.rollback(std.mem.trim(u8, name, " @/")) catch return false;
        return true;
    }
    if (!fs.mounted) return false;
    const trimmed = std.mem.trim(u8, name, " \r\n\t/@");
    var found: ?SnapshotSlot = null;
    for (fs.sb.snapshots) |s| {
        if (s.active != 0 and std.mem.eql(u8, s.nameSlice(), trimmed)) {
            found = s;
            break;
        }
    }
    const sn = found orelse return false;

    var cat_raw: [4096]u8 = undefined;
    if (!readBlock4k(fs.base_lba, sn.catalog_block, &cat_raw)) return false;
    if (hotload.crc32(&cat_raw) != sn.catalog_crc32) return false;

    var next_sb = fs.sb;
    next_sb.txg = fs.sb.txg + 1;
    next_sb.catalog_block = sn.catalog_block;
    next_sb.catalog_crc32 = sn.catalog_crc32;
    next_sb.last_commit_us = hw.nowUs();

    const cat_ptr: *const CatalogBlock = @ptrCast(@alignCast(&cat_raw));
    next_sb.file_count = cat_ptr.count;

    const next_slot: u32 = 1 - @as(u32, fs.active_slot);
    if (!writeSuperSlot(fs.base_lba, next_slot, &next_sb)) return false;
    fs.sb = next_sb;
    fs.cat = cat_ptr.*;
    fs.active_slot = @truncate(next_slot);
    log_mod.logFmt("REMOXFS ROLLBACK: instant time-travel -> '@{s}' (cat_blk={d}, files={d}, new txg={d})!", .{
        trimmed, sn.catalog_block, fs.cat.count, fs.sb.txg,
    });
    return true;
}

/// ZFS Full Pool Scrub: reads raw SD blocks for every file, verifies Merkle CRCs, and auto-heals bit-rot via `ditto`!
pub fn scrub(out: []u8) []const u8 {
    if (live != null) return scrubV3(out, scan == null);
    if (!fs.mounted) return std.fmt.bufPrint(out, "REMOXFS not mounted\n", .{}) catch out[0..0];

    var checked: u32 = 0;
    var healed: u32 = 0;
    var errors: u32 = 0;
    const t0 = hw.nowUs();

    for (fs.cat.entries) |e| {
        if (e.active == 0 or e.block_count == 0) continue;
        const dsz: usize = e.effectiveDiskSize();
        if (dsz > LZ4_SCRATCH_MAX) continue;
        checked += 1;

        const exp_crc = if (e.disk_crc32 != 0) e.disk_crc32 else e.data_crc32;
        const p_ok = readExtentRaw(e.start_block, e.block_count, lz4_buf[0..dsz], false) and hotload.crc32(lz4_buf[0..dsz]) == exp_crc;

        if ((e.flags & FLAG_DITTO) != 0 and e.ditto_start_block > 0) {
            if (!p_ok) {
                // Heal Primary from Ditto!
                if (readExtentRaw(e.ditto_start_block, e.block_count, lz4_buf[0..dsz], false) and hotload.crc32(lz4_buf[0..dsz]) == exp_crc) {
                    if (writeExtent(e.start_block, e.block_count, lz4_buf[0..dsz])) {
                        healed += 1;
                    }
                } else {
                    errors += 1;
                }
            } else {
                // Also verify Ditto copy & heal Ditto from Primary if Ditto rotted!
                var chk_ok = true;
                var blk_buf: [4096]u8 = undefined;
                var crc_d: u32 = 0xFFFF_FFFF;
                var rem = dsz;
                var b: u32 = 0;
                while (b < e.block_count and rem > 0) : (b += 1) {
                    if (!readBlock4kRaw(fs.base_lba, e.ditto_start_block + b, &blk_buf)) {
                        chk_ok = false;
                        break;
                    }
                    const n = @min(@as(usize, BLOCK_SIZE), rem);
                    for (blk_buf[0..n]) |byte| {
                        crc_d ^= byte;
                        var bit: u4 = 0;
                        while (bit < 8) : (bit += 1) {
                            crc_d = if ((crc_d & 1) != 0) (crc_d >> 1) ^ 0xEDB8_8320 else (crc_d >> 1);
                        }
                    }
                    rem -= n;
                }
                if (!chk_ok or (~crc_d) != exp_crc) {
                    if (writeExtent(e.ditto_start_block, e.block_count, lz4_buf[0..dsz])) {
                        healed += 1;
                    }
                }
            }
        } else if (!p_ok) {
            errors += 1;
        }
    }

    fs.sb.scrub_count +%= 1;
    fs.sb.heals_count +%= healed;
    const next_slot: u32 = 1 - @as(u32, fs.active_slot);
    var nsb = fs.sb;
    nsb.txg += 1;
    if (writeSuperSlot(fs.base_lba, next_slot, &nsb)) {
        fs.sb = nsb;
        fs.active_slot = @truncate(next_slot);
    }

    const dt_ms = (hw.nowUs() -% t0) / 1000;
    return std.fmt.bufPrint(
        out,
        "REMOXFS ZFS SCRUB #{d} complete in {d}ms: checked={d} files | HEALED={d} | unrecoverable={d} | total_heals={d}\n",
        .{ fs.sb.scrub_count, dt_ms, checked, healed, errors, fs.sb.heals_count },
    ) catch out[0..0];
}

/// Fault-injection test: intentionally flips bits in a file's Primary SD block to prove ZFS `ditto` self-healing live!
pub fn injectBitRot(name: []const u8) bool {
    if (live != null) return false;
    if (!fs.mounted) return false;
    const idx = findEntryIndex(name) orelse return false;
    const e = &fs.cat.entries[idx];
    if (e.block_count == 0) return false;
    var blk_buf: [4096]u8 = undefined;
    if (!readBlock4kRaw(fs.base_lba, e.start_block, &blk_buf)) return false;
    blk_buf[0] ^= 0xFF;
    blk_buf[1] ^= 0xAA;
    if (!emmc.writeBlocks(fs.base_lba + e.start_block * SECTORS_PER_BLOCK, &blk_buf)) return false;
    arcInvalidate(e.start_block);
    return true;
}

fn kindStr(k: u8) []const u8 {
    return switch (k) {
        1 => "text",
        2 => "rapp",
        3 => "js",
        4 => "rex",
        5 => "cfg",
        else => "raw",
    };
}

pub fn formatSnaps(out: []u8) []const u8 {
    if (live != null) return listV3(out, "", true);
    if (!fs.mounted) return std.fmt.bufPrint(out, "REMOXFS not mounted\n", .{}) catch out[0..0];
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(out[pos..], "REMOXFS v2 ZERO-COPY SNAPSHOTS ({d}/{d}):\n", .{ fs.sb.snap_count, MAX_SNAPSHOTS }) catch return out[0..0];
    pos += hdr.len;
    for (fs.sb.snapshots) |s| {
        if (s.active == 0) continue;
        const l = std.fmt.bufPrint(out[pos..], "  @{s:<20}  txg=#{d:<5}  cat_blk={d:<5}  crc={X:0>8}\n", .{
            s.nameSlice(), s.txg, s.catalog_block, s.catalog_crc32,
        }) catch break;
        pos += l.len;
    }
    return out[0..pos];
}

pub fn formatLs(out: []u8) []const u8 {
    return formatLsDir("", out);
}

/// Unix-style directory-aware `ls [dir]` (e.g. `ls /`, `ls /etc`, `ls /usr/share/nexus7`, `ls /bin`).
pub fn formatLsDir(dir_arg: []const u8, out: []u8) []const u8 {
    if (live != null) return listV3(out, dir_arg, false);
    if (!fs.mounted) {
        return std.fmt.bufPrint(out, "REMOXFS not mounted (run `./tools/remo.py fs-format` to initialize!)\n", .{}) catch out[0..0];
    }
    const prefix = std.mem.trim(u8, dir_arg, " \t\r\n/");
    var pos: usize = 0;
    const used_kb: u64 = @as(u64, fs.sb.used_blocks) * 4;
    const total_kb: u64 = @as(u64, fs.sb.total_blocks) * 4;
    const free_kb: u64 = @as(u64, fs.sb.total_blocks -| fs.sb.used_blocks) * 4;
    const arc_tot = arc_hits + arc_misses;
    const arc_pct: u32 = if (arc_tot > 0) (arc_hits * 100) / arc_tot else 0;
    const hdr = if (total_kb >= 1024 * 1024)
        std.fmt.bufPrint(
            out[pos..],
            "REMOXFS v2 [Mini-ZFS/{s}] /{s}  txg={d} snaps={d} heals={d} ARC={d}% ({d} KB used / {d} MB total, {d} MB free):\n",
            .{ @tagName(fs.backing), prefix, fs.sb.txg, fs.sb.snap_count, fs.sb.heals_count, arc_pct, used_kb, total_kb / 1024, free_kb / 1024 },
        ) catch return out[0..pos]
    else
        std.fmt.bufPrint(
            out[pos..],
            "REMOXFS v2 [Mini-ZFS/{s}] /{s}  txg={d} snaps={d} heals={d} ARC={d}% ({d}/{d} KB used, {d} KB free):\n",
            .{ @tagName(fs.backing), prefix, fs.sb.txg, fs.sb.snap_count, fs.sb.heals_count, arc_pct, used_kb, total_kb, free_kb },
        ) catch return out[0..pos];
    pos += hdr.len;

    const col = std.fmt.bufPrint(out[pos..], "  PATH                               KIND   LOGICAL     DISK   ZFS-FLAGS  REV  CRC32\n", .{}) catch return out[0..pos];
    pos += col.len;

    var shown: usize = 0;
    for (fs.cat.entries) |e| {
        if (e.active == 0) continue;
        const n = e.nameSlice();
        if (prefix.len > 0) {
            const exact = std.mem.eql(u8, n, prefix);
            const under = n.len > prefix.len and std.mem.startsWith(u8, n, prefix) and n[prefix.len] == '/';
            if (!exact and !under) continue;
        }
        const fstr: []const u8 = if ((e.flags & (FLAG_LZ4 | FLAG_DITTO)) == (FLAG_LZ4 | FLAG_DITTO))
            "LZ4+2xDIT"
        else if ((e.flags & FLAG_LZ4) != 0)
            "LZ4      "
        else if ((e.flags & FLAG_DITTO) != 0)
            "2xDITTO  "
        else
            "RAW-EXT  ";
        const line = std.fmt.bufPrint(out[pos..], "  /{s:<33} {s:<5} {d:>8}B {d:>8}B  {s}  v{d:<3} {X:0>8}\n", .{
            n, kindStr(e.kind), e.size, e.effectiveDiskSize(), fstr, e.version, e.data_crc32,
        }) catch return out[0..pos];
        pos += line.len;
        shown += 1;
    }
    if (shown == 0) {
        const em = std.fmt.bufPrint(out[pos..], "  (no files matching '/{s}')\n", .{prefix}) catch return out[0..pos];
        pos += em.len;
    }
    return out[0..pos];
}

/// Render a clean Unix FHS directory tree of the entire REMOXFS v2 volume (`ssh remox@remox.local "tree"`).
pub fn formatTree(out: []u8) []const u8 {
    if (live != null) return listV3(out, "", false);
    if (!fs.mounted) return std.fmt.bufPrint(out, "REMOXFS not mounted\n", .{}) catch out[0..0];
    var pos: usize = 0;
    const roots = [_]struct { dir: []const u8, desc: []const u8 }{
        .{ .dir = "boot", .desc = "Foundation EL2 & Matrix kernel manifests" },
        .{ .dir = "bin", .desc = "Isolated EL0 (.rapp) userland binaries" },
        .{ .dir = "etc", .desc = "System configuration (hostname, fstab, os-release)" },
        .{ .dir = "sys", .desc = "Immutable Foundation & hardware descriptors" },
        .{ .dir = "usr", .desc = "Read-only share/ asset packs & lib/ modules" },
        .{ .dir = "var", .desc = "Persistent log/, crashdumps & notes/" },
        .{ .dir = "home", .desc = "User workspaces (/home/remox)" },
    };

    const hdr = std.fmt.bufPrint(out[pos..], "/ (REMOXFS v2 Mini-ZFS, txg=#{d}, {d}/{d} files)\n", .{
        fs.sb.txg, fs.sb.file_count, MAX_FILES,
    }) catch return out[0..0];
    pos += hdr.len;

    for (roots) |r| {
        const dh = std.fmt.bufPrint(out[pos..], "├── {s}/   ({s})\n", .{ r.dir, r.desc }) catch break;
        pos += dh.len;
        for (fs.cat.entries) |e| {
            if (e.active == 0) continue;
            const n = e.nameSlice();
            if (n.len > r.dir.len + 1 and std.mem.startsWith(u8, n, r.dir) and n[r.dir.len] == '/') {
                const sub = n[r.dir.len + 1 ..];
                const fl = std.fmt.bufPrint(out[pos..], "│   ├── {s:<30} ({d:>7} B, v{d}, {s})\n", .{
                    sub, e.size, e.version, kindStr(e.kind),
                }) catch break;
                pos += fl.len;
            }
        }
    }
    // Any legacy root-level files
    var any_root = false;
    for (fs.cat.entries) |e| {
        if (e.active == 0) continue;
        const n = e.nameSlice();
        if (std.mem.indexOfScalar(u8, n, '/') == null) {
            if (!any_root) {
                any_root = true;
                const rh = std.fmt.bufPrint(out[pos..], "└── (root files)\n", .{}) catch break;
                pos += rh.len;
            }
            const fl = std.fmt.bufPrint(out[pos..], "    ├── {s:<30} ({d:>7} B, v{d}, {s})\n", .{
                n, e.size, e.version, kindStr(e.kind),
            }) catch break;
            pos += fl.len;
        }
    }
    return out[0..pos];
}

/// Idempotently seed the canonical Unix-solid REMOXFS v2 directory hierarchy (/etc, /boot, /sys, /home).
pub fn seedUnixHierarchy() u32 {
    if (live != null) return 0;
    if (!fs.mounted) return 0;
    const seeds = [_]struct { path: []const u8, kind: FileKind, body: []const u8 }{
        .{ .path = "etc/hostname", .kind = .cfg, .body = "remox.local\n" },
        .{ .path = "etc/os-release", .kind = .cfg, .body = "NAME=\"REMOX OS\"\nVERSION=\"3.3.0 (The Foundation + Matrix + Sin City)\"\nARCH=\"ARMv7-A Cortex-A7 EL2 HYP + LPAE Stage-2\"\nFS=\"REMOXFS v2 Mini-ZFS\"\n" },
        .{ .path = "etc/fstab", .kind = .cfg, .body = "# <device>      <mount>  <type>      <options>\nmmc0p1          /boot/sd fat32       rw,cow\nmmc0p2          /        remoxfs-v2  rw,cow,lz4,copies=2,arc\n" },
        .{ .path = "sys/foundation.cfg", .kind = .cfg, .body = "el2_hyp=0x1A\nhcr=0x09 (FMO=1,VM=1)\nvtcr=0x80003040\ncnthp_hz=50\nquorum=4-core-swmr\n" },
        .{ .path = "boot/manifest.txt", .kind = .text, .body = "REMOX Dual-Tier Boot Manifest\n  EL2 Foundation : 0x01000000..0x01200000 (Stage-2 VTTBR sealed)\n  EL1 Matrix     : 0x00008000 (LZ4 express hot-swappable)\n  Assets         : /usr/share/nexus7/assets.pak & /usr/share/nexus7/engine.js\n" },
    };
    var created: u32 = 0;
    for (seeds) |s| {
        if (findEntryIndex(s.path) == null) {
            if (writeFile(s.path, s.body, s.kind, "init")) created += 1;
        }
    }
    return created;
}

/// Claim all trailing unallocated SDXC space as a native MBR partition (type=0x52 'R') and format REMOXFS v2 Mini-ZFS on it!
pub fn claimFreePartition(out: []u8) []const u8 {
    if (live != null) return "Already mounted v3.\n";
    const part = fat32.createFreeSpacePartition(MBR_TYPE_REMOXFS) orelse
        return std.fmt.bufPrint(out, "fs-claim failed: no empty MBR slot or < 32 MB unallocated SD space!\n", .{}) catch out[0..0];
    if (!format(0)) {
        return std.fmt.bufPrint(out, "Partition created at LBA {d}, but REMOXFS format failed!\n", .{part.lba_start}) catch out[0..0];
    }
    const mb = (@as(u64, part.num_sectors) * 512) / (1024 * 1024);
    const ditto_mb = (@as(u64, fs.sb.ditto_catalog_block) * 4) / 1024;
    return std.fmt.bufPrint(
        out,
        "CLAIMED NATIVE REMOXFS v2 PARTITION (MBR type=0x52 'R')!\n" ++
            "  LBA        : {d} .. {d} ({d} sectors = {d} MB)\n" ++
            "  4KB Blocks : {d} blocks | Primary cat=blk 1 | Ditto cat=blk {d} ({d} MB physical separation!)\n" ++
            "  Status     : MOUNTED (partition) txg={d} | Ready for Mini-ZFS LZ4 + 2xDitto + Snapshots!\n",
        .{
            part.lba_start,
            part.lba_start + part.num_sectors - 1,
            part.num_sectors,
            mb,
            fs.sb.total_blocks,
            fs.sb.ditto_catalog_block,
            ditto_mb,
            fs.sb.txg,
        },
    ) catch out[0..0];
}

pub fn formatInfo(out: []u8) []const u8 {
    var pos: usize = 0;
    const c_line = std.fmt.bufPrint(
        out[pos..],
        "EMMC    : ready={s} type={s} prod='{s}' {d} MB {d}-bit @ {d}MHz rd={d} wr={d}\n",
        .{
            if (emmc.card.ready) "YES" else "NO",
            if (emmc.card.is_sdhc) "SDHC/XC" else "SDSC",
            &emmc.card.product_name,
            (emmc.card.total_sectors * 512) / (1024 * 1024),
            emmc.card.bus_width,
            emmc.card.sd_clk_hz / 1_000_000,
            emmc.card.reads,
            emmc.card.writes,
        },
    ) catch return out[0..pos];
    pos += c_line.len;

    for (fat32.vol.parts, 0..) |p, idx| {
        if (p.num_sectors == 0) continue;
        const pl = std.fmt.bufPrint(out[pos..], "MBR P{d}  : type=0x{X:0>2} start_lba={d} sectors={d} ({d} MB)\n", .{
            idx + 1, p.part_type, p.lba_start, p.num_sectors, (@as(u64, p.num_sectors) * 512) / (1024 * 1024),
        }) catch return out[0..pos];
        pos += pl.len;
    }

    const f_line = std.fmt.bufPrint(out[pos..], "FAT32   : mounted={s} label='{s}' part_lba={d} spc={d} clusters={d}\n", .{
        if (fat32.vol.mounted) "YES" else "NO",
        &fat32.vol.label,
        fat32.vol.part_lba,
        fat32.vol.sectors_per_cluster,
        fat32.vol.total_clusters,
    }) catch return out[0..pos];
    pos += f_line.len;

    const arc_tot = arc_hits + arc_misses;
    const arc_pct: u32 = if (arc_tot > 0) (arc_hits * 100) / arc_tot else 0;
    if (live) |*v| {
        const row = std.fmt.bufPrint(out[pos..], "REMOXFS : v3 partition txg={d} files={d} snapshots={d} sectors={d} free={d} KiB\n", .{ v.root.txg, v.root.files.count, v.root.snaps.count, v.root.sectors, (v.root.sectors - v.root.next) / 2 }) catch return out[0..pos];
        return out[0 .. pos + row.len];
    }
    const r_line = std.fmt.bufPrint(out[pos..], "REMOXFS : v2 Mini-ZFS mounted={s} ({s}) {d}MB txg={d} snaps={d} heals={d} scrubs={d} ARC={d}% ({d} hits)\n", .{
        if (fs.mounted) "YES" else "NO",
        @tagName(fs.backing),
        (@as(u64, fs.sb.total_blocks) * 4) / 1024,
        fs.sb.txg,
        fs.sb.snap_count,
        fs.sb.heals_count,
        fs.sb.scrub_count,
        arc_pct,
        arc_hits,
    }) catch return out[0..pos];
    pos += r_line.len;

    return out[0..pos];
}

// v3 has an independent on-disk format. Keep the v2 catalog as a recovery
// image and reserve its unused tail so a legacy kernel cannot allocate over v3.
pub const v3 = @import("remoxfs3.zig");
const multi = if (@import("builtin").is_test) test_disk else @import("multikernel.zig");
const anchor = "sys/remoxfs.v3";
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
// Dedicated cached RAM at 181..182 MiB, after the persistent Nexus 7 assets.
fn buffers() *v3.Buffers {
    if (@import("builtin").is_test) return &test_disk.buffers;
    return @ptrFromInt(@import("storage_layout.zig").record_buffers);
}
fn range(start: u32, blocks: u32) !SdRange {
    if (start == 0 or blocks < 2 or start >= fs.sb.total_blocks or blocks > fs.sb.total_blocks - start or fs.sb.total_blocks > fs.total_sectors / 8 or
        @as(u64, fs.base_lba) + fs.total_sectors > emmc.card.total_sectors) return error.BadRange;
    return .{ .base = fs.base_lba + (start + 1) * 8, .sectors = @as(u64, blocks - 1) * 8 };
}
fn mountV3() !void {
    const idx = findEntryIndex(anchor) orelse return;
    const e = &fs.cat.entries[idx];
    const disk = try range(e.start_block, e.block_count);
    var marker: [4096]u8 = undefined;
    if (e.flags != 0x80 or e.size != 4096 or !readBlock4kRaw(fs.base_lba, e.start_block, &marker) or
        !std.mem.eql(u8, marker[0..8], "RMXBRG03") or v3.Crc.hash(&marker) != e.data_crc32 or
        std.mem.readInt(u32, marker[8..12], .little) != disk.base or std.mem.readInt(u64, marker[16..24], .little) != disk.sectors) return error.InvalidBridge;
    live = try Volume.open(disk, buffers());
}

fn highWater(cat: *const CatalogBlock) !u32 {
    if (!std.mem.eql(u8, &cat.magic, &MAGIC_CAT)) return error.InvalidCatalog;
    var limit: u32 = 1;
    var count: u32 = 0;
    for (&cat.entries) |*e| {
        if (e.active == 0) continue;
        count += 1;
        if (e.name_len == 0 or e.name_len > 48 or e.flags & ~@as(u8, 3) != 0 or e.size > fat32.MAX_STAGE_SIZE or
            (e.effectiveDiskSize() +| 4095) / 4096 != e.block_count or (e.flags & FLAG_LZ4 == 0 and e.effectiveDiskSize() != e.size)) return error.InvalidFile;
        if (e.block_count == 0) continue;
        if (e.start_block == 0) return error.InvalidFile;
        limit = @max(limit, e.start_block +| e.block_count);
        if (e.flags & FLAG_DITTO != 0) limit = @max(limit, e.ditto_start_block +| e.block_count);
    }
    if (count != cat.count) return error.InvalidCatalog;
    return limit;
}
fn loadLegacyCat(blk: u32, crc: u32, cat: *CatalogBlock) !void {
    if (blk == 0 or blk >= fs.sb.total_blocks or !readBlock4kRaw(fs.base_lba, blk, @ptrCast(cat)) or catalogCrc(cat) != crc) return error.BadSnapshot;
}
fn legacyLimit(sb: *const Superblock) !u32 {
    var cat: CatalogBlock = undefined;
    try loadLegacyCat(sb.catalog_block, sb.catalog_crc32, &cat);
    var limit = @max(try highWater(&cat), sb.catalog_block +| 1, sb.ditto_catalog_block +| 1);
    for (&sb.snapshots) |*s| {
        if (s.active == 0) continue;
        try loadLegacyCat(s.catalog_block, s.catalog_crc32, &cat);
        limit = @max(limit, try highWater(&cat), s.catalog_block +| 1);
    }
    return limit;
}
fn copyLegacy(v: *Volume, cat: *const CatalogBlock) !void {
    for (&cat.entries) |*old| {
        if (old.active == 0) continue;
        multi.beat(0);
        const dst = fat32.stageSlice(old.size);
        const sz = old.effectiveDiskSize();
        const raw = if (old.flags & FLAG_LZ4 != 0) lz4_buf[0..@min(sz, lz4_buf.len)] else dst;
        const want = if (old.disk_crc32 == 0) old.data_crc32 else old.disk_crc32;
        if (raw.len != sz) return error.BadLength;
        if (!readExtentRaw(old.start_block, old.block_count, raw, false) or v3.Crc.hash(raw) != want) {
            if (old.flags & FLAG_DITTO == 0 or !readExtentRaw(old.ditto_start_block, old.block_count, raw, false) or v3.Crc.hash(raw) != want) return error.SourceCRC;
        }
        if (old.flags & FLAG_LZ4 != 0 and (lz4.decompress(raw, dst) orelse return error.BadLZ4) != dst.len) return error.BadLength;
        var e = try v3.Entry.init(old.nameSlice(), old.size, old.data_crc32, old.kind);
        e.version = old.version;
        e.author = old.author;
        e.txg = old.txg_modified;
        e.mtime_us = old.mtime_us;
        try v.put(e, dst);
        multi.beat(0);
        const found = try v.lookup(e.name(), false) orelse return error.Verify;
        try v.readAt(&found, 0, dst);
        if (v3.Crc.hash(dst) != old.data_crc32) return error.Verify;
    }
    if (v.root.files.count != cat.count) return error.Verify;
}

pub fn migrate(expected_txg: u64) !void {
    if (live != null) return;
    if (!hw.IS_ARMV7 or !fs.mounted or fs.backing != .partition or fs.sb.txg != expected_txg or
        findEntryIndex(anchor) != null or @atomicLoad(u8, &fat32.async_state, .acquire) == 1) return error.UnsafeMigration;
    var slot: ?usize = null;
    for (&fs.cat.entries, 0..) |*e, i| if (e.active == 0) {
        slot = i;
        break;
    };
    const idx = slot orelse return error.CatalogFull;
    var other: Superblock = undefined;
    if (!readSuperSlot(fs.base_lba, 1 - fs.active_slot, &other) or other.total_blocks != fs.sb.total_blocks) return error.InvalidBackup;
    // Leave both generations and every snapshot extent untouched. Two new
    // catalog blocks and a marker precede the v3 superblocks.
    const free = @max(try legacyLimit(&fs.sb), try legacyLimit(&other));
    if (free >= fs.sb.total_blocks or fs.sb.total_blocks - free < 4096) return error.NoSpace;
    const start = free + 2;
    const blocks = fs.sb.total_blocks - start;
    const disk = try range(start, blocks);
    var v = try Volume.create(disk, buffers(), fs.sb.txg);
    for (&fs.sb.snapshots) |*s| {
        if (s.active == 0) continue;
        var cat: CatalogBlock = undefined;
        try loadLegacyCat(s.catalog_block, s.catalog_crc32, &cat);
        try copyLegacy(&v, &cat);
        try v.createSnapshot(s.nameSlice(), s.txg);
        try v.clearDirectoryForImport();
    }
    try copyLegacy(&v, &fs.cat);
    if (v.root.snaps.count != fs.sb.snap_count) return error.Verify;
    // Rotate once more so both root slots name a complete import.
    try v.cancel();
    const verified = try Volume.open(disk, buffers());
    if (verified.root.txg != v.root.txg) return error.Verify;
    var marker: [4096]u8 = @splat(0);
    @memcpy(marker[0..8], "RMXBRG03");
    std.mem.writeInt(u32, marker[8..12], disk.base, .little);
    std.mem.writeInt(u64, marker[16..24], disk.sectors, .little);
    var verify: [4096]u8 = undefined;
    if (!writeBlock4k(fs.base_lba, start, &marker) or !readBlock4kRaw(fs.base_lba, start, &verify) or !std.mem.eql(u8, &marker, &verify)) return error.MarkerIO;
    var cat = fs.cat;
    var sb = fs.sb;
    sb.txg += 1;
    cat.txg = sb.txg;
    var e = std.mem.zeroes(FileEntry);
    e.active = 1;
    e.flags = 0x80;
    e.version = 1;
    e.txg_modified = sb.txg;
    e.start_block = start;
    e.block_count = blocks;
    e.name_len = anchor.len;
    @memcpy(e.name[0..anchor.len], anchor);
    e.size = 4096;
    e.data_crc32 = v3.Crc.hash(&marker);
    cat.entries[idx] = e;
    if (!commitCatalog(&cat, &sb, free, free + 1)) return error.Publish;
    if (!mount() or live == null) return error.Remount;
}

pub fn currentTxg() u64 {
    return if (live) |*v| v.root.txg else fs.sb.txg;
}

pub fn fileCount() u64 {
    return if (live) |*v| v.root.files.count else fs.sb.file_count;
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

pub fn listV3(out: []u8, dir: []const u8, snaps: bool) []const u8 {
    const v = &live.?;
    var chain = if (snaps) v.root.snaps else v.root.files;
    const prefix = std.mem.trim(u8, dir, " \r\n\t/");
    var pos: usize = (std.fmt.bufPrint(out, "REMOXFS v3 txg={d} files={d} snapshots={d} used={d}/{d} KiB pending={d}\n", .{ v.root.txg, v.root.files.count, v.root.snaps.count, v.root.next / 2, v.root.sectors / 2, v.offset }) catch return "").len;
    while (v.pop(&chain) catch return "REMOXFS v3 catalog error\n") |e| {
        const path = e.name();
        if (!std.mem.startsWith(u8, path, prefix) or (prefix.len > 0 and path.len > prefix.len and path[prefix.len] != '/')) continue;
        const line = std.fmt.bufPrint(out[pos..], "{s}{s} {d} B v{d} txg={d} {X:0>8}\n", .{ if (snaps) @as([]const u8, "@") else "/", path, e.size, e.version, e.txg, e.crc }) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

test "v2 migration publishes last, retains compressed live and snapshot contents" {
    const t = std.testing;
    try t.expect(format(0));
    const earlier = &@as([1200]u8, @splat(1));
    const later = &@as([1200]u8, @splat(2));
    try t.expect(writeFile("a", earlier, .text, "me"));
    try t.expect(createSnapshot("prior"));
    try t.expect(writeFile("a", later, .text, "me"));
    const generation = fs.sb.txg;
    try t.expectError(error.UnsafeMigration, migrate(generation - 1));
    test_disk.cut = fs.base_lba + 1 - @as(u32, fs.active_slot);
    try t.expectError(error.Publish, migrate(generation));
    test_disk.cut = null;
    try t.expect(mount());
    try t.expect(live == null);
    try migrate(generation);
    try t.expect(mount());
    var dst: [2048]u8 = undefined;
    try t.expectEqualStrings(later, dst[0..readFile("a", &dst).?]);
    try t.expect(rollbackSnapshot("prior"));
    try t.expectEqualStrings(earlier, dst[0..readFile("a", &dst).?]);
}
