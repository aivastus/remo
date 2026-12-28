//! Shared disk-backed resources for the native and JavaScript engines.
//! Never trust old RAM across an image replacement. The first launch reads
//! the mounted file, checks the entire archive and only then exposes it.
const std = @import("std");
const hw = @import("hw.zig");
const remoxfs = @import("remoxfs.zig");
const log = @import("log.zig");
const memory = @import("storage_layout.zig");
const layout = @import("nexus7_layout.zig");

pub const PAK_PATH = "usr/share/nexus7/assets.pak";
pub const JS_PATH = "usr/share/nexus7/engine.js";

comptime {
    if (layout.size > memory.nexus_js - memory.nexus_pack) @compileError("Nexus 7 pack exceeds its RAM mapping");
    for (layout.files) |e| {
        if (e.offset % 4 != 0 or e.offset + e.len > layout.size) @compileError("invalid Nexus 7 mapping");
    }
}

var pak_loaded = false;
var js_len: usize = 0;
var js_generation: u64 = 0;

fn matchesPack(buf: []const u8) bool {
    if (buf.len != layout.size or !std.mem.eql(u8, buf[0..8], "RMXPAK01")) return false;
    // The native renderer relies on the exact member layout, including
    // internal indices. Only accept the pack used to generate the offsets.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(buf, &digest, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), layout.sha256);
}

pub fn ensurePakLoaded() bool {
    if (!hw.IS_ARMV7) return false;
    if (pak_loaded) return true;
    const dest: *[layout.size]u8 = @ptrFromInt(memory.nexus_pack);
    const n = remoxfs.readFile(PAK_PATH, dest) orelse 0;
    if (!matchesPack(dest[0..n])) {
        log.logFmt("Nexus 7 missing or incompatible /{s} ({d} bytes)", .{ PAK_PATH, n });
        return false;
    }
    pak_loaded = true;
    log.logFmt("Nexus 7 verified {d} assets ({d} B) from REMOXFS v{d}", .{ layout.files.len, n, @as(u8, if (remoxfs.live != null) 3 else 2) });
    return true;
}

pub fn getJsEngineSrc() ?[]const u8 {
    if (!hw.IS_ARMV7) return null;
    const dest: *[memory.record_buffers - memory.nexus_js]u8 = @ptrFromInt(memory.nexus_js);
    const txg = remoxfs.currentTxg();
    if (js_len == 0 or js_generation != txg) {
        js_len = remoxfs.readFile(JS_PATH, dest) orelse 0;
        if (js_len == 0) return null;
        js_generation = txg;
        log.logFmt("Nexus 7 loaded /{s} ({d} B)", .{ JS_PATH, js_len });
    }
    return dest[0..js_len];
}

pub fn findAsset(name: []const u8) ?[]const u8 {
    if (!ensurePakLoaded()) return null;
    const base: [*]const u8 = @ptrFromInt(memory.nexus_pack);
    for (layout.files) |e| {
        if (std.mem.eql(u8, e.name, name)) return base[e.offset..][0..e.len];
    }
    return null;
}

pub fn assetCount() usize {
    return if (ensurePakLoaded()) layout.files.len else 0;
}

pub fn assetNameAt(idx: usize) []const u8 {
    if (idx >= assetCount()) return "";
    return layout.files[idx].name;
}
