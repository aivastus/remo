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
pub const SYS_WRITE: u32 = 4;
pub const SYS_GETPID: u32 = 20;
pub const SYS_YIELD: u32 = 158;
pub const SYS_USLEEP: u32 = 162;
pub const SYS_CLOCK_US: u32 = 265;
pub const SYS_GETCPU: u32 = 345;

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
