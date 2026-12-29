//! REMOX RTOS Excellence & POSIX Conformance Certification Suite (`rtos_cert.rapp`)
//! Runs inside an isolated ARMv7 PL0 split-W^X sandbox on real Cortex-A7 silicon:
//!   1. OPTS-style POSIX Conformance & Negative Errno Matrix (24 strict checks)
//!   2. Rhealstone-REMOX Microbenchmarks (SVC, Yield, QNX Pulse, PI-Mutex, posix_spawn+waitpid)
//!   3. REMOX `cyclictest` (100 x 10ms clock_nanosleep TIMER_ABSTIME -> Min/Avg/P99/Max jitter us)
const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("rtos_cert"),
    .desc = posix.padDesc("RTOS+POSIX cert"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

fn logLine(comptime fmt: []const u8, args: anytype) void {
    var buf: [240]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = posix.write(1, s);
}

fn tsToUs(ts: posix.Timespec) u64 {
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000 + @as(u64, @intCast(ts.tv_nsec)) / 1000;
}

fn addUs(ts: posix.Timespec, delta_us: u64) posix.Timespec {
    const total_ns: u64 = @as(u64, @intCast(ts.tv_nsec)) + delta_us * 1000;
    return .{
        .tv_sec = ts.tv_sec + @as(i64, @intCast(total_ns / 1_000_000_000)),
        .tv_nsec = @intCast(total_ns % 1_000_000_000),
    };
}

fn check(passed: *u32, total: *u32, fail_mask: *u32, ok: bool) void {
    const bit: u5 = @intCast(total.* & 31);
    total.* += 1;
    if (ok) {
        passed.* += 1;
    } else {
        fail_mask.* |= (@as(u32, 1) << bit);
    }
}

export fn _rapp_entry(_: *const posix.RemoxApi) linksection(".text.entry") callconv(.c) void {
    var passed: u32 = 0;
    var total: u32 = 0;
    var fail_mask: u32 = 0;

    // ========================================================================
    // SUITE 1: OPTS-Style POSIX Edge-Case & Negative Errno Matrix (24 checks)
    // ========================================================================

    // 1. Identity syscalls
    check(&passed, &total, &fail_mask, posix.getpid() > 0 and posix.sched_getcpu() < 4);

    // 2. CLOCK_MONOTONIC monotonicity
    var t0: posix.Timespec = .{};
    var t1: posix.Timespec = .{};
    check(&passed, &total, &fail_mask, posix.clock_gettime(posix.CLOCK_MONOTONIC, &t0) == 0 and
        posix.clock_gettime(posix.CLOCK_MONOTONIC, &t1) == 0 and tsToUs(t1) >= tsToUs(t0));

    // 3. Invalid clock_id -> EINVAL (-22)
    check(&passed, &total, &fail_mask, posix.clock_gettime(99, &t0) == -22);

    // 4. Confused-deputy kernel pointer in clock_gettime -> EFAULT (-14)
    const kern_ts: *posix.Timespec = @ptrFromInt(0x0000_8000);
    check(&passed, &total, &fail_mask, posix.clock_gettime(posix.CLOCK_MONOTONIC, kern_ts) == -14);

    // 5. Negative tv_sec in clock_nanosleep -> EINVAL (-22)
    const neg_ts: posix.Timespec = .{ .tv_sec = -1, .tv_nsec = 0 };
    check(&passed, &total, &fail_mask, posix.clock_nanosleep(posix.CLOCK_MONOTONIC, 0, &neg_ts) == -22);

    // 6. Out-of-range tv_nsec >= 1e9 in clock_nanosleep -> EINVAL (-22)
    const bad_ns: posix.Timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000_000 };
    check(&passed, &total, &fail_mask, posix.clock_nanosleep(posix.CLOCK_MONOTONIC, 0, &bad_ns) == -22);

    // 7. Invalid FDs -> EBADF (-9)
    var tmp8: [8]u8 = @splat(0);
    check(&passed, &total, &fail_mask, posix.read(-1, &tmp8) == -9 and posix.read(99, &tmp8) == -9 and posix.close(99) == -9);

    // 8. Write to read-only fd 0 -> EPERM (-1)
    check(&passed, &total, &fail_mask, posix.write(0, "nope") == -1);

    // 9. lseek on non-seekable /dev/console -> ESPIPE (-29)
    check(&passed, &total, &fail_mask, posix.lseek(1, 0, posix.SEEK_SET) == -29);

    // 10. /dev/null read EOF + write discard
    const nfd = posix.open("/dev/null", posix.O_RDWR);
    check(&passed, &total, &fail_mask, nfd >= 3 and posix.read(nfd, &tmp8) == 0 and posix.write(@intCast(nfd), "abc") == 3 and posix.close(nfd) == 0);

    // 11. /dev/zero fills zeroes
    const zfd = posix.open("/dev/zero", posix.O_RDONLY);
    var zbuf: [8]u8 = @splat(0xAA);
    var all_zero = false;
    if (zfd >= 3 and posix.read(zfd, &zbuf) == 8) {
        all_zero = true;
        for (zbuf) |b| if (b != 0) {
            all_zero = false;
        };
    }
    if (zfd >= 3) _ = posix.close(zfd);
    check(&passed, &total, &fail_mask, all_zero);

    // 12. /dev/urandom returns non-zero entropy
    const ufd = posix.open("/dev/urandom", posix.O_RDONLY);
    var ubuf: [16]u8 = @splat(0);
    var any_nz = false;
    if (ufd >= 3 and posix.read(ufd, &ubuf) == 16) {
        for (ubuf) |b| if (b != 0) {
            any_nz = true;
        };
    }
    if (ufd >= 3) _ = posix.close(ufd);
    check(&passed, &total, &fail_mask, any_nz);

    // 13. Read-only hardware device /dev/vsync rejects O_WRONLY -> EPERM (-1)
    check(&passed, &total, &fail_mask, posix.open("/dev/vsync", posix.O_WRONLY) == -1);

    // 14. Path traversal blocked -> EACCES (-13)
    check(&passed, &total, &fail_mask, posix.open("/../etc/motd", posix.O_RDONLY) == -13 and
        posix.open("etc/../boot/kernel7.img", posix.O_RDONLY) == -13);

    // 15. Unknown device /dev/kmem blocked -> EACCES (-13)
    check(&passed, &total, &fail_mask, posix.open("/dev/kmem", posix.O_RDONLY) == -13);

    // 16. Missing file -> ENOENT (-2)
    check(&passed, &total, &fail_mask, posix.open("/does_not_exist_9999", posix.O_RDONLY) == -2);

    // 17. EMFILE (-24) FD table exhaustion & clean recovery after close
    var opened: [13]i32 = @splat(-1);
    var open_ok = true;
    for (0..13) |i| {
        opened[i] = posix.open("/dev/null", posix.O_RDONLY);
        if (opened[i] < 3) open_ok = false;
    }
    const overflow_rc = posix.open("/dev/null", posix.O_RDONLY);
    for (opened) |f| if (f >= 3) {
        _ = posix.close(f);
    };
    const reopen_fd = posix.open("/dev/null", posix.O_RDONLY);
    if (reopen_fd >= 3) _ = posix.close(reopen_fd);
    check(&passed, &total, &fail_mask, open_ok and overflow_rc == -24 and reopen_fd >= 3);

    // 18. REMOXFS v3 fstat + SEEK_END + SEEK_SET + negative seek EINVAL (-22)
    var ffd = posix.open("/sys/services/desktop.rms", posix.O_RDONLY);
    if (ffd < 0) ffd = posix.open("/etc/motd", posix.O_RDONLY);
    var fs_ok = false;
    if (ffd >= 3) {
        var st: posix.RemoxStat = .{};
        const st_ok = posix.fstat(ffd, &st) == 0 and st.st_size >= 8;
        const end_pos = posix.lseek(ffd, 0, posix.SEEK_END);
        const bad_seek = posix.lseek(ffd, -1, posix.SEEK_SET);
        const back0 = posix.lseek(ffd, 0, posix.SEEK_SET);
        var b1: [8]u8 = @splat(0);
        const r1 = posix.read(ffd, &b1);
        fs_ok = st_ok and end_pos == @as(i32, @intCast(st.st_size)) and bad_seek == -22 and back0 == 0 and r1 == 8;
        _ = posix.close(ffd);
    }
    check(&passed, &total, &fail_mask, fs_ok);

    // 19. Confused-deputy write from Foundation Vault 0x0100_0000 -> EFAULT (-14)
    const vault_slice: [*]const u8 = @ptrFromInt(0x0100_0000);
    check(&passed, &total, &fail_mask, posix.write(1, vault_slice[0..16]) == -14);

    // 20. Confused-deputy read into own Stage-2 RX code page -> EFAULT (-14, SVC-WX!)
    const zfd2 = posix.open("/dev/zero", posix.O_RDONLY);
    var wx_ok = false;
    if (zfd2 >= 3) {
        const self_code: [*]u8 = @ptrFromInt(@intFromPtr(&rapp_header));
        wx_ok = (posix.read(zfd2, self_code[0..4]) == -14);
        _ = posix.close(zfd2);
    }
    check(&passed, &total, &fail_mask, wx_ok);

    // 21. W^X shm_open + PROT_EXEC rejected (-13) + RW map/verify/munmap
    const sfd = posix.shm_open("/cert_shm", posix.O_RDWR | posix.O_CREAT);
    var shm_ok = false;
    if (sfd >= 3) {
        const rwx_rc = posix.mmap_shm(sfd, 4096, posix.PROT_READ | posix.PROT_WRITE | posix.PROT_EXEC);
        const rw_rc = posix.mmap_shm(sfd, 4096, posix.PROT_READ | posix.PROT_WRITE);
        if (rwx_rc == -13 and rw_rc > 0) {
            const addr: u32 = @bitCast(rw_rc);
            const ptr: *volatile u32 = @ptrFromInt(addr);
            ptr.* = 0xCAFE_1234;
            shm_ok = (ptr.* == 0xCAFE_1234) and (posix.munmap(addr, 4096) == 0);
        }
        _ = posix.close(sfd);
    }
    check(&passed, &total, &fail_mask, shm_ok);

    // 22. PI Mutex contract: lock, recursive deadlock (-22), busy trylock (-11), unlock, non-owner unlock (-1)
    check(&passed, &total, &fail_mask, posix.pi_mutex(posix.PI_LOCK, 1) == 0 and
        posix.pi_mutex(posix.PI_LOCK, 1) == -22 and
        posix.pi_mutex(posix.PI_TRYLOCK, 1) == -11 and
        posix.pi_mutex(posix.PI_UNLOCK, 1) == 0 and
        posix.pi_mutex(posix.PI_UNLOCK, 1) == -1);

    // 23. poll POLLNVAL on invalid FD + /dev/pulse send/poll/read/EAGAIN
    const pfd = posix.open("/dev/pulse", posix.O_RDONLY);
    var pulse_ok = false;
    if (pfd >= 3) {
        // Drain any pending VSync pulses first
        var drain: u32 = 0;
        while (drain < 20) : (drain += 1) {
            var p: posix.Pulse = .{};
            if (posix.read(pfd, std.mem.asBytes(&p)) < 0) break;
        }
        var empty_p: posix.Pulse = .{};
        const eagain_ok = (posix.read(pfd, std.mem.asBytes(&empty_p)) == -11);
        _ = posix.pulse_send(0, posix.PULSE_USER, 0xA1B2_C3D4);
        var pfds = [_]posix.PollFd{
            .{ .fd = 99, .events = posix.POLLIN },
            .{ .fd = pfd, .events = posix.POLLIN },
        };
        const pr = posix.poll(&pfds, 20);
        var got_val: u32 = 0;
        var k: u32 = 0;
        while (k < 16) : (k += 1) {
            var p: posix.Pulse = .{};
            if (posix.read(pfd, std.mem.asBytes(&p)) != @sizeOf(posix.Pulse)) break;
            if (p.code == posix.PULSE_USER) {
                got_val = p.value;
                break;
            }
        }
        pulse_ok = eagain_ok and pr >= 2 and (pfds[0].revents == 0x20) and (pfds[1].revents & posix.POLLIN != 0) and got_val == 0xA1B2_C3D4;
        _ = posix.close(pfd);
    }
    check(&passed, &total, &fail_mask, pulse_ok);

    // 24. posix_spawn + waitpid + cross-domain SHM handshake
    const c_shm = posix.shm_open("/demo_shm", posix.O_RDWR | posix.O_CREAT);
    var spawn_ok = false;
    if (c_shm >= 3) {
        const mapped = posix.mmap_shm(c_shm, 4096, posix.PROT_READ | posix.PROT_WRITE);
        if (mapped > 0) {
            const addr: u32 = @bitCast(mapped);
            const w: [*]volatile u32 = @ptrFromInt(addr);
            w[0] = 0x1994_CAFE;
            w[1] = 0;
            w[2] = 0;
            const cpid = posix.posix_spawn("posix_child", 1337, 500_000);
            var wst: i32 = 0;
            if (cpid > 0 and posix.waitpid(cpid, &wst, 0) == cpid) {
                spawn_ok = (wst == (42 << 8)) and (w[1] == 0x5245_4D58) and (w[2] == 1337);
            }
            _ = posix.munmap(addr, 4096);
        }
        _ = posix.close(c_shm);
    }
    check(&passed, &total, &fail_mask, spawn_ok);

    // 25. Fork-Bomb Immunity: spam 12 rapid posix_spawn calls, verify hard EAGAIN (-11) cap,
    //     reap all spawned children cleanly, and confirm full slot recovery afterwards!
    const fb_shm = posix.shm_open("/demo_shm", posix.O_RDWR | posix.O_CREAT);
    var fb_pids: [12]i32 = @splat(0);
    var fb_spawned: u32 = 0;
    var fb_eagain: u32 = 0;
    var fb_k: u32 = 0;
    while (fb_k < 12) : (fb_k += 1) {
        const r = posix.posix_spawn("posix_child", 0xB0AB_0000 | fb_k, 500_000);
        if (r > 0) {
            fb_pids[fb_spawned] = r;
            fb_spawned += 1;
        } else if (r == -11) {
            fb_eagain += 1;
        }
    }
    var fb_reaped: u32 = 0;
    for (0..fb_spawned) |idx| {
        var wst: i32 = 0;
        if (posix.waitpid(fb_pids[idx], &wst, 0) == fb_pids[idx] and wst == (42 << 8)) {
            fb_reaped += 1;
        }
    }
    // Verify clean recovery after fork bomb subsides
    const rec_pid = posix.posix_spawn("posix_child", 999, 500_000);
    var rec_st: i32 = 0;
    const rec_ok = (rec_pid > 0 and posix.waitpid(rec_pid, &rec_st, 0) == rec_pid and rec_st == (42 << 8));
    if (fb_shm >= 3) _ = posix.close(fb_shm);
    check(&passed, &total, &fail_mask, fb_spawned >= 1 and fb_eagain >= 1 and fb_reaped == fb_spawned and rec_ok);

    logLine("[RTOS-CERT] POSIX_OPTS={d}/{d} fail_mask=0x{X:0>8}\n", .{ passed, total, fail_mask });

    // ========================================================================
    // SUITE 2: Rhealstone-REMOX Microbenchmarks (real Cortex-A7 silicon)
    // ========================================================================

    // 2A. Null SVC latency (1,000 x getpid) -> report in nanoseconds!
    var b0 = posix.clock_us();
    var it: u32 = 0;
    while (it < 1000) : (it += 1) {
        _ = posix.getpid();
    }
    const svc_us = posix.clock_us() -% b0; // 1000 calls -> svc_us * 1000 / 1000 = ns!

    // 2B. Task yield / context-switch latency (200 x sched_yield)
    b0 = posix.clock_us();
    it = 0;
    while (it < 200) : (it += 1) {
        posix.sched_yield();
    }
    const yield_ns = ((posix.clock_us() -% b0) * 1000) / 200;

    // 2C. QNX Pulse round-trip latency (200 x send + read)
    const bpfd = posix.open("/dev/pulse", posix.O_RDONLY);
    var pulse_ns: u32 = 0;
    if (bpfd >= 3) {
        b0 = posix.clock_us();
        it = 0;
        while (it < 200) : (it += 1) {
            _ = posix.pulse_send(0, posix.PULSE_USER, it);
            var p: posix.Pulse = .{};
            _ = posix.read(bpfd, std.mem.asBytes(&p));
        }
        pulse_ns = ((posix.clock_us() -% b0) * 1000) / 200;
        _ = posix.close(bpfd);
    }

    // 2D. PI-Mutex shuffle latency (500 x lock + unlock)
    b0 = posix.clock_us();
    it = 0;
    while (it < 500) : (it += 1) {
        _ = posix.pi_mutex(posix.PI_LOCK, 2);
        _ = posix.pi_mutex(posix.PI_UNLOCK, 2);
    }
    const pimtx_ns = ((posix.clock_us() -% b0) * 1000) / 500;

    // 2E. Full posix_spawn + waitpid lifecycle (5 x posix_child)
    var spawn_us_total: u32 = 0;
    const sp_shm = posix.shm_open("/demo_shm", posix.O_RDWR | posix.O_CREAT);
    b0 = posix.clock_us();
    var sp_ok: u32 = 0;
    it = 0;
    while (it < 5) : (it += 1) {
        const cpid = posix.posix_spawn("posix_child", it, 500_000);
        var wst: i32 = 0;
        if (cpid > 0 and posix.waitpid(cpid, &wst, 0) == cpid) sp_ok += 1;
    }
    spawn_us_total = posix.clock_us() -% b0;
    if (sp_shm >= 3) _ = posix.close(sp_shm);
    const spawn_avg_us: u32 = if (sp_ok > 0) spawn_us_total / sp_ok else 0;

    logLine("[RTOS-CERT] RHEALSTONE svc_ns={d} yield_ns={d} pulse_ns={d} pimtx_ns={d} spawn_us={d}\n", .{
        svc_us * 1000 / 1000, yield_ns, pulse_ns, pimtx_ns, spawn_avg_us,
    });

    // ========================================================================
    // SUITE 3: REMOX `cyclictest` (100 x 10ms clock_nanosleep TIMER_ABSTIME)
    // ========================================================================
    const N_CYCLIC: usize = 100;
    const PERIOD_US: u64 = 10_000; // 100 Hz real-time pacing
    var samples: [N_CYCLIC]u32 = @splat(0);
    var cur: posix.Timespec = .{};
    _ = posix.clock_gettime(posix.CLOCK_MONOTONIC, &cur);
    var next_ts = addUs(cur, PERIOD_US);

    var min_j: u32 = 0xFFFF_FFFF;
    var max_j: u32 = 0;
    var sum_j: u64 = 0;

    for (0..N_CYCLIC) |i| {
        _ = posix.clock_nanosleep(posix.CLOCK_MONOTONIC, posix.TIMER_ABSTIME, &next_ts);
        var woke: posix.Timespec = .{};
        _ = posix.clock_gettime(posix.CLOCK_MONOTONIC, &woke);
        const target_us = tsToUs(next_ts);
        const woke_us = tsToUs(woke);
        const jitter: u32 = if (woke_us >= target_us) @intCast(@min(woke_us - target_us, 0xFFFF_FFFF)) else 0;
        samples[i] = jitter;
        if (jitter < min_j) min_j = jitter;
        if (jitter > max_j) max_j = jitter;
        sum_j += jitter;
        next_ts = addUs(next_ts, PERIOD_US);
    }

    // Insertion-sort samples to compute exact P50 & P99 wakeup jitter!
    var i: usize = 1;
    while (i < N_CYCLIC) : (i += 1) {
        const key = samples[i];
        var j: usize = i;
        while (j > 0 and samples[j - 1] > key) : (j -= 1) {
            samples[j] = samples[j - 1];
        }
        samples[j] = key;
    }
    const avg_j: u32 = @intCast(sum_j / N_CYCLIC);
    const p50_j = samples[N_CYCLIC / 2];
    const p99_j = samples[N_CYCLIC - 2];

    logLine("[RTOS-CERT] CYCLICTEST n={d} period_us={d} min_us={d} p50_us={d} avg_us={d} p99_us={d} max_us={d}\n", .{
        N_CYCLIC, PERIOD_US, min_j, p50_j, avg_j, p99_j, max_j,
    });
    logLine("[RTOS-CERT] DONE status={s}\n", .{if (passed == total) "CERTIFIED" else "FAILED"});
    posix.exit(if (passed == total) 0 else 1);
}
