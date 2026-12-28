//! REMOXFS v1 — Custom Clean-Room Copy-on-Write (CoW) Filesystem for REMOX OS!
//! Features:
//!  - Dual Ping-Pong Superblocks (ZFS Uberblock style) with monotonic `txg` & CRC32
//!  - Atomic Copy-on-Write metadata & data writes (zero corruption on sudden power loss!)
//!  - End-to-end per-file & per-catalog CRC32 integrity verification on every read
//!  - OSDI '26-inspired file kinds, per-file version counter, and provenance `author` tag
//!  - Auto-mounts Native MBR Partition (type 0x52 'R') OR contiguous `REMOXFS.IMG` raw extent!

const std = @import("std");
const hw = @import("hw.zig");
const emmc = @import("emmc.zig");
const fat32 = @import("fat32.zig");
const hotload = @import("hotload.zig");
const log_mod = @import("log.zig");

pub const MAGIC_SUPER = "REMOXFS1".*;
pub const MAGIC_CAT = "RMXCAT01".*;
pub const BLOCK_SIZE: u32 = 4096;
pub const SECTORS_PER_BLOCK: u32 = 8;
pub const MAX_FILES: usize = 31;
pub const MBR_TYPE_REMOXFS: u8 = 0x52; // 'R' for REMOXFS!

pub const FileKind = enum(u8) {
    raw = 0,
    text = 1,
    rapp = 2,
    js = 3,
    rex = 4,
    cfg = 5,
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
    reserved: [412]u8,
    super_crc32: u32,
};

pub const FileEntry = extern struct {
    active: u8,
    kind: u8,
    flags: u8,
    name_len: u8,
    name: [48]u8,
    size: u32,
    start_block: u32,
    block_count: u32,
    data_crc32: u32,
    version: u32,
    txg_modified: u64,
    mtime_us: u64,
    author: [16]u8,
    pad: [24]u8,

    pub fn nameSlice(self: *const FileEntry) []const u8 {
        const n = @min(@as(usize, self.name_len), self.name.len);
        return self.name[0..n];
    }

    pub fn authorSlice(self: *const FileEntry) []const u8 {
        var n: usize = 0;
        while (n < self.author.len and self.author[n] != 0) : (n += 1) {}
        return self.author[0..n];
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
    if (@sizeOf(Superblock) != 512) @compileError("Superblock must be 512 bytes");
    if (@sizeOf(FileEntry) != 128) @compileError("FileEntry must be 128 bytes");
    if (@sizeOf(CatalogBlock) != 4096) @compileError("CatalogBlock must be 4096 bytes");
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

fn readBlock4k(base_lba: u32, blk: u32, dst: *[4096]u8) bool {
    return emmc.readBlocks(base_lba + blk * SECTORS_PER_BLOCK, dst);
}

fn writeBlock4k(base_lba: u32, blk: u32, src: *const [4096]u8) bool {
    return emmc.writeBlocks(base_lba + blk * SECTORS_PER_BLOCK, src);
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

fn tryMountAt(base_lba: u32, total_sectors: u32, mode: BackingMode) bool {
    var sb0: Superblock = undefined;
    var sb1: Superblock = undefined;
    const ok0 = readSuperSlot(base_lba, 0, &sb0);
    const ok1 = readSuperSlot(base_lba, 1, &sb1);
    if (!ok0 and !ok1) return false;

    const use1 = (ok1 and (!ok0 or sb1.txg > sb0.txg));
    const best_sb = if (use1) sb1 else sb0;
    const best_slot: u8 = if (use1) 1 else 0;

    if (best_sb.catalog_block == 0 or best_sb.catalog_block >= best_sb.total_blocks) return false;

    var cat_raw: [4096]u8 = undefined;
    if (!readBlock4k(base_lba, best_sb.catalog_block, &cat_raw)) return false;
    if (hotload.crc32(&cat_raw) != best_sb.catalog_crc32) {
        // Primary uberblock catalog damaged — automatic ZFS-style fallback to previous txg slot!
        const alt_ok = if (use1) ok0 else ok1;
        if (!alt_ok) return false;
        const alt_sb = if (use1) sb0 else sb1;
        if (!readBlock4k(base_lba, alt_sb.catalog_block, &cat_raw)) return false;
        if (hotload.crc32(&cat_raw) != alt_sb.catalog_crc32) return false;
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

    log_mod.logFmt("REMOXFS: mounted ({s}) LBA={d} blocks={d} txg={d} slot={d} files={d}", .{
        @tagName(mode), base_lba, fs.sb.total_blocks, fs.sb.txg, fs.active_slot, fs.sb.file_count,
    });
    return true;
}

/// Auto-discover and mount REMOXFS (Partition type 0x52 first, else contiguous REMOXFS.IMG).
pub fn mount() bool {
    fs = .{};
    if (!emmc.card.ready) return false;

    // Priority 1: Native MBR Partition with type 0x52 ('R' = REMOXFS!)
    for (fat32.vol.parts) |p| {
        if (p.part_type == MBR_TYPE_REMOXFS and p.num_sectors >= 64) {
            if (tryMountAt(p.lba_start, p.num_sectors, .partition)) return true;
        }
    }

    // Priority 2: Contiguous REMOXFS.IMG raw extent inside FAT32 Partition 1
    if (fat32.vol.mounted) {
        if (fat32.findContiguousExtent("REMOXFS.IMG")) |ext| {
            if (tryMountAt(ext.start_lba, ext.num_sectors, .container)) return true;
        }
    }
    return false;
}

/// Format a new REMOXFS v1 volume (uses native Partition 0x52 if present, else allocates
/// a contiguous `REMOXFS.IMG` container of `size_mb` MB on FAT32 Partition 1!).
pub fn format(size_mb: u32) bool {
    if (!emmc.card.ready) return false;

    var base_lba: u32 = 0;
    var num_sectors: u32 = 0;
    var mode: BackingMode = .none;

    // Prefer native MBR partition 0x52 if present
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

    var cat = std.mem.zeroes(CatalogBlock);
    cat.magic = MAGIC_CAT;
    cat.txg = 1;
    cat.count = 0;
    const cat_crc = catalogCrc(&cat);

    // Write initial Catalog to Block 1
    const cat_bytes: *const [4096]u8 = @ptrCast(&cat);
    if (!writeBlock4k(base_lba, 1, cat_bytes)) return false;

    var sb = std.mem.zeroes(Superblock);
    sb.magic = MAGIC_SUPER;
    sb.version = 1;
    sb.block_size = BLOCK_SIZE;
    sb.total_blocks = total_blocks;
    sb.catalog_block = 1;
    sb.txg = 1;
    sb.file_count = 0;
    sb.used_blocks = 2; // Block 0 (superblocks) + Block 1 (catalog)
    sb.created_us = hw.nowUs();
    sb.last_commit_us = sb.created_us;
    sb.catalog_crc32 = cat_crc;
    sb.next_alloc_hint = 2;
    const lbl = "REMOX-DINO-FS";
    @memcpy(sb.label[0..lbl.len], lbl);

    // Initialize both ping-pong superblock slots cleanly
    if (!writeSuperSlot(base_lba, 0, &sb)) return false;
    if (!writeSuperSlot(base_lba, 1, &sb)) return false;

    if (!tryMountAt(base_lba, num_sectors, mode)) return false;

    // Seed a welcome README.txt as Transaction Generation #2 to verify CoW commit immediately!
    const welcome =
        "REMOXFS v1 - Copy-on-Write Filesystem for REMOX OS (Remote T-Rex)\n" ++
        "Dual Ping-Pong Superblocks + Per-File CRC32 + OSDI '26 Provenance\n";
    _ = writeFile("README.txt", welcome, .text, "remox-fmt");
    return true;
}

fn isBlockUsed(blk: u32, cat: *const CatalogBlock, active_cat_blk: u32) bool {
    if (blk == 0 or blk == active_cat_blk) return true;
    for (cat.entries) |e| {
        if (e.active != 0 and e.block_count > 0) {
            if (blk >= e.start_block and blk < e.start_block + e.block_count) return true;
        }
    }
    return false;
}

/// Find `count` contiguous free 4 KB blocks that do NOT overlap any currently live file or catalog!
fn allocCoWRun(count: u32, exclude_start: u32, exclude_count: u32) ?u32 {
    if (count == 0 or count >= fs.sb.total_blocks) return null;
    const total = fs.sb.total_blocks;
    const hint = if (fs.sb.next_alloc_hint >= 1 and fs.sb.next_alloc_hint < total) fs.sb.next_alloc_hint else 1;

    // Two passes: first starting at next_alloc_hint (LFS-style sequential wear leveling!), then wrap around from 1
    var pass: u32 = 0;
    while (pass < 2) : (pass += 1) {
        const start_b: u32 = if (pass == 0) hint else 1;
        const end_b: u32 = if (pass == 0) total else @min(hint + count, total);
        var run_start: u32 = start_b;
        var run_len: u32 = 0;

        var b: u32 = start_b;
        while (b < end_b) : (b += 1) {
            const in_excl = (exclude_count > 0 and b >= exclude_start and b < exclude_start + exclude_count);
            if (!in_excl and !isBlockUsed(b, &fs.cat, fs.sb.catalog_block)) {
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
    for (fs.cat.entries, 0..) |e, idx| {
        if (e.active != 0 and std.mem.eql(u8, e.nameSlice(), name)) return idx;
    }
    return null;
}

/// Atomic Copy-on-Write file creation or update:
/// 1. Allocate fresh non-overlapping data blocks + fresh catalog block
/// 2. Write data blocks + verify read-back CRC32 from SD card
/// 3. Write new Catalog block
/// 4. Flip alternate Ping-Pong Superblock with `txg + 1`!
pub fn writeFile(name: []const u8, data: []const u8, kind: FileKind, author: []const u8) bool {
    if (!fs.mounted) return false;
    const trimmed = std.mem.trim(u8, name, " \r\n\t/");
    if (trimmed.len == 0 or trimmed.len > 48) return false;

    const need_blocks: u32 = if (data.len == 0) 0 else @intCast((data.len + BLOCK_SIZE - 1) / BLOCK_SIZE);

    // Locate existing slot or free slot in catalog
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

    // 1. Allocate fresh CoW data blocks (never touching old blocks!)
    var new_data_blk: u32 = 0;
    if (need_blocks > 0) {
        new_data_blk = allocCoWRun(need_blocks, 0, 0) orelse return false;
    }
    // Allocate fresh CoW catalog block (disjoint from both current catalog AND new data!)
    const new_cat_blk = allocCoWRun(1, new_data_blk, need_blocks) orelse return false;

    // 2. Write data blocks & verify CRC32 read-back
    const data_crc = hotload.crc32(data);
    if (need_blocks > 0) {
        var blk_buf: [4096]u8 = undefined;
        var b: u32 = 0;
        while (b < need_blocks) : (b += 1) {
            @memset(&blk_buf, 0);
            const off: usize = @as(usize, b) * BLOCK_SIZE;
            if (off < data.len) {
                const n = @min(@as(usize, BLOCK_SIZE), data.len - off);
                @memcpy(blk_buf[0..n], data[off .. off + n]);
            }
            if (!writeBlock4k(fs.base_lba, new_data_blk + b, &blk_buf)) return false;
        }

        // Read-back end-to-end CRC32 check before committing metadata!
        var crc_chk: u32 = 0xFFFF_FFFF;
        var rem = data.len;
        b = 0;
        while (b < need_blocks and rem > 0) : (b += 1) {
            if (!readBlock4k(fs.base_lba, new_data_blk + b, &blk_buf)) return false;
            const n = @min(@as(usize, BLOCK_SIZE), rem);
            for (blk_buf[0..n]) |byte| {
                crc_chk ^= @as(u32, byte);
                var bit: u32 = 0;
                while (bit < 8) : (bit += 1) {
                    if ((crc_chk & 1) != 0) {
                        crc_chk = (crc_chk >> 1) ^ 0xEDB8_8320;
                    } else {
                        crc_chk >>= 1;
                    }
                }
            }
            rem -= n;
        }
        if ((~crc_chk) != data_crc) return false;
    }

    // 3. Construct new CoW catalog in RAM and commit to `new_cat_blk`
    const new_txg = fs.sb.txg + 1;
    var next_cat = fs.cat;
    next_cat.txg = new_txg;

    var ent = std.mem.zeroes(FileEntry);
    ent.active = 1;
    ent.kind = @intFromEnum(kind);
    ent.flags = 0;
    ent.name_len = @intCast(trimmed.len);
    @memcpy(ent.name[0..trimmed.len], trimmed);
    ent.size = @intCast(data.len);
    ent.start_block = new_data_blk;
    ent.block_count = need_blocks;
    ent.data_crc32 = data_crc;
    ent.version = prev_ver + 1;
    ent.txg_modified = new_txg;
    ent.mtime_us = hw.nowUs();
    const auth_len = @min(author.len, ent.author.len);
    @memcpy(ent.author[0..auth_len], author[0..auth_len]);
    next_cat.entries[idx] = ent;

    var fcount: u32 = 0;
    var used_blks: u32 = 2; // superblock + catalog
    for (next_cat.entries) |e| {
        if (e.active != 0) {
            fcount += 1;
            used_blks += e.block_count;
        }
    }
    next_cat.count = fcount;

    const cat_bytes: *const [4096]u8 = @ptrCast(&next_cat);
    if (!writeBlock4k(fs.base_lba, new_cat_blk, cat_bytes)) return false;

    // 4. Atomic Ping-Pong Superblock Flip!
    var next_sb = fs.sb;
    next_sb.txg = new_txg;
    next_sb.catalog_block = new_cat_blk;
    next_sb.file_count = fcount;
    next_sb.used_blocks = used_blks;
    next_sb.last_commit_us = hw.nowUs();
    next_sb.catalog_crc32 = catalogCrc(&next_cat);
    next_sb.next_alloc_hint = (new_cat_blk + 1) % next_sb.total_blocks;
    if (next_sb.next_alloc_hint == 0) next_sb.next_alloc_hint = 1;

    const next_slot: u32 = 1 - @as(u32, fs.active_slot);
    if (!writeSuperSlot(fs.base_lba, next_slot, &next_sb)) return false;

    // Commit succeeded — update in-memory state!
    fs.sb = next_sb;
    fs.cat = next_cat;
    fs.active_slot = @truncate(next_slot);

    log_mod.logFmt("REMOXFS: CoW write '{s}' ({d} B, v{d}, txg={d}, crc=0x{X:0>8}, by={s})", .{
        trimmed, data.len, ent.version, new_txg, data_crc, author,
    });
    return true;
}

pub fn deleteFile(name: []const u8) bool {
    if (!fs.mounted) return false;
    const idx = findEntryIndex(name) orelse return false;

    const new_cat_blk = allocCoWRun(1, 0, 0) orelse return false;
    const new_txg = fs.sb.txg + 1;
    var next_cat = fs.cat;
    next_cat.txg = new_txg;
    next_cat.entries[idx] = std.mem.zeroes(FileEntry);

    var fcount: u32 = 0;
    var used_blks: u32 = 2;
    for (next_cat.entries) |e| {
        if (e.active != 0) {
            fcount += 1;
            used_blks += e.block_count;
        }
    }
    next_cat.count = fcount;

    const cat_bytes: *const [4096]u8 = @ptrCast(&next_cat);
    if (!writeBlock4k(fs.base_lba, new_cat_blk, cat_bytes)) return false;

    var next_sb = fs.sb;
    next_sb.txg = new_txg;
    next_sb.catalog_block = new_cat_blk;
    next_sb.file_count = fcount;
    next_sb.used_blocks = used_blks;
    next_sb.last_commit_us = hw.nowUs();
    next_sb.catalog_crc32 = catalogCrc(&next_cat);
    next_sb.next_alloc_hint = (new_cat_blk + 1) % next_sb.total_blocks;
    if (next_sb.next_alloc_hint == 0) next_sb.next_alloc_hint = 1;

    const next_slot: u32 = 1 - @as(u32, fs.active_slot);
    if (!writeSuperSlot(fs.base_lba, next_slot, &next_sb)) return false;

    fs.sb = next_sb;
    fs.cat = next_cat;
    fs.active_slot = @truncate(next_slot);
    return true;
}

/// Read file from REMOXFS with full end-to-end CRC32 integrity verification!
pub fn readFile(name: []const u8, dst: []u8) ?usize {
    if (!fs.mounted) return null;
    const idx = findEntryIndex(name) orelse return null;
    const ent = &fs.cat.entries[idx];
    if (ent.size == 0) return 0;
    if (ent.size > dst.len) return null;

    var blk_buf: [4096]u8 = undefined;
    var copied: usize = 0;
    var b: u32 = 0;
    while (b < ent.block_count and copied < ent.size) : (b += 1) {
        if (!readBlock4k(fs.base_lba, ent.start_block + b, &blk_buf)) return null;
        const n = @min(@as(usize, BLOCK_SIZE), ent.size - copied);
        @memcpy(dst[copied .. copied + n], blk_buf[0..n]);
        copied += n;
    }

    // ZFS-style end-to-end data integrity verification on every read!
    if (hotload.crc32(dst[0..copied]) != ent.data_crc32) {
        log_mod.logFmt("REMOXFS: CRC MISMATCH reading '{s}'!", .{name});
        return null;
    }
    return copied;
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

pub fn formatLs(out: []u8) []const u8 {
    if (!fs.mounted) {
        return std.fmt.bufPrint(out, "REMOXFS not mounted (run `./tools/remo.py fs-format` to initialize!)\n", .{}) catch out[0..0];
    }
    var pos: usize = 0;
    const free_kb = (fs.sb.total_blocks -| fs.sb.used_blocks) * 4;
    const total_kb = fs.sb.total_blocks * 4;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOXFS v1 [{s}] txg={d} slot={d} cat_blk={d} ({d}/{d} KB used, {d} KB free) files={d}:\n",
        .{ @tagName(fs.backing), fs.sb.txg, fs.active_slot, fs.sb.catalog_block, fs.sb.used_blocks * 4, total_kb, free_kb, fs.sb.file_count },
    ) catch return out[0..pos];
    pos += hdr.len;

    const col = std.fmt.bufPrint(out[pos..], "  NAME                     KIND    SIZE  REV  TXG  CRC32     AUTHOR\n", .{}) catch return out[0..pos];
    pos += col.len;

    for (fs.cat.entries) |e| {
        if (e.active == 0) continue;
        const line = std.fmt.bufPrint(out[pos..], "  {s:<24} {s:<5} {d:>6}B  v{d:<3} #{d:<3} {X:0>8}  {s}\n", .{
            e.nameSlice(), kindStr(e.kind), e.size, e.version, e.txg_modified, e.data_crc32, e.authorSlice(),
        }) catch return out[0..pos];
        pos += line.len;
    }
    return out[0..pos];
}

pub fn formatInfo(out: []u8) []const u8 {
    var pos: usize = 0;
    const c_line = std.fmt.bufPrint(
        out[pos..],
        "EMMC    : ready={s} stage={s} type={s} prod='{s}' {d} MB ({d} sectors) clk={d}kHz rd={d} wr={d} irpt=0x{X:0>8}\n",
        .{
            if (emmc.card.ready) "YES" else "NO",
            emmc.card.last_stage,
            if (emmc.card.is_sdhc) "SDHC/XC" else "SDSC",
            &emmc.card.product_name,
            (emmc.card.total_sectors * 512) / (1024 * 1024),
            emmc.card.total_sectors,
            emmc.card.sd_clk_hz / 1000,
            emmc.card.reads,
            emmc.card.writes,
            emmc.card.last_irpt,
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

    const r_line = std.fmt.bufPrint(out[pos..], "REMOXFS : mounted={s} mode={s} base_lba={d} blocks={d} ({d} MB) txg={d} slot={d} files={d}\n", .{
        if (fs.mounted) "YES" else "NO",
        @tagName(fs.backing),
        fs.base_lba,
        fs.sb.total_blocks,
        (fs.sb.total_blocks * 4) / 1024,
        fs.sb.txg,
        fs.active_slot,
        fs.sb.file_count,
    }) catch return out[0..pos];
    pos += r_line.len;

    return out[0..pos];
}
