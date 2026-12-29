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

    var msg: [128]u8 = undefined;
    var pos: usize = 0;
    putStr(&msg, &pos, "[posix_rtos] pid=");
    putDec(&msg, &pos, posix.getpid());
    putStr(&msg, &pos, " core=");
    putDec(&msg, &pos, posix.sched_getcpu());
    putStr(&msg, &pos, " PHASE-A POSIX+VFS: ");
    putDec(&msg, &pos, passed);
    putStr(&msg, &pos, "/");
    putDec(&msg, &pos, total);
    putStr(&msg, &pos, if (passed == total) " ALL PASSED!\n" else " CHECK FAILURES\n");
    _ = posix.write(1, msg[0..pos]);
    posix.exit(if (passed == total) 0 else 1);
}
