//! REMOX External Asset Pack Loader (`RMXPAK01`) — Zero-Bloat Disk-Backed Assets from REMOXFS v2!
//! Loads `/usr/share/nexus7/assets.pak` (all 56 binary assets) and `/usr/share/nexus7/engine.js`
//! on-demand from REMOXFS v2 into persistent high RAM (`0x0B00_0000` / `0x0B40_0000`), which ALSO
//! survives live kernel hot-reloads intact! Zero bytes of Nexus 7 JS/assets embedded in kernel7.img!

const std = @import("std");
const hw = @import("hw.zig");
const remoxfs = @import("remoxfs.zig");
const hotload = @import("hotload.zig");
const log_mod = @import("log.zig");

const PAK_MAGIC = "RMXPAK01".*;
const JS_MAGIC = "RMXJS001".*;

// High persistent RAM cache (176..181 MB, well above HLS @ 160..164.5 MB, below VC mem @ 832 MB!)
// Survives live kernel hot-reloads so second+ boots open JS Nexus 7 in 0 ms!
const PAK_CACHE_ADDR: usize = 0x0B00_0000;
const PAK_CACHE_CAP: usize = 4 * 1024 * 1024; // 4 MB
const JS_CACHE_ADDR: usize = 0x0B40_0000;
const JS_CACHE_CAP: usize = 1 * 1024 * 1024; // 1 MB (16-byte header + JS source)

pub const PAK_PATH = "usr/share/nexus7/assets.pak";
pub const JS_PATH = "usr/share/nexus7/engine.js";

const PakHeader = extern struct {
    magic: [8]u8,
    count: u32,
    total_size: u32,
};

const PakIndexEntry = extern struct {
    name: [32]u8,
    offset: u32,
    len: u32,

    fn nameSlice(self: *const PakIndexEntry) []const u8 {
        var n: usize = 0;
        while (n < self.name.len and self.name[n] != 0) : (n += 1) {}
        return self.name[0..n];
    }
};

const JsCacheHeader = extern struct {
    magic: [8]u8,
    len: u32,
    crc32: u32,
};

var pak_loaded: bool = false;
var pak_count: usize = 0;
var pak_total_size: usize = 0;
var js_loaded: bool = false;
var js_len: usize = 0;

fn pakBuf() []u8 {
    const p: [*]u8 = @ptrFromInt(PAK_CACHE_ADDR);
    return p[0..PAK_CACHE_CAP];
}

fn checkPakValid(buf: []const u8) bool {
    if (buf.len < @sizeOf(PakHeader)) return false;
    const hdr: *const PakHeader = @ptrCast(@alignCast(buf.ptr));
    if (!std.mem.eql(u8, &hdr.magic, &PAK_MAGIC)) return false;
    if (hdr.count == 0 or hdr.count > 128) return false;
    if (hdr.total_size < @sizeOf(PakHeader) + hdr.count * @sizeOf(PakIndexEntry)) return false;
    if (hdr.total_size > PAK_CACHE_CAP) return false;
    pak_count = hdr.count;
    pak_total_size = hdr.total_size;
    pak_loaded = true;
    return true;
}

/// Ensure `/usr/share/nexus7/assets.pak` is loaded into the persistent 0x0B00_0000 RAM cache.
pub fn ensurePakLoaded() bool {
    if (pak_loaded) return true;
    if (!hw.IS_ARMV7) return false;
    const buf = pakBuf();
    // 1. Fast path: already resident in persistent high RAM from before a live hot-reload!
    if (checkPakValid(buf)) return true;
    // 2. Load from REMOXFS v2 on SD card!
    const n = remoxfs.readFile(PAK_PATH, buf) orelse return false;
    if (checkPakValid(buf[0..n])) {
        log_mod.logFmt("ASSETS   : Loaded /{s} ({d} KB, {d} assets) from REMOXFS v2!", .{
            PAK_PATH, n / 1024, pak_count,
        });
        return true;
    }
    return false;
}

/// Ensure `/usr/share/nexus7/engine.js` is loaded into the persistent 0x0B40_0000 RAM cache.
pub fn getJsEngineSrc() ?[]const u8 {
    if (!hw.IS_ARMV7) return null;
    const base: [*]u8 = @ptrFromInt(JS_CACHE_ADDR);
    const hdr: *JsCacheHeader = @ptrCast(@alignCast(base));
    const payload: [*]u8 = base + @sizeOf(JsCacheHeader);

    if (js_loaded and js_len > 0) return payload[0..js_len];

    // 1. Fast path: survived hot-reload intact in high RAM!
    if (std.mem.eql(u8, &hdr.magic, &JS_MAGIC) and hdr.len > 0 and hdr.len <= JS_CACHE_CAP - @sizeOf(JsCacheHeader)) {
        if (hotload.crc32(payload[0..hdr.len]) == hdr.crc32) {
            js_len = hdr.len;
            js_loaded = true;
            return payload[0..js_len];
        }
    }

    // 2. Load from REMOXFS v2!
    const dst = payload[0 .. JS_CACHE_CAP - @sizeOf(JsCacheHeader)];
    const n = remoxfs.readFile(JS_PATH, dst) orelse return null;
    hdr.magic = JS_MAGIC;
    hdr.len = @intCast(n);
    hdr.crc32 = hotload.crc32(dst[0..n]);
    hw.dsb();
    js_len = n;
    js_loaded = true;
    log_mod.logFmt("ASSETS   : Loaded /{s} ({d} KB) from REMOXFS v2!", .{ JS_PATH, n / 1024 });
    return dst[0..n];
}

pub fn findAsset(name: []const u8) ?[]const u8 {
    if (!ensurePakLoaded()) return null;
    const base: [*]const u8 = @ptrFromInt(PAK_CACHE_ADDR);
    const entries: [*]const PakIndexEntry = @ptrCast(@alignCast(base + @sizeOf(PakHeader)));
    for (0..pak_count) |i| {
        const e = &entries[i];
        if (std.mem.eql(u8, e.nameSlice(), name)) {
            if (@as(usize, e.offset) + e.len <= pak_total_size) {
                return base[e.offset .. e.offset + e.len];
            }
        }
    }
    return null;
}

pub fn assetCount() usize {
    if (!ensurePakLoaded()) return 0;
    return pak_count;
}

pub fn assetNameAt(idx: usize) []const u8 {
    if (!ensurePakLoaded() or idx >= pak_count) return "";
    const base: [*]const u8 = @ptrFromInt(PAK_CACHE_ADDR);
    const entries: [*]const PakIndexEntry = @ptrCast(@alignCast(base + @sizeOf(PakHeader)));
    return entries[idx].nameSlice();
}
