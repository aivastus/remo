//! REMOX Phase C Standalone Child `.rapp`: spawned via `posix_spawn` in its own hardware-isolated
//! ARMv7 USR MMU Domain, communicates zero-copy with parent via hardware-fenced SHM, and exits 42!
const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("posix_child"),
    .desc = posix.padDesc("POSIX child"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

export fn _rapp_entry(arg: usize) linksection(".text.entry") callconv(.c) void {
    // Fork-bomb stress mode: stay alive briefly (80 ms) so rapid parent spawn bursts hit MAX_USER_PROCS!
    if ((arg & 0xFFFF_0000) == 0xB0AB_0000) {
        posix.usleep(80_000);
        posix.exit(42);
    }
    const fd = posix.shm_open("/demo_shm", posix.O_RDWR);
    if (fd < 3) posix.exit(10);
    const raw_addr = posix.mmap_shm(fd, 4096, posix.PROT_READ | posix.PROT_WRITE);
    if (raw_addr < 0) posix.exit(11);
    const words: [*]volatile u32 = @ptrFromInt(@as(u32, @bitCast(raw_addr)));
    // Verify parent's challenge word and write zero-copy reply!
    if (words[0] == 0x1994_CAFE) {
        words[1] = 0x5245_4D58; // "REMX"
        words[2] = @truncate(arg);
    }
    _ = posix.munmap(@bitCast(raw_addr), 4096);
    _ = posix.close(fd);
    posix.exit(42);
}
