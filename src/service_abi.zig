//! Matrix service ABI v1. All calls use the Pi 2 ARM hard-float C ABI.
pub const Role = enum(u32) {
    quickjs,
    nexus7,
    tvcal,
    desktop,
    scenes,
    quake,
    doom3,

    pub fn path(role: Role) []const u8 {
        return switch (role) {
            .quickjs => "sys/services/quickjs.rms",
            .nexus7 => "sys/services/nexus7.rms",
            .tvcal => "sys/services/tvcal.rms",
            .desktop => "sys/services/desktop.rms",
            .scenes => "sys/services/scenes.rms",
            .quake => "sys/services/quake.rms",
            .doom3 => "sys/services/doom3.rms",
        };
    }
    pub fn text(role: Role) usize {
        const id: usize = @backingInt(role);
        if (role == .quake) return quake_base;
        if (role == .doom3) return doom3_base;
        // Keep the original two banks stable. Additional roles each get
        // three 2 MiB blocks above the 4K scanout and cached canvas.
        return if (id < 2) base + id * block else extra_base + (id - 2) * 3 * block;
    }
    pub fn constants(role: Role) usize {
        return role.text() + (if (@backingInt(role) < 2) @as(usize, 2) else 1) * block;
    }
    pub fn data(role: Role) usize {
        return role.text() + (if (@backingInt(role) < 2) @as(usize, 4) else 2) * block;
    }
    pub fn capacity(role: Role) usize {
        return switch (role) {
            .nexus7 => 4 * block,
            .quake => 2 * block,
            else => block,
        };
    }
};
pub const block = 2 * 1024 * 1024;
pub const base = 224 * 1024 * 1024;
pub const staging = 242 * 1024 * 1024;
pub const extra_base = 336 * 1024 * 1024;
pub const quake_base = 512 * 1024 * 1024;
pub const doom3_base = 552 * 1024 * 1024;
pub const max_image = block;

pub const Host = extern struct {
    now: *const fn () callconv(.c) u64,
    log: *const fn ([*]const u8, usize) callconv(.c) void,
    remox_js_expired: *const fn () callconv(.c) c_int,
    remox_js_beat: *const fn () callconv(.c) void,
    remox_js_find_asset: *const fn (name: [*]const u8, name_len: u32, out_len: *u32) callconv(.c) ?[*]const u8,
    remox_js_asset_count: *const fn () callconv(.c) u32,
    remox_js_asset_name: *const fn (idx: u32, out_len: *u32) callconv(.c) ?[*]const u8,
    remox_js_gfx_blit_abgr: *const fn (src: [*]const u32, src_len: u32, src_w: u32, src_h: u32) callconv(.c) void,
    remox_js_log_out: *const fn (ptr: [*]const u8, len: u32) callconv(.c) void,
    remox_js_getpid: *const fn () callconv(.c) u32,
    remox_js_getcpu: *const fn () callconv(.c) u32,
    remox_js_now_ms: *const fn () callconv(.c) u32,
    remox_js_sleep_ms: *const fn (ms: u32) callconv(.c) void,
    remox_js_gfx_width: *const fn () callconv(.c) u32,
    remox_js_gfx_height: *const fn () callconv(.c) u32,
    remox_js_fs_ls: *const fn (buf: [*]u8, cap: u32) callconv(.c) i32,
    remox_js_fs_read: *const fn (name: [*]const u8, name_len: u32, buf: [*]u8, cap: u32) callconv(.c) i32,
    remox_js_fs_write: *const fn (name: [*]const u8, name_len: u32, data: [*]const u8, data_len: u32) callconv(.c) i32,
    remox_js_fs_rm: *const fn (name: [*]const u8, name_len: u32) callconv(.c) i32,
    remox_js_gfx_clear: *const fn (rgb: u32) callconv(.c) void,
    remox_js_gfx_rect: *const fn (x: i32, y: i32, w: i32, h: i32, rgb: u32) callconv(.c) void,
    remox_js_gfx_text: *const fn (x: i32, y: i32, ptr: [*]const u8, len: u32, rgb: u32) callconv(.c) void,
    remox_js_gfx_flip: *const fn () callconv(.c) void,
};
pub const Javascript = extern struct {
    init: *const fn (*const Host) callconv(.c) c_int,
    eval: *const fn (code: [*]const u8, code_len: u32, out_buf: [*]u8, out_cap: u32) callconv(.c) c_int,
    boot: *const fn (engine_src: [*]const u8, engine_len: u32, err_buf: [*]u8, err_cap: u32) callconv(.c) c_int,
    frame: *const fn (sync_word: u32, lbl_buf: [*]u8, lbl_cap: u32) callconv(.c) c_int,
};
pub const Player = extern struct {
    init: *const fn () callconv(.c) void,
    mix: *const fn ([*]i16, usize) callconv(.c) void,
    jump: *const fn (u8) callconv(.c) void,
    pause: *const fn (bool) callconv(.c) void,
    seek: *const fn (i32) callconv(.c) void,
    step: *const fn () callconv(.c) u64,
    render: *const fn ([*]u32, usize, usize) callconv(.c) void,
    sync: *const fn () callconv(.c) u16,
    label: *const fn (*usize) callconv(.c) [*]const u8,
    state: PlayerState,
    scene_magic: [8]u8 = scene_magic_bytes.*,
    scene: Scene,
};

// A signed compatibility promise. Bump schema for any layout or ownership
// change, including any new pointer into a service's own text or constants.
pub const PlayerState = extern struct {
    magic: [8]u8 = "N7STATE1".*,
    schema: u32,
    bytes: u32,
    base: *anyopaque,
    pack_hash: [64]u8,
};

// Optional, append-only player extension. A null output queries whether
// the current stage supplies triangles. Otherwise return a vertex count.
pub const scene_magic_bytes = "N7TRI001";
pub const Scene = *const fn (?[*]volatile Vertex, usize, u32, u32) callconv(.c) usize;
pub const Vertex = extern struct {
    xs: i16,
    ys: i16, // VC4 12.4 fixed point
    zs: f32,
    inv_w: f32,
    v0: f32,
    v1: f32,
    v2: f32, // B, G, R
};

// Textured VideoCore IV NV Shaded Vertex (exact 32 bytes, 5 varyings: B, G, R, U, V!)
pub const NvVertexTex = extern struct {
    xs: i16,
    ys: i16,
    zs: f32,
    inv_w: f32,
    v0: f32, // B
    v1: f32, // G
    v2: f32, // R
    v3: f32, // U
    v4: f32, // V
};

pub const TvCal = extern struct {
    render: *const fn (*anyopaque, u32, u32) callconv(.c) void,
    event: *const fn (*anyopaque, *const anyopaque) callconv(.c) bool,
};

pub const Scenes = extern struct {
    validate: *const fn ([*]const u8, usize, usize) callconv(.c) bool,
    draw: *const fn ([*]volatile Vertex, u32, u32, f32, u32, [*]const u8, usize) callconv(.c) u32,
};

pub const QuakeHost = extern struct {
    now: *const fn () callconv(.c) u64,
    log: *const fn ([*]const u8, u32) callconv(.c) void,
    present: *const fn (*?[*]u32, *u32) callconv(.c) void,
    audio_push: *const fn ([*]const i16, u32) callconv(.c) void,
    smp_kick: *const fn (u32, u32) callconv(.c) void,
    smp_wait: *const fn () callconv(.c) void,
};

pub const Quake = extern struct {
    init: *const fn (*const QuakeHost, [*]const u8, u32, u32, u32, c_int) callconv(.c) c_int,
    frame: *const fn (f32) callconv(.c) c_int,
    cmd: *const fn ([*:0]const u8) callconv(.c) void,
    input: *const fn (c_int, c_int, c_int, c_int) callconv(.c) void,
    pad: *const fn (i8, i8, i8, i8, u8, u8, i16, i16, u32, u8) callconv(.c) u32,
    work_run: *const fn (u32) callconv(.c) void,
    stats: *const fn ([*]u8, u32, *u32) callconv(.c) u32,
};

pub const TexBatch = extern struct {
    mat_id: u16,
    _pad: u16 = 0,
    first_tri: u32,
    tri_cnt: u32,
};

pub const Doom3Host = extern struct {
    now: *const fn () callconv(.c) u64,
    log: *const fn ([*]const u8, u32) callconv(.c) void,
    tex_atlas: *const fn () callconv(.c) [*]volatile u32,
    vtx_buf: *const fn (u32) callconv(.c) [*]volatile NvVertexTex,
    max_tris: *const fn () callconv(.c) u32,
    draw_text: *const fn ([*]volatile u32, u32, u32, u32, u32, u32, [*]const u8, u32, u32, u32) callconv(.c) void,
    audio_buffered: *const fn () callconv(.c) u32,
    audio_push: *const fn ([*]const i16, u32) callconv(.c) u32,
    asset_pack: *const fn (*u32) callconv(.c) ?[*]const u8,
    load_level: *const fn (u32, *u32) callconv(.c) ?[*]const u8,
    bind_tex_pool: *const fn (usize, u32, u32) callconv(.c) void,
};

pub const Doom3 = extern struct {
    init: *const fn (*const Doom3Host, u32, u32, u32, u32) callconv(.c) u32,
    step_and_snap: *const fn (f32, u32, f32, f32, f32, f32, u32, u32, i32, u32) callconv(.c) u32,
    build_frame: *const fn () callconv(.c) u32,
    build_frame_c2: *const fn () callconv(.c) u32,
    merge_c2: *const fn (u32) callconv(.c) u32,
    get_batches: *const fn (*u32) callconv(.c) ?[*]const TexBatch,
    set_cam_pose: *const fn (u32, f32, f32, f32, f32, f32, u32) callconv(.c) void,
    draw_hud: *const fn ([*]u32, u32, u32, u32, u32, u32, u32) callconv(.c) void,
    pump_audio: *const fn () callconv(.c) void,
};
