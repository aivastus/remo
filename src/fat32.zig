//! Bare-Metal MBR + FAT32 Boot Partition Driver (CoW-safe file updates + CRC32 read-back!).
//! Allows REMOX to inspect & remotely flash Raspberry Pi boot files (config.txt, kernel7.img)
//! over Ethernet without ever pulling the microSD card!

const std = @import("std");
const hw = @import("hw.zig");
const emmc = @import("emmc.zig");
const hotload = @import("hotload.zig");
const log_mod = @import("log.zig");

pub const MbrPart = struct {
    bootable: u8 = 0,
    part_type: u8 = 0,
    lba_start: u32 = 0,
    num_sectors: u32 = 0,
};

pub const Fat32Volume = struct {
    mounted: bool = false,
    parts: [4]MbrPart = .{ .{}, .{}, .{}, .{} },
    part_lba: u32 = 0,
    part_sectors: u32 = 0,
    sectors_per_cluster: u32 = 0,
    reserved_sectors: u32 = 0,
    num_fats: u32 = 0,
    fat_size: u32 = 0,
    root_cluster: u32 = 0,
    fat_lba: u32 = 0,
    data_lba: u32 = 0,
    total_clusters: u32 = 0,
    label: [11]u8 = "NO NAME    ".*,
};

pub const DirEntryLoc = struct {
    dir_lba: u32,
    entry_idx: usize, // 0..15 within sector
    first_cluster: u32,
    file_size: u32,
    attr: u8,
};

pub const ContiguousExtent = struct {
    start_lba: u32,
    num_sectors: u32,
};

pub var vol: Fat32Volume = .{};

// Dedicated 16 MB staging RAM buffer for remote SD/REMOXFS uploads (128..144 MB — 100% clear of desktop 0x0400_0000, stream 0x0500_0000 & sandboxes 0x0600_0000!)
pub const STAGE_ADDR: usize = 0x0800_0000;
pub const MAX_STAGE_SIZE: usize = 16 * 1024 * 1024;

// Core 2 (OS-2: AUDIO/VAULT) Asynchronous Non-Blocking SD Card Flasher!
// Keeps Core 0's 500 Hz USB mouse, 1080p GUI, V3D 60 FPS & Port 80 live stream 100% responsive during multi-MB SD writes!
pub const AsyncState = enum(u8) { idle = 0, running = 1, done_ok = 2, done_fail = 3 };
pub var async_state: u8 align(32) = 0;
pub var async_done_sectors: u32 align(32) = 0;
pub var async_total_sectors: u32 align(32) = 0;
pub var async_crc: u32 align(32) = 0;
var async_name: [64]u8 = @splat(0);
var async_name_len: usize = 0;
var async_data_len: usize = 0;
var fat_io_buf: [16384]u8 align(32) = undefined; // Static 16 KB multi-block EMMC I/O buffer (zero stack pressure!)

pub fn startAsyncWrite(name: []const u8, data_len: usize, crc: u32) bool {
    if (@atomicLoad(u8, &async_state, .acquire) == @backingInt(AsyncState.running)) return false;
    const n = @min(name.len, async_name.len);
    @memcpy(async_name[0..n], name[0..n]);
    async_name_len = n;
    async_data_len = data_len;
    @atomicStore(u32, &async_crc, crc, .release);
    @atomicStore(u32, &async_done_sectors, 0, .release);
    const total_secs: u32 = @intCast(((data_len + 511) / 512) * 2); // write + CRC read-back
    @atomicStore(u32, &async_total_sectors, @max(total_secs, 1), .release);
    hw.dsb();
    @atomicStore(u8, &async_state, @backingInt(AsyncState.running), .release);
    return true;
}

/// Called periodically on Physical Core 2 (`kworkerMain` in sched.zig)!
pub fn core2VaultPump(audio_tick: ?*const fn () callconv(.c) void) void {
    if (@atomicLoad(u8, &async_state, .acquire) != @backingInt(AsyncState.running)) return;
    const name = async_name[0..async_name_len];
    const data = stageSlice(async_data_len);
    const ok = writeFileEx(name, data, audio_tick);
    hw.dsb();
    @atomicStore(u8, &async_state, if (ok) @backingInt(AsyncState.done_ok) else @backingInt(AsyncState.done_fail), .release);
}

pub fn stageSlice(size: usize) []u8 {
    const clamped = @min(size, MAX_STAGE_SIZE);
    const ptr: [*]u8 = @ptrFromInt(STAGE_ADDR);
    return ptr[0..clamped];
}

pub fn clusterToLba(cluster: u32) u32 {
    return vol.data_lba + (cluster - 2) * vol.sectors_per_cluster;
}

/// Convert "config.txt" -> "CONFIG  TXT" (uppercase 8.3 FAT format).
pub fn toFat83(name: []const u8) ?[11]u8 {
    const trimmed = std.mem.trim(u8, name, " \r\n\t/");
    if (trimmed.len == 0) return null;
    var out: [11]u8 = @splat(' ');

    var dot_pos: ?usize = null;
    for (trimmed, 0..) |c, i| {
        if (c == '.') dot_pos = i;
    }

    const base = if (dot_pos) |dp| trimmed[0..dp] else trimmed;
    const ext = if (dot_pos) |dp| trimmed[dp + 1 ..] else "";
    if (base.len == 0 or base.len > 8 or ext.len > 3) return null;

    for (base, 0..) |c, i| out[i] = std.ascii.toUpper(c);
    for (ext, 0..) |c, i| out[8 + i] = std.ascii.toUpper(c);
    return out;
}

/// Convert "CONFIG  TXT" -> "CONFIG.TXT" into buf.
pub fn formatFat83(raw: *const [11]u8, buf: *[13]u8) []const u8 {
    var base_len: usize = 8;
    while (base_len > 0 and raw[base_len - 1] == ' ') base_len -= 1;
    var ext_len: usize = 3;
    while (ext_len > 0 and raw[8 + ext_len - 1] == ' ') ext_len -= 1;

    var pos: usize = 0;
    @memcpy(buf[0..base_len], raw[0..base_len]);
    pos += base_len;
    if (ext_len > 0) {
        buf[pos] = '.';
        pos += 1;
        @memcpy(buf[pos .. pos + ext_len], raw[8 .. 8 + ext_len]);
        pos += ext_len;
    }
    return buf[0..pos];
}

fn isFat32Bpb(sec: *const [512]u8) bool {
    if (sec[510] != 0x55 or sec[511] != 0xAA) return false;
    const bps = std.mem.readInt(u16, sec[11..13], .little);
    const spc = sec[13];
    const fat16_sz = std.mem.readInt(u16, sec[22..24], .little);
    const fat32_sz = std.mem.readInt(u32, sec[36..40], .little);
    return bps == 512 and spc >= 1 and (spc & (spc - 1)) == 0 and fat16_sz == 0 and fat32_sz > 0;
}

pub fn mount() bool {
    vol = .{};
    if (!emmc.card.ready) return false;

    var mbr: [512]u8 = undefined;
    if (!emmc.readBlock(0, &mbr)) return false;
    if (mbr[510] != 0x55 or mbr[511] != 0xAA) return false;

    var fat_part_lba: u32 = 0;
    var fat_part_secs: u32 = 0;

    if (isFat32Bpb(&mbr)) {
        // Superfloppy FAT32 directly at LBA 0
        fat_part_lba = 0;
        fat_part_secs = std.mem.readInt(u32, mbr[32..36], .little);
    } else {
        // Parse 4 MBR partition entries at offset 446
        var p: usize = 0;
        while (p < 4) : (p += 1) {
            const off = 446 + p * 16;
            vol.parts[p] = .{
                .bootable = mbr[off],
                .part_type = mbr[off + 4],
                .lba_start = std.mem.readInt(u32, mbr[off + 8 ..][0..4], .little),
                .num_sectors = std.mem.readInt(u32, mbr[off + 12 ..][0..4], .little),
            };
            const pt = vol.parts[p].part_type;
            if (fat_part_secs == 0 and (pt == 0x0B or pt == 0x0C or pt == 0x0E) and vol.parts[p].num_sectors > 0) {
                fat_part_lba = vol.parts[p].lba_start;
                fat_part_secs = vol.parts[p].num_sectors;
            }
        }
        if (fat_part_secs == 0) return false;
    }

    var bpb: [512]u8 = undefined;
    if (!emmc.readBlock(fat_part_lba, &bpb)) return false;
    if (!isFat32Bpb(&bpb)) return false;

    vol.part_lba = fat_part_lba;
    vol.part_sectors = if (fat_part_secs > 0) fat_part_secs else std.mem.readInt(u32, bpb[32..36], .little);
    vol.sectors_per_cluster = bpb[13];
    vol.reserved_sectors = std.mem.readInt(u16, bpb[14..16], .little);
    vol.num_fats = bpb[16];
    vol.fat_size = std.mem.readInt(u32, bpb[36..40], .little);
    vol.root_cluster = std.mem.readInt(u32, bpb[44..48], .little);
    @memcpy(&vol.label, bpb[71..82]);

    vol.fat_lba = vol.part_lba + vol.reserved_sectors;
    vol.data_lba = vol.fat_lba + vol.num_fats * vol.fat_size;
    const data_sectors = vol.part_sectors -| (vol.reserved_sectors + vol.num_fats * vol.fat_size);
    vol.total_clusters = data_sectors / vol.sectors_per_cluster;
    vol.mounted = true;
    fat_cache_lba = 0xFFFF_FFFF;

    log_mod.logFmt("FAT32: mounted '{s}' LBA={d} spc={d} clusters={d}", .{
        &vol.label, vol.part_lba, vol.sectors_per_cluster, vol.total_clusters,
    });
    return true;
}

var fat_cache_lba: u32 = 0xFFFF_FFFF;
var fat_cache_buf: [512]u8 = undefined;

fn readFatEntry(cluster: u32) ?u32 {
    if (cluster < 2 or cluster >= vol.total_clusters + 2) return null;
    const fat_offset: u32 = cluster * 4;
    const fat_sec = vol.fat_lba + (fat_offset / 512);
    const ent_off = fat_offset % 512;
    if (fat_cache_lba != fat_sec) {
        if (!emmc.readBlock(fat_sec, &fat_cache_buf)) {
            fat_cache_lba = 0xFFFF_FFFF;
            return null;
        }
        fat_cache_lba = fat_sec;
    }
    return std.mem.readInt(u32, fat_cache_buf[ent_off..][0..4], .little) & 0x0FFF_FFFF;
}

fn writeFatEntry(cluster: u32, val: u32) bool {
    if (cluster < 2 or cluster >= vol.total_clusters + 2) return false;
    const fat_offset: u32 = cluster * 4;
    const rel_sec = fat_offset / 512;
    const ent_off = fat_offset % 512;

    var sec: [512]u8 = undefined;
    if (!emmc.readBlock(vol.fat_lba + rel_sec, &sec)) return false;
    const existing = std.mem.readInt(u32, sec[ent_off..][0..4], .little);
    const updated = (existing & 0xF000_0000) | (val & 0x0FFF_FFFF);
    std.mem.writeInt(u32, sec[ent_off..][0..4], updated, .little);
    if (fat_cache_lba == vol.fat_lba + rel_sec) {
        @memcpy(&fat_cache_buf, &sec);
    }

    var f: u32 = 0;
    while (f < vol.num_fats) : (f += 1) {
        if (!emmc.writeBlock(vol.fat_lba + f * vol.fat_size + rel_sec, &sec)) return false;
    }
    return true;
}

fn isEoc(val: u32) bool {
    return val >= 0x0FFF_FFF8;
}

fn flushFatSector(rel_sec: u32, sec: *const [512]u8) bool {
    if (fat_cache_lba == vol.fat_lba + rel_sec) {
        @memcpy(&fat_cache_buf, sec);
    }
    var f: u32 = 0;
    while (f < vol.num_fats) : (f += 1) {
        if (!emmc.writeBlock(vol.fat_lba + f * vol.fat_size + rel_sec, sec)) return false;
    }
    return true;
}

fn freeClusterChain(start_cluster: u32) void {
    var sec_buf: [512]u8 = undefined;
    var cached_sec: u32 = 0xFFFF_FFFF;
    var dirty = false;

    var cl = start_cluster;
    var guard: u32 = 0;
    while (cl >= 2 and cl < vol.total_clusters + 2 and guard < 65536) : (guard += 1) {
        const rel_sec = (cl * 4) / 512;
        if (rel_sec != cached_sec) {
            if (dirty) _ = flushFatSector(cached_sec, &sec_buf);
            if (!emmc.readBlock(vol.fat_lba + rel_sec, &sec_buf)) return;
            cached_sec = rel_sec;
            dirty = false;
        }
        const ent_off = (cl * 4) % 512;
        const raw = std.mem.readInt(u32, sec_buf[ent_off..][0..4], .little);
        const next = raw & 0x0FFF_FFFF;
        std.mem.writeInt(u32, sec_buf[ent_off..][0..4], raw & 0xF000_0000, .little);
        dirty = true;
        if (isEoc(next) or next < 2) break;
        cl = next;
    }
    if (dirty and cached_sec != 0xFFFF_FFFF) {
        _ = flushFatSector(cached_sec, &sec_buf);
    }
}

/// Find N contiguous free clusters and batch-link them per 512B FAT sector (128x faster!).
fn allocContiguousClusters(count: u32) ?u32 {
    if (count == 0 or count > vol.total_clusters) return null;
    const max_cl = vol.total_clusters + 2;
    var run_start: u32 = 0;
    var run_len: u32 = 0;

    var sec_buf: [512]u8 = undefined;
    var cached_sec: u32 = 0xFFFF_FFFF;

    var cl: u32 = 2;
    while (cl < max_cl) : (cl += 1) {
        const rel_sec = (cl * 4) / 512;
        if (rel_sec != cached_sec) {
            if (!emmc.readBlock(vol.fat_lba + rel_sec, &sec_buf)) return null;
            cached_sec = rel_sec;
        }
        const ent_off = (cl * 4) % 512;
        const val = std.mem.readInt(u32, sec_buf[ent_off..][0..4], .little) & 0x0FFF_FFFF;
        if (val == 0) {
            if (run_len == 0) run_start = cl;
            run_len += 1;
            if (run_len == count) {
                // Batch-write all 128 FAT entries per sector (64 sector writes for 16 MB instead of 8,192!)
                var w_sec: [512]u8 = undefined;
                var w_cached: u32 = 0xFFFF_FFFF;
                var k: u32 = 0;
                while (k < count) : (k += 1) {
                    const c = run_start + k;
                    const rsec = (c * 4) / 512;
                    if (rsec != w_cached) {
                        if (w_cached != 0xFFFF_FFFF) {
                            if (!flushFatSector(w_cached, &w_sec)) return null;
                        }
                        if (!emmc.readBlock(vol.fat_lba + rsec, &w_sec)) return null;
                        w_cached = rsec;
                    }
                    const eoff = (c * 4) % 512;
                    const prev = std.mem.readInt(u32, w_sec[eoff..][0..4], .little);
                    const next_val: u32 = if (k + 1 < count) (c + 1) else 0x0FFF_FFFF;
                    std.mem.writeInt(u32, w_sec[eoff..][0..4], (prev & 0xF000_0000) | next_val, .little);
                }
                if (w_cached != 0xFFFF_FFFF) {
                    if (!flushFatSector(w_cached, &w_sec)) return null;
                }
                return run_start;
            }
        } else {
            run_len = 0;
        }
    }
    return null;
}

pub fn findFile(name: []const u8) ?DirEntryLoc {
    if (!vol.mounted) return null;
    const target = toFat83(name) orelse return null;

    var cl = vol.root_cluster;
    var guard: u32 = 0;
    var sec: [512]u8 = undefined;

    while (cl >= 2 and cl < vol.total_clusters + 2 and guard < 256) : (guard += 1) {
        const base_lba = clusterToLba(cl);
        var s: u32 = 0;
        while (s < vol.sectors_per_cluster) : (s += 1) {
            if (!emmc.readBlock(base_lba + s, &sec)) return null;
            var i: usize = 0;
            while (i < 16) : (i += 1) {
                const ent = sec[i * 32 ..][0..32];
                if (ent[0] == 0x00) return null; // end of directory
                if (ent[0] == 0xE5) continue; // deleted
                const attr = ent[11];
                if (attr == 0x0F or (attr & 0x08) != 0) continue; // LFN or volume label
                if (std.mem.eql(u8, ent[0..11], &target)) {
                    const hi = std.mem.readInt(u16, ent[20..22], .little);
                    const lo = std.mem.readInt(u16, ent[26..28], .little);
                    const sz = std.mem.readInt(u32, ent[28..32], .little);
                    return .{
                        .dir_lba = base_lba + s,
                        .entry_idx = i,
                        .first_cluster = (@as(u32, hi) << 16) | lo,
                        .file_size = sz,
                        .attr = attr,
                    };
                }
            }
        }
        const next = readFatEntry(cl) orelse break;
        if (isEoc(next)) break;
        cl = next;
    }
    return null;
}

fn findFreeRootSlot() ?struct { dir_lba: u32, entry_idx: usize } {
    var cl = vol.root_cluster;
    var prev_cl: u32 = cl;
    var guard: u32 = 0;
    var sec: [512]u8 = undefined;

    while (cl >= 2 and cl < vol.total_clusters + 2 and guard < 256) : (guard += 1) {
        const base_lba = clusterToLba(cl);
        var s: u32 = 0;
        while (s < vol.sectors_per_cluster) : (s += 1) {
            if (!emmc.readBlock(base_lba + s, &sec)) return null;
            var i: usize = 0;
            while (i < 16) : (i += 1) {
                const b0 = sec[i * 32];
                if (b0 == 0x00 or b0 == 0xE5) {
                    return .{ .dir_lba = base_lba + s, .entry_idx = i };
                }
            }
        }
        prev_cl = cl;
        const next = readFatEntry(cl) orelse break;
        if (isEoc(next)) {
            // Extend root directory by 1 zeroed cluster
            const new_cl = allocContiguousClusters(1) orelse return null;
            var zero: [512]u8 = @splat(0);
            const new_lba = clusterToLba(new_cl);
            var zs: u32 = 0;
            while (zs < vol.sectors_per_cluster) : (zs += 1) {
                if (!emmc.writeBlock(new_lba + zs, &zero)) return null;
            }
            if (!writeFatEntry(prev_cl, new_cl)) return null;
            return .{ .dir_lba = new_lba, .entry_idx = 0 };
        }
        cl = next;
    }
    return null;
}

pub fn listRoot(out: []u8) []const u8 {
    if (!vol.mounted) {
        return std.fmt.bufPrint(out, "FAT32 not mounted (emmc ready={s} stage={s})\n", .{
            if (emmc.card.ready) "yes" else "no", emmc.card.last_stage,
        }) catch out[0..0];
    }

    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(out[pos..], "FAT32 Boot Volume '{s}' (LBA={d} spc={d} clusters={d}):\n", .{
        &vol.label, vol.part_lba, vol.sectors_per_cluster, vol.total_clusters,
    }) catch return out[0..pos];
    pos += hdr.len;

    var cl = vol.root_cluster;
    var guard: u32 = 0;
    var sec: [512]u8 = undefined;
    var count: u32 = 0;

    while (cl >= 2 and cl < vol.total_clusters + 2 and guard < 64) : (guard += 1) {
        const base_lba = clusterToLba(cl);
        var s: u32 = 0;
        while (s < vol.sectors_per_cluster) : (s += 1) {
            if (!emmc.readBlock(base_lba + s, &sec)) break;
            var i: usize = 0;
            while (i < 16) : (i += 1) {
                const ent = sec[i * 32 ..][0..32];
                if (ent[0] == 0x00) return out[0..pos];
                if (ent[0] == 0xE5) continue;
                const attr = ent[11];
                if (attr == 0x0F or (attr & 0x08) != 0) continue;

                var name_buf: [13]u8 = undefined;
                const nm = formatFat83(ent[0..11], &name_buf);
                const hi = std.mem.readInt(u16, ent[20..22], .little);
                const lo = std.mem.readInt(u16, ent[26..28], .little);
                const fcl = (@as(u32, hi) << 16) | lo;
                const sz = std.mem.readInt(u32, ent[28..32], .little);
                const is_dir = (attr & 0x10) != 0;

                const line = std.fmt.bufPrint(out[pos..], "  {s:<13} {d:>9} B  cl={d:<6} {s}\n", .{
                    nm, sz, fcl, if (is_dir) "<DIR>" else "",
                }) catch return out[0..pos];
                pos += line.len;
                count += 1;
            }
        }
        const next = readFatEntry(cl) orelse break;
        if (isEoc(next)) break;
        cl = next;
    }
    return out[0..pos];
}

// The control key is provisioned offline. Never return it through FAT_CAT
// or the interactive shell, including case and whitespace aliases.
fn reserved(name: []const u8) bool {
    const target = toFat83(name) orelse return false;
    return std.mem.eql(u8, &target, "REMONET KEY");
}

test "control key is reserved even through FAT short-name aliases" {
    try std.testing.expect(reserved("REMONET.KEY"));
    try std.testing.expect(reserved(" /remonet.key "));
    try std.testing.expect(!reserved("CONFIG.TXT"));
}

pub fn readControlKey(key: *[32]u8) bool {
    const loc = findFile("REMONET.KEY") orelse return false;
    if (loc.file_size != key.len) return false;
    return (readRootFile("REMONET.KEY", key) orelse return false) == key.len and !std.mem.allEqual(u8, key, 0);
}

pub fn readFile(name: []const u8, dst: []u8) ?usize {
    if (reserved(name)) return null;
    return readRootFile(name, dst);
}

fn readRootFile(name: []const u8, dst: []u8) ?usize {
    const loc = findFile(name) orelse return null;
    if ((loc.attr & 0x10) != 0) return null; // directory
    const to_read = @min(@as(usize, loc.file_size), dst.len);
    if (to_read == 0) return 0;

    var cl = loc.first_cluster;
    var written: usize = 0;
    var sec: [512]u8 = undefined;
    var guard: u32 = 0;

    while (written < to_read and cl >= 2 and cl < vol.total_clusters + 2 and guard < 65536) : (guard += 1) {
        const base_lba = clusterToLba(cl);
        var s: u32 = 0;
        while (s < vol.sectors_per_cluster and written < to_read) : (s += 1) {
            if (!emmc.readBlock(base_lba + s, &sec)) return null;
            const n = @min(@as(usize, 512), to_read - written);
            @memcpy(dst[written .. written + n], sec[0..n]);
            written += n;
        }
        if (written >= to_read) break;
        const next = readFatEntry(cl) orelse break;
        if (isEoc(next)) break;
        cl = next;
    }
    return written;
}

/// Verify read-back CRC32 of a freshly written cluster chain using fast 16 KB multi-block CMD18 bursts!
fn verifyFileCrcEx(first_cluster: u32, size: usize, expected_crc: u32, audio_tick: ?*const fn () callconv(.c) void) bool {
    var cl = first_cluster;
    var rem = size;
    var crc: u32 = 0xFFFF_FFFF;
    var guard: u32 = 0;

    while (rem > 0 and cl >= 2 and cl < vol.total_clusters + 2 and guard < 32768) : (guard += 1) {
        // Coalesce contiguous clusters up to 32 sectors (16 KB) for single CMD18 multi-block read!
        var run_secs: usize = vol.sectors_per_cluster;
        var last_cl = cl;
        while (run_secs + vol.sectors_per_cluster <= 32 and run_secs * 512 < rem) {
            const nxt = readFatEntry(last_cl) orelse break;
            if (isEoc(nxt) or nxt != last_cl + 1) break;
            last_cl = nxt;
            run_secs += vol.sectors_per_cluster;
        }
        const need_secs = @min(run_secs, (rem + 511) / 512);
        const read_bytes = need_secs * 512;
        if (!emmc.readBlocks(clusterToLba(cl), fat_io_buf[0..read_bytes])) return false;

        const take = @min(read_bytes, rem);
        for (fat_io_buf[0..take]) |b| {
            crc ^= b;
            var bit: u4 = 0;
            while (bit < 8) : (bit += 1) {
                crc = if ((crc & 1) != 0) (crc >> 1) ^ 0xEDB8_8320 else (crc >> 1);
            }
        }
        rem -= take;
        const prev = @atomicLoad(u32, &async_done_sectors, .monotonic);
        @atomicStore(u32, &async_done_sectors, prev +% @as(u32, @intCast(need_secs)), .monotonic);
        @import("multikernel.zig").beat(@import("smp.zig").coreId());
        if (audio_tick) |afn| afn();

        if (rem == 0) break;
        const next = readFatEntry(last_cl) orelse return false;
        if (isEoc(next)) break;
        cl = next;
    }
    return rem == 0 and (~crc) == expected_crc;
}

pub fn writeFile(name: []const u8, data: []const u8) bool {
    return writeFileEx(name, data, null);
}

/// CoW-safe FAT32 write: allocates fresh contiguous clusters, writes in 16 KB multi-block CMD25 bursts,
/// verifies CRC32 read-back with CMD18 bursts, atomically updates the directory sector, then frees old chain!
pub fn writeFileEx(name: []const u8, data: []const u8, audio_tick: ?*const fn () callconv(.c) void) bool {
    if (reserved(name)) return false;
    if (!vol.mounted) return false;
    const fat_name = toFat83(name) orelse return false;

    const cluster_bytes: usize = @as(usize, vol.sectors_per_cluster) * 512;
    const clusters_needed: u32 = if (data.len == 0) 0 else @intCast((data.len + cluster_bytes - 1) / cluster_bytes);

    var new_first_cl: u32 = 0;
    if (clusters_needed > 0) {
        new_first_cl = allocContiguousClusters(clusters_needed) orelse return false;

        const total_sectors: usize = @as(usize, clusters_needed) * @as(usize, vol.sectors_per_cluster);
        const start_lba = clusterToLba(new_first_cl);
        var done_secs: usize = 0;
        var off: usize = 0;

        while (done_secs < total_sectors) {
            const take_secs: usize = @min(@as(usize, 32), total_sectors - done_secs);
            const byte_len: usize = take_secs * 512;
            const copy_len = if (off < data.len) @min(byte_len, data.len - off) else 0;
            if (copy_len > 0) @memcpy(fat_io_buf[0..copy_len], data[off .. off + copy_len]);
            if (copy_len < byte_len) @memset(fat_io_buf[copy_len..byte_len], 0);
            off += copy_len;

            if (!emmc.writeBlocks(start_lba + @as(u32, @intCast(done_secs)), fat_io_buf[0..byte_len])) {
                freeClusterChain(new_first_cl);
                return false;
            }
            done_secs += take_secs;
            const prev = @atomicLoad(u32, &async_done_sectors, .monotonic);
            @atomicStore(u32, &async_done_sectors, prev +% @as(u32, @intCast(take_secs)), .monotonic);
            @import("multikernel.zig").beat(@import("smp.zig").coreId());
            if (audio_tick) |afn| afn();
        }

        // Verify read-back CRC32 BEFORE pointing the directory entry to the new clusters!
        const exp_crc = hotload.crc32(data);
        if (!verifyFileCrcEx(new_first_cl, data.len, exp_crc, audio_tick)) {
            freeClusterChain(new_first_cl);
            return false;
        }
    }

    // Locate existing dir entry or allocate a new one
    var dir_lba: u32 = 0;
    var entry_idx: usize = 0;
    var old_cluster: u32 = 0;
    if (findFile(name)) |existing| {
        if ((existing.attr & 0x10) != 0) {
            if (new_first_cl >= 2) freeClusterChain(new_first_cl);
            return false;
        }
        dir_lba = existing.dir_lba;
        entry_idx = existing.entry_idx;
        old_cluster = existing.first_cluster;
    } else {
        const slot = findFreeRootSlot() orelse {
            if (new_first_cl >= 2) freeClusterChain(new_first_cl);
            return false;
        };
        dir_lba = slot.dir_lba;
        entry_idx = slot.entry_idx;
    }

    var dir_sec: [512]u8 = undefined;
    if (!emmc.readBlock(dir_lba, &dir_sec)) {
        if (new_first_cl >= 2) freeClusterChain(new_first_cl);
        return false;
    }

    const ent = dir_sec[entry_idx * 32 ..][0..32];
    @memset(ent, 0);
    @memcpy(ent[0..11], &fat_name);
    ent[11] = 0x20; // Archive attribute
    std.mem.writeInt(u16, ent[20..22], @truncate(new_first_cl >> 16), .little);
    std.mem.writeInt(u16, ent[26..28], @truncate(new_first_cl & 0xFFFF), .little);
    std.mem.writeInt(u32, ent[28..32], @intCast(data.len), .little);

    // Atomic single-sector directory commit!
    if (!emmc.writeBlock(dir_lba, &dir_sec)) {
        if (new_first_cl >= 2) freeClusterChain(new_first_cl);
        return false;
    }

    // Only free the old cluster chain AFTER the new file is committed & verified!
    if (old_cluster >= 2) {
        freeClusterChain(old_cluster);
    }

    log_mod.logFmt("FAT32: wrote '{s}' ({d} B, cl={d}, verified OK)", .{ name, data.len, new_first_cl });
    return true;
}

/// Find an existing contiguous file (like REMOXFS.IMG) and return its raw LBA extent.
pub fn findContiguousExtent(name: []const u8) ?ContiguousExtent {
    const loc = findFile(name) orelse return null;
    if (loc.first_cluster < 2 or loc.file_size < 65536) return null;

    const cluster_bytes: u32 = vol.sectors_per_cluster * 512;
    const expected_clusters: u32 = (loc.file_size + cluster_bytes - 1) / cluster_bytes;
    var cl = loc.first_cluster;
    var count: u32 = 1;
    while (count < expected_clusters) : (count += 1) {
        const next = readFatEntry(cl) orelse return null;
        if (next != cl + 1) return null; // not contiguous!
        cl = next;
    }
    return .{
        .start_lba = clusterToLba(loc.first_cluster),
        .num_sectors = expected_clusters * vol.sectors_per_cluster,
    };
}

/// Create (or replace) a guaranteed-contiguous raw container file on FAT32 (e.g., REMOXFS.IMG).
pub fn createContiguousContainer(name: []const u8, size_bytes: u32) ?ContiguousExtent {
    if (!vol.mounted) return null;
    const fat_name = toFat83(name) orelse return null;

    const cluster_bytes: u32 = vol.sectors_per_cluster * 512;
    const clusters_needed: u32 = (size_bytes + cluster_bytes - 1) / cluster_bytes;
    if (clusters_needed == 0) return null;

    // If an old one exists, free it first so we can re-allocate cleanly
    var dir_lba: u32 = 0;
    var entry_idx: usize = 0;
    if (findFile(name)) |existing| {
        if (existing.first_cluster >= 2) freeClusterChain(existing.first_cluster);
        dir_lba = existing.dir_lba;
        entry_idx = existing.entry_idx;
    } else {
        const slot = findFreeRootSlot() orelse return null;
        dir_lba = slot.dir_lba;
        entry_idx = slot.entry_idx;
    }

    const first_cl = allocContiguousClusters(clusters_needed) orelse return null;
    const actual_bytes = clusters_needed * cluster_bytes;

    var dir_sec: [512]u8 = undefined;
    if (!emmc.readBlock(dir_lba, &dir_sec)) {
        freeClusterChain(first_cl);
        return null;
    }
    const ent = dir_sec[entry_idx * 32 ..][0..32];
    @memset(ent, 0);
    @memcpy(ent[0..11], &fat_name);
    ent[11] = 0x20;
    std.mem.writeInt(u16, ent[20..22], @truncate(first_cl >> 16), .little);
    std.mem.writeInt(u16, ent[26..28], @truncate(first_cl & 0xFFFF), .little);
    std.mem.writeInt(u32, ent[28..32], actual_bytes, .little);

    if (!emmc.writeBlock(dir_lba, &dir_sec)) {
        freeClusterChain(first_cl);
        return null;
    }

    return .{
        .start_lba = clusterToLba(first_cl),
        .num_sectors = clusters_needed * vol.sectors_per_cluster,
    };
}

/// Safely carve out all trailing unallocated SD space into an empty MBR partition slot (e.g. P3, type 0x52 = 'R' REMOXFS!).
/// Non-destructive: never modifies existing partitions (P1 bootfs / P2 Linux) and verifies read-back of Sector 0!
pub fn createFreeSpacePartition(part_type: u8) ?MbrPart {
    if (!emmc.card.ready or emmc.card.total_sectors < 131072) return null;

    var mbr: [512]u8 = undefined;
    if (!emmc.readBlock(0, &mbr)) return null;
    if (mbr[510] != 0x55 or mbr[511] != 0xAA) return null;
    if (isFat32Bpb(&mbr)) return null; // superfloppy has no MBR partition table

    var max_end: u64 = 2048;
    var empty_slot: ?usize = null;

    var p: usize = 0;
    while (p < 4) : (p += 1) {
        const off = 446 + p * 16;
        const ptype = mbr[off + 4];
        const lba = std.mem.readInt(u32, mbr[off + 8 ..][0..4], .little);
        const nsecs = std.mem.readInt(u32, mbr[off + 12 ..][0..4], .little);

        if (ptype == part_type and nsecs >= 64) {
            // Already exists — refresh in-memory table & return idempotently!
            vol.parts[p] = .{ .bootable = mbr[off], .part_type = ptype, .lba_start = lba, .num_sectors = nsecs };
            return vol.parts[p];
        }
        if (ptype == 0 and nsecs == 0) {
            if (empty_slot == null) empty_slot = p;
        } else {
            const end_lba = @as(u64, lba) + @as(u64, nsecs);
            if (end_lba > max_end) max_end = end_lba;
        }
    }

    const slot = empty_slot orelse return null;
    const start_lba_u64 = ((max_end + 2047) / 2048) * 2048; // 1 MB alignment
    const card_limit: u64 = @min(emmc.card.total_sectors, @as(u64, 0xFFFF_FFF0));
    if (card_limit <= start_lba_u64 + 65536) return null; // need >= 32 MB free

    const num_secs_u64 = ((card_limit - start_lba_u64) / 8) * 8; // exact 4 KB block multiple
    if (num_secs_u64 == 0 or num_secs_u64 > 0xFFFF_FFF0) return null;

    const start_lba: u32 = @intCast(start_lba_u64);
    const num_secs: u32 = @intCast(num_secs_u64);

    const off = 446 + slot * 16;
    mbr[off + 0] = 0x00;
    mbr[off + 1] = 0xFE;
    mbr[off + 2] = 0xFF;
    mbr[off + 3] = 0xFF;
    mbr[off + 4] = part_type;
    mbr[off + 5] = 0xFE;
    mbr[off + 6] = 0xFF;
    mbr[off + 7] = 0xFF;
    std.mem.writeInt(u32, mbr[off + 8 ..][0..4], start_lba, .little);
    std.mem.writeInt(u32, mbr[off + 12 ..][0..4], num_secs, .little);

    if (!emmc.writeBlock(0, &mbr)) return null;
    var verify: [512]u8 = undefined;
    if (!emmc.readBlock(0, &verify)) return null;
    if (!std.mem.eql(u8, &mbr, &verify)) return null;

    vol.parts[slot] = .{
        .bootable = 0,
        .part_type = part_type,
        .lba_start = start_lba,
        .num_sectors = num_secs,
    };
    log_mod.logFmt("MBR: created P{d} type=0x{X:0>2} start_lba={d} sectors={d} ({d} MB)!", .{
        slot + 1, part_type, start_lba, num_secs, (@as(u64, num_secs) * 512) / (1024 * 1024),
    });
    return vol.parts[slot];
}
