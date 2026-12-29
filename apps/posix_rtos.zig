//! REMOX Phase A Standalone `.rapp` Verification App: Unified POSIX VFS, `/dev/*` Resource Managers & Drift-Free Clocks.
//! Runs in an isolated ARMv7 PL0 split-W^X sandbox and exercises open/read/write/lseek/fstat/poll/clock_gettime/clock_nanosleep!
const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("posix_rtos"),
    .desc = posix.padDesc("POSIX Phase A"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

fn putStr(buf: []u8, pos: *usize, s: []const u8) void {
    for (s) |c| {
        if (pos.* < buf.len) {
            buf[pos.*] = c;
            pos.* += 1;
        }
    }
}

fn putDec(buf: []u8, pos: *usize, val: u32) void {
    var tmp: [12]u8 = undefined;
    var n: usize = 0;
    var v = val;
    if (v == 0) {
        tmp[0] = '0';
        n = 1;
    } else {
        while (v > 0 and n < tmp.len) : (n += 1) {
            tmp[n] = @intCast('0' + (v % 10));
            v /= 10;
        }
    }
    while (n > 0) {
        n -= 1;
        if (pos.* < buf.len) {
            buf[pos.*] = tmp[n];
            pos.* += 1;
        }
    }
}

export fn _rapp_entry(_: *const posix.RemoxApi) linksection(".text.entry") callconv(.c) void {
    var passed: u32 = 0;
    var total: u32 = 0;

    // [1] clock_gettime(CLOCK_MONOTONIC) + drift-free clock_nanosleep(TIMER_ABSTIME, +20ms)
    total += 1;
    var ts0: posix.Timespec = .{};
    var ts1: posix.Timespec = .{};
    if (posix.clock_gettime(posix.CLOCK_MONOTONIC, &ts0) == 0) {
        var target = ts0;
        target.tv_nsec += 20_000_000;
        if (target.tv_nsec >= 1_000_000_000) {
            target.tv_sec += 1;
            target.tv_nsec -= 1_000_000_000;
        }
        if (posix.clock_nanosleep(posix.CLOCK_MONOTONIC, posix.TIMER_ABSTIME, &target) == 0 and
            posix.clock_gettime(posix.CLOCK_MONOTONIC, &ts1) == 0)
        {
            const dt_ns = (ts1.tv_sec - ts0.tv_sec) * 1_000_000_000 + (ts1.tv_nsec - ts0.tv_nsec);
            if (dt_ns >= 18_000_000) passed += 1;
        }
    }

    // [2] /dev/vsync open + fstat + poll(POLLIN) + read(VsyncEvent) + close
    total += 1;
    const vs_fd = posix.open("/dev/vsync", posix.O_RDONLY);
    if (vs_fd >= 3) {
        var st: posix.RemoxStat = .{};
        var ev: posix.VsyncEvent = .{};
        var pfds = [_]posix.PollFd{.{ .fd = vs_fd, .events = posix.POLLIN }};
        const pr = posix.poll(&pfds, 50);
        const rr = posix.read(vs_fd, std.mem.asBytes(&ev));
        if (posix.fstat(vs_fd, &st) == 0 and pr >= 1 and (pfds[0].revents & posix.POLLIN) != 0 and rr == @sizeOf(posix.VsyncEvent) and ev.timestamp_us > 0) {
            passed += 1;
        }
        _ = posix.close(vs_fd);
    }

    // [3] /dev/urandom open + read(8 bytes) + close
    total += 1;
    const ur_fd = posix.open("/dev/urandom", posix.O_RDONLY);
    if (ur_fd >= 3) {
        var rnd: [8]u8 = @splat(0);
        if (posix.read(ur_fd, &rnd) == 8) {
            var any_nz = false;
            for (rnd) |b| if (b != 0) {
                any_nz = true;
            };
            if (any_nz) passed += 1;
        }
        _ = posix.close(ur_fd);
    }

    // [4] /dev/null open + write + close
    total += 1;
    const null_fd = posix.open("/dev/null", posix.O_WRONLY);
    if (null_fd >= 3) {
        if (posix.write(@intCast(null_fd), "discard-me") == 10 and posix.close(null_fd) == 0) {
            passed += 1;
        }
    }

    // [5] Security: path traversal & unmapped /dev/kmem MUST be rejected (-13 EACCES)!
    total += 1;
    if (posix.open("/../etc/passwd", posix.O_RDONLY) == -13 and posix.open("/dev/kmem", posix.O_RDONLY) == -13) {
        passed += 1;
    }

    // [6] REMOXFS v3 POSIX read + fstat + lseek on `sys/services/desktop.rms` (or `etc/motd`)!
    total += 1;
    var fs_fd = posix.open("/sys/services/desktop.rms", posix.O_RDONLY);
    if (fs_fd < 0) fs_fd = posix.open("/etc/motd", posix.O_RDONLY);
    if (fs_fd >= 3) {
        var st: posix.RemoxStat = .{};
        var hdr: [8]u8 = @splat(0);
        const fstat_ok = posix.fstat(fs_fd, &st) == 0 and st.st_size >= 8;
        const r1 = posix.read(fs_fd, &hdr);
        const pos_back = posix.lseek(fs_fd, 0, posix.SEEK_SET);
        var hdr2: [8]u8 = @splat(0);
        const r2 = posix.read(fs_fd, &hdr2);
        if (fstat_ok and r1 == 8 and pos_back == 0 and r2 == 8 and std.mem.eql(u8, &hdr, &hdr2)) {
            passed += 1;
        }
        _ = posix.close(fs_fd);
    }

    // [7] Phase B: INTEGRITY-178B Periodic Time Partition (50 Hz / 10 ms budget / max 3 overruns)
    total += 1;
    if (posix.rt_set_partition(20_000, 10_000, 3) == 0 and posix.rt_set_partition(100, 50, 3) == -22) {
        posix.sched_yield();
        passed += 1;
    }

    // [8] Phase B: QNX Non-Blocking Pulses (/dev/pulse + pulse_send + poll + read)
    total += 1;
    const p_fd = posix.open("/dev/pulse", posix.O_RDONLY);
    if (p_fd >= 3) {
        if (posix.pulse_send(0, posix.PULSE_USER, 0xC0DE_5050) == 0) {
            var pfds = [_]posix.PollFd{.{ .fd = p_fd, .events = posix.POLLIN }};
            const pr = posix.poll(&pfds, 50);
            var got_user = false;
            var spins: u32 = 0;
            while (spins < 16) : (spins += 1) {
                var pulse: posix.Pulse = .{};
                if (posix.read(p_fd, std.mem.asBytes(&pulse)) != @sizeOf(posix.Pulse)) break;
                if (pulse.code == posix.PULSE_USER and pulse.value == 0xC0DE_5050) {
                    got_user = true;
                    break;
                }
            }
            if (pr >= 1 and (pfds[0].revents & posix.POLLIN) != 0 and got_user) {
                passed += 1;
            }
        }
        _ = posix.close(p_fd);
    }

    // [9] Phase B: Priority Inheritance Mutex (lock, trylock busy -> -11 EAGAIN, unlock)
    total += 1;
    if (posix.pi_mutex(posix.PI_LOCK, 0) == 0 and
        posix.pi_mutex(posix.PI_TRYLOCK, 0) == -11 and
        posix.pi_mutex(posix.PI_UNLOCK, 0) == 0)
    {
        passed += 1;
    }

    // [10] Phase C: Bounded W^X Shared Memory (shm_open + PROT_EXEC rejected -13 + RW mmap)
    total += 1;
    const shm_fd = posix.shm_open("/demo_shm", posix.O_RDWR | posix.O_CREAT);
    var shm_addr: u32 = 0;
    if (shm_fd >= 3) {
        const bad_rwx = posix.mmap_shm(shm_fd, 4096, posix.PROT_READ | posix.PROT_WRITE | posix.PROT_EXEC);
        const good_rw = posix.mmap_shm(shm_fd, 4096, posix.PROT_READ | posix.PROT_WRITE);
        if (bad_rwx == -13 and good_rw > 0) {
            shm_addr = @bitCast(good_rw);
            const words: [*]volatile u32 = @ptrFromInt(shm_addr);
            words[0] = 0x1994_CAFE;
            words[1] = 0;
            words[2] = 0;
            passed += 1;
        }
    }

    // [11] Phase C: posix_spawn("posix_child") + waitpid + cross-domain zero-copy SHM reply!
    total += 1;
    if (shm_addr != 0) {
        const cpid = posix.posix_spawn("posix_child", 777, 500_000);
        var wstatus: i32 = 0;
        if (cpid > 0 and posix.waitpid(cpid, &wstatus, 0) == cpid) {
            const words: [*]const volatile u32 = @ptrFromInt(shm_addr);
            if (wstatus == (42 << 8) and words[1] == 0x5245_4D58 and words[2] == 777) {
                passed += 1;
            }
        }
        _ = posix.munmap(shm_addr, 4096);
    }
    if (shm_fd >= 3) _ = posix.close(shm_fd);

    // [12] Phase C: /dev/v3d0 (12-QPU telemetry) + /dev/audio0 (44.1 kHz stereo PCM ring to Core 2!)
    total += 1;
    const v3d_fd = posix.open("/dev/v3d0", posix.O_RDONLY);
    const aud_fd = posix.open("/dev/audio0", posix.O_WRONLY);
    if (v3d_fd >= 3 and aud_fd >= 3) {
        var vinfo: posix.V3dInfo = .{};
        const vr = posix.read(v3d_fd, std.mem.asBytes(&vinfo));
        var pcm: [128]i16 = @splat(0); // 64 stereo frames (256 bytes)
        var i: usize = 0;
        while (i < 64) : (i += 1) {
            const s: i16 = if ((i & 16) != 0) 900 else -900;
            pcm[i * 2] = s;
            pcm[i * 2 + 1] = s;
        }
        const aw = posix.write(@intCast(aud_fd), std.mem.asBytes(&pcm));
        if (vr == @sizeOf(posix.V3dInfo) and vinfo.qpus == 12 and aw == 256) {
            passed += 1;
        }
    }
    if (v3d_fd >= 3) _ = posix.close(v3d_fd);
    if (aud_fd >= 3) _ = posix.close(aud_fd);

    var msg: [128]u8 = undefined;
    var pos: usize = 0;
    putStr(&msg, &pos, "[posix_rtos] pid=");
    putDec(&msg, &pos, posix.getpid());
    putStr(&msg, &pos, " core=");
    putDec(&msg, &pos, posix.sched_getcpu());
    putStr(&msg, &pos, " PHASE-A+B+C RTOS: ");
    putDec(&msg, &pos, passed);
    putStr(&msg, &pos, "/");
    putDec(&msg, &pos, total);
    putStr(&msg, &pos, if (passed == total) " ALL PASSED!\n" else " CHECK FAILURES\n");
    _ = posix.write(1, msg[0..pos]);
    posix.exit(if (passed == total) 0 else 1);
}
