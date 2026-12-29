//! REMOX Independent Live-Updatable Application Loader (.rapp format) & RAM App Registry!
//! Apps upload over REMO-NET UDP in ~30ms with ZERO reboot, verify CRC32, flush D/I caches,
//! and spawn immediately as preemptively scheduled SMP processes on Cores 1..3!

const std = @import("std");
const hw = @import("hw.zig");
const hotload = @import("hotload.zig");
const sched = @import("sched.zig");
const smp = @import("smp.zig");
const log_mod = @import("log.zig");

pub const MAX_APPS: usize = 8;
pub const APP_MEM_BASE: usize = 0x0600_0000; // 96 MB mark (8 x 1 MB hardware-isolated MMU Domains 1..8!)
pub const APP_SLOT_STRIDE: usize = 0x0010_0000; // 1 MB per isolated app sandbox (exact ARMv7 Section!)
pub const MAX_APP_SIZE: usize = 512 * 1024; // 512 KB max per .rapp binary (leaving 512 KB for BSS+stack)
pub const APP_STAGE_ADDR: usize = 0x0380_0000; // 56 MB mark (temporary receive staging)

/// 64-byte header at offset 0 of every `.rapp` binary.
pub const RappHeader = extern struct {
    magic: [4]u8, // "RAPP"
    abi_version: u16, // 1
    flags: u16, // bit 0 = background SMP worker
    entry_offset: u32, // offset from base of image to entry point (usually 64)
    load_size: u32, // total file size in bytes
    bss_size: u32, // extra zeroed bytes after load_size
    crc32: u32, // CRC32 of bytes [24..load_size] (0 = skip internal check; outer UDP CRC32 always checked)
    name: [24]u8, // null-terminated app name
    desc: [16]u8, // null-terminated short description
};

/// Stable C-ABI kernel service table passed to every `.rapp` entry point in r0!
/// Apps can ALSO invoke genuine ARM `svc #0` POSIX syscalls directly!
pub const RemoxApi = extern struct {
    abi_version: u32,
    write: *const fn (fd: u32, ptr: [*]const u8, len: u32) callconv(.c) i32,
    usleep: *const fn (usec: u32) callconv(.c) void,
    yield: *const fn () callconv(.c) void,
    getpid: *const fn () callconv(.c) u32,
    getcpu: *const fn () callconv(.c) u32,
    clock_us: *const fn () callconv(.c) u32,
    exit: *const fn (code: i32) callconv(.c) noreturn,
    slot_base: usize,
    app_arg: usize,
};

pub const InstalledApp = struct {
    used: bool = false,
    slot_idx: usize = 0,
    base_addr: usize = 0,
    entry_addr: usize = 0,
    code_size: u32 = 0,
    image_crc32: u32 = 0,
    version: u32 = 0, // Increments every time this app is hot-updated live!
    name_len: usize = 0,
    name: [24]u8 = @splat(0),
    desc_len: usize = 0,
    desc: [16]u8 = @splat(0),

    pub fn nameSlice(self: *const InstalledApp) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn descSlice(self: *const InstalledApp) []const u8 {
        return self.desc[0..self.desc_len];
    }
};

var app_lock: smp.SpinLock = .{};
pub var apps: [MAX_APPS]InstalledApp = @splat(.{});

pub fn stageSlice(size: usize) []u8 {
    const ptr: [*]u8 = @ptrFromInt(APP_STAGE_ADDR);
    return ptr[0..size];
}

fn cstrLen(buf: []const u8) usize {
    for (buf, 0..) |b, i| {
        if (b == 0) return i;
    }
    return buf.len;
}

/// Flush newly written app machine code from D-cache to PoC & invalidate I-cache across all cores!
pub fn syncCodeCaches(start: usize, len: usize) void {
    const line: usize = 32;
    var a: usize = start & ~(line - 1);
    const end: usize = start + len + 64;
    while (a < end) : (a += line) {
        asm volatile ("mcr p15, 0, %[addr], c7, c10, 1" // DCCMVAC
            :
            : [addr] "r" (@as(u32, @truncate(a))),
            : .{ .memory = true });
    }
    hw.dsb();
    // Invalidate entire instruction cache (+ Inner Shareable broadcast on ARMv7!)
    if (hw.IS_ARMV7) {
        asm volatile ("mcr p15, 0, %[z], c7, c1, 0" // ICIALLUIS
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true });
    } else {
        asm volatile ("mcr p15, 0, %[z], c7, c5, 0"
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true });
    }
    hw.dsb();
    hw.isb();
}

/// Install or hot-update a `.rapp` binary from raw bytes into the RAM App Registry (ZERO reboot!).
/// Returns slot index on success, or null if header/magic is invalid.
pub fn installFromBytes(data: []const u8) ?usize {
    if (data.len < @sizeOf(RappHeader) or data.len > MAX_APP_SIZE) return null;

    const hdr: *align(1) const RappHeader = @ptrCast(data.ptr);
    if (!std.mem.eql(u8, &hdr.magic, "RAPP")) return null;
    if (hdr.abi_version != 1) return null;
    if (hdr.entry_offset < @sizeOf(RappHeader) or hdr.entry_offset >= data.len) return null;

    const nlen = cstrLen(&hdr.name);
    if (nlen == 0) return null;
    const app_name = hdr.name[0..nlen];
    const dlen = cstrLen(&hdr.desc);

    const flags = app_lock.lockIrqSave();
    defer app_lock.unlockIrqRestore(flags);

    // Hot-update existing app with same name, or allocate first free slot
    var target: ?usize = null;
    for (&apps, 0..) |*a, idx| {
        if (a.used and std.mem.eql(u8, a.nameSlice(), app_name)) {
            target = idx;
            break;
        }
    }
    if (target == null) {
        for (&apps, 0..) |*a, idx| {
            if (!a.used) {
                target = idx;
                break;
            }
        }
    }
    const slot = target orelse return null;

const base_addr = APP_MEM_BASE + slot * APP_SLOT_STRIDE;
    if (sched.sandboxBusy(base_addr)) return null;
    const hyp_el2 = @import("hyp_el2.zig");
    // Unlock slot to RW+XN before writing image & exit trampoline (strict split W^X!).
    if (hyp_el2.isStage2Active()) {
        if (!hyp_el2.setAppPermissions(@intCast(slot), 0)) return null;
    }
    const dst: [*]u8 = @ptrFromInt(base_addr);
    @memcpy(dst[0..data.len], data);
    const bss_len: usize = @min(hdr.bss_size, 256 * 1024);
    if (bss_len > 0) {
        @memset(dst[data.len .. data.len + bss_len], 0);
    }
    // Install 2-instruction USR-mode clean exit trampoline in dedicated page 255 (mov r7, #1; svc #0)
    const tramp_ptr: [*]u32 = @ptrFromInt(base_addr + 0x000F_FFE0);
    tramp_ptr[0] = 0xE3A0_7001; // mov r7, #SYS_EXIT (1)
    tramp_ptr[1] = 0xEF00_0000; // svc #0
    tramp_ptr[2] = 0xEAFF_FFFE; // b .
    syncCodeCaches(base_addr, data.len + bss_len);
    syncCodeCaches(base_addr + 0x000F_FFE0, 64);

    // Seal [0..code_pages) + trampoline page 255 as RX, and [code_pages..255) as RW+XN in Stage-2!
    const rx_bytes: usize = if (hdr.load_size != 0 and (hdr.load_size & 0xFFF) == 0 and hdr.load_size <= data.len)
        hdr.load_size
    else
        data.len;
    const code_pages: u32 = @intCast(@min((rx_bytes + 4095) / 4096, 128));
    if (hyp_el2.isStage2Active()) {
        if (!hyp_el2.setAppPermissions(@intCast(slot), @max(code_pages, 1))) return null;
    }

    const img_crc = hotload.crc32(data);
    const prev_ver = if (apps[slot].used) apps[slot].version else 0;
    apps[slot] = .{
        .used = true,
        .slot_idx = slot,
        .base_addr = base_addr,
        .entry_addr = base_addr + hdr.entry_offset,
        .code_size = @intCast(data.len),
        .image_crc32 = img_crc,
        .version = prev_ver + 1,
        .name_len = nlen,
        .desc_len = dlen,
    };
    @memcpy(apps[slot].name[0..nlen], app_name);
    @memcpy(apps[slot].desc[0..dlen], hdr.desc[0..dlen]);

    if (@import("foundation.zig").onAppBuildInstalled(app_name, img_crc)) {
        log_mod.logFmt("[SIN-CITY] REDEEMED '{s}' with fixed build (CRC32=0x{X:0>8}) -> cleared for Matrix re-entry!", .{ app_name, img_crc });
    }
    log_mod.logFmt("RAPP installed: '{s}' v{d} ({d}B CRC32=0x{X:0>8}) @ 0x{X:0>8} [slot {d} / USR Domain {d}]", .{
        app_name, apps[slot].version, data.len, img_crc, base_addr, slot, slot + 1,
    });
    return slot;
}

/// Launch an installed `.rapp` app in REAL hardware-isolated ARMv7 USR mode (MMU Domain = slot + 1)!
pub fn launchSlot(slot: usize) u32 {
    return launchBound(slot, 0, null);
}

pub fn launchBound(slot: usize, arg: usize, bind: ?*const fn (u32) void) u32 {
    return launchWithBudget(slot, arg, bind, 0);
}

fn launchWithBudget(slot: usize, arg: usize, bind: ?*const fn (u32) void, budget_us: u64) u32 {
    return launchWithBudgetParent(slot, arg, bind, budget_us, 0);
}

pub fn launchWithBudgetParent(slot: usize, arg: usize, bind: ?*const fn (u32) void, budget_us: u64, parent_pid: u32) u32 {
    return launchEx(slot, arg, bind, budget_us, parent_pid, -1, parent_pid != 0);
}

pub fn launchTandemReplica(slot: usize, arg: usize, pinned_core: i8, budget_us: u64) u32 {
    return launchEx(slot, arg, null, budget_us, 0, pinned_core, true);
}

fn launchEx(slot: usize, arg: usize, bind: ?*const fn (u32) void, budget_us: u64, parent_pid: u32, pinned_core: i8, allow_concurrent: bool) u32 {
    const flags = app_lock.lockIrqSave();
    defer app_lock.unlockIrqRestore(flags);
    if (slot >= MAX_APPS or !apps[slot].used) return 0;
    const name = apps[slot].nameSlice();
    const img_crc = apps[slot].image_crc32;
    const foundation = @import("foundation.zig");
    if (!foundation.mayLaunchApp(name, img_crc)) {
        log_mod.logFmt("[SIN-CITY] LAUNCH BLOCKED: '{s}' (CRC32=0x{X:0>8}) is permanently banished until fixed!", .{ name, img_crc });
        return 0;
    }
    const eff_budget = foundation.probationBudgetUs(name, budget_us);
    const dom: u8 = @intCast(slot + 1);
    const pid = sched.spawnBoundPinned(name, apps[slot].entry_addr, apps[slot].base_addr, dom, arg, eff_budget, img_crc, parent_pid, pinned_core, allow_concurrent, bind);
    if (pid != 0 and parent_pid == 0) {
        log_mod.logFmt("Spawned RAPP '{s}' as PID {d} (ppid={d} cpu={d}) [ARMv7 USR/Domain {d} @ 0x{X:0>8}]", .{
            name, pid, parent_pid, pinned_core, dom, apps[slot].base_addr,
        });
    }
    return pid;
}

/// Resolve an installed RAM app slot by name (or load from REMOXFS v3 if not yet installed).
pub fn ensureInstalled(query: []const u8) ?usize {
    if (!hw.IS_ARMV7 or query.len == 0) return null;
    for (&apps, 0..) |*a, idx| {
        if (a.used and std.mem.eql(u8, a.nameSlice(), query)) return idx;
    }
    const disk = stageSlice(MAX_APP_SIZE);
    var path_buf: [64]u8 = undefined;
    const rel = std.mem.trim(u8, query, "/");
    var size_opt = @import("remoxfs.zig").readFile(rel, disk);
    if (size_opt == null) {
        const alt = std.fmt.bufPrint(&path_buf, "bin/{s}.rapp", .{rel}) catch return null;
        size_opt = @import("remoxfs.zig").readFile(alt, disk);
    }
    const sz = size_opt orelse return null;
    return installFromBytes(disk[0..sz]);
}

/// POSIX `posix_spawn` backend: resolves an installed RAM app by name or loads a `.rapp` from REMOXFS v3,
/// enforces Sin City banlist + probation budget, and launches in an isolated split-W^X Domain!
pub fn spawnForParent(query: []const u8, arg: usize, budget_us: u64, parent_pid: u32) u32 {
    const slot = ensureInstalled(query) orelse return 0;
    return launchWithBudgetParent(slot, arg, null, budget_us, parent_pid);
}

// Diagnostic applications use the same domain allocation and busy-slot
// checks as any other application. Never overwrite a fixed user slot.
fn diagnostic(comptime name: []const u8, budget_us: u64) u32 {
    if (!hw.IS_ARMV7) return 0;
    const disk = stageSlice(MAX_APP_SIZE);
    const size = @import("remoxfs.zig").readFile("bin/" ++ name ++ ".rapp", disk) orelse return 0;
    if (size < @sizeOf(RappHeader)) return 0;
    const hdr: *align(1) const RappHeader = @ptrCast(disk.ptr);
    if (!std.mem.eql(u8, hdr.name[0..cstrLen(&hdr.name)], name)) return 0;
    const slot = installFromBytes(disk[0..size]) orelse return 0;
    return launchWithBudget(slot, 0, null, budget_us);
}

pub fn launchRogueExploitTest() u32 {
    return diagnostic("rogue_exploit", 0);
}

pub fn launchWcetHogTest() u32 {
    return diagnostic("wcet_hog", 50_000);
}

/// Launch an installed `.rapp` app by name (or numeric slot string "0".."7").
pub fn launchByName(query: []const u8) u32 {
    if (query.len == 1 and query[0] >= '0' and query[0] <= '7') {
        return launchSlot(query[0] - '0');
    }
    for (&apps, 0..) |*a, idx| {
        if (a.used and std.mem.eql(u8, a.nameSlice(), query)) {
            return launchSlot(idx);
        }
    }
    return 0;
}

pub fn installedCount() usize {
    var n: usize = 0;
    for (&apps) |*a| {
        if (a.used) n += 1;
    }
    return n;
}

pub fn formatAppList(out: []u8) []const u8 {
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(out[pos..], "SLOT  VER   SIZE    ADDR        NAME              DESC\n", .{}) catch return out[0..0];
    pos += hdr.len;
    var any = false;
    for (&apps, 0..) |*a, idx| {
        if (!a.used) continue;
        any = true;
        const line = std.fmt.bufPrint(
            out[pos..],
            "  {d}   v{d: <3} {d: >6}B  0x{X:0>8}  {s: <16}  {s}\n",
            .{ idx, a.version, a.code_size, a.base_addr, a.nameSlice(), a.descSlice() },
        ) catch break;
        pos += line.len;
    }
    if (!any) {
        const msg = std.fmt.bufPrint(out[pos..], "(no .rapp apps installed yet — run: ./tools/remo.py install <app.rapp>)\n", .{}) catch return out[0..pos];
        pos += msg.len;
    }
    return out[0..pos];
}
