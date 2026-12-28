//! Cached workspaces on the 1 GiB Pi 2. The Nexus 7 pack, JS, storage
//! and renderer workspaces sit below the QuickJS heap. These buffers do not grow .bss.
const std = @import("std");
const MiB = 1024 * 1024;
pub const nexus_pack = 176 * MiB;
pub const nexus_js = nexus_pack + 4 * MiB;
const base = nexus_js + MiB;
const heap_base = 192 * MiB;
pub const record_buffers = base;
pub const upload = base + MiB;
pub const mesh = base + 2 * MiB;
pub const mesh_bytes = MiB;
pub const scratch = base + 3 * MiB;
pub const scratch_bytes = heap_base - scratch;
comptime {
    if (@sizeOf(@import("remoxfs3.zig").Buffers) > upload - record_buffers or @import("remoxfs3.zig").record_size > mesh - upload) @compileError("v3 memory overlap");
}
