//! REMOX RTOS Gauntlet Multi-Role PL0 Worker (`gauntlet_worker.rapp`)
//! Runs inside a hardware-isolated ARMv7 USR MMU Domain + PL2 Stage-2 split-W^X sandbox:
//!   Mode 1 (0x1000_0000 | idx)  : Eclipse Thread-Metric Cooperative Yield Ring (PRIO 1, Core 1)
//!   Mode 2 (0x2000_0000 | role) : Mars Pathfinder `pi_stress` (Low=2, Med=1, High=0 on Core 2)
//!   Mode 3 (0x3000_0000 | idx)  : `hackbench` multi-core QNX Pulse IPC Storm (Cores 1 & 2)
//!   Mode 4 (0x4000_0000)        : Coherent Cross-Core PL0<->PL0 SHM Ping-Pong (Core 2)
//!   Mode 5 (0x5000_0000)        : RT-Bench L2/DRAM Cache-Line Bus Thrasher (Core 2)
//!   Mode 6 (0x6000_0000)        : Thread-Metric TM-2 Preemptive Scheduler High-Prio Partner (Core 1)
const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("gauntlet_worker"),
    .desc = posix.padDesc("RTOS bench work"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

const SHM_STOP: usize = 1;
const SHM_PARENT_PID: usize = 2;
const SHM_READY_MASK: usize = 3;
const SHM_WORK_BASE: usize = 4;
const SHM_PI_PHASE: usize = 8;
const SHM_PI_ROUNDS: usize = 9;
const SHM_PI_SUM_US: usize = 10;
const SHM_PI_MAX_US: usize = 11;
const SHM_PI_TARGET: usize = 12;
const SHM_PI_HIGH_PID: usize = 13;
const SHM_IPC_SEQ: usize = 16;
const SHM_IPC_ACK: usize = 17;
const SHM_PREEMPT_PID: usize = 18;
const SHM_PREEMPT_CNT: usize = 19;
const SHM_THRASH_START: usize = 256;
const SHM_THRASH_WORDS: usize = 128 * 1024; // 512 KiB cache/DRAM thrash region

inline fn dmb() void {
    asm volatile ("dmb ish" ::: .{ .memory = true });
}

fn burnUs(us: u32) void {
    const t0 = posix.clock_us();
    while ((posix.clock_us() -% t0) < us) {
        asm volatile ("" ::: .{ .memory = true });
    }
}

export fn _rapp_entry(arg: usize) linksection(".text.entry") callconv(.c) void {
    const fd = posix.shm_open("/gauntlet_shm", posix.O_RDWR);
    if (fd < 3) posix.exit(10);
    const raw = posix.mmap_shm(fd, 1024 * 1024, posix.PROT_READ | posix.PROT_WRITE);
    if (raw < 0) posix.exit(11);
    const shm: [*]volatile u32 = @ptrFromInt(@as(u32, @bitCast(raw)));

    const mode = arg & 0xF000_0000;
    const sub = arg & 0x0FFF_FFFF;

    switch (mode) {
        0x1000_0000 => {
            // Mode 1: Thread-Metric Cooperative Yield Ring on Core 2 (PRIO 1)
            _ = posix.set_prio(1, 3);
            const idx: usize = sub & 3;
            shm[SHM_READY_MASK] = shm[SHM_READY_MASK] | (@as(u32, 1) << @intCast(idx));
            dmb();
            var iters: u32 = 0;
            while (shm[SHM_STOP] == 0) {
                iters +%= 1;
                posix.sched_yield();
            }
            shm[SHM_WORK_BASE + idx] = iters;
            dmb();
        },
        0x2000_0000 => {
            // Mode 2: Mars Pathfinder `pi_stress` — ALL 3 processes pinned to Core 2!
            // Guaranteed contention on every round: Low locks M3 -> pulses High (PRIO 0) -> High
            // preempts Low immediately -> High blocks on M3 -> PI boosts Low(2)->(0) over Med(1)!
            const role: u32 = sub & 3;
            _ = posix.set_prio(role, 3); // Core 2 with exact priority 2 (Low), 1 (Med), 0 (High)!
            const rounds = shm[SHM_PI_TARGET];

            if (role == 0) {
                // HIGH priority (PRIO 0): waits for pulse from Low while Low holds M3, then locks M3!
                const pfd = posix.open("/dev/pulse", posix.O_RDONLY);
                shm[SHM_PI_HIGH_PID] = posix.getpid();
                shm[SHM_READY_MASK] = shm[SHM_READY_MASK] | 1;
                dmb();
                var pfds = [_]posix.PollFd{.{ .fd = pfd, .events = posix.POLLIN }};
                var r: u32 = 0;
                var sum_us: u32 = 0;
                var max_us: u32 = 0;
                while (r < rounds and shm[SHM_STOP] == 0) : (r += 1) {
                    if (posix.poll(&pfds, 200) <= 0) break;
                    var p: posix.Pulse = .{};
                    _ = posix.read(pfd, std.mem.asBytes(&p));
                    const t0 = posix.clock_us();
                    // Low STILL holds M3 right now -> blocks & triggers Priority Inheritance boost!
                    if (posix.pi_mutex(posix.PI_LOCK, 3) == 0) {
                        const dt = posix.clock_us() -% t0;
                        shm[SHM_PI_PHASE] = 2;
                        _ = posix.pi_mutex(posix.PI_UNLOCK, 3);
                        sum_us +%= dt;
                        if (dt > max_us) max_us = dt;
                        shm[SHM_PI_SUM_US] = sum_us;
                        shm[SHM_PI_MAX_US] = max_us;
                        shm[SHM_PI_ROUNDS] = r + 1;
                        dmb();
                    }
                }
                if (pfd >= 3) _ = posix.close(pfd);
            } else if (role == 1) {
                // MEDIUM priority (PRIO 1): CPU hog trying to preempt & starve Low(2) on Core 2!
                shm[SHM_READY_MASK] = shm[SHM_READY_MASK] | 2;
                dmb();
                while (shm[SHM_STOP] == 0) {
                    if (shm[SHM_PI_PHASE] == 1) {
                        burnUs(200);
                        posix.sched_yield();
                    } else {
                        posix.usleep(200);
                    }
                }
            } else if (role == 2) {
                // LOW priority (PRIO 2): acquires M3, pulses High (immediate preemption!), then unlocks!
                shm[SHM_READY_MASK] = shm[SHM_READY_MASK] | 4;
                dmb();
                var wait_r: u32 = 0;
                while (shm[SHM_PI_HIGH_PID] == 0 and shm[SHM_STOP] == 0 and wait_r < 200) : (wait_r += 1) {
                    posix.usleep(200);
                }
                const hpid = shm[SHM_PI_HIGH_PID];
                var r: u32 = 0;
                while (r < rounds and shm[SHM_STOP] == 0 and hpid > 0) : (r += 1) {
                    if (posix.pi_mutex(posix.PI_LOCK, 3) != 0) break;
                    shm[SHM_PI_PHASE] = 1;
                    dmb();
                    // Wake High(0) immediately while we STILL hold M3 -> guaranteed PI boost!
                    _ = posix.pulse_send(hpid, posix.PULSE_USER, r);
                    // Short 40 us critical section executed at INHERITED Priority 0 (preempting Med!)
                    burnUs(40);
                    _ = posix.pi_mutex(posix.PI_UNLOCK, 3);
                    var spins: u32 = 0;
                    while (shm[SHM_PI_ROUNDS] <= r and shm[SHM_STOP] == 0 and spins < 500) : (spins += 1) {
                        posix.usleep(100);
                    }
                }
            }
        },
        0x3000_0000 => {
            // Mode 3: `hackbench` multi-core QNX Pulse storm across Cores 1 & 2!
            const idx: usize = sub & 3;
            const pin: u32 = if ((idx & 1) == 0) 2 else 3;
            _ = posix.set_prio(1, pin);
            const ppid = shm[SHM_PARENT_PID];
            const pfd = posix.open("/dev/pulse", posix.O_RDONLY);
            var sent: u32 = 0;
            while (sent < 500) : (sent += 1) {
                _ = posix.pulse_send(ppid, posix.PULSE_USER, (idx << 16) | sent);
                if (pfd >= 3 and (sent & 3) == 0) {
                    var p: posix.Pulse = .{};
                    _ = posix.read(pfd, std.mem.asBytes(&p));
                }
                if ((sent & 15) == 0) posix.sched_yield();
            }
            if (pfd >= 3) _ = posix.close(pfd);
            shm[SHM_WORK_BASE + idx] = sent;
            dmb();
        },
        0x4000_0000 => {
            // Mode 4: Coherent Cross-Core PL0<->PL0 SHM ping-pong responder on Core 1 (PRIO 1)!
            _ = posix.set_prio(1, 2);
            shm[SHM_READY_MASK] = 1;
            dmb();
            var last: u32 = 0;
            while (shm[SHM_STOP] == 0) {
                const s = shm[SHM_IPC_SEQ];
                if (s != last) {
                    last = s;
                    shm[SHM_IPC_ACK] = s;
                    dmb();
                }
            }
        },
        0x5000_0000 => {
            // Mode 5: RT-Bench L2/DRAM Bus Bandwidth Thrasher on Core 1 (Priority 1 -> coexists with V3D!)
            _ = posix.set_prio(1, 2);
            shm[SHM_READY_MASK] = 1;
            dmb();
            var pass: u32 = 0;
            while (shm[SHM_STOP] == 0) {
                pass +%= 1;
                var off: usize = 0;
                while (off < SHM_THRASH_WORDS and shm[SHM_STOP] == 0) : (off += 8) {
                    shm[SHM_THRASH_START + off] = pass ^ @as(u32, @truncate(off));
                }
                shm[SHM_WORK_BASE] = pass;
            }
        },
        0x6000_0000 => {
            // Mode 6: Thread-Metric TM-2 Preemptive Partner (Core 2, Priority 0!)
            _ = posix.set_prio(0, 3);
            const pfd = posix.open("/dev/pulse", posix.O_RDONLY);
            shm[SHM_PREEMPT_PID] = posix.getpid();
            shm[SHM_READY_MASK] = 1;
            dmb();
            var pfds = [_]posix.PollFd{.{ .fd = pfd, .events = posix.POLLIN }};
            var cnt: u32 = 0;
            while (shm[SHM_STOP] == 0) {
                if (posix.poll(&pfds, 20) > 0) {
                    var p: posix.Pulse = .{};
                    if (posix.read(pfd, std.mem.asBytes(&p)) == @sizeOf(posix.Pulse)) {
                        cnt +%= 1;
                        shm[SHM_PREEMPT_CNT] = cnt;
                    }
                }
            }
            if (pfd >= 3) _ = posix.close(pfd);
        },
        else => {},
    }

    _ = posix.munmap(@bitCast(raw), 1024 * 1024);
    _ = posix.close(fd);
    posix.exit(0);
}
