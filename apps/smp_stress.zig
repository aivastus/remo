//! REMOX Standalone `.rapp` App #2: Multicore SMP Prime Cruncher
//! Spawn 2-4 instances (`./tools/remo.py run smp_stress`) to watch Cores 1, 2, 3 light up
//! on the REMOX Desktop 4-core CPU meter and preemptively time-slice in `./tools/remo.py ps`!

const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("smp_stress"),
    .desc = posix.padDesc("SMP prime burn"),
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

fn isPrime(n: u32) bool {
    if (n < 2) return false;
    var d: u32 = 2;
    while (d * d <= n) : (d += 1) {
        if (n % d == 0) return false;
    }
    return true;
}

export fn _rapp_entry(_: *const posix.RemoxApi) linksection(".text.entry") callconv(.c) void {
    const pid = posix.getpid();
    var round: u32 = 1;
    var total_primes: u32 = 0;

    while (round <= 60) : (round += 1) {
        // Pure CPU-bound prime crunch burst (~250ms of real work -> preempted every 10ms!)
        var n: u32 = 2 + (round * 1000);
        const end_n = n + 4000;
        var found: u32 = 0;
        while (n < end_n) : (n += 1) {
            if (isPrime(n)) found += 1;
        }
        total_primes += found;

        if ((round % 4) == 0) {
            const cpu = posix.sched_getcpu();
            var msg: [96]u8 = undefined;
            var pos: usize = 0;
            putStr(&msg, &pos, "[smp_stress] pid=");
            putDec(&msg, &pos, pid);
            putStr(&msg, &pos, " core=");
            putDec(&msg, &pos, cpu);
            putStr(&msg, &pos, " primes=");
            putDec(&msg, &pos, total_primes);
            putStr(&msg, &pos, "\n");
            _ = posix.write(1, msg[0..pos]);
        }
        // Tiny 20ms yield breath so you see dynamic load fluctuation
        posix.usleep(20_000);
    }

    posix.exit(0);
}
