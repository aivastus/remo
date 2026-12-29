//! REMOX Standalone `.rapp` POSIX SDK (ARMv7 EABI `svc #0` + `RemoxApi` table).
//! Zero libc, position-independent, hot-updatable over Ethernet in ~30 ms without rebooting!

pub const RappHeader = extern struct {
    magic: [4]u8 = .{ 'R', 'A', 'P', 'P' },
    abi_version: u16 = 1,
    flags: u16 = 1,
    entry_offset: u32 = 0x40,
    load_size: u32 = 0,
    bss_size: u32 = 0,
    crc32: u32 = 0,
    name: [24]u8,
    desc: [16]u8,
};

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

pub fn padName(comptime s: []const u8) [24]u8 {
    var out: [24]u8 = @splat(0);
    for (s, 0..) |c, i| {
        if (i < 24) out[i] = c;
    }
    return out;
}

pub fn padDesc(comptime s: []const u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    for (s, 0..) |c, i| {
        if (i < 16) out[i] = c;
    }
    return out;
}

// Genuine ARMv7 POSIX EABI `svc #0` syscalls!
pub const SYS_EXIT: u32 = 1;
pub const SYS_READ: u32 = 3;
pub const SYS_WRITE: u32 = 4;
pub const SYS_OPEN: u32 = 5;
pub const SYS_CLOSE: u32 = 6;
pub const SYS_LSEEK: u32 = 19;
pub const SYS_GETPID: u32 = 20;
pub const SYS_MUNMAP: u32 = 91;
pub const SYS_FSTAT: u32 = 108;
pub const SYS_WAITPID: u32 = 114;
pub const SYS_YIELD: u32 = 158;
pub const SYS_USLEEP: u32 = 162;
pub const SYS_POLL: u32 = 168;
pub const SYS_MMAP2: u32 = 192;
pub const SYS_CLOCK_GETTIME: u32 = 263;
pub const SYS_CLOCK_US: u32 = 265;
pub const SYS_CLOCK_NANOSLEEP: u32 = 266;
pub const SYS_GETCPU: u32 = 345;
pub const SYS_SET_PARTITION: u32 = 350;
pub const SYS_PULSE_SEND: u32 = 351;
pub const SYS_PI_MUTEX: u32 = 352;
pub const SYS_POSIX_SPAWN: u32 = 353;
pub const SYS_SHM_OPEN: u32 = 354;
pub const SYS_TANDEM_VOTE: u32 = 355;
pub const SYS_SET_PRIO: u32 = 356;

pub const O_CREAT: u32 = 0x40;
pub const PROT_READ: u32 = 1;
pub const PROT_WRITE: u32 = 2;
pub const PROT_EXEC: u32 = 4;
pub const WNOHANG: u32 = 1;

pub const V3dInfo = extern struct {
    ready: u32 = 0,
    qpus: u32 = 0,
    gpu_mhz: u32 = 0,
    frames: u32 = 0,
    triangles: u32 = 0,
    render_us: u32 = 0,
};

pub const PULSE_VSYNC: u16 = 1;
pub const PULSE_AUDIO: u16 = 2;
pub const PULSE_INPUT: u16 = 3;
pub const PULSE_USER: u16 = 4;

pub const PI_LOCK: u32 = 0;
pub const PI_TRYLOCK: u32 = 1;
pub const PI_UNLOCK: u32 = 2;

pub const Pulse = extern struct {
    code: u16 = 0,
    priority: u8 = 0,
    _pad: u8 = 0,
    value: u32 = 0,
    timestamp_us: u64 = 0,
};

pub const O_RDONLY: u32 = 0;
pub const O_WRONLY: u32 = 1;
pub const O_RDWR: u32 = 2;

pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;

pub const CLOCK_REALTIME: u32 = 0;
pub const CLOCK_MONOTONIC: u32 = 1;
pub const TIMER_ABSTIME: u32 = 1;

pub const POLLIN: i16 = 0x0001;
pub const POLLOUT: i16 = 0x0004;

pub const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i32 = 0,
    _pad: i32 = 0,
};

pub const PollFd = extern struct {
    fd: i32 = -1,
    events: i16 = 0,
    revents: i16 = 0,
};

pub const RemoxStat = extern struct {
    st_mode: u32 = 0,
    st_ino: u32 = 0,
    st_size: u64 = 0,
    st_blksize: u32 = 0,
    st_blocks: u32 = 0,
    st_rights: u32 = 0,
    st_dev_kind: u32 = 0,
};

pub const VsyncEvent = extern struct {
    seq: u32 = 0,
    width: u16 = 0,
    height: u16 = 0,
    timestamp_us: u64 = 0,
};

pub inline fn open(path: [*:0]const u8, flags: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_OPEN),
          [a0] "{r0}" (@intFromPtr(path)),
          [a1] "{r1}" (flags),
          [a2] "{r2}" (@as(u32, 0)),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn close(fd: i32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_CLOSE),
          [a0] "{r0}" (@as(u32, @bitCast(fd))),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn read(fd: i32, buf: []u8) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_READ),
          [a0] "{r0}" (@as(u32, @bitCast(fd))),
          [a1] "{r1}" (@intFromPtr(buf.ptr)),
          [a2] "{r2}" (buf.len),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn lseek(fd: i32, offset: i32, whence: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_LSEEK),
          [a0] "{r0}" (@as(u32, @bitCast(fd))),
          [a1] "{r1}" (@as(u32, @bitCast(offset))),
          [a2] "{r2}" (whence),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn fstat(fd: i32, st: *RemoxStat) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_FSTAT),
          [a0] "{r0}" (@as(u32, @bitCast(fd))),
          [a1] "{r1}" (@intFromPtr(st)),
        : .{ .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn poll(fds: []PollFd, timeout_ms: i32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_POLL),
          [a0] "{r0}" (@intFromPtr(fds.ptr)),
          [a1] "{r1}" (fds.len),
          [a2] "{r2}" (@as(u32, @bitCast(timeout_ms))),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn clock_gettime(clk_id: u32, ts: *Timespec) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_CLOCK_GETTIME),
          [a0] "{r0}" (clk_id),
          [a1] "{r1}" (@intFromPtr(ts)),
        : .{ .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn clock_nanosleep(clk_id: u32, flags: u32, req: *const Timespec) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_CLOCK_NANOSLEEP),
          [a0] "{r0}" (clk_id),
          [a1] "{r1}" (flags),
          [a2] "{r2}" (@intFromPtr(req)),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn rt_set_partition(period_us: u32, budget_us: u32, max_overruns: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_SET_PARTITION),
          [a0] "{r0}" (period_us),
          [a1] "{r1}" (budget_us),
          [a2] "{r2}" (max_overruns),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn pulse_send(target_pid: u32, code: u16, value: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_PULSE_SEND),
          [a0] "{r0}" (target_pid),
          [a1] "{r1}" (@as(u32, code)),
          [a2] "{r2}" (value),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn pi_mutex(op: u32, mutex_id: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_PI_MUTEX),
          [a0] "{r0}" (op),
          [a1] "{r1}" (mutex_id),
          [a2] "{r2}" (@as(u32, 0)),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn posix_spawn(name: [*:0]const u8, arg: u32, wcet_budget_us: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_POSIX_SPAWN),
          [a0] "{r0}" (@intFromPtr(name)),
          [a1] "{r1}" (arg),
          [a2] "{r2}" (wcet_budget_us),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn waitpid(pid: i32, status: ?*i32, options: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_WAITPID),
          [a0] "{r0}" (@as(u32, @bitCast(pid))),
          [a1] "{r1}" (if (status) |p| @intFromPtr(p) else @as(usize, 0)),
          [a2] "{r2}" (options),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn shm_open(name: [*:0]const u8, flags: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_SHM_OPEN),
          [a0] "{r0}" (@intFromPtr(name)),
          [a1] "{r1}" (flags),
          [a2] "{r2}" (@as(u32, 0)),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn mmap_shm(fd: i32, len: u32, prot: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_MMAP2),
          [a0] "{r0}" (@as(u32, @bitCast(fd))),
          [a1] "{r1}" (len),
          [a2] "{r2}" (prot),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn munmap(addr: u32, len: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_MUNMAP),
          [a0] "{r0}" (addr),
          [a1] "{r1}" (len),
          [a2] "{r2}" (@as(u32, 0)),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn set_prio(prio: u32, core_pin: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_SET_PRIO),
          [a0] "{r0}" (prio),
          [a1] "{r1}" (core_pin),
        : .{ .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

/// Read Cortex-A7 1-cycle hardware PMU Cycle Counter (`PMCCNTR`) directly from PL0 (~1 ns resolution)!
pub inline fn read_pmccntr() u32 {
    return asm volatile ("mrc p15, 0, %[r], c9, c13, 0"
        : [r] "=r" (-> u32),
    );
}

pub inline fn tandem_vote(seq: u32, words: []const i32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_TANDEM_VOTE),
          [a0] "{r0}" (seq),
          [a1] "{r1}" (@intFromPtr(words.ptr)),
          [a2] "{r2}" (words.len),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn write(fd: u32, buf: []const u8) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_WRITE),
          [a0] "{r0}" (fd),
          [a1] "{r1}" (@intFromPtr(buf.ptr)),
          [a2] "{r2}" (buf.len),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn getpid() u32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> u32),
        : [n] "{r7}" (SYS_GETPID),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn sched_getcpu() u32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> u32),
        : [n] "{r7}" (SYS_GETCPU),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn usleep(usec: u32) void {
    _ = asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_USLEEP),
          [a0] "{r0}" (usec),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn sched_yield() void {
    _ = asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_YIELD),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn clock_us() u32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> u32),
        : [n] "{r7}" (SYS_CLOCK_US),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
}

pub inline fn exit(code: i32) noreturn {
    _ = asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (SYS_EXIT),
          [a0] "{r0}" (code),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true }
    );
    while (true) {}
}
