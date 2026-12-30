//! Matrix 0 owns service activation. Read the committed version into staging
//! at an idle entry point. The current service survives a rejected update.
const std = @import("std");
const hw = @import("hw.zig");
const fs = @import("remoxfs.zig");
const hyp = @import("hyp_el2.zig");
const log = @import("log.zig");
const abi = @import("service_abi.zig");
const format = @import("service_image.zig");

// Set from the firmware-reported ARM allocation before storage starts.
pub var arm_limit: usize = 0;

const Slot = struct {
    active: bool = false,
    generation: u64 = 0,
    sector: u64 = 0,
    file_txg: u64 = 0,
    file_crc: u32 = 0,
    version: u64 = 0,
    code_len: usize = 0,
    const_len: usize = 0,
};
var slots: [std.enums.values(abi.Role).len]Slot = @splat(.{});

fn memory(base: usize, n: usize) []u8 {
    return @as([*]u8, @ptrFromInt(base))[0..n];
}

pub fn roleFor(name: []const u8) ?abi.Role {
    for (std.enums.values(abi.Role)) |role| {
        if (std.mem.eql(u8, role.path(), name)) return role;
    }
    return null;
}

fn readVerified(volume: *const fs.Volume, role: abi.Role, file: *const fs.v3.Entry) !format.Image {
    if (!hw.IS_ARMV7) return error.Unsupported;
    if (file.size > abi.max_image) return error.TooLarge;
    if (arm_limit < abi.staging + abi.max_image or arm_limit < role.data() + role.capacity()) return error.InsufficientRam;
    const raw = memory(abi.staging, @intCast(file.size));
    try volume.readAt(file, 0, raw);
    return format.verify(role, raw, @embedFile("service.pub").*);
}

// Verify the unpublished records before switching the directory root.
// The active service still owns its code and state until the next acquire.
pub fn verifyPending(volume: *const fs.Volume) !void {
    const r = &volume.root;
    const role = roleFor(r.pending[0..r.name_len]) orelse return;
    if (volume.offset != r.expected) return error.Incomplete;
    var file = try fs.v3.Entry.init(role.path(), r.expected, r.expected_crc, r.kind);
    file.start = r.next;
    _ = try readVerified(volume, role, &file);
}

const Quiesce = *const fn () bool;

fn refresh(role: abi.Role, slot: *Slot, quiesce: ?Quiesce) !void {
    const keep_state = quiesce != null;
    const volume = if (fs.live) |*v| v else return error.NoVolume;
    if (slot.active and slot.generation == volume.root.txg) return;
    const file = try volume.lookup(role.path(), false) orelse return error.NotInstalled;
    // Compaction can reuse an earlier service sector for a later version.
    if (slot.active and slot.sector == file.start and slot.file_txg == file.txg and slot.file_crc == file.crc) {
        slot.generation = volume.root.txg;
        return;
    }
    const image = try readVerified(volume, role, &file);
    if (keep_state and (role != .nexus7 or !slot.active or
        !format.resumable(memory(role.constants(), slot.const_len), image))) return error.RequiresRelaunch;
    // The old mixer remains callable during all SD reads and signature
    // checks. Stop new entries and require an acknowledgement before W^X.
    if (quiesce) |stop| if (!stop()) return error.MixerBusy;
    if (!hyp.control(switch (role) {
        .quickjs => .js_write,
        .nexus7 => .player_write,
        .tvcal => .tvcal_write,
        .scenes => .scenes_write,
        .desktop => .desktop_write,
        .quake => .quake_write,
        .doom3 => .doom3_write,
    })) return error.NoHyp;
    slot.active = false;
    const text_len = if (keep_state) @max(image.text.len, slot.code_len) else abi.block;
    const const_len = if (keep_state) @max(image.constants.len, slot.const_len) else abi.block;
    const text = memory(role.text(), text_len);
    const constants = memory(role.constants(), const_len);
    const data = memory(role.data(), role.capacity());
    @memcpy(text[0..image.text.len], image.text);
    @memset(text[image.text.len..], 0);
    @memcpy(constants[0..image.constants.len], image.constants);
    @memset(constants[image.constants.len..], 0);
    if (!keep_state) {
        @memcpy(data[0..image.data.len], image.data);
        @memset(data[image.data.len..], 0);
    }
    @import("app_loader.zig").syncCodeCaches(role.text(), text.len);
    if (!hyp.controlMeasured(switch (role) {
        .quickjs => .js_execute,
        .nexus7 => .player_execute,
        .tvcal => .tvcal_execute,
        .scenes => .scenes_execute,
        .desktop => .desktop_execute,
        .quake => .quake_execute,
        .doom3 => .doom3_execute,
    }, @intCast(image.text.len), @intCast(image.constants.len))) return error.SealFailed;
    slot.* = .{ .active = true, .generation = volume.root.txg, .sector = file.start, .file_txg = file.txg, .file_crc = file.crc, .version = file.version, .code_len = image.text.len, .const_len = image.constants.len };
    log.logFmt("Matrix loaded {s} v{d} ({d} B, signature verified)", .{ role.path(), file.version, file.size });
}

pub fn acquire(role: abi.Role) bool {
    if (!hw.IS_ARMV7 or !hyp.isActive()) return false;
    const slot = &slots[@backingInt(role)];
    refresh(role, slot, null) catch |err| {
        log.logFmt("Matrix {s} {s}, retained v{d}", .{ role.path(), @errorName(err), slot.version });
    };
    return slot.active;
}

// Core 0 checks for updates between native frames. Incompatible
// versions wait for relaunch.
var queued = false;
pub fn queuePlayer() void {
    queued = true;
}

pub fn playerBoundary(quiesce: Quiesce) bool {
    if (!queued) return true;
    queued = false;
    const slot = &slots[@backingInt(abi.Role.nexus7)];
    const prior = slot.version;
    refresh(.nexus7, slot, quiesce) catch |err| {
        log.logFmt("Matrix kept player v{d} ({s})", .{ prior, @errorName(err) });
        return slot.active;
    };
    if (prior != slot.version) log.logFmt("Matrix player v{d} to v{d}, state retained", .{ prior, slot.version });
    return slot.active;
}

pub fn sceneRenderer() ?abi.Scene {
    const role = abi.Role.nexus7;
    const slot = &slots[@backingInt(role)];
    if (!slot.active) return null;
    const addr = format.sceneAddress(memory(role.constants(), slot.const_len), slot.code_len) orelse return null;
    const draw: abi.Scene = @ptrFromInt(addr);
    return if (draw(null, 0, 0, 0) != 0) draw else null;
}
