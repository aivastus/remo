//! REMOXFS v3. A volume is a range of sectors supplied by the device adapter.
//! Only the two alternating roots are mutable. A root names an immutable
//! directory, a list of snapshots, and optionally an unpublished transfer.
const std = @import("std");
pub const Crc = std.hash.crc.@"CRC-32/ISO-HDLC";
pub const record_size = 256 * 1024;
const stride = record_size / 512 + 1;
const Sector = [512]u8;
const magic = "REMOXFS3".*;
const Chain = extern struct {
    head: u64 = 0,
    count: u64 = 0,
    crc: u32 = 0,
    reserved: u32 = 0,
};
pub const Entry = extern struct {
    prev: Chain = .{},
    saved: Chain = .{},
    start: u64 = 0,
    size: u64 = 0,
    version: u64 = 0,
    txg: u64 = 0,
    crc: u32 = 0,
    kind: u8 = 0,
    len: u8 = 0,
    name_buf: [234]u8 = @splat(0),
    author: [16]u8 = @splat(0),
    mtime_us: u64 = 0,
    pad: [168]u8 = @splat(0),

    pub fn name(e: *const Entry) []const u8 {
        return e.name_buf[0..e.len];
    }
    pub fn init(path: []const u8, size: u64, crc: u32, kind: u8) !Entry {
        const n = std.mem.trim(u8, path, "/");
        if (n.len == 0 or n.len > 234 or std.mem.indexOfScalar(u8, n, 0) != null) return error.BadPath;
        var parts = std.mem.splitScalar(u8, n, '/');
        while (parts.next()) |p| if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return error.BadPath;
        var e: Entry = .{ .size = size, .crc = crc, .kind = kind, .len = @intCast(n.len) };
        @memcpy(e.name_buf[0..n.len], n);
        return e;
    }
};

pub const Root = extern struct {
    magic: [8]u8 = magic,
    sectors: u64 = 0,
    txg: u64 = 0,
    next: u64 = 2,
    files: Chain = .{},
    snaps: Chain = .{},
    // A transfer can safely restart at the last committed record boundary.
    progress: u64 = 0,
    expected: u64 = 0,
    expected_crc: u32 = 0,
    prefix_crc: u32 = 0,
    name_len: u8 = 0,
    kind: u8 = 0,
    pending: [234]u8 = @splat(0),
    // Formerly reserved zero bytes. Identity is volume metadata, outside
    // file enumeration, package access and directory snapshot rollback.
    identity_crc: u32 = 0,
    identity_sector: u64 = 0,
    pad: [156]u8 = @splat(0),
    crc: u32 = 0,
};
comptime {
    if (@sizeOf(Entry) != 512 or @sizeOf(Root) != 512 or @offsetOf(Root, "identity_sector") != 344 or @offsetOf(Root, "crc") != 508) @compileError("v3 sector layout");
}
fn sectorsFor(n: u64) u64 {
    return n / record_size * stride + if (n % record_size == 0) @as(u64, 0) else (n % record_size + 511) / 512 + 1;
}
fn validChain(c: Chain, limit: u64) bool {
    return if (c.count == 0) c.head == 0 and c.crc == 0 else c.head >= 2 and c.head < limit and c.count < limit;
}
fn validRoot(r: *const Root, sectors: u64) bool {
    return std.mem.eql(u8, &r.magic, &magic) and r.sectors == sectors and r.next >= 2 and r.next <= sectors and
        r.txg > 0 and r.crc == Crc.hash(std.mem.asBytes(r)[0..508]) and
        validChain(r.files, r.next) and validChain(r.snaps, r.next) and r.name_len <= 234 and
        r.progress <= r.expected and r.progress % record_size == 0 and sectorsFor(r.expected) <= sectors - r.next;
}

pub const Buffers = struct {
    io: [record_size + 512]u8 align(32),
    verify: [record_size + 512]u8 align(32),
};

/// Verify the committed tree (including snapshots) one record or one
/// directory entry at a time. No writes or shared mutable cursor in the
/// volume. Concurrent commits stop the scan rather than mix generations.
pub const Scrub = struct {
    txg: u64,
    files: Chain,
    snapshots: Chain,
    entry: ?Entry = null,
    checked: u64 = 0,
    bytes: u64 = 0,
    offset: u64 = 0,
    crc: Crc = Crc.init(),

    pub fn init(root: *const Root) Scrub {
        return .{ .txg = root.txg, .files = root.files, .snapshots = root.snaps };
    }
    pub fn step(scan: *Scrub, v: anytype) !bool {
        if (scan.txg != v.root.txg) return error.GenerationChanged;
        if (scan.entry == null) {
            if (try v.pop(&scan.files)) |e| {
                scan.entry = e;
                scan.offset = 0;
                scan.crc = Crc.init();
            } else if (try v.pop(&scan.snapshots)) |snap| {
                scan.files = snap.saved;
                return false;
            } else return true;
        }
        const file = &scan.entry.?;
        const n: usize = @intCast(@min(record_size, file.size - scan.offset));
        const chunk = v.buf.io[0..n];
        try v.readAt(file, scan.offset, chunk);
        scan.crc.update(chunk);
        scan.offset += n;
        scan.bytes +|= n;
        if (scan.offset == file.size) {
            if (scan.crc.final() != file.crc) return error.BadFileCRC;
            scan.checked +|= 1;
            scan.entry = null;
        }
        return false;
    }
};

pub fn Volume(comptime Disk: type) type {
    return struct {
        const Self = @This();
        disk: Disk,
        buf: *Buffers,
        root: Root,
        offset: u64 = 0,
        running: Crc = Crc.init(),

        pub fn open(disk: Disk, buf: *Buffers) !Self {
            var best: ?Root = null;
            for (0..2) |i| {
                var r: Root = undefined;
                if (!disk.read(i, std.mem.asBytes(&r)) or !validRoot(&r, disk.sectors) or r.txg % 2 != i) continue;
                if (best == null or r.txg > best.?.txg) best = r;
            }
            const root = best orelse return error.NoValidRoot;
            var v: Self = .{ .disk = disk, .buf = buf, .root = root, .offset = root.progress };
            v.running.crc = ~root.prefix_crc;
            return v;
        }
        // Only used on a new extent before exposing it to the mount path.
        pub fn create(disk: Disk, buf: *Buffers, generation: u64) !Self {
            if (disk.sectors < 4) return error.NoSpace;
            var v: Self = .{ .disk = disk, .buf = buf, .root = .{ .sectors = disk.sectors, .txg = generation } };
            try v.commit(v.root);
            try v.commit(v.root);
            return v;
        }
        fn commit(v: *Self, next: Root) !void {
            var r = next;
            r.txg = try std.math.add(u64, v.root.txg, 1);
            r.crc = Crc.hash(std.mem.asBytes(&r)[0..508]);
            if (!validRoot(&r, v.disk.sectors)) return error.InvalidRoot;
            const slot = r.txg % 2;
            var verify: Sector = undefined;
            if (!v.disk.write(slot, std.mem.asBytes(&r)) or !v.disk.read(slot, &verify) or !std.mem.eql(u8, &verify, std.mem.asBytes(&r))) return error.RootIO;
            v.root = r;
        }

        pub fn loadIdentity(v: *const Self, seed: *[32]u8) !bool {
            const sector = v.root.identity_sector;
            if (sector == 0 and v.root.identity_crc == 0) return false;
            var page: Sector = undefined;
            defer std.crypto.secureZero(u8, &page);
            if (sector < 2 or sector >= v.root.next or !v.disk.read(sector, &page) or
                Crc.hash(&page) != v.root.identity_crc or !std.mem.eql(u8, page[0..8], "RMXHOST1")) return error.InvalidIdentity;
            seed.* = page[8..40].*;
            return true;
        }

        // Publish only once. If an existing sector cannot be read, refuse
        // to rotate the host silently. No key bytes appear in a filename.
        pub fn installIdentity(v: *Self, seed: *const [32]u8) !void {
            var r = v.root;
            if (r.identity_sector != 0 or r.identity_crc != 0) return error.IdentityExists;
            if (r.name_len != 0) return error.Busy;
            if (r.next >= r.sectors) return error.NoSpace;
            var page: Sector = @splat(0);
            defer std.crypto.secureZero(u8, &page);
            @memcpy(page[0..8], "RMXHOST1");
            page[8..40].* = seed.*;
            var check: Sector = undefined;
            defer std.crypto.secureZero(u8, &check);
            if (!v.disk.write(r.next, &page) or !v.disk.read(r.next, &check) or
                !std.mem.eql(u8, &page, &check)) return error.IdentityIO;
            r.identity_sector = r.next;
            r.identity_crc = Crc.hash(&page);
            r.next += 1;
            try v.commit(r);
            try v.commit(v.root);
        }

        pub fn pop(v: *const Self, chain: *Chain) !?Entry {
            if (chain.count == 0) return null;
            var e: Entry = undefined;
            if (!v.disk.read(chain.head, std.mem.asBytes(&e)) or Crc.hash(std.mem.asBytes(&e)) != chain.crc or e.len == 0 or e.len > 234 or
                !validChain(e.prev, chain.head) or e.prev.count != chain.count - 1 or !validChain(e.saved, chain.head) or
                e.start > chain.head or sectorsFor(e.size) > chain.head - e.start or (e.size != 0 and e.start < 2)) return error.BadNode;
            chain.* = e.prev;
            return e;
        }
        pub fn lookup(v: *const Self, path: []const u8, snapshot: bool) !?Entry {
            var chain = if (snapshot) v.root.snaps else v.root.files;
            const n = std.mem.trim(u8, path, "/");
            while (try v.pop(&chain)) |e| if (std.mem.eql(u8, e.name(), n)) return e;
            return null;
        }
        fn push(v: *Self, r: *Root, entry: Entry, snapshot: bool) !void {
            if (r.next >= r.sectors) return error.NoSpace;
            const c = if (snapshot) &r.snaps else &r.files;
            var e = entry;
            e.prev = c.*;
            const bytes = std.mem.asBytes(&e);
            var chk: Sector = undefined;
            if (!v.disk.write(r.next, bytes) or !v.disk.read(r.next, &chk) or !std.mem.eql(u8, bytes, &chk)) return error.NodeIO;
            c.* = .{ .head = r.next, .crc = Crc.hash(bytes), .count = c.count + 1 };
            r.next += 1;
        }
        // Path copying only on replacement/deletion. Older roots keep their chains.
        fn omit(v: *Self, r: *Root, path: []const u8, snapshot: bool) !void {
            const c = if (snapshot) &r.snaps else &r.files;
            var src = c.*;
            c.* = .{};
            while (try v.pop(&src)) |e| {
                if (!std.mem.eql(u8, e.name(), path)) try v.push(r, e, snapshot);
            }
        }
        pub fn remove(v: *Self, path: []const u8) !void {
            if (v.root.name_len != 0) return error.Busy;
            const old = try v.lookup(path, false) orelse return error.NotFound;
            var r = v.root;
            try v.omit(&r, old.name(), false);
            try v.commit(r);
        }
        pub fn createSnapshot(v: *Self, path: []const u8, txg: u64) !void {
            if (v.root.name_len != 0) return error.Busy;
            var e = try Entry.init(path, 0, 0, 0);
            e.saved = v.root.files;
            e.txg = txg;
            var r = v.root;
            if (try v.lookup(path, true) != null) try v.omit(&r, e.name(), true);
            try v.push(&r, e, true);
            try v.commit(r);
        }
        pub fn rollback(v: *Self, path: []const u8) !void {
            if (v.root.name_len != 0) return error.Busy;
            const snap = try v.lookup(path, true) orelse return error.NotFound;
            var r = v.root;
            r.files = snap.saved;
            try v.commit(r);
        }
        pub fn deleteSnapshot(v: *Self, path: []const u8) !void {
            if (v.root.name_len != 0) return error.Busy;
            const old = try v.lookup(path, true) orelse return error.NotFound;
            var r = v.root;
            try v.omit(&r, old.name(), true);
            try v.commit(r);
        }

        pub const ReclaimStats = struct {
            before_sectors: u64,
            after_sectors: u64,
            reclaimed_sectors: u64,
            live_files: u64,
        };

        fn writeRecordAt(v: *Self, sector: u64, data: []const u8) !void {
            const crc = Crc.hash(data);
            const n: usize = @intCast(sectorsFor(data.len) * 512);
            const io = v.buf.io[0..n];
            @memcpy(io[0..data.len], data);
            @memset(io[data.len..], 0);
            std.mem.writeInt(u32, io[n - 512 ..][0..4], crc, .little);
            std.mem.writeInt(u64, io[n - 504 ..][0..8], sector, .little);
            const check = v.buf.verify[0..n];
            if (!v.disk.write(sector, io) or !v.disk.read(sector, check) or !std.mem.eql(u8, io, check)) return error.DataIO;
        }

        fn relocateLiveTree(v: *Self, dst_start: u64) !Root {
            var r = v.root;
            r.next = dst_start;
            r.files = .{};
            // 1. Preserve host identity sector outside snapshots/files!
            if (v.root.identity_sector != 0) {
                if (r.next >= r.sectors) return error.NoSpace;
                var id_page: Sector = undefined;
                var id_chk: Sector = undefined;
                defer {
                    std.crypto.secureZero(u8, &id_page);
                    std.crypto.secureZero(u8, &id_chk);
                }
                if (!v.disk.read(v.root.identity_sector, &id_page) or Crc.hash(&id_page) != v.root.identity_crc) return error.InvalidIdentity;
                if (!v.disk.write(r.next, &id_page) or !v.disk.read(r.next, &id_chk) or !std.mem.eql(u8, &id_page, &id_chk)) return error.IdentityIO;
                r.identity_sector = r.next;
                r.next += 1;
            }
            // 2. Relocate every live file's records & metadata node contiguously starting at `r.next`!
            var src = v.root.files;
            while (try v.pop(&src)) |e| {
                const need = sectorsFor(e.size);
                if (need >= r.sectors - r.next) return error.NoSpace;
                const new_start = r.next;
                var off: u64 = 0;
                while (off < e.size) {
                    const chunk_len: usize = @intCast(@min(record_size, e.size - off));
                    // Read + CRC-verify old record into a temporary slice of `v.buf.verify`, then write with updated sector trailer!
                    const old_sector = e.start + off / record_size * stride;
                    const old_n: usize = @intCast(sectorsFor(chunk_len) * 512);
                    const old_buf = v.buf.verify[0..old_n];
                    if (!v.disk.read(old_sector, old_buf) or std.mem.readInt(u64, old_buf[old_n - 504 ..][0..8], .little) != old_sector or
                        Crc.hash(old_buf[0..chunk_len]) != std.mem.readInt(u32, old_buf[old_n - 512 ..][0..4], .little)) return error.BadRecord;
                    const new_sector = new_start + off / record_size * stride;
                    try v.writeRecordAt(new_sector, old_buf[0..chunk_len]);
                    off += chunk_len;
                }
                var ne = e;
                ne.start = new_start;
                r.next = new_start + need;
                try v.push(&r, ne, false);
            }
            return r;
        }

        /// Crash-safe two-phase CoW space reclamation / compaction:
        ///   Phase 1: Relocate all live files + host identity to tail staging at `v.root.next` and commit root.
        ///   Phase 2: Compact cleanly down to sector 2 and commit BOTH alternating roots.
        /// Refuses if a transfer is pending (`Busy`) or snapshots are pinned (`SnapshotsPresent`).
        pub fn reclaim(v: *Self) !ReclaimStats {
            if (v.root.name_len != 0) return error.Busy;
            if (v.root.snaps.count != 0) return error.SnapshotsPresent;
            const before = v.root.next;
            // Compute exact live sector footprint
            var live_sectors: u64 = if (v.root.identity_sector != 0) 1 else 0;
            var first_live = if (v.root.identity_sector != 0) v.root.identity_sector else before;
            var scan_c = v.root.files;
            while (scan_c.count != 0) {
                first_live = @min(first_live, scan_c.head);
                const e = (try v.pop(&scan_c)).?;
                if (e.size != 0) first_live = @min(first_live, e.start);
                live_sectors += sectorsFor(e.size) + 1;
            }
            if (before <= 2 + live_sectors) {
                return .{ .before_sectors = before, .after_sectors = before, .reclaimed_sectors = 0, .live_files = v.root.files.count };
            }
            // After a reset during phase 2 the committed tree is already in
            // the tail. A second staging copy may no longer fit on this disk.
            if (first_live < 2 + live_sectors) {
                if (live_sectors > v.root.sectors - before) return error.NoSpace;
                const staged = try v.relocateLiveTree(before);
                try v.commit(staged);
            }
            // Both fallback roots must reference the safe copy before reuse.
            try v.commit(v.root);
            // Phase 2: Atomic compact to sector 2 (tail stage untouched until both roots commit!)
            const compact = try v.relocateLiveTree(2);
            try v.commit(compact);
            try v.commit(v.root);
            return .{
                .before_sectors = before,
                .after_sectors = v.root.next,
                .reclaimed_sectors = before - v.root.next,
                .live_files = v.root.files.count,
            };
        }
        pub fn clearDirectoryForImport(v: *Self) !void {
            var r = v.root;
            r.files = .{};
            try v.commit(r);
        }
        pub fn begin(v: *Self, e: Entry) !void {
            var r = v.root;
            if (r.name_len != 0) {
                if (r.expected != e.size or r.expected_crc != e.crc or r.kind != e.kind or !std.mem.eql(u8, r.pending[0..r.name_len], e.name())) return error.Busy;
                return;
            }
            if (sectorsFor(e.size) >= r.sectors - r.next or r.files.count >= r.sectors - r.next - sectorsFor(e.size)) return error.NoSpace;
            r.expected = e.size;
            r.expected_crc = e.crc;
            r.name_len = e.len;
            r.kind = e.kind;
            r.pending = e.name_buf;
            try v.commit(r);
            v.offset = 0;
            v.running = Crc.init();
        }
        fn clearPending(r: *Root) void {
            r.expected = 0;
            r.expected_crc = 0;
            r.name_len = 0;
            r.pending = @splat(0);
            r.prefix_crc = 0;
            r.progress = 0;
        }
        pub fn cancel(v: *Self) !void {
            var r = v.root;
            clearPending(&r);
            try v.commit(r);
            v.offset = 0;
            v.running = Crc.init();
        }
        pub fn append(v: *Self, off: u64, data: []const u8, expected: u32) !void {
            const r = &v.root;
            if (r.name_len == 0 or off != v.offset or data.len == 0 or data.len != @min(record_size, r.expected - off)) return error.InvalidOffset;
            if (Crc.hash(data) != expected) return error.BadCRC;
            const sector = r.next + off / record_size * stride;
            const n: usize = @intCast(sectorsFor(data.len) * 512);
            const io = v.buf.io[0..n];
            @memcpy(io[0..data.len], data);
            @memset(io[data.len..], 0);
            std.mem.writeInt(u32, io[n - 512 ..][0..4], expected, .little);
            std.mem.writeInt(u64, io[n - 504 ..][0..8], sector, .little);
            const check = v.buf.verify[0..n];
            if (!v.disk.write(sector, io) or !v.disk.read(sector, check) or !std.mem.eql(u8, io, check)) return error.DataIO;
            v.running.update(check[0..data.len]);
            v.offset += data.len;
            if (v.offset < r.expected and v.offset % (8 * 1024 * 1024) == 0) {
                var next = r.*;
                next.progress = v.offset;
                next.prefix_crc = v.running.final();
                try v.commit(next);
            }
        }
        pub fn finish(v: *Self, meta: ?Entry) !void {
            var r = v.root;
            if (r.name_len == 0 or v.offset != r.expected or v.running.final() != r.expected_crc) return error.BadCRC;
            var e = try Entry.init(r.pending[0..r.name_len], r.expected, r.expected_crc, r.kind);
            e.start = r.next;
            r.next += sectorsFor(e.size);
            e.txg = r.txg + 1;
            e.version = 1;
            if (try v.lookup(e.name(), false)) |old| {
                e.version = old.version + 1;
                try v.omit(&r, e.name(), false);
            }
            if (meta) |m| {
                e.author = m.author;
                e.mtime_us = m.mtime_us;
                if (m.version != 0) e.version = m.version;
                if (m.txg != 0) e.txg = m.txg;
            }
            try v.push(&r, e, false);
            clearPending(&r);
            try v.commit(r);
            v.offset = 0;
        }
        pub fn put(v: *Self, e: Entry, data: []const u8) !void {
            if (v.root.name_len != 0 or e.size != data.len or e.crc != Crc.hash(data)) return error.InvalidWrite;
            try v.begin(e);
            errdefer v.cancel() catch {};
            while (v.offset < data.len) {
                const off: usize = @intCast(v.offset);
                const chunk = data[off..][0..@min(record_size, data.len - off)];
                try v.append(off, chunk, Crc.hash(chunk));
            }
            try v.finish(e);
        }
        pub fn readAt(v: *const Self, e: *const Entry, offset: u64, dst: []u8) !void {
            if (offset > e.size or dst.len > e.size - offset) return error.InvalidOffset;
            var done: usize = 0;
            while (done < dst.len) {
                const pos = offset + done;
                const start = pos - pos % record_size;
                const sector = e.start + start / record_size * stride;
                const len: usize = @intCast(@min(record_size, e.size - start));
                const n: usize = @intCast(sectorsFor(len) * 512);
                const buf = v.buf.verify[0..n];
                if (!v.disk.read(sector, buf) or std.mem.readInt(u64, buf[n - 504 ..][0..8], .little) != sector or
                    Crc.hash(buf[0..len]) != std.mem.readInt(u32, buf[n - 512 ..][0..4], .little)) return error.BadRecord;
                const skip: usize = @intCast(pos - start);
                const take = @min(dst.len - done, len - skip);
                @memcpy(dst[done..][0..take], buf[skip..][0..take]);
                done += take;
            }
            if (offset == 0 and dst.len == e.size and Crc.hash(dst) != e.crc) return error.BadCRC;
        }
    };
}

const FakeDisk = struct {
    bytes: []u8,
    sectors: u64,
    fn read(d: FakeDisk, s: u64, out: []u8) bool {
        const pos: usize = @intCast(s * 512);
        @memcpy(out, d.bytes[pos..][0..out.len]);
        return true;
    }
    fn write(d: FakeDisk, s: u64, in: []const u8) bool {
        const pos: usize = @intCast(s * 512);
        @memcpy(d.bytes[pos..][0..in.len], in);
        return true;
    }
};
test "immutable directories, snapshots, rollback, record integrity, root fallback" {
    const bytes = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(bytes);
    var buf: Buffers = undefined;
    const disk = FakeDisk{ .bytes = bytes, .sectors = bytes.len / 512 };
    const V = Volume(FakeDisk);
    var v = try V.create(disk, &buf, 5);
    for (0..40) |i| {
        var path: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "bin/app{d}", .{i});
        try v.put(try Entry.init(name, 3, Crc.hash("abc"), 0), "abc");
    }
    try v.createSnapshot("baseline", v.root.txg);
    try v.remove("bin/app8");
    try std.testing.expect((try v.lookup("bin/app8", false)) == null);
    try v.put(try Entry.init("bin/app3", 3, Crc.hash("def"), 0), "def");
    try v.rollback("baseline");
    v = try V.open(disk, &buf);
    try std.testing.expectEqual(40, v.root.files.count);
    var dst: [3]u8 = undefined;
    const e = (try v.lookup("bin/app3", false)).?;
    try v.readAt(&e, 0, &dst);
    try std.testing.expectEqualStrings("abc", &dst);
    var scan = Scrub.init(&v.root);
    while (!try scan.step(&v)) {}
    try std.testing.expectEqual(80, scan.checked); // 40 current + 40 in baseline
    try std.testing.expectEqual(240, scan.bytes);
    bytes[e.start * 512] ^= 1;
    try std.testing.expectError(error.BadRecord, v.readAt(&e, 0, &dst));
    scan = Scrub.init(&v.root);
    while (scan.step(&v)) |done| {
        if (done) return error.CorruptionMissed;
    } else |err| try std.testing.expectEqual(error.BadRecord, err);
    bytes[v.root.txg % 2 * 512] ^= 1;
    const older = try V.open(disk, &buf);
    try std.testing.expectError(error.GenerationChanged, scan.step(&older));
    try std.testing.expectEqual(39, older.root.files.count);
    try std.testing.expectEqual(v.root.txg - 1, older.root.txg);
}
test "resumable transfer survives restart and never publishes wrong CRC" {
    const bytes = try std.testing.allocator.alloc(u8, 10 << 20);
    defer std.testing.allocator.free(bytes);
    var buf: Buffers = undefined;
    const disk = FakeDisk{ .bytes = bytes, .sectors = bytes.len / 512 };
    const V = Volume(FakeDisk);
    var v = try V.create(disk, &buf, 0);
    const data = try std.testing.allocator.alloc(u8, (8 << 20) + 2);
    defer std.testing.allocator.free(data);
    @memset(data, 12);
    data[data.len - 1] = 1;
    const e = try Entry.init("big", data.len, Crc.hash(data), 0);
    try v.begin(e);
    try std.testing.expectError(error.InvalidOffset, v.append(1, data, 0));
    try std.testing.expectError(error.BadCRC, v.append(0, data[0..record_size], 0));
    for (0..32) |i| {
        const b = data[i * record_size ..][0..record_size];
        try v.append(v.offset, b, Crc.hash(b));
    }
    v = try V.open(disk, &buf);
    try std.testing.expectEqual(8 << 20, v.offset);
    try std.testing.expect((try v.lookup("big", false)) == null);
    try v.begin(e);
    try v.append(v.offset, "xx", Crc.hash("xx"));
    try std.testing.expectError(error.BadCRC, v.finish(null));
    v = try V.open(disk, &buf);
    const tail = data[8 << 20 ..];
    try v.append(v.offset, tail, Crc.hash(tail));
    try v.finish(null);
    const found = (try v.lookup("big", false)).?;
    var last: [4]u8 = undefined;
    try v.readAt(&found, data.len - 4, &last);
    try std.testing.expectEqualSlices(u8, data[data.len - 4 ..], &last);
    try std.testing.expectError(error.InvalidOffset, v.readAt(&found, 0x100000000, &last));
    try std.testing.expectError(error.NoSpace, v.begin(try Entry.init("bad", 0xffffffffffffffff, 0, 0)));
    try v.begin(try Entry.init("other", 1, 0, 0));
    try v.cancel();
    try std.testing.expectEqual(0, v.root.name_len);
}

test "host identity remains outside snapshots, survives either root and rejects damaged media" {
    var bytes: [16384]u8 = @splat(0);
    var buf: Buffers = undefined;
    const disk = FakeDisk{ .bytes = &bytes, .sectors = bytes.len / 512 };
    const V = Volume(FakeDisk);
    var v = try V.create(disk, &buf, 0);
    try v.createSnapshot("empty", v.root.txg);
    const seed: [32]u8 = @splat(22);
    var got: [32]u8 = undefined;
    try std.testing.expect(!try v.loadIdentity(&got));
    try v.installIdentity(&seed);
    try std.testing.expectError(error.IdentityExists, v.installIdentity(&seed));
    bytes[v.root.txg % 2 * 512] ^= 1;
    v = try V.open(disk, &buf);
    try v.rollback("empty");
    try std.testing.expectEqual(0, v.root.files.count);
    try std.testing.expect(try v.loadIdentity(&got));
    try std.testing.expectEqualSlices(u8, &seed, &got);
    bytes[v.root.identity_sector * 512 + 9] ^= 1;
    try std.testing.expectError(error.InvalidIdentity, v.loadIdentity(&got));
}

test "large volume arithmetic and a random read past 4 GiB on a sparse adapter" {
    const frontier: u64 = 1 << 32;
    const mock = struct {
        sectors: u64 = 1 << 34,
        fn read(_: @This(), sector: u64, out: []u8) bool {
            if (sector != frontier + (frontier / record_size) * stride or out.len != 1024) return false;
            @memset(out, 0);
            @memcpy(out[0..4], "tail");
            std.mem.writeInt(u32, out[512..516], Crc.hash("tail"), .little);
            std.mem.writeInt(u64, out[520..528], sector, .little);
            return true;
        }
    };
    var buf: Buffers = undefined;
    const v: Volume(mock) = .{ .disk = .{}, .buf = &buf, .root = .{ .sectors = 1 << 34 } };
    var e = try Entry.init("large", frontier + 4, 0, 0);
    e.start = frontier;
    var out: [4]u8 = undefined;
    try v.readAt(&e, frontier, &out);
    try std.testing.expectEqualStrings("tail", &out);
    try std.testing.expectError(error.InvalidOffset, v.readAt(&e, frontier + 1, &out));
    try std.testing.expect(sectorsFor(std.math.maxInt(u64)) > frontier);
}

test "reclaim compacts overwritten and deleted files while preserving identity and snapshot safety" {
    const bytes = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(bytes);
    var buf: Buffers = undefined;
    const disk = FakeDisk{ .bytes = bytes, .sectors = bytes.len / 512 };
    const V = Volume(FakeDisk);
    var v = try V.create(disk, &buf, 1);
    const seed: [32]u8 = @splat(0xA5);
    try v.installIdentity(&seed);

    // Repeatedly overwrite and delete files so the CoW append frontier grows substantially
    const payload = &@as([4096]u8, @splat(0x42));
    for (0..30) |i| {
        var pbuf: [32]u8 = undefined;
        const p = try std.fmt.bufPrint(&pbuf, "tmp/churn_{d}", .{i % 3});
        try v.put(try Entry.init(p, payload.len, Crc.hash(payload), 0), payload);
    }
    try v.remove("tmp/churn_1");
    try v.remove("tmp/churn_2");
    try v.createSnapshot("pin", v.root.txg);
    try std.testing.expectError(error.SnapshotsPresent, v.reclaim());

    // Delete pinned snapshot -> reclaim compacts all dead extents back to sector 2!
    try v.deleteSnapshot("pin");
    const st = try v.reclaim();
    try std.testing.expect(st.reclaimed_sectors > 200);
    try std.testing.expectEqual(@as(u64, 1), st.live_files);
    try std.testing.expect(st.after_sectors < 20);

    // Remount from disk, verify surviving file + host identity + full Scrub pass!
    v = try V.open(disk, &buf);
    var got_seed: [32]u8 = undefined;
    try std.testing.expect(try v.loadIdentity(&got_seed));
    try std.testing.expectEqualSlices(u8, &seed, &got_seed);
    const surviving = (try v.lookup("tmp/churn_0", false)).?;
    var check_data: [4096]u8 = undefined;
    try v.readAt(&surviving, 0, &check_data);
    try std.testing.expectEqualSlices(u8, payload, &check_data);
    var scan = Scrub.init(&v.root);
    while (!try scan.step(&v)) {}
    try std.testing.expectEqual(@as(u64, 1), scan.checked);
}

test "reclaim resumes from a committed staging tree without another tail allocation" {
    const t = std.testing;
    const bytes = try t.allocator.alloc(u8, 24 * 512);
    defer t.allocator.free(bytes);
    var buf: Buffers = undefined;
    const disk = FakeDisk{ .bytes = bytes, .sectors = bytes.len / 512 };
    const V = Volume(FakeDisk);
    var v = try V.create(disk, &buf, 1);
    const seed: [32]u8 = @splat(1);
    try v.installIdentity(&seed);
    const payload: [1536]u8 = @splat(42);
    const e = try Entry.init("x", payload.len, Crc.hash(&payload), 0);
    for (0..3) |_| try v.put(e, &payload);
    // Simulate power loss immediately after publishing the tail copy.
    try v.commit(try v.relocateLiveTree(v.root.next));
    v = try V.open(disk, &buf);
    try t.expectEqual(disk.sectors, v.root.next);
    const result = try v.reclaim();
    try t.expectEqual(8, result.after_sectors);
    // Either compacted root must survive the loss of its peer.
    bytes[(v.root.txg % 2) * 512] ^= 1;
    v = try V.open(disk, &buf);
    var got: [payload.len]u8 = undefined;
    try v.readAt(&(try v.lookup("x", false)).?, 0, &got);
    try t.expectEqualSlices(u8, &payload, &got);
    var restored: [32]u8 = undefined;
    try t.expect(try v.loadIdentity(&restored));
    try t.expectEqualSlices(u8, &seed, &restored);
}
