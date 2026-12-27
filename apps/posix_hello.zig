//! REMOX Standalone `.rapp` App #1: POSIX Hello & Heartbeat
//! Demonstrates genuine ARM `svc #0` POSIX syscalls (getpid, sched_getcpu, write, usleep, exit)
//! running preemptively on Cores 1..3 — hot-updatable live over Ethernet in ~30 ms!

const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("posix_hello"),
    .desc = posix.padDesc("POSIX SVC demo"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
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

fn putStr(buf: []u8, pos: *usize, s: []const u8) void {
    for (s) |c| {
        if (pos.* < buf.len) {
            buf[pos.*] = c;
            pos.* += 1;
        }
    }
}

export fn _rapp_entry(_: *const posix.RemoxApi) linksection(".text.entry") callconv(.c) void {
    const pid = posix.getpid();
    var tick: u32 = 1;

    while (tick <= 40) : (tick += 1) {
        const cpu = posix.sched_getcpu();
        const now_ms = posix.clock_us() / 1000;

        var msg: [96]u8 = undefined;
        var pos: usize = 0;
        putStr(&msg, &pos, "[posix_hello] pid=");
        putDec(&msg, &pos, pid);
        putStr(&msg, &pos, " core=");
        putDec(&msg, &pos, cpu);
        putStr(&msg, &pos, " beat=");
        putDec(&msg, &pos, tick);
        putStr(&msg, &pos, " t=");
        putDec(&msg, &pos, now_ms);
        putStr(&msg, &pos, "ms\n");

        _ = posix.write(1, msg[0..pos]);
        posix.usleep(500_000); // Sleep 500ms via real POSIX SVC!
    }

    posix.exit(0);
}
