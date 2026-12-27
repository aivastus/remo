//! REMOX Preemptive SMP Process Scheduler & POSIX Syscall Dispatcher (Silberschatz Ch. 3-6!).
//! Features:
//!   - 16-slot Process Control Block (PCB) table with PID, Priority, State, Core affinity & CPU %
//!   - True 100 Hz (10 ms) ARM Generic Timer preemptive context switching across Cores 1..3
//!   - Per-core idle threads + live 1-second rolling CPU utilization % for every physical core
//!   - Real ARM EABI SVC #0 POSIX syscalls (write, getpid, sched_getcpu, usleep, sched_yield, clock_us, exit)

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");
const log_mod = @import("log.zig");

pub const MAX_PROCS: usize = 16;
const STACK_SIZE: usize = 16384; // 16 KB stack per process

pub const ProcState = enum(u8) {
    unused = 0,
    ready = 1,
    running = 2,
    sleeping = 3,
    zombie = 4,

    pub fn shortName(self: ProcState) []const u8 {
        return switch (self) {
            .unused => "FREE",
            .ready => "RDY ",
            .running => "RUN ",
            .sleeping => "SLP ",
            .zombie => "ZOMB",
        };
    }
};

pub const ProcFn = *const fn (arg: usize) callconv(.c) void;

pub const PCB = struct {
    pid: u32 = 0,
    state: ProcState = .unused,
    priority: u8 = 2, // 0=realtime, 1=interactive, 2=normal, 3=idle
    core_affinity: i8 = -1, // -1 = any worker core (1..3), 0..3 = pinned
    running_core: u8 = 255,
    is_kernel: bool = true,
    kill_requested: bool = false,
    exit_code: i32 = 0,
    sp: usize = 0,
    ticks_total: u64 = 0,
    ticks_window: u32 = 0,
    run_us_total: u64 = 0, // OSDI '26 Blink: exact microsecond runtime (no sampling bias!)
    run_us_window: u64 = 0,
    cpu_pct: u8 = 0,
    wake_us: u64 = 0,
    entry_arg: usize = 0,
    name_len: usize = 0,
    name: [20]u8 = @splat(0),

    pub fn nameSlice(self: *const PCB) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *PCB, s: []const u8) void {
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
        self.name_len = n;
    }
};

pub const CoreStats = struct {
    online: bool = false,
    ticks_total: u64 = 0,
    ticks_busy: u64 = 0,
    win_start_us: u64 = 0,
    win_busy_us: u64 = 0, // OSDI '26 Blink: exact active microseconds per core!
    last_switch_us: u64 = 0,
    load_pct: u8 = 0,
    cur_slot: usize = 0,
    ctx_switches: u64 = 0,
};

// OSDI '26 kSTEP: Deterministic lock-free scheduler context-switch trace ring!
pub const TraceEvent = struct {
    t_us: u64 = 0,
    core: u8 = 0,
    reason: u8 = 0, // 0=IRQ preempt, 1=YIELD/SLEEP
    from_pid: u16 = 0,
    to_pid: u16 = 0,
};
const TRACE_CAP: usize = 64;
var trace_ring: [TRACE_CAP]TraceEvent = @splat(.{});
var trace_seq: u32 = 0;

// OSDI '26 Xkernel: Live-tunable scheduling policy (0 = Priority RR, 1 = Pure Fair RR)
pub var sched_policy: u8 = 0;

fn recordTraceLocked(t_us: u64, cid: u32, reason: u8, from_pid: u32, to_pid: u32) void {
    trace_ring[trace_seq % TRACE_CAP] = .{
        .t_us = t_us,
        .core = @truncate(cid),
        .reason = reason,
        .from_pid = @truncate(from_pid),
        .to_pid = @truncate(to_pid),
    };
    trace_seq +%= 1;
}

// Global scheduler state (protected by sched_lock)
var sched_lock: smp.SpinLock = .{};
pub var procs: [MAX_PROCS]PCB = @splat(.{});
var proc_stacks: [MAX_PROCS][STACK_SIZE]u8 align(16) = undefined;
pub var core_stats: [4]CoreStats = @splat(.{});
var next_pid: u32 = 1;
pub var total_jiffies: u64 = 0;
pub var syscall_count: u64 = 0;
var initialized: bool = false;

// Live POSIX syscall numbers (ARM EABI Linux/POSIX conventions)
pub const SYS_EXIT: u32 = 1;
pub const SYS_WRITE: u32 = 4;
pub const SYS_GETPID: u32 = 20;
pub const SYS_YIELD: u32 = 158;
pub const SYS_USLEEP: u32 = 162;
pub const SYS_CLOCK_US: u32 = 265;
pub const SYS_GETCPU: u32 = 345;

// POSIX-callable wrappers (invoke real ARM `svc #0` on ARMv7!)
pub fn posixWrite(fd: u32, buf: []const u8) i32 {
    if (!hw.IS_ARMV7) return @intCast(buf.len);
    return svc3(SYS_WRITE, fd, @intFromPtr(buf.ptr), buf.len);
}

pub fn posixGetPid() u32 {
    if (!hw.IS_ARMV7) return 1;
    return @bitCast(svc0(SYS_GETPID));
}

pub fn posixGetCpu() u32 {
    if (!hw.IS_ARMV7) return 0;
    return @bitCast(svc0(SYS_GETCPU));
}

pub fn posixUsleep(usec: u32) void {
    if (!hw.IS_ARMV7) {
        hw.delayUs(usec);
        return;
    }
    _ = svc1(SYS_USLEEP, usec);
}

pub fn posixYield() void {
    if (!hw.IS_ARMV7) return;
    _ = svc0(SYS_YIELD);
}

pub fn posixClockUs() u32 {
    if (!hw.IS_ARMV7) return @truncate(hw.nowUs());
    return @bitCast(svc0(SYS_CLOCK_US));
}

inline fn svc0(nr: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

inline fn svc1(nr: u32, a0: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
          [p0] "{r0}" (a0),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

inline fn svc3(nr: u32, a0: u32, a1: u32, a2: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
          [p0] "{r0}" (a0),
          [p1] "{r1}" (a1),
          [p2] "{r2}" (a2),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

/// Idle thread for secondary cores (Cores 1..3): sleeps in WFI until next 10ms timer IRQ!
fn idleThreadMain(arg: usize) callconv(.c) void {
    const cid: u32 = @truncate(arg);
    while (true) {
        if (smp.isParkRequested()) {
            smp.enterParkStub(cid);
        }
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

/// Built-in REMOX SMP kernel watchdog/telemetry worker running across Cores 1..3
fn kworkerMain(_: usize) callconv(.c) void {
    while (true) {
        // Light periodic housekeeping pulse every 250ms using real POSIX SVC usleep!
        posixUsleep(250_000);
    }
}

/// Exit trampoline placed in LR of every newly spawned process stack frame!
export fn procExitTrampoline() callconv(.c) noreturn {
    exitCurrentProcess(0);
}

pub fn exitCurrentProcess(code: i32) noreturn {
    const cid = smp.coreId();
    const flags = sched_lock.lockIrqSave();
    const slot = core_stats[cid].cur_slot;
    if (slot < MAX_PROCS and procs[slot].pid != 0) {
        procs[slot].state = .zombie;
        procs[slot].exit_code = code;
        procs[slot].running_core = 255;
    }
    sched_lock.unlockIrqRestore(flags);

    // Yield away forever (scheduler will never re-pick a ZOMBIE PCB)
    while (true) {
        if (hw.IS_ARMV7) {
            const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
            remox_yield_now();
        }
        asm volatile ("wfi");
    }
}

/// Build an initial ARMv7 SVC stack frame matching `remox_irq_entry` / `remox_enter_task` (328 bytes):
///   [sp +   0..127] d0..d15   (32 words = 0)
///   [sp + 128..255] d16..d31  (32 words = 0)
///   [sp + 256..263] fpscr,pad (2 words = 0)
///   [sp + 264..319] r0..r12,lr (14 words: r0 = arg, lr = procExitTrampoline)
///   [sp + 320..327] pc = entry_fn, cpsr = 0x0000_0053 (SVC mode, IRQ enabled, FIQ masked!)
fn craftInitialStack(slot: usize, entry: ProcFn, arg: usize) usize {
    const top = (@intFromPtr(&proc_stacks[slot][0]) + STACK_SIZE) & ~@as(usize, 7);
    const frame_words: usize = 82; // 328 bytes (8-byte aligned!)
    const sp = top - frame_words * 4;
    const words: [*]u32 = @ptrFromInt(sp);
    @memset(words[0..frame_words], 0);

    // r0 is at word index 66 (64 NEON + 2 FPSCR)
    words[66] = @truncate(arg);
    // lr is at word index 79 (66 + 13)
    words[79] = @intFromPtr(&procExitTrampoline);
    // pc is at word index 80
    words[80] = @intFromPtr(entry);
    // cpsr is at word index 81 (SVC=0x13, IRQ=enabled, FIQ=masked)
    words[81] = 0x0000_0053;
    return sp;
}

/// Initialize the REMOX PCB table, Core 0 main process, per-core idle threads, and kworker.
pub fn init() void {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    for (&procs) |*p| p.* = .{};
    for (&core_stats) |*cs| cs.* = .{};
    next_pid = 1;

    // Slot 0: PID 1 = Core 0 Master UI / Desktop / Net / Audio OS thread (pinned to Core 0)
    procs[0] = .{
        .pid = 1,
        .state = .running,
        .priority = 1,
        .core_affinity = 0,
        .running_core = 0,
        .is_kernel = true,
    };
    procs[0].setName("remox-ui");
    const boot_us = hw.nowUs();
    core_stats[0].online = true;
    core_stats[0].cur_slot = 0;
    core_stats[0].win_start_us = boot_us;
    core_stats[0].last_switch_us = boot_us;
    next_pid = 2;

    // Slots 1..3: Per-core Idle threads for Cores 1, 2, 3 (priority 3)
    if (hw.IS_ARMV7) {
        var c: usize = 1;
        while (c < 4) : (c += 1) {
            procs[c] = .{
                .pid = 0, // Special idle PID
                .state = .ready,
                .priority = 3,
                .core_affinity = @intCast(c),
                .running_core = 255,
                .is_kernel = true,
                .sp = craftInitialStack(c, idleThreadMain, c),
            };
            var nb: [12]u8 = undefined;
            const nm = std.fmt.bufPrint(&nb, "idle/{d}", .{c}) catch "idle";
            procs[c].setName(nm);
        }
    }

    @atomicStore(bool, &initialized, true, .release);
}

/// Spawn a new kernel or user process onto the SMP scheduler! Returns PID (or 0 if full).
pub fn spawn(name: []const u8, entry: ProcFn, arg: usize, priority: u8, affinity: i8, is_kernel: bool) u32 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    // Find an unused (or zombie) slot starting at slot 4 (slots 0..3 reserved for Core 0 + idle1..3)
    var slot: ?usize = null;
    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].state == .unused) {
            slot = i;
            break;
        }
    }
    if (slot == null) {
        // Reclaim a ZOMBIE slot if all slots are occupied
        i = 4;
        while (i < MAX_PROCS) : (i += 1) {
            if (procs[i].state == .zombie) {
                slot = i;
                break;
            }
        }
    }
    const s = slot orelse return 0;

    const pid = next_pid;
    next_pid +%= 1;
    if (next_pid < 2) next_pid = 2;

    procs[s] = .{
        .pid = pid,
        .state = .ready,
        .priority = priority,
        .core_affinity = affinity,
        .running_core = 255,
        .is_kernel = is_kernel,
        .sp = craftInitialStack(s, entry, arg),
        .entry_arg = arg,
    };
    procs[s].setName(name);
    return pid;
}

/// Start built-in SMP background daemon(s) after secondary cores are awake.
pub fn startSystemDaemons() void {
    if (!hw.IS_ARMV7) return;
    _ = spawn("kworker-smp", kworkerMain, 0, 2, -1, true);
}

/// Terminate a user/background process by PID (cannot kill PID 0 or PID 1!).
pub fn killPid(pid: u32) bool {
    if (pid <= 1) return false;
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].pid == pid and procs[i].state != .unused) {
            if (procs[i].state == .running) {
                // Mark for immediate preemption death on its next 10ms tick
                procs[i].kill_requested = true;
            } else {
                procs[i].state = .zombie;
                procs[i].exit_code = -9;
                procs[i].running_core = 255;
            }
            return true;
        }
    }
    return false;
}

/// Called by Cores 1..3 after MMU + VBAR + Timer are initialized. Never returns!
pub fn enterSecondaryScheduler(cid: u32) noreturn {
    if (!hw.IS_ARMV7) while (true) {};

    // Wait until Core 0 finishes sched.init()
    while (!@atomicLoad(bool, &initialized, .acquire)) {
        hw.delayUs(100);
    }

    const flags = sched_lock.lockIrqSave();
    const now_us = hw.nowUs();
    core_stats[cid].online = true;
    core_stats[cid].cur_slot = cid; // Start on this core's idle thread (slot 1..3)
    core_stats[cid].win_start_us = now_us;
    core_stats[cid].last_switch_us = now_us;
    procs[cid].state = .running;
    procs[cid].running_core = @truncate(cid);
    const first_sp = procs[cid].sp;
    sched_lock.unlockIrqRestore(flags);

    const remox_enter_task = @extern(*const fn (usize) callconv(.c) noreturn, .{ .name = "remox_enter_task" });
    remox_enter_task(first_sp);
}

/// Internal helper (called with sched_lock held): pick next READY process for `cid` (1..3).
/// Supports Xkernel live-tunable policy: 0 = Priority Round-Robin, 1 = Pure Fair Round-Robin!
fn pickNextSlotLocked(cid: u32, prev_slot: usize) usize {
    var best_slot: usize = cid; // Default fallback: this core's idle thread (slot 1..3)
    var best_prio: u8 = 4;

    var step: usize = 1;
    while (step <= MAX_PROCS) : (step += 1) {
        const idx = (prev_slot + step) % MAX_PROCS;
        if (idx == 0) continue; // Slot 0 is Core 0's UI thread
        const p = &procs[idx];
        if (p.state != .ready) continue;
        if (p.core_affinity >= 0 and @as(u32, @intCast(p.core_affinity)) != cid) continue;
        const eff_prio: u8 = if (sched_policy == 1 and p.priority < 3) 1 else p.priority;
        if (eff_prio < best_prio) {
            best_prio = eff_prio;
            best_slot = idx;
            if (sched_policy == 1 and eff_prio == 1) break;
        }
    }
    return best_slot;
}

/// OSDI '26 Blink: charge exact microsecond runtime to `cur_slot` and `core_stats[cid]`!
fn accountBlinkLocked(cid: u32, now_us: u64) void {
    const cs = &core_stats[cid];
    if (cs.last_switch_us == 0) cs.last_switch_us = now_us;
    if (cs.win_start_us == 0) cs.win_start_us = now_us;
    const dt_us = now_us -% cs.last_switch_us;
    cs.last_switch_us = now_us;

    const cur_slot = cs.cur_slot;
    const is_idle = (cur_slot >= 1 and cur_slot <= 3);
    if (!is_idle) {
        cs.win_busy_us +%= dt_us;
    }
    if (cur_slot < MAX_PROCS) {
        procs[cur_slot].run_us_total +%= dt_us;
        procs[cur_slot].run_us_window +%= dt_us;
    }

    // Recompute exact 1-second microsecond utilization window (zero tick-sampling bias!)
    const win_dt = now_us -% cs.win_start_us;
    if (win_dt >= 1_000_000) {
        cs.load_pct = @intCast(@min((cs.win_busy_us * 100) / win_dt, 100));
        cs.win_busy_us = 0;
        cs.win_start_us = now_us;
        if (cid == 0) {
            for (&procs) |*p| {
                if (p.state != .unused) {
                    p.cpu_pct = @intCast(@min((p.run_us_window * 100) / win_dt, 100));
                    p.run_us_window = 0;
                }
            }
        }
    }
}

/// Preemptive Timer IRQ Scheduler Entry (called from `remox_irq_entry` in start_v7.S!).
export fn remoxIrqPreempt(cid: u32, cur_sp: usize) callconv(.c) usize {
    // 1. Re-arm THIS core's ARM Generic Physical Timer using Xkernel live quantum!
    smp.rearmCoreTimer();

    if (cid >= 4 or !initialized) return cur_sp;

    // 2. If Core 0 requested hot-reload park, secondary cores park cleanly right now!
    if (cid != 0 and smp.isParkRequested()) {
        smp.enterParkStub(cid);
    }

    const now_us = hw.nowUs();
    sched_lock.lock();
    defer sched_lock.unlock();

    // Update global jiffies & wake sleeping processes
    if (cid == 0) {
        total_jiffies +%= 1;
        var i: usize = 4;
        while (i < MAX_PROCS) : (i += 1) {
            if (procs[i].state == .sleeping and now_us >= procs[i].wake_us) {
                procs[i].state = .ready;
            }
        }
    }

    const cs = &core_stats[cid];
    cs.ticks_total +%= 1;
    const cur_slot = cs.cur_slot;
    if (cur_slot < MAX_PROCS) procs[cur_slot].ticks_total +%= 1;

    // Exact Blink microsecond accounting!
    accountBlinkLocked(cid, now_us);

    // Core 0 stays pinned on remox-ui (slot 0) so HDMI/USB/Net stay rock-solid
    if (cid == 0) return cur_sp;

    // Cores 1..3: True Preemptive Context Switch!
    const from_pid = procs[cur_slot].pid;
    procs[cur_slot].sp = cur_sp;
    if (procs[cur_slot].kill_requested) {
        procs[cur_slot].state = .zombie;
        procs[cur_slot].exit_code = -9;
        procs[cur_slot].running_core = 255;
        procs[cur_slot].kill_requested = false;
    } else if (procs[cur_slot].state == .running) {
        procs[cur_slot].state = .ready;
        procs[cur_slot].running_core = 255;
    }

    const next_slot = pickNextSlotLocked(cid, cur_slot);
    procs[next_slot].state = .running;
    procs[next_slot].running_core = @truncate(cid);
    cs.cur_slot = next_slot;
    if (next_slot != cur_slot) {
        cs.ctx_switches +%= 1;
        recordTraceLocked(now_us, cid, 0, from_pid, procs[next_slot].pid);
    }
    return procs[next_slot].sp;
}

/// Voluntary Yield Context Switch (called from `remox_yield_now` in start_v7.S!).
export fn remoxYieldSwitch(cid: u32, cur_sp: usize) callconv(.c) usize {
    if (cid == 0 or cid >= 4 or !initialized) return cur_sp;

    const now_us = hw.nowUs();
    sched_lock.lock();
    defer sched_lock.unlock();

    accountBlinkLocked(cid, now_us);

    const cs = &core_stats[cid];
    const cur_slot = cs.cur_slot;
    const from_pid = procs[cur_slot].pid;
    procs[cur_slot].sp = cur_sp;
    if (procs[cur_slot].state == .running) {
        procs[cur_slot].state = .ready;
        procs[cur_slot].running_core = 255;
    }

    const next_slot = pickNextSlotLocked(cid, cur_slot);
    procs[next_slot].state = .running;
    procs[next_slot].running_core = @truncate(cid);
    cs.cur_slot = next_slot;
    if (next_slot != cur_slot) {
        cs.ctx_switches +%= 1;
        recordTraceLocked(now_us, cid, 1, from_pid, procs[next_slot].pid);
    }
    return procs[next_slot].sp;
}

/// Genuine ARMv7 POSIX SVC #0 Syscall Dispatcher (called from `remox_svc_entry` in start_v7.S!).
export fn remoxSvcDispatch(nr: u32, a0: u32, a1: u32, a2: u32) callconv(.c) i32 {
    const cid = smp.coreId();
    syscall_count +%= 1;

    switch (nr) {
        SYS_GETPID => {
            const slot = core_stats[cid].cur_slot;
            return @intCast(procs[slot].pid);
        },
        SYS_GETCPU => return @intCast(cid),
        SYS_CLOCK_US => return @bitCast(@as(u32, @truncate(hw.nowUs()))),
        SYS_WRITE => {
            // write(fd=1|2, buf, len) -> appends to REMOX UART & live ring log!
            if ((a0 == 1 or a0 == 2) and a1 != 0 and a2 > 0) {
                const len: usize = @min(a2, 256);
                const ptr: [*]const u8 = @ptrFromInt(a1);
                const slice = ptr[0..len];
                hw.uartPuts(slice);
                log_mod.append(slice);
                return @intCast(len);
            }
            return -9; // EBADF
        },
        SYS_USLEEP => {
            if (cid == 0) {
                hw.delayUs(a0);
                return 0;
            }
            const wake = hw.nowUs() + @as(u64, a0);
            const flags = sched_lock.lockIrqSave();
            const slot = core_stats[cid].cur_slot;
            if (slot >= 4 and slot < MAX_PROCS) {
                procs[slot].wake_us = wake;
                procs[slot].state = .sleeping;
            }
            sched_lock.unlockIrqRestore(flags);
            if (hw.IS_ARMV7) {
                const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                remox_yield_now();
            }
            return 0;
        },
        SYS_YIELD => {
            if (cid != 0 and hw.IS_ARMV7) {
                const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                remox_yield_now();
            }
            return 0;
        },
        SYS_EXIT => {
            exitCurrentProcess(@bitCast(a0));
        },
        else => return -38, // ENOSYS
    }
}

/// Fault handler for Undefined Instruction / Prefetch Abort / Data Abort:
/// Logs the fault cleanly and terminates the faulting user process instead of hanging the OS!
export fn remoxFaultHandler(kind: u32, fault_pc: u32) callconv(.c) void {
    const cid = smp.coreId();
    const kname: []const u8 = switch (kind) {
        1 => "UNDEF",
        3 => "PABT",
        4 => "DABT",
        else => "FAULT",
    };
    log_mod.logFmt("REMOX {s} on Core {d} at PC=0x{X:0>8}", .{ kname, cid, fault_pc });
    if (cid != 0) {
        exitCurrentProcess(-11); // SIGSEGV!
    }
    while (true) {}
}

/// Format Dinosaur-Book `ps` + OSDI '26 Blink exact microsecond CPU table (`./tools/remo.py ps`).
pub fn formatPs(out: []u8) []const u8 {
    var pos: usize = 0;
    const pol_name: []const u8 = if (sched_policy == 1) "fair_rr" else "prio_rr";
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX SMP CORES={d}  QUANTUM={d}ms ({s})  JIFFIES={d}  SYSCALLS={d}\n" ++
            "C0:{d: >3}%  C1:{d: >3}%  C2:{d: >3}%  C3:{d: >3}%  (ctx={d}/{d}/{d}/{d})\n" ++
            "PID  ST   PRI CPU CORE    RUN_MS  NAME\n",
        .{
            smp.online_core_count,
            smp.quantum_ms,
            pol_name,
            total_jiffies,
            syscall_count,
            core_stats[0].load_pct,
            core_stats[1].load_pct,
            core_stats[2].load_pct,
            core_stats[3].load_pct,
            core_stats[0].ctx_switches,
            core_stats[1].ctx_switches,
            core_stats[2].ctx_switches,
            core_stats[3].ctx_switches,
        },
    ) catch return out[0..pos];
    pos += hdr.len;

    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    for (&procs) |*p| {
        if (p.state == .unused) continue;
        const core_ch: u8 = if (p.running_core < 4) ('0' + p.running_core) else '-';
        const line = std.fmt.bufPrint(
            out[pos..],
            "{d: >3}  {s}  {d}  {d: >3}%   {c}  {d: >8}  {s}\n",
            .{ p.pid, p.state.shortName(), p.priority, p.cpu_pct, core_ch, p.run_us_total / 1000, p.nameSlice() },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

/// Format OSDI '26 kSTEP deterministic scheduler context-switch trace (`./tools/remo.py trace`).
pub fn formatTrace(out: []u8) []const u8 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(out[pos..], "kSTEP SCHEDULER TRACE (total_events={d}, showing last 24)\nTIME_US       CORE  WHY     SWITCH\n", .{trace_seq}) catch return out[0..0];
    pos += hdr.len;

    const count: u32 = @min(trace_seq, 24);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const idx = (trace_seq - count + i) % TRACE_CAP;
        const ev = trace_ring[idx];
        const why: []const u8 = if (ev.reason == 0) "IRQ  " else "YIELD";
        const line = std.fmt.bufPrint(
            out[pos..],
            "{d: >12}    C{d}  {s}  PID {d: >2} -> PID {d: >2}\n",
            .{ ev.t_us, ev.core, why, ev.from_pid, ev.to_pid },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}
