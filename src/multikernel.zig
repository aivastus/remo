//! REMOX 4-Core Barrelfish-Style Multikernel Coordinator & Core 3 Immortal Debugger!
//! Instead of a single fragile SMP blob where a Core 0 panic kills the whole machine:
//!   - Core 0 (OS-0): UI / Graphics / Audio / Primary Network
//!   - Core 1 (OS-1): Isolated ARMv7 USR-mode Sandbox Compute OS
//!   - Core 2 (OS-2): Storage Vault & Compute Worker OS
//!   - Core 3 (OS-3): IMMORTAL ISOLATED DEBUGGER & WATCHDOG OS
//!       Monitors Core 0's live heartbeat; if Core 0 panics or hangs > 3.5s,
//!       Core 3 seizes the framebuffer + LAN9514 Ethernet NIC, renders a Swiss-Red
//!       post-mortem crash debugger on TV, and stays reachable via SSH & REMO-NET!

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");
const console_mod = @import("console.zig");
const log_mod = @import("log.zig");

pub const CoreRole = enum(u8) {
    ui_graphics = 0, // Core 0
    usr_compute = 1, // Core 1
    storage_vault = 2, // Core 2
    immortal_dbg = 3, // Core 3
};

pub fn roleName(core: usize) []const u8 {
    return switch (core) {
        0 => "OS-0: UI/GFX/NET",
        1 => "OS-1: USR-COMPUTE",
        2 => "OS-2: VAULT/WORK",
        3 => "OS-3: IMMORTAL-DBG",
        else => "UNKNOWN",
    };
}

pub const CrashSnapshot = struct {
    active: u32 = 0, // 1 = Core 0 panicked or hung!
    crashed_core: u32 = 0,
    timestamp_us: u64 = 0,
    pc: u32 = 0,
    lr: u32 = 0,
    sp: u32 = 0,
    cpsr: u32 = 0,
    dfsr: u32 = 0,
    dfar: u32 = 0,
    reason_len: usize = 0,
    reason: [128]u8 = @splat(0),
};

// Hardware-coherent SMP cross-core heartbeat & crash mailbox (cached Shareable RAM across Cores 0..3!)
pub var core_hb_ms: [4]u32 align(32) = .{ 0, 0, 0, 0 };
pub var core_ticks: [4]u32 align(32) = .{ 0, 0, 0, 0 };
pub var core0_watchdog_armed: u32 align(32) = 0;
pub var rescue_active: u32 align(32) = 0;
pub var crash: CrashSnapshot align(32) = .{};

// Shared active framebuffer geometry so Core 3 can draw post-mortem screen even if Core 0 died!
pub var rescue_fb_addr: usize align(32) = 0;
pub var rescue_fb_w: u32 align(32) = 960;
pub var rescue_fb_h: u32 align(32) = 540;
pub var rescue_fb_pitch: u32 align(32) = 960 * 4;

// Callback pointer registered by main.zig so Core 3 can seize Ethernet + SSH in rescue mode!
pub const RescueLoopFn = *const fn () callconv(.c) noreturn;
pub var rescue_net_loop: ?RescueLoopFn = null;

inline fn nowMs32() u32 {
    return @truncate(hw.nowUs() / 1000);
}

pub fn init() void {
    const now = nowMs32();
    for (0..4) |i| {
        @atomicStore(u32, &core_hb_ms[i], now, .release);
        @atomicStore(u32, &core_ticks[i], 0, .release);
    }
    @atomicStore(u32, &core0_watchdog_armed, 0, .release);
    @atomicStore(u32, &rescue_active, 0, .release);
    crash = .{};
}

pub fn armCore0Watchdog() void {
    @atomicStore(u32, &core_hb_ms[0], nowMs32(), .release);
    @atomicStore(u32, &core0_watchdog_armed, 1, .release);
}

pub fn disarmCore0Watchdog() void {
    @atomicStore(u32, &core0_watchdog_armed, 0, .release);
}

pub inline fn beat(core_id: usize) void {
    if (core_id < 4) {
        @atomicStore(u32, &core_hb_ms[core_id], nowMs32(), .release);
        const prev = @atomicLoad(u32, &core_ticks[core_id], .monotonic);
        @atomicStore(u32, &core_ticks[core_id], prev +% 1, .monotonic);
    }
}

pub fn publishFb(arm_addr: usize, w: u32, h: u32, pitch: u32) void {
    @atomicStore(usize, &rescue_fb_addr, arm_addr, .release);
    @atomicStore(u32, &rescue_fb_w, w, .release);
    @atomicStore(u32, &rescue_fb_h, h, .release);
    @atomicStore(u32, &rescue_fb_pitch, pitch, .release);
}

/// Called by Core 0 on kernel panic or fatal fault — captures register snapshot and hands control to Core 3!
pub fn reportCore0Crash(reason: []const u8, pc: u32, lr: u32, sp: u32, cpsr: u32, dfsr: u32, dfar: u32) void {
    crash.crashed_core = 0;
    crash.timestamp_us = hw.nowUs();
    crash.pc = pc;
    crash.lr = lr;
    crash.sp = sp;
    crash.cpsr = cpsr;
    crash.dfsr = dfsr;
    crash.dfar = dfar;
    const n = @min(reason.len, crash.reason.len);
    @memcpy(crash.reason[0..n], reason[0..n]);
    crash.reason_len = n;
    hw.dsb();
    @atomicStore(u32, &crash.active, 1, .release);
    hw.dsb();
}

/// Render a sharp Swiss Modernist Red-Band Post-Mortem Debugger screen directly from Core 3!
pub fn drawCore3RescueScreen() void {
    const fb_addr = @atomicLoad(usize, &rescue_fb_addr, .acquire);
    const fw = @atomicLoad(u32, &rescue_fb_w, .acquire);
    const fh = @atomicLoad(u32, &rescue_fb_h, .acquire);
    const pitch = @atomicLoad(u32, &rescue_fb_pitch, .acquire);
    if (fb_addr == 0 or fw < 320 or fh < 200) return;

    const buf: [*]u32 = @ptrFromInt(fb_addr);
    const p32: usize = @as(usize, pitch) / 4;

    // Warm Swiss archival paper background + bold Swiss International Red top band!
    const PAPER: u32 = 0xFFF4_F0E8;
    const RED: u32 = 0xFFD6_2828;
    const INK: u32 = 0xFF14_1413;
    const MUTED: u32 = 0xFF5A_564E;

    var y: usize = 0;
    while (y < fh) : (y += 1) {
        const row = buf + y * p32;
        const fill: u32 = if (y < 64) RED else PAPER;
        @memset(row[0..fw], fill);
    }
    // 3px black Swiss divider line
    var dy: usize = 64;
    while (dy < 67 and dy < fh) : (dy += 1) @memset((buf + dy * p32)[0..fw], INK);

    console_mod.drawStringSans(buf, p32, fw, fh, 32, 18, "CORE 3 IMMORTAL DEBUGGER // CORE 0 HALTED", 0xFFFF_FFFF, 2);

    var b: [140]u8 = undefined;
    var ly: i32 = 86;
    const rsn = crash.reason[0..crash.reason_len];
    const l0 = std.fmt.bufPrint(&b, "REASON : {s}", .{if (rsn.len > 0) rsn else "CORE 0 HEARTBEAT TIMEOUT (>3.5s)"}) catch b[0..0];
    console_mod.drawStringSans(buf, p32, fw, fh, 32, ly, l0, RED, 1);
    ly += 24;

    const l1 = std.fmt.bufPrint(&b, "CPU    : CORE 0 FROZEN   |   CORE 3 RESCUE OS ACTIVE (NETWORK SEIZED)", .{}) catch b[0..0];
    console_mod.drawStringSans(buf, p32, fw, fh, 32, ly, l1, INK, 1);
    ly += 22;

    const l2 = std.fmt.bufPrint(&b, "REGS   : PC=0x{X:0>8}  LR=0x{X:0>8}  SP=0x{X:0>8}  CPSR=0x{X:0>8}", .{
        crash.pc, crash.lr, crash.sp, crash.cpsr,
    }) catch b[0..0];
    console_mod.drawStringSans(buf, p32, fw, fh, 32, ly, l2, INK, 1);
    ly += 20;

    const l3 = std.fmt.bufPrint(&b, "MMU    : DFSR=0x{X:0>8}  DFAR=0x{X:0>8}  UPTIME={d}s", .{
        crash.dfsr, crash.dfar, crash.timestamp_us / 1_000_000,
    }) catch b[0..0];
    console_mod.drawStringSans(buf, p32, fw, fh, 32, ly, l3, MUTED, 1);
    ly += 30;

    console_mod.drawStringSans(buf, p32, fw, fh, 32, ly, "REMOTE RECOVERY ONLINE ON CORE 3:", INK, 1);
    ly += 22;
    console_mod.drawStringSans(buf, p32, fw, fh, 44, ly, "1. ssh remox@remox.local \"crashdump\"   (inspect post-mortem & log)", MUTED, 1);
    ly += 20;
    console_mod.drawStringSans(buf, p32, fw, fh, 44, ly, "2. ./tools/remo.py sd-put ...          (remotely patch SD card)", MUTED, 1);
    ly += 20;
    console_mod.drawStringSans(buf, p32, fw, fh, 44, ly, "3. ssh remox@remox.local \"reboot\"      (clean remote hardware reboot)", MUTED, 1);
    hw.dsb();
}

/// Dedicated OS-3 (Physical Core 3) Immortal Debugger & Watchdog main loop!
/// Never runs untrusted user .rapp apps; monitors Core 0 every 25ms and seizes control on crash/hang!
pub fn core3ImmortalDebuggerMain(_: usize) callconv(.c) void {
    log_mod.logFmt("MULTIKERNEL: OS-3 Immortal Debugger ONLINE on Core 3 (monitoring Core 0!)", .{});
    while (true) {
        beat(3);

        // Check if Core 0 explicitly reported a panic/fault OR stopped beating for > 4.5 seconds!
        const panicked = @atomicLoad(u32, &crash.active, .acquire) != 0;
        var hung = false;
        if (@atomicLoad(u32, &core0_watchdog_armed, .acquire) != 0) {
            const now = nowMs32();
            const last0 = @atomicLoad(u32, &core_hb_ms[0], .acquire);
            if ((now -% last0) > 4500) {
                hung = true;
                reportCore0Crash("Core 0 Watchdog Hang (>4.5s without heartbeat!)", 0, 0, 0, 0, 0, 0);
            }
        }

        if (panicked or hung) {
            @atomicStore(u32, &rescue_active, 1, .release);
            hw.uartPuts("\n!!! [OS-3 IMMORTAL DEBUGGER] CORE 0 LOST -> SEIZING DISPLAY & ETHERNET !!!\n");
            log_mod.logFmt("[OS-3 DEBUGGER] Core 0 crashed/hung! Core 3 seized display & network!", .{});
            drawCore3RescueScreen();
            if (rescue_net_loop) |loop_fn| {
                loop_fn();
            }
            while (true) {
                beat(3);
                hw.delayMs(100);
            }
        }

        hw.delayMs(25);
    }
}

pub fn formatStatus(out: []u8) []const u8 {
    const now = nowMs32();
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(out[pos..], "REMOX 4-CORE BARRELFISH MULTIKERNEL (Rescue={s}):\n", .{
        if (@atomicLoad(u32, &rescue_active, .acquire) != 0) "CORE-3 ACTIVE!" else "standby",
    }) catch return out[0..0];
    pos += hdr.len;

    for (0..4) |c| {
        const hb = @atomicLoad(u32, &core_hb_ms[c], .acquire);
        const age_ms: u32 = now -% hb;
        const ticks = @atomicLoad(u32, &core_ticks[c], .acquire);
        const online = smp.isCoreOnline(c);
        const line = std.fmt.bufPrint(out[pos..], "  Core {d}  {s:<20}  {s}  hb={d}ms ago  beats={d}\n", .{
            c, roleName(c), if (online) "ONLINE " else "OFFLINE", age_ms, ticks,
        }) catch break;
        pos += line.len;
    }

    if (@atomicLoad(u32, &crash.active, .acquire) != 0) {
        const rsn = crash.reason[0..crash.reason_len];
        const cl = std.fmt.bufPrint(
            out[pos..],
            "\nCORE 0 CRASH POST-MORTEM:\n  Reason: {s}\n  PC=0x{X:0>8} LR=0x{X:0>8} SP=0x{X:0>8} CPSR=0x{X:0>8}\n  DFSR=0x{X:0>8} DFAR=0x{X:0>8}\n",
            .{ rsn, crash.pc, crash.lr, crash.sp, crash.cpsr, crash.dfsr, crash.dfar },
        ) catch return out[0..pos];
        pos += cl.len;
    }
    return out[0..pos];
}
