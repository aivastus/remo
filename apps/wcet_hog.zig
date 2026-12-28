//! Preemption diagnostic launched with a 50 ms execution budget.
const posix = @import("remox_posix.zig");
export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("wcet_hog"),
    .desc = posix.padDesc("WCET test"),
};

export fn _rapp_entry(_: *const posix.RemoxApi) linksection(".text.entry") callconv(.c) void {
    while (true) asm volatile ("nop");
}
