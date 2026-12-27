//! Live bare-metal OS hot-reload (chainloads a freshly uploaded kernel.img at 0x8000).

const hw = @import("hw.zig");

pub const STAGE_ADDR: usize = 0x0200_0000; // 32 MB mark (safe above ~10 MB kernel)
pub const MAX_IMAGE_SIZE: usize = 12 * 1024 * 1024;
const TRAMPOLINE_ADDR: usize = 0x01F0_0000; // 31 MB mark (safe from 0x8000..0x00C08000 copy)

extern const hotload_trampoline_start: u8;
extern const hotload_trampoline_end: u8;

pub fn stageSlice(size: usize) []u8 {
    const ptr: [*]u8 = @ptrFromInt(STAGE_ADDR);
    return ptr[0..size];
}

pub fn crc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= @as(u32, b);
        var bit: u32 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 1) != 0) {
                crc = (crc >> 1) ^ 0xEDB8_8320;
            } else {
                crc >>= 1;
            }
        }
    }
    return ~crc;
}

fn cleanAndInvalidateCaches() void {
    if (hw.IS_ARMV7) {
        // Clean & invalidate L1 D-cache by set/way
        asm volatile ("mcr p15, 2, %[v], c0, c0, 0"
            :
            : [v] "r" (@as(u32, 0)),
        );
        hw.isb();
        const ccsidr = asm volatile ("mrc p15, 1, %[r], c0, c0, 0"
            : [r] "=r" (-> u32),
        );
        const line_shift: u5 = @truncate((ccsidr & 0x7) + 4);
        const max_way: u32 = (ccsidr >> 3) & 0x3FF;
        const max_set: u32 = (ccsidr >> 13) & 0x7FFF;
        const way_shift: u5 = @intCast(@clz(max_way));

        var way: u32 = 0;
        while (way <= max_way) : (way += 1) {
            var set: u32 = 0;
            while (set <= max_set) : (set += 1) {
                const val: u32 = (way << way_shift) | (set << line_shift);
                asm volatile ("mcr p15, 0, %[v], c7, c14, 2"
                    :
                    : [v] "r" (val),
                    : .{ .memory = true }
                );
            }
        }
        asm volatile ("mcr p15, 0, %[z], c7, c5, 0"
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true }
        );
    } else {
        // ARMv6 (ARM1176JZF-S): clean & invalidate entire D-cache + invalidate I-cache
        asm volatile (
            \\mcr p15, 0, %[z], c7, c14, 0
            \\mcr p15, 0, %[z], c7, c5, 0
            :
            : [z] "r" (@as(u32, 0)),
            : .{ .memory = true }
        );
    }
    hw.dsb();
    hw.isb();
}

/// Copies the staged kernel image from 0x02000000 to 0x00008000 via high-RAM trampoline
/// and cold-boots it immediately. Never returns.
pub fn execStagedKernel(image_size: usize) noreturn {
    // 1. Copy position-independent trampoline to 0x01F00000
    const t_start = @intFromPtr(&hotload_trampoline_start);
    const t_end = @intFromPtr(&hotload_trampoline_end);
    const t_len = t_end - t_start;
    const src_bytes: [*]const u8 = @ptrFromInt(t_start);
    const dst_bytes: [*]u8 = @ptrFromInt(TRAMPOLINE_ADDR);
    @memcpy(dst_bytes[0..t_len], src_bytes[0..t_len]);

    // 2. Flush staged kernel + trampoline out of D-cache into physical SDRAM
    cleanAndInvalidateCaches();

    // 3. Disable MMU, D-cache, I-cache, Branch prediction
    var sctlr = hw.readSctlr();
    sctlr &= ~@as(u32, (1 << 0) | (1 << 2) | (1 << 11) | (1 << 12));
    asm volatile ("mcr p15, 0, %[v], c1, c0, 0"
        :
        : [v] "r" (sctlr),
        : .{ .memory = true }
    );
    hw.dsb();
    hw.isb();

    // 4. Jump to high-RAM trampoline(src=0x02000000, dst=0x00008000, words)
    const TrampFn = *const fn (u32, u32, u32) callconv(.c) noreturn;
    const tramp: TrampFn = @ptrFromInt(TRAMPOLINE_ADDR);
    const word_count: u32 = @intCast((image_size + 3) / 4);
    tramp(@intCast(STAGE_ADDR), 0x0000_8000, word_count);
}
