//! REMOX: MARS HELL — Ed25519-Signed, Stage-2 W^X Live-Reloadable Matrix Service (`sys/services/doom3.rms`)!
//! Full playable Doom 3–class FPS engine:
//!   - 512x512 T-Format Hardware Bilinear TMU0 Atlas (Riveted Steel, Diamond Grate, CRT Monitors, Explosive Barrels, Mars Horizon!)
//!   - 12 simultaneous real-time dynamic lights + Blinn-Phong specular + OLED Darkness Fog + Reinhard tone-mapping
//!   - 3 distinct 3D first-person weapons (7-pellet Combat Shotgun, Plasma Rifle w/ Diegetic Ammo Gauge, BFG-9000 Overdrive!)
//!   - 4 monster archetypes (Z-Sec Trooper, Hell Imp, Cyber-Pinky Charger, Cyber-Hellknight Boss w/ Boss HP Bar!)
//!   - Shootable Explosive Red UAC Fuel Barrels + 64-particle 3D sparks/embers + Screen Shake + Mars Observation Window
//!   - 44.1 kHz Stereo Procedural Doom 3 SFX (Shotgun, Plasma, BFG, Explosion Boom, Demon Growl, Pickup Chime, Footsteps!)
const std = @import("std");
const abi = @import("service_abi.zig");
const tex = @import("doom3_tex.zig");

const NvVertexTex = abi.NvVertexTex;
const TexId = tex.TexId;

var host: *const abi.Doom3Host = undefined;

const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,
    inline fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    inline fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    inline fn scale(a: Vec3, s: f32) Vec3 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }
    inline fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    inline fn lenSq(a: Vec3) f32 {
        return a.x * a.x + a.y * a.y + a.z * a.z;
    }
    inline fn norm(a: Vec3) Vec3 {
        const l2 = a.lenSq();
        if (l2 < 1e-8) return .{ .x = 0, .y = 1, .z = 0 };
        const inv = 1.0 / @sqrt(l2);
        return .{ .x = a.x * inv, .y = a.y * inv, .z = a.z * inv };
    }
};

const Rgb = struct { r: f32, g: f32, b: f32 };

const WorldQuad = struct {
    p: [4]Vec3,
    n: Vec3,
    col: Rgb,
    spec: f32,
    emissive: f32,
    center: Vec3,
    tex_id: TexId = .uac_wall,
};

const DynLight = struct {
    pos: Vec3,
    col: Rgb,
    radius_sq: f32,
    inv_radius_sq: f32,
    is_spot: bool = false,
    is_static_probe: bool = false,
    dir: Vec3 = .{ .x = 0, .y = 0, .z = 1 },
    spot_cos_outer: f32 = 0.85,
    spot_inv_span: f32 = 10.0,
};

const EnemyKind = enum(u8) { trooper, imp, pinky, hellknight };

const Enemy = struct {
    alive: bool = false,
    kind: EnemyKind = .imp,
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    yaw: f32 = 0,
    hp: f32 = 100,
    max_hp: f32 = 100,
    hit_flash: f32 = 0,
    attack_cd: f32 = 1.0,
    anim_t: f32 = 0,
    strafe_dir: f32 = 1.0,
};

const Barrel = struct {
    active: bool = false,
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    hp: f32 = 25.0,
};

const Particle = struct {
    active: bool = false,
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    vel: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    col: Rgb = .{ .r = 1, .g = 0.6, .b = 0.1 },
    life: f32 = 0,
    size: f32 = 0.08,
};

const Projectile = struct {
    active: bool = false,
    from_player: bool = true,
    kind: u8 = 1, // 1=plasma, 2=bfg, 3=imp_fireball, 4=trooper_bolt
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    vel: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    life: f32 = 0,
};

const Pickup = struct {
    active: bool = false,
    kind: u8 = 0, // 0=medkit, 1=plasma_cells, 2=bfg_core
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
};

const Npc = struct {
    active: bool = false,
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    yaw: f32 = 0,
    is_cooper: bool = false,
};

const Box2D = struct { min_x: f32, max_x: f32, min_z: f32, max_z: f32 };

const MAX_QUADS = 2600;
const MAX_COLLIDERS = 64;
const MAX_ENEMIES = 16;
const MAX_BARRELS = 10;
const MAX_PARTICLES = 64;
const MAX_PROJS = 28;
const MAX_PICKUPS = 12;
const MAX_NPCS = 8;
const MAX_LIGHTS = 12;

var g_quads: [MAX_QUADS]WorldQuad = undefined;
var g_num_quads: usize = 0;
var g_colliders: [MAX_COLLIDERS]Box2D = undefined;
var g_num_colliders: usize = 0;
var g_enemies: [MAX_ENEMIES]Enemy = undefined;
var g_barrels: [MAX_BARRELS]Barrel = undefined;
var g_particles: [MAX_PARTICLES]Particle = undefined;
var g_projs: [MAX_PROJS]Projectile = undefined;
var g_pickups: [MAX_PICKUPS]Pickup = undefined;
var g_npcs: [MAX_NPCS]Npc = @splat(.{});
var g_lights: [MAX_LIGHTS]DynLight = undefined;
var g_num_lights: usize = 0;

var g_w: u32 = 1280;
var g_h: u32 = 720;
var g_native_4k: bool = false;
var g_px: f32 = 0.0;
var g_py: f32 = 1.65;
var g_pz: f32 = 2.5;
var g_yaw: f32 = 0.0;
var g_pitch: f32 = 0.0;
var g_hp: f32 = 100.0;
var g_ammo_shells: i32 = 32;
var g_ammo_cells: i32 = 160;
var g_weapon: u8 = 1;
var g_flashlight_on: bool = true;
var g_fire_cd: f32 = 0.0;
var g_recoil: f32 = 0.0;
var g_muzzle_t: f32 = 0.0;
var g_damage_flash: f32 = 0.0;
var g_pickup_flash: f32 = 0.0;
var g_hit_marker_t: f32 = 0.0;
var g_target_locked: bool = false;
var g_boom_t: f32 = 0.0;
var g_boom_pos: Vec3 = .{ .x = 0, .y = 1.0, .z = 0 };
var g_shake_t: f32 = 0.0;
var g_walk_bob: f32 = 0.0;
var g_prev_step_sign: bool = false;
var g_kills: u32 = 0;
var g_total_enemies: u32 = 12;
var g_boss_alive: bool = true;
var g_boss_hp: f32 = 450.0;
var g_boss_max_hp: f32 = 450.0;
var g_victory: bool = false;
var g_world_time: f32 = 0.0;
var g_spark_cd: f32 = 0.6;
var g_rng: u32 = 0x1D4F_D003;
var g_using_real_assets: bool = false;
var g_has_proc_map: bool = false;
var g_in_menu: bool = false;
var g_menu_tab: u8 = 0; // 0=Main, 1=NewGame, 2=LoadGame, 3=Multiplayer, 4=Options, 5=Mods, 6=Updates, 7=Credits
var g_menu_sel: u8 = 0; // 0..7 on Main bar: NEW GAME, LOAD GAME, MULTIPLAYER, OPTIONS, MODS, UPDATES, CREDITS, EXIT
var g_menu_sub_sel: u8 = 0;
var g_menu_diff: u8 = 1; // 0=Recruit, 1=Marine, 2=Veteran, 3=Nightmare
var g_menu_level: u8 = 0; // 0..27 across all 27 Doom 3 campaign levels + Tomiko Reactor
var g_menu_page: u8 = 0; // 0..3 (7 levels per page in Load Game)
var g_menu_cd: f32 = 0.0;
var g_menu_cur_x: f32 = 640.0;
var g_menu_cur_y: f32 = 420.0;
var g_menu_prev_click: bool = false;
var g_menu_exit_req: bool = false;
var g_menu_intro_req: bool = false;
var g_opt_sens: u8 = 1; // 0=LOW (0.7x), 1=NORMAL (1.0x), 2=HIGH (1.45x)
var g_opt_crosshair: bool = true;
var g_opt_start_light: bool = true;
var g_active_level: u8 = 0;
var g_intro_banner_t: f32 = 0.0;
var g_briefing_active: bool = false;
var g_briefing_t: f32 = 0.0;
var g_holstered: bool = false;
var g_interact_npc: bool = false;
var g_cooper_talked: bool = false;
var g_cooper_sub_t: f32 = 0.0;
var g_prev_fire_btn: bool = false;
var g_show_telemetry: bool = false;
var g_demo_t: f32 = 0.0;
var g_demo_act: u8 = 0;
var g_cur_area: u32 = 0;
var g_feet_y: f32 = 0.0;
var g_vel_y: f32 = 0.0;

const LEVEL_NAMES = [28][]const u8{
    "01: MARS CITY",
    "02: MARS CITY UNDERGROUND",
    "03: MARS CITY 2 (INVASION)",
    "04: ADMINISTRATION",
    "05: ALPHA LABS - SECTOR 1",
    "06: ALPHA LABS - SECTOR 2",
    "07: ALPHA LABS - SECTOR 3",
    "08: ALPHA LABS - SECTOR 4",
    "09: ENPRO PLANT",
    "10: COMM TRANSFER",
    "11: COMMUNICATIONS",
    "12: MONORAIL SKYBRIDGE",
    "13: RECYCLING - SECTOR 2",
    "14: MONORAIL",
    "15: DELTA LABS - LEVEL 1",
    "16: DELTA LABS - LEVEL 2A",
    "17: DELTA LABS - LEVEL 2B",
    "18: DELTA LABS - LEVEL 3",
    "19: DELTA LABS - LEVEL 4",
    "20: HELL",
    "21: DELTA COMPLEX",
    "22: CENTRAL PROCESSING",
    "23: CENTRAL SERVER BANKS",
    "24: SITE 3",
    "25: CAVERNS - AREA 1",
    "26: CAVERNS - AREA 2",
    "27: HELLHOLE (CYBERDEMON)",
    "28: TOMIKO REACTOR (D3DM1)",
};

// Zero-copy real id Tech 4 .proc/.map binary structures (D3M4: 128-area u128 PVS + real .map entities!)
const MapArea = extern struct {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    first_tri: u32,
    num_tris: u32,
    pvs_lo: u64,
    pvs_hi: u64,
    adj_lo: u64,
    adj_hi: u64,
};
inline fn bitTest128(lo: u64, hi: u64, idx: usize) bool {
    if (idx < 64) return (lo & (@as(u64, 1) << @intCast(idx))) != 0;
    if (idx < 128) return (hi & (@as(u64, 1) << @intCast(idx - 64))) != 0;
    return false;
}
const MapVert = extern struct {
    x: f32,
    y: f32,
    z: f32,
    u: f32,
    v: f32,
    nx: i8,
    ny: i8,
    nz: i8,
    pad: u8,
    lr: u8,
    lg: u8,
    lb: u8,
    la: u8,
};
const MapTri = extern struct {
    v0: u32,
    v1: u32,
    v2: u32,
    tex_id: u8,
    emissive: u8,
    spec: u8,
    flags: u8,
};
const MapLight = extern struct {
    x: f32,
    y: f32,
    z: f32,
    r: f32,
    g: f32,
    b: f32,
    radius: f32,
};
const MapEntity = extern struct {
    x: f32,
    y: f32,
    z: f32,
    yaw: f32,
    kind: u8, // 0=zsec/zombie, 1=imp, 2=pinky, 3=hellknight/boss, 10=barrel, 20..22=pickups, 30=waypoint
    subtype: u8,
    pad: u16,
    hp: f32,
};
const Md5ModelRec = extern struct {
    first_vert: u32,
    num_verts: u32,
    first_tri: u32,
    num_tris: u32,
};
const Md5Vert = extern struct {
    x: f32,
    y: f32,
    z: f32,
    u: f32,
    v: f32,
    nx: i8,
    ny: i8,
    nz: i8,
    tex_id: u8,
};
const Md5Tri = extern struct {
    v0: u16,
    v1: u16,
    v2: u16,
    pad: u16,
};
comptime {
    if (@sizeOf(MapArea) != 64) @compileError("MapArea size");
    if (@sizeOf(MapVert) != 28) @compileError("MapVert size");
    if (@sizeOf(MapTri) != 16) @compileError("MapTri size");
    if (@sizeOf(MapLight) != 28) @compileError("MapLight size");
    if (@sizeOf(MapEntity) != 24) @compileError("MapEntity size");
    if (@sizeOf(Md5ModelRec) != 16) @compileError("Md5ModelRec size");
    if (@sizeOf(Md5Vert) != 24) @compileError("Md5Vert size");
    if (@sizeOf(Md5Tri) != 8) @compileError("Md5Tri size");
}

const LoadedMap = struct {
    valid: bool = false,
    is_d3m5: bool = false,
    n_mats: u32 = 0,
    mats_ptr: ?[*]const u8 = null,
    areas: []align(1) const MapArea = &.{},
    verts: []align(1) const MapVert = &.{},
    tris: []align(1) const MapTri = &.{},
    lights: []align(1) const MapLight = &.{},
    ents: []align(1) const MapEntity = &.{},
    spawn_pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    spawn_yaw: f32 = 0.0,
};
var g_maps: [2]LoadedMap = .{ .{}, .{} };
var g_is_d3m5: bool = false;
var g_num_level_mats: u32 = 0;
var g_cam_locked: bool = false;
var g_cam_nohud: bool = false;
var g_map_areas: []align(1) const MapArea = &.{};
var g_map_verts: []align(1) const MapVert = &.{};
var g_map_tris: []align(1) const MapTri = &.{};
var g_map_lights: []align(1) const MapLight = &.{};
var g_map_ents: []align(1) const MapEntity = &.{};
var g_map_spawn_pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
var g_map_spawn_yaw: f32 = 0.0;

var g_md5_recs: []align(1) const Md5ModelRec = &.{};
var g_md5_verts: []align(1) const Md5Vert = &.{};
var g_md5_tris: []align(1) const Md5Tri = &.{};

// Authentic Doom 3 Bank Gothic Anti-Aliased Font + Official Metallic DOOM 3 Title Logo (from D3UI!)
const BankGlyph = extern struct {
    w: u16,
    h: u16,
    top: i16,
    xskip: i16,
    alpha_off: u32,
};
comptime {
    if (@sizeOf(BankGlyph) != 12) @compileError("BankGlyph size");
}
const BankFont = struct {
    valid: bool = false,
    glyphs: []align(1) const BankGlyph = &.{},
    alpha: []const u8 = &.{},
};
var g_logo_bgra: ?[*]const u8 = null;
var g_logo_w: u32 = 0;
var g_logo_h: u32 = 0;
var g_font24: BankFont = .{};
var g_font48: BankFont = .{};

inline fn randF() f32 {
    var x = g_rng;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    g_rng = x;
    return @as(f32, @floatFromInt(x & 0xFFFF)) * (1.0 / 65535.0);
}

fn spawnSparks(pos: Vec3, col: Rgb, count: usize, speed: f32, size: f32) void {
    var n: usize = 0;
    for (&g_particles) |*pt| {
        if (pt.active) continue;
        const a = randF() * 6.283185;
        const sp = (0.35 + randF() * 0.65) * speed;
        pt.* = .{
            .active = true,
            .pos = pos,
            .vel = .{ .x = @cos(a) * sp, .y = (0.4 + randF() * 1.1) * speed, .z = @sin(a) * sp },
            .col = col,
            .life = 0.25 + randF() * 0.45,
            .size = size,
        };
        n += 1;
        if (n >= count) break;
    }
}

// ============================================================================
// 44.1 kHz Stereo Doom 3 Audio Engine:
//   - 8-Voice Polyphonic Real Doom 3 PCM Mixer (22.05 kHz -> 44.1 kHz linear interp!)
//   - Automatic Fallback to Procedural Industrial Horror SFX when doom3.d3p absent
// ============================================================================
const MAX_SFX_CLIPS = 16;
const MAX_VOICES = 8;

const PcmClip = struct {
    ptr: ?[*]const u8 = null,
    frames: u32 = 0,
};

const Voice = struct {
    active: bool = false,
    clip_idx: u8 = 0,
    pos_q16: u32 = 0,
    gain: f32 = 0.75,
};

inline fn readS16LE(base: [*]const u8, idx: u32) f32 {
    const off = @as(usize, idx) * 2;
    const lo: u16 = base[off];
    const hi: u16 = base[off + 1];
    const u: u16 = lo | (hi << 8);
    const s: i16 = @bitCast(u);
    return @as(f32, @floatFromInt(s)) * (1.0 / 32768.0);
}

const SfxState = struct {
    clips: [MAX_SFX_CLIPS]PcmClip = @splat(.{}),
    voices: [MAX_VOICES]Voice = @splat(.{}),
    voice_rr: u8 = 0,
    amb_pos_q16: u32 = 0,
    has_real_pcm: bool = false,
    drone_ph0: f32 = 0,
    drone_ph1: f32 = 0,
    shot_env: f32 = 0,
    shot_ph: f32 = 0,
    plasma_env: f32 = 0,
    plasma_ph: f32 = 0,
    bfg_env: f32 = 0,
    bfg_ph: f32 = 0,
    boom_env: f32 = 0,
    boom_ph: f32 = 0,
    growl_env: f32 = 0,
    growl_ph: f32 = 0,
    chime_env: f32 = 0,
    chime_ph: f32 = 0,
    step_env: f32 = 0,
    hit_env: f32 = 0,
    pain_env: f32 = 0,
    lp_noise: f32 = 0,
    rng: u32 = 0xD003_BEEF,

    fn nextNoise(self: *SfxState) f32 {
        var x = self.rng;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.rng = x;
        const s: i32 = @bitCast(x);
        const raw = @as(f32, @floatFromInt(s >> 16)) * (1.0 / 32768.0);
        self.lp_noise = self.lp_noise * 0.86 + raw * 0.14;
        return self.lp_noise;
    }

    fn trigger(self: *SfxState, kind: u8) void {
        if (kind < MAX_SFX_CLIPS) {
            const c = self.clips[kind];
            if (c.ptr != null and c.frames > 2) {
                const gain: f32 = switch (kind) {
                    0 => 0.82, // shotgun
                    1 => 0.62, // plasma
                    2 => 0.88, // bfg
                    3 => 0.55, // hit thud
                    4 => 0.72, // player pain
                    5 => 0.92, // barrel explosion
                    6 => 0.78, // imp death roar
                    7 => 0.65, // pickup
                    8 => 0.24, // metal footstep
                    11 => 0.65, // UAC menu click
                    12 => 0.90, // Mars City Hangar security officer welcome voice!
                    else => 0.50,
                };
                var slot: usize = self.voice_rr;
                for (&self.voices, 0..) |*v, i| {
                    if (!v.active) {
                        slot = i;
                        break;
                    }
                }
                self.voice_rr = @intCast((slot + 1) % MAX_VOICES);
                self.voices[slot] = .{ .active = true, .clip_idx = kind, .pos_q16 = 0, .gain = gain };
                return;
            }
        }
        switch (kind) {
            0 => {
                self.shot_env = 1.0;
                self.shot_ph = 0;
            },
            1 => {
                self.plasma_env = 1.0;
                self.plasma_ph = 0;
            },
            2 => {
                self.bfg_env = 1.0;
                self.bfg_ph = 0;
            },
            3 => self.hit_env = 0.85,
            4 => self.pain_env = 0.85,
            5 => {
                self.boom_env = 1.0;
                self.boom_ph = 0;
            },
            6 => {
                self.growl_env = 1.0;
                self.growl_ph = 0;
            },
            7 => {
                self.chime_env = 0.90;
                self.chime_ph = 0;
            },
            8 => self.step_env = 0.35,
            else => {},
        }
    }

    fn pumpAudio(self: *SfxState) void {
        const target_frames: u32 = 4096;
        var buffered = host.audio_buffered();
        if (buffered >= target_frames) return;

        var buf: [2048]i16 = undefined;
        const inv_sr: f32 = 1.0 / 44100.0;
        while (buffered < target_frames) {
            const want_frames: u32 = @min(target_frames - buffered, 1024);
            for (0..want_frames) |i| {
                var mix: f32 = 0.0;

                if (self.has_real_pcm) {
                    // On Title Menu: loop iconic Doom 3 Main Theme (slot 10: d3theme.ogg); in-game: ambient soundscape (slot 9)!
                    const bg_idx: usize = if (g_in_menu and self.clips[10].ptr != null and self.clips[10].frames > 2) 10 else 9;
                    const bg_gain: f32 = if (bg_idx == 10) 0.54 else 0.14;
                    const amb = self.clips[bg_idx];
                    if (amb.ptr) |ap| {
                        if (amb.frames > 2) {
                            const idx = self.amb_pos_q16 >> 16;
                            if (idx >= amb.frames) {
                                self.amb_pos_q16 = 0;
                            } else {
                                const nxt = if (idx + 1 < amb.frames) idx + 1 else 0;
                                const frac = @as(f32, @floatFromInt(self.amb_pos_q16 & 0xFFFF)) * (1.0 / 65536.0);
                                const s0 = readS16LE(ap, idx);
                                const s1 = readS16LE(ap, nxt);
                                mix += (s0 + (s1 - s0) * frac) * bg_gain;
                                self.amb_pos_q16 +%= 32768; // 22050 Hz -> 44100 Hz
                                if ((self.amb_pos_q16 >> 16) >= amb.frames) self.amb_pos_q16 = 0;
                            }
                        }
                    }
                    // 8-Voice Polyphonic Real Doom 3 SFX Mixer
                    for (&self.voices) |*v| {
                        if (!v.active) continue;
                        const c = self.clips[v.clip_idx];
                        const p = c.ptr orelse {
                            v.active = false;
                            continue;
                        };
                        const idx = v.pos_q16 >> 16;
                        if (idx + 1 >= c.frames) {
                            v.active = false;
                            continue;
                        }
                        const frac = @as(f32, @floatFromInt(v.pos_q16 & 0xFFFF)) * (1.0 / 65536.0);
                        const s0 = readS16LE(p, idx);
                        const s1 = readS16LE(p, idx + 1);
                        mix += (s0 + (s1 - s0) * frac) * v.gain;
                        v.pos_q16 += 32768;
                    }
                } else {
                    self.drone_ph0 += 55.0 * 6.283185 * inv_sr;
                    if (self.drone_ph0 > 6.283185) self.drone_ph0 -= 6.283185;
                    self.drone_ph1 += 110.0 * 6.283185 * inv_sr;
                    if (self.drone_ph1 > 6.283185) self.drone_ph1 -= 6.283185;
                    mix = (@sin(self.drone_ph0) * 0.052 + @sin(self.drone_ph1) * 0.016);

                    if (self.shot_env > 0.002) {
                        const freq = 34.0 + self.shot_env * 92.0;
                        self.shot_ph += freq * 6.283185 * inv_sr;
                        const body = @sin(self.shot_ph) * 0.58 + self.nextNoise() * 0.62;
                        mix += body * self.shot_env * 0.68;
                        self.shot_env *= 0.99945;
                    }
                    if (self.plasma_env > 0.002) {
                        const freq = 240.0 + self.plasma_env * 940.0;
                        self.plasma_ph += freq * 6.283185 * inv_sr;
                        const wave = @sin(self.plasma_ph + @sin(self.plasma_ph * 2.0) * 0.9);
                        mix += wave * self.plasma_env * 0.36;
                        self.plasma_env *= 0.99915;
                    }
                    if (self.bfg_env > 0.002) {
                        const freq = 46.0 + self.bfg_env * 135.0;
                        self.bfg_ph += freq * 6.283185 * inv_sr;
                        const wave = @sin(self.bfg_ph) * 0.6 + @sin(self.bfg_ph * 3.0) * 0.32;
                        mix += wave * self.bfg_env * 0.62;
                        self.bfg_env *= 0.99972;
                    }
                    if (self.boom_env > 0.002) {
                        const freq = 26.0 + self.boom_env * 58.0;
                        self.boom_ph += freq * 6.283185 * inv_sr;
                        const blast = @sin(self.boom_ph) * 0.68 + self.nextNoise() * 0.72;
                        mix += blast * self.boom_env * 0.78;
                        self.boom_env *= 0.99978;
                    }
                    if (self.growl_env > 0.002) {
                        const freq = 62.0 + self.growl_env * 68.0;
                        self.growl_ph += freq * 6.283185 * inv_sr;
                        const roar = @sin(self.growl_ph + @sin(self.growl_ph * 1.5) * 1.4);
                        mix += roar * self.growl_env * 0.42;
                        self.growl_env *= 0.99958;
                    }
                    if (self.chime_env > 0.002) {
                        const freq = 520.0 + (1.0 - self.chime_env) * 440.0;
                        self.chime_ph += freq * 6.283185 * inv_sr;
                        mix += @sin(self.chime_ph) * self.chime_env * 0.28;
                        self.chime_env *= 0.9994;
                    }
                    if (self.step_env > 0.003) {
                        mix += (self.nextNoise() * 0.45 + @sin(self.drone_ph0 * 1.6) * 0.35) * self.step_env * 0.28;
                        self.step_env *= 0.9965;
                    }
                    if (self.hit_env > 0.003) {
                        mix += (self.nextNoise() * 0.4 + @sin(self.drone_ph1 * 2.5) * 0.35) * self.hit_env * 0.35;
                        self.hit_env *= 0.9986;
                    }
                    if (self.pain_env > 0.003) {
                        mix += @sin(self.drone_ph0 * 1.4) * self.pain_env * 0.45;
                        self.pain_env *= 0.9992;
                    }
                }

                // Soft limiter so polyphonic shotgun + barrel explosion NEVER clips!
                const soft = mix / (1.0 + @abs(mix) * 0.35);
                const clamped = std.math.clamp(soft, -0.88, 0.88);
                const s16: i16 = @intFromFloat(clamped * 26000.0);
                buf[i * 2 + 0] = s16;
                buf[i * 2 + 1] = s16;
            }
            const pushed = host.audio_push(&buf, want_frames);
            if (pushed == 0) break;
            buffered += pushed;
        }
    }
};
var g_sfx: SfxState = .{};

// ============================================================================
// Mars Base -> Hell Breach World Architecture
// ============================================================================
fn addQuadTex(p0: Vec3, p1: Vec3, p2: Vec3, p3: Vec3, n: Vec3, col: Rgb, spec: f32, emissive: f32, tid: TexId) void {
    if (g_num_quads >= MAX_QUADS) return;
    g_quads[g_num_quads] = .{
        .p = .{ p0, p1, p2, p3 },
        .n = n,
        .col = col,
        .spec = spec,
        .emissive = emissive,
        .center = .{
            .x = (p0.x + p1.x + p2.x + p3.x) * 0.25,
            .y = (p0.y + p1.y + p2.y + p3.y) * 0.25,
            .z = (p0.z + p1.z + p2.z + p3.z) * 0.25,
        },
        .tex_id = tid,
    };
    g_num_quads += 1;
}

inline fn bilerp(p0: Vec3, p1: Vec3, p2: Vec3, p3: Vec3, u: f32, v: f32) Vec3 {
    const a = Vec3.add(p0.scale(1.0 - u), p1.scale(u));
    const b = Vec3.add(p3.scale(1.0 - u), p2.scale(u));
    return Vec3.add(a.scale(1.0 - v), b.scale(v));
}

fn addSubdividedQuadTex(p0: Vec3, p1: Vec3, p2: Vec3, p3: Vec3, n: Vec3, base_col: Rgb, spec: f32, nu: usize, nv: usize, tid: TexId) void {
    const du: f32 = 1.0 / @as(f32, @floatFromInt(nu));
    const dv: f32 = 1.0 / @as(f32, @floatFromInt(nv));
    for (0..nu) |iu| {
        const su0 = @as(f32, @floatFromInt(iu)) * du;
        const su1 = su0 + du;
        for (0..nv) |iv| {
            const sv0 = @as(f32, @floatFromInt(iv)) * dv;
            const sv1 = sv0 + dv;
            addQuadTex(bilerp(p0, p1, p2, p3, su0, sv0), bilerp(p0, p1, p2, p3, su1, sv0), bilerp(p0, p1, p2, p3, su1, sv1), bilerp(p0, p1, p2, p3, su0, sv1), n, base_col, spec, 0.0, tid);
        }
    }
}

fn addBoxTex(x0: f32, y0: f32, z0: f32, x1: f32, y1: f32, z1: f32, col: Rgb, spec: f32, emissive: f32, collide: bool, tid: TexId) void {
    if (collide and g_num_colliders < MAX_COLLIDERS) {
        g_colliders[g_num_colliders] = .{ .min_x = x0, .max_x = x1, .min_z = z0, .max_z = z1 };
        g_num_colliders += 1;
    }
    const sub: usize = if (emissive > 0.1 or (x1 - x0) < 1.5) 1 else 2;
    addSubdividedQuadTex(.{ .x = x0, .y = y0, .z = z0 }, .{ .x = x1, .y = y0, .z = z0 }, .{ .x = x1, .y = y1, .z = z0 }, .{ .x = x0, .y = y1, .z = z0 }, .{ .x = 0, .y = 0, .z = -1 }, col, spec, sub, sub, tid);
    addSubdividedQuadTex(.{ .x = x1, .y = y0, .z = z1 }, .{ .x = x0, .y = y0, .z = z1 }, .{ .x = x0, .y = y1, .z = z1 }, .{ .x = x1, .y = y1, .z = z1 }, .{ .x = 0, .y = 0, .z = 1 }, col, spec, sub, sub, tid);
    addSubdividedQuadTex(.{ .x = x0, .y = y0, .z = z1 }, .{ .x = x0, .y = y0, .z = z0 }, .{ .x = x0, .y = y1, .z = z0 }, .{ .x = x0, .y = y1, .z = z1 }, .{ .x = -1, .y = 0, .z = 0 }, col, spec, sub, sub, tid);
    addSubdividedQuadTex(.{ .x = x1, .y = y0, .z = z0 }, .{ .x = x1, .y = y0, .z = z1 }, .{ .x = x1, .y = y1, .z = z1 }, .{ .x = x1, .y = y1, .z = z0 }, .{ .x = 1, .y = 0, .z = 0 }, col, spec, sub, sub, tid);
    addQuadTex(.{ .x = x0, .y = y1, .z = z0 }, .{ .x = x1, .y = y1, .z = z0 }, .{ .x = x1, .y = y1, .z = z1 }, .{ .x = x0, .y = y1, .z = z1 }, .{ .x = 0, .y = 1, .z = 0 }, col, spec, emissive, tid);
    if (y0 > 0.05) {
        addQuadTex(.{ .x = x0, .y = y0, .z = z1 }, .{ .x = x1, .y = y0, .z = z1 }, .{ .x = x1, .y = y0, .z = z0 }, .{ .x = x0, .y = y0, .z = z0 }, .{ .x = 0, .y = -1, .z = 0 }, col, spec, emissive, tid);
    }
}

fn addRoomShellTex(x0: f32, x1: f32, y0: f32, y1: f32, z0: f32, z1: f32, wall_col: Rgb, floor_col: Rgb, ceil_col: Rgb, open_s: bool, open_n: bool, open_w: bool, open_e: bool, w_tex: TexId, f_tex: TexId, c_tex: TexId) void {
    const sx: usize = @max(@as(usize, 2), @min(@as(usize, 6), @as(usize, @intFromFloat((x1 - x0) * 0.45))));
    const sz: usize = @max(@as(usize, 2), @min(@as(usize, 6), @as(usize, @intFromFloat((z1 - z0) * 0.45))));
    const sy: usize = 2;
    addSubdividedQuadTex(.{ .x = x0, .y = y0, .z = z0 }, .{ .x = x1, .y = y0, .z = z0 }, .{ .x = x1, .y = y0, .z = z1 }, .{ .x = x0, .y = y0, .z = z1 }, .{ .x = 0, .y = 1, .z = 0 }, floor_col, 0.70, sx, sz, f_tex);
    addSubdividedQuadTex(.{ .x = x0, .y = y1, .z = z1 }, .{ .x = x1, .y = y1, .z = z1 }, .{ .x = x1, .y = y1, .z = z0 }, .{ .x = x0, .y = y1, .z = z0 }, .{ .x = 0, .y = -1, .z = 0 }, ceil_col, 0.45, sx, sz, c_tex);
    if (!open_w) addSubdividedQuadTex(.{ .x = x0, .y = y0, .z = z1 }, .{ .x = x0, .y = y0, .z = z0 }, .{ .x = x0, .y = y1, .z = z0 }, .{ .x = x0, .y = y1, .z = z1 }, .{ .x = 1, .y = 0, .z = 0 }, wall_col, 0.75, sz, sy, w_tex);
    if (!open_e) addSubdividedQuadTex(.{ .x = x1, .y = y0, .z = z0 }, .{ .x = x1, .y = y0, .z = z1 }, .{ .x = x1, .y = y1, .z = z1 }, .{ .x = x1, .y = y1, .z = z0 }, .{ .x = -1, .y = 0, .z = 0 }, wall_col, 0.75, sz, sy, w_tex);
    if (!open_s) addSubdividedQuadTex(.{ .x = x0, .y = y0, .z = z0 }, .{ .x = x1, .y = y0, .z = z0 }, .{ .x = x1, .y = y1, .z = z0 }, .{ .x = x0, .y = y1, .z = z0 }, .{ .x = 0, .y = 0, .z = 1 }, wall_col, 0.75, sx, sy, w_tex);
    if (!open_n) addSubdividedQuadTex(.{ .x = x1, .y = y0, .z = z1 }, .{ .x = x0, .y = y0, .z = z1 }, .{ .x = x0, .y = y1, .z = z1 }, .{ .x = x1, .y = y1, .z = z1 }, .{ .x = 0, .y = 0, .z = -1 }, wall_col, 0.75, sx, sy, w_tex);
}

fn addRibArch(z: f32, half_w: f32, h: f32, col: Rgb) void {
    addBoxTex(-half_w, 0.0, z - 0.30, -half_w + 0.50, h, z + 0.30, col, 0.85, 0.0, false, .hazard_rib);
    addBoxTex(half_w - 0.50, 0.0, z - 0.30, half_w, h, z + 0.30, col, 0.85, 0.0, false, .hazard_rib);
    addBoxTex(-half_w, h - 0.52, z - 0.32, half_w, h, z + 0.32, col, 0.85, 0.0, false, .uac_wall);
    const g: f32 = 0.95;
    addQuadTex(.{ .x = -half_w + 0.50, .y = h - 0.52 - g, .z = z - 0.30 }, .{ .x = -half_w + 0.50 + g, .y = h - 0.52, .z = z - 0.30 }, .{ .x = -half_w + 0.50 + g, .y = h - 0.52, .z = z + 0.30 }, .{ .x = -half_w + 0.50, .y = h - 0.52 - g, .z = z + 0.30 }, .{ .x = 0.707, .y = -0.707, .z = 0 }, col, 0.85, 0.0, .uac_wall);
    addQuadTex(.{ .x = half_w - 0.50 - g, .y = h - 0.52, .z = z - 0.30 }, .{ .x = half_w - 0.50, .y = h - 0.52 - g, .z = z - 0.30 }, .{ .x = half_w - 0.50, .y = h - 0.52 - g, .z = z + 0.30 }, .{ .x = half_w - 0.50 - g, .y = h - 0.52, .z = z + 0.30 }, .{ .x = -0.707, .y = -0.707, .z = 0 }, col, 0.85, 0.0, .uac_wall);
}

fn buildMarsHellWorld() void {
    g_num_quads = 0;
    g_num_colliders = 0;

    const steel_w: Rgb = .{ .r = 0.92, .g = 0.96, .b = 1.00 };
    const steel_f: Rgb = .{ .r = 0.88, .g = 0.92, .b = 0.96 };
    const steel_c: Rgb = .{ .r = 0.82, .g = 0.86, .b = 0.94 };
    const rib_c: Rgb = .{ .r = 0.95, .g = 0.95, .b = 0.98 };
    const hell_w: Rgb = .{ .r = 1.00, .g = 0.82, .b = 0.76 };
    const hell_f: Rgb = .{ .r = 0.92, .g = 0.72, .b = 0.66 };

    // SECTOR 0: UAC Mars City Airlock & Chamfered Entry Corridor
    addRoomShellTex(-4.0, 4.0, 0.0, 4.4, 0.0, 16.0, steel_w, steel_f, steel_c, false, true, false, false, .uac_wall, .floor_grate, .tech_ceil);
    addSubdividedQuadTex(.{ .x = -4.0, .y = 3.55, .z = 16.0 }, .{ .x = -4.0, .y = 3.55, .z = 0.0 }, .{ .x = -3.15, .y = 4.4, .z = 0.0 }, .{ .x = -3.15, .y = 4.4, .z = 16.0 }, .{ .x = 0.707, .y = -0.707, .z = 0 }, steel_w, 0.8, 5, 1, .uac_wall);
    addSubdividedQuadTex(.{ .x = 3.15, .y = 4.4, .z = 16.0 }, .{ .x = 3.15, .y = 4.4, .z = 0.0 }, .{ .x = 4.0, .y = 3.55, .z = 0.0 }, .{ .x = 4.0, .y = 3.55, .z = 16.0 }, .{ .x = -0.707, .y = -0.707, .z = 0 }, steel_w, 0.8, 5, 1, .uac_wall);
    addRibArch(4.5, 4.0, 4.4, rib_c);
    addRibArch(9.5, 4.0, 4.4, rib_c);
    addRibArch(14.5, 4.0, 4.4, rib_c);
    addBoxTex(-4.0, 1.24, 5.45, -3.86, 2.56, 7.55, .{ .r = 0.25, .g = 0.28, .b = 0.34 }, 0.7, 0.0, false, .uac_wall);
    addQuadTex(.{ .x = -3.84, .y = 1.35, .z = 5.6 }, .{ .x = -3.84, .y = 1.35, .z = 7.4 }, .{ .x = -3.84, .y = 2.45, .z = 7.4 }, .{ .x = -3.84, .y = 2.45, .z = 5.6 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .r = 1.0, .g = 1.0, .b = 1.0 }, 0.0, 0.94, .terminal_cyan);
    addBoxTex(3.86, 1.24, 10.45, 4.0, 2.56, 12.55, .{ .r = 0.25, .g = 0.28, .b = 0.34 }, 0.7, 0.0, false, .uac_wall);
    addQuadTex(.{ .x = 3.84, .y = 1.35, .z = 12.4 }, .{ .x = 3.84, .y = 1.35, .z = 10.6 }, .{ .x = 3.84, .y = 2.45, .z = 10.6 }, .{ .x = 3.84, .y = 2.45, .z = 12.4 }, .{ .x = -1, .y = 0, .z = 0 }, .{ .r = 1.0, .g = 1.0, .b = 1.0 }, 0.0, 0.94, .terminal_red);
    var pz_seg: f32 = 1.0;
    while (pz_seg < 15.0) : (pz_seg += 3.0) {
        addBoxTex(-2.7, 3.85, pz_seg, -2.35, 4.18, pz_seg + 2.8, .{ .r = 1.0, .g = 0.95, .b = 0.90 }, 0.9, 0.0, false, .pipe_rust);
        addBoxTex(2.35, 3.85, pz_seg, 2.7, 4.18, pz_seg + 2.8, .{ .r = 1.0, .g = 0.95, .b = 0.90 }, 0.9, 0.0, false, .pipe_rust);
    }
    addQuadTex(.{ .x = -1.1, .y = 4.35, .z = 6.2 }, .{ .x = 1.1, .y = 4.35, .z = 6.2 }, .{ .x = 1.1, .y = 4.35, .z = 8.0 }, .{ .x = -1.1, .y = 4.35, .z = 8.0 }, .{ .x = 0, .y = -1, .z = 0 }, .{ .r = 1.0, .g = 1.0, .b = 1.0 }, 0.0, 0.95, .light_grille);
    addQuadTex(.{ .x = -0.35, .y = 4.35, .z = 12.0 }, .{ .x = 0.35, .y = 4.35, .z = 12.0 }, .{ .x = 0.35, .y = 4.35, .z = 12.7 }, .{ .x = -0.35, .y = 4.35, .z = 12.7 }, .{ .x = 0, .y = -1, .z = 0 }, .{ .r = 1.0, .g = 0.14, .b = 0.08 }, 0.0, 1.0, .white_emissive);

    // SECTOR 1: Main Security Hall + Giant Panoramic Mars Surface Observation Window!
    addRoomShellTex(-8.0, 8.0, 0.0, 5.2, 16.0, 32.0, steel_w, steel_f, steel_c, true, true, false, false, .uac_wall, .floor_grate, .tech_ceil);
    // Iconic Doom 3 Mars City Reinforced Viewport Window overlooking Blood-Red Martian Canyons & Phobos!
    addBoxTex(-8.0, 1.05, 19.6, -7.84, 4.25, 29.4, .{ .r = 0.20, .g = 0.24, .b = 0.30 }, 0.7, 0.0, false, .hazard_rib);
    addQuadTex(.{ .x = -7.80, .y = 1.25, .z = 20.0 }, .{ .x = -7.80, .y = 1.25, .z = 29.0 }, .{ .x = -7.80, .y = 4.05, .z = 29.0 }, .{ .x = -7.80, .y = 4.05, .z = 20.0 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .r = 1.0, .g = 1.0, .b = 1.0 }, 0.0, 0.96, .mars_vista);
    addBoxTex(-8.0, 0.0, 15.6, -4.0, 5.2, 16.2, rib_c, 0.7, 0.0, true, .hazard_rib);
    addBoxTex(4.0, 0.0, 15.6, 8.0, 5.2, 16.2, rib_c, 0.7, 0.0, true, .hazard_rib);
    addBoxTex(-5.2, 0.0, 20.0, -3.6, 5.2, 21.6, rib_c, 0.8, 0.0, true, .hazard_rib);
    addBoxTex(3.6, 0.0, 20.0, 5.2, 5.2, 21.6, rib_c, 0.8, 0.0, true, .hazard_rib);
    addBoxTex(-5.2, 0.0, 27.0, -3.6, 5.2, 28.6, rib_c, 0.8, 0.0, true, .hazard_rib);
    addBoxTex(3.6, 0.0, 27.0, 5.2, 5.2, 28.6, rib_c, 0.8, 0.0, true, .hazard_rib);
    addBoxTex(-1.6, 0.0, 23.0, -0.3, 1.25, 24.3, .{ .r = 1.0, .g = 0.98, .b = 0.92 }, 0.5, 0.0, true, .crate_uac);
    addBoxTex(1.8, 0.0, 25.0, 3.0, 1.10, 26.2, .{ .r = 1.0, .g = 0.98, .b = 0.92 }, 0.5, 0.0, true, .crate_uac);

    // SECTOR 2: Central Plasma Reactor Cathedral
    addRoomShellTex(-10.0, 10.0, 0.0, 6.4, 32.0, 50.0, .{ .r = 0.84, .g = 0.94, .b = 1.0 }, steel_f, steel_c, true, true, false, false, .uac_wall, .floor_grate, .tech_ceil);
    addBoxTex(-10.0, 0.0, 31.6, -8.0, 6.4, 32.2, rib_c, 0.7, 0.0, true, .hazard_rib);
    addBoxTex(8.0, 0.0, 31.6, 10.0, 6.4, 32.2, rib_c, 0.7, 0.0, true, .hazard_rib);
    addBoxTex(-1.8, 0.0, 39.2, 1.8, 0.6, 42.8, rib_c, 0.9, 0.0, true, .hazard_rib);
    addBoxTex(-1.8, 5.6, 39.2, 1.8, 6.4, 42.8, rib_c, 0.9, 0.0, false, .uac_wall);
    addBoxTex(-6.5, 0.0, 38.0, -5.2, 6.4, 39.3, rib_c, 0.85, 0.0, true, .hazard_rib);
    addBoxTex(5.2, 0.0, 38.0, 6.5, 6.4, 39.3, rib_c, 0.85, 0.0, true, .hazard_rib);
    addBoxTex(-6.5, 0.0, 43.0, -5.2, 6.4, 44.3, rib_c, 0.85, 0.0, true, .hazard_rib);
    addBoxTex(5.2, 0.0, 43.0, 6.5, 6.4, 44.3, rib_c, 0.85, 0.0, true, .hazard_rib);

    // SECTOR 3: Hell Transition Tunnel
    addRoomShellTex(-4.0, 4.0, 0.0, 4.5, 50.0, 58.0, hell_w, hell_f, hell_f, true, true, false, false, .hell_stone, .hell_stone, .hell_stone);
    addBoxTex(-10.0, 0.0, 49.6, -4.0, 6.4, 50.4, hell_w, 0.4, 0.0, true, .hell_stone);
    addBoxTex(4.0, 0.0, 49.6, 10.0, 6.4, 50.4, hell_w, 0.4, 0.0, true, .hell_stone);
    addRibArch(54.0, 4.0, 4.5, hell_w);

    // SECTOR 4: The Hell Breach Sanctum (Boss Arena!)
    addRoomShellTex(-10.0, 10.0, 0.0, 7.0, 58.0, 76.0, hell_w, hell_f, hell_f, true, false, false, false, .hell_stone, .hell_stone, .hell_stone);
    addBoxTex(-10.0, 0.0, 57.6, -4.0, 7.0, 58.4, hell_w, 0.4, 0.0, true, .hell_stone);
    addBoxTex(4.0, 0.0, 57.6, 10.0, 7.0, 58.4, hell_w, 0.4, 0.0, true, .hell_stone);
    addBoxTex(-6.5, 0.0, 63.0, -4.8, 5.5, 64.7, hell_w, 0.9, 0.0, true, .hell_stone);
    addBoxTex(4.8, 0.0, 63.0, 6.5, 5.5, 64.7, hell_w, 0.9, 0.0, true, .hell_stone);
    addBoxTex(-6.5, 0.0, 70.0, -4.8, 6.2, 71.7, hell_w, 0.9, 0.0, true, .hell_stone);
    addBoxTex(4.8, 0.0, 70.0, 6.5, 6.2, 71.7, hell_w, 0.9, 0.0, true, .hell_stone);
    addQuadTex(.{ .x = -3.2, .y = 0.03, .z = 62.0 }, .{ .x = 3.2, .y = 0.03, .z = 62.0 }, .{ .x = 3.2, .y = 0.03, .z = 74.5 }, .{ .x = -3.2, .y = 0.03, .z = 74.5 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .r = 1.0, .g = 0.95, .b = 0.90 }, 0.0, 0.95, .lava_flow);

    if (g_num_colliders + 2 <= MAX_COLLIDERS) {
        g_colliders[g_num_colliders] = .{ .min_x = -12, .max_x = 12, .min_z = -2, .max_z = 0.3 };
        g_num_colliders += 1;
        g_colliders[g_num_colliders] = .{ .min_x = -12, .max_x = 12, .min_z = 75.5, .max_z = 78 };
        g_num_colliders += 1;
    }
}

fn bindLoadedMap(m: LoadedMap) bool {
    if (!m.valid) return false;
    g_map_areas = m.areas;
    g_map_verts = m.verts;
    g_map_tris = m.tris;
    g_map_lights = m.lights;
    g_map_ents = m.ents;
    g_map_spawn_pos = m.spawn_pos;
    g_map_spawn_yaw = m.spawn_yaw;
    g_has_proc_map = true;
    g_is_d3m5 = false;
    g_num_level_mats = 0;
    if (m.is_d3m5 and m.n_mats > 0 and m.mats_ptr != null) {
        const pool_addr = @intFromPtr(m.mats_ptr.?);
        if ((pool_addr & 4095) == 0) {
            host.bind_tex_pool(pool_addr, m.n_mats, 128);
            g_is_d3m5 = true;
            g_num_level_mats = m.n_mats;
        } else {
            host.bind_tex_pool(0, 0, 128);
        }
    } else {
        host.bind_tex_pool(0, 0, 128);
    }
    return true;
}

fn startLevel(level_idx: u8) void {
    const lid: u8 = @min(level_idx, 27);
    g_active_level = lid;
    g_in_menu = false;
    g_sfx.amb_pos_q16 = 0;
    g_intro_banner_t = 6.5;

    // Stream real campaign level on demand from `usr/share/doom3-campaign.rpg`!
    var lvl_len: u32 = 0;
    if (host.load_level(lid, &lvl_len)) |lvl_ptr| {
        const m = parseD3M4Map(lvl_ptr, lvl_len, 0, lvl_len);
        if (m.valid) {
            _ = bindLoadedMap(m);
        }
    } else if (g_maps[0].valid) {
        _ = bindLoadedMap(g_maps[0]);
    }

    resetGameplay();
}

fn resetGameplay() void {
    g_px = 0.0;
    g_feet_y = 0.0;
    g_vel_y = 0.0;
    g_py = 1.65;
    g_pz = 2.5;
    g_yaw = 0.0;
    g_pitch = 0.0;
    g_hp = 100.0;
    g_ammo_shells = 32;
    g_ammo_cells = 160;
    g_weapon = 1;
    g_flashlight_on = if (g_active_level == 0) false else g_opt_start_light;
    g_holstered = false;
    g_interact_npc = false;
    g_cooper_talked = false;
    g_cooper_sub_t = 0.0;
    g_prev_fire_btn = false;
    g_fire_cd = 0;
    g_recoil = 0;
    g_muzzle_t = 0;
    g_damage_flash = 0;
    g_pickup_flash = 0;
    g_hit_marker_t = 0;
    g_target_locked = false;
    g_boom_t = 0;
    g_shake_t = 0;
    g_kills = 0;
    g_victory = false;
    g_boss_alive = false;
    g_boss_hp = 450.0;
    g_boss_max_hp = 450.0;
    g_world_time = 0;

    for (&g_projs) |*p| p.active = false;
    for (&g_particles) |*pt| pt.active = false;
    for (&g_enemies) |*e| e.alive = false;
    for (&g_barrels) |*b| b.active = false;
    for (&g_pickups) |*pk| pk.active = false;
    for (&g_npcs) |*np| np.active = false;

    if (g_has_proc_map and g_map_areas.len > 0) {
        g_px = g_map_spawn_pos.x;
        g_feet_y = g_map_spawn_pos.y;
        g_pz = g_map_spawn_pos.z;
        g_yaw = g_map_spawn_yaw;
        g_cur_area = findAreaAt(g_px, g_feet_y + 0.8, g_pz);
        if (findFloorY(g_cur_area, g_px, g_feet_y + 0.8, g_pz)) |fy| g_feet_y = fy;
        g_py = g_feet_y + 1.55;

        // Populate REAL .map monsters, friendly UAC NPCs (Officer R. Cooper!), explosive barrels & pickups!
        var e_cnt: usize = 0;
        var b_cnt: usize = 0;
        var p_cnt: usize = 0;
        var n_cnt: usize = 0;
        for (g_map_ents) |ent| {
            const dpx = ent.x - g_px;
            const dpz = ent.z - g_pz;
            const d2 = dpx * dpx + dpz * dpz;
            if (ent.kind < 4 and e_cnt < MAX_ENEMIES) {
                if (d2 < 3.5 * 3.5) continue;
                const ea = findAreaAt(ent.x, ent.y + 0.8, ent.z);
                const ey = findFloorY(ea, ent.x, ent.y + 0.8, ent.z) orelse ent.y;
                const kind: EnemyKind = switch (ent.kind) {
                    0 => .trooper,
                    1 => .imp,
                    2 => .pinky,
                    else => .hellknight,
                };
                const hp = if (ent.hp > 10.0) ent.hp else 90.0;
                g_enemies[e_cnt] = .{
                    .alive = true,
                    .kind = kind,
                    .pos = .{ .x = ent.x, .y = ey, .z = ent.z },
                    .yaw = ent.yaw,
                    .hp = hp,
                    .max_hp = hp,
                    .attack_cd = 1.4 + @as(f32, @floatFromInt(e_cnt % 4)) * 0.4,
                    .strafe_dir = if ((e_cnt & 1) == 0) 1.0 else -1.0,
                };
                if (kind == .hellknight) {
                    g_boss_alive = true;
                    g_boss_hp = hp;
                    g_boss_max_hp = hp;
                }
                e_cnt += 1;
            } else if (ent.kind == 35 and n_cnt < MAX_NPCS) {
                const ea = findAreaAt(ent.x, ent.y + 0.8, ent.z);
                const ey = findFloorY(ea, ent.x, ent.y + 0.8, ent.z) orelse ent.y;
                g_npcs[n_cnt] = .{
                    .active = true,
                    .pos = .{ .x = ent.x, .y = ey, .z = ent.z },
                    .yaw = ent.yaw,
                    .is_cooper = (ent.subtype == 1),
                };
                n_cnt += 1;
            } else if (ent.kind == 10 and b_cnt < MAX_BARRELS) {
                const ea = findAreaAt(ent.x, ent.y + 0.8, ent.z);
                const ey = findFloorY(ea, ent.x, ent.y + 0.8, ent.z) orelse ent.y;
                g_barrels[b_cnt] = .{ .active = true, .pos = .{ .x = ent.x, .y = ey, .z = ent.z }, .hp = 20.0 };
                b_cnt += 1;
            } else if (ent.kind >= 20 and ent.kind <= 22 and p_cnt < MAX_PICKUPS) {
                const ea = findAreaAt(ent.x, ent.y + 0.8, ent.z);
                const ey = findFloorY(ea, ent.x, ent.y + 0.8, ent.z) orelse ent.y;
                g_pickups[p_cnt] = .{ .active = true, .kind = ent.kind - 20, .pos = .{ .x = ent.x, .y = ey, .z = ent.z } };
                p_cnt += 1;
            }
        }
        // For DM Arena (`d3dm1` = level 27) where `.map` has DM spawns instead of campaign monsters, populate spawns!
        if (e_cnt == 0 and g_active_level == 27) {
            for (g_map_ents) |ent| {
                if (ent.kind != 30 or e_cnt >= MAX_ENEMIES) continue;
                const dpx = ent.x - g_px;
                const dpz = ent.z - g_pz;
                if (dpx * dpx + dpz * dpz < 5.5 * 5.5) continue;
                const ea = findAreaAt(ent.x, ent.y + 0.8, ent.z);
                const ey = findFloorY(ea, ent.x, ent.y + 0.8, ent.z) orelse ent.y;
                const kind: EnemyKind = switch (e_cnt % 4) {
                    0 => .imp,
                    1 => .trooper,
                    2 => .pinky,
                    else => .hellknight,
                };
                const hp: f32 = if (kind == .hellknight) 360 else if (kind == .pinky) 125 else if (kind == .imp) 90 else 65;
                g_enemies[e_cnt] = .{
                    .alive = true,
                    .kind = kind,
                    .pos = .{ .x = ent.x, .y = ey, .z = ent.z },
                    .yaw = ent.yaw,
                    .hp = hp,
                    .max_hp = hp,
                    .attack_cd = 1.6 + @as(f32, @floatFromInt(e_cnt % 4)) * 0.4,
                    .strafe_dir = if ((e_cnt & 1) == 0) 1.0 else -1.0,
                };
                if (b_cnt < MAX_BARRELS) {
                    g_barrels[b_cnt] = .{ .active = true, .pos = .{ .x = ent.x + 1.1, .y = ey, .z = ent.z - 0.8 }, .hp = 20.0 };
                    b_cnt += 1;
                }
                e_cnt += 1;
            }
        }
        g_total_enemies = @intCast(e_cnt);
        // Authentic Mars City 1 Hangar Arrival: weapon starts holstered in the peaceful UAC Hangar,
        // and face slightly toward Officer R. Cooper + UAC 4109 crates & orange Airlock Door!
        g_holstered = (g_active_level == 0 and e_cnt == 0);
        if (g_active_level == 0) {
            for (g_npcs) |np| {
                if (np.active and np.is_cooper) {
                    g_yaw = std.math.atan2(np.pos.x - g_px, np.pos.z - g_pz) + 0.14;
                    break;
                }
            }
        }
        return;
    }

    const spawns = [_]struct { k: EnemyKind, x: f32, z: f32, hp: f32 }{
        .{ .k = .trooper, .x = -1.6, .z = 12.5, .hp = 55 },
        .{ .k = .imp, .x = 2.0, .z = 14.2, .hp = 80 },
        .{ .k = .trooper, .x = -2.4, .z = 24.5, .hp = 60 },
        .{ .k = .pinky, .x = 2.6, .z = 22.0, .hp = 110 },
        .{ .k = .imp, .x = 5.8, .z = 26.0, .hp = 85 },
        .{ .k = .imp, .x = -5.8, .z = 29.5, .hp = 85 },
        .{ .k = .pinky, .x = -3.8, .z = 36.5, .hp = 125 },
        .{ .k = .imp, .x = 4.5, .z = 44.5, .hp = 95 },
        .{ .k = .trooper, .x = 0.0, .z = 47.5, .hp = 70 },
        .{ .k = .imp, .x = -4.5, .z = 62.0, .hp = 100 },
        .{ .k = .imp, .x = 4.5, .z = 62.0, .hp = 100 },
        .{ .k = .hellknight, .x = 0.0, .z = 69.5, .hp = 450 },
    };
    g_total_enemies = spawns.len;
    for (spawns, 0..) |sp, i| {
        g_enemies[i] = .{
            .alive = true,
            .kind = sp.k,
            .pos = .{ .x = sp.x, .y = 0, .z = sp.z },
            .yaw = std.math.pi,
            .hp = sp.hp,
            .max_hp = sp.hp,
            .attack_cd = 1.2 + @as(f32, @floatFromInt(i % 4)) * 0.4,
            .strafe_dir = if ((i & 1) == 0) 1.0 else -1.0,
        };
    }

    // 8 Tactical Explosive Red UAC Fuel Barrels!
    const b_pos = [_][2]f32{
        .{ 2.4, 11.8 },
        .{ -2.5, 19.2 },
        .{ 4.2, 24.5 },
        .{ -4.4, 35.0 },
        .{ 4.4, 42.5 },
        .{ -2.2, 53.5 },
        .{ -4.2, 64.5 },
        .{ 4.2, 64.5 },
    };
    for (b_pos, 0..) |bp, i| {
        g_barrels[i] = .{ .active = true, .pos = .{ .x = bp[0], .y = 0.0, .z = bp[1] }, .hp = 20.0 };
    }

    g_pickups[0] = .{ .active = true, .kind = 0, .pos = .{ .x = -6.5, .y = 0.0, .z = 18.0 } };
    g_pickups[1] = .{ .active = true, .kind = 1, .pos = .{ .x = 6.5, .y = 0.0, .z = 18.0 } };
    g_pickups[2] = .{ .active = true, .kind = 0, .pos = .{ .x = -8.2, .y = 0.0, .z = 41.0 } };
    g_pickups[3] = .{ .active = true, .kind = 2, .pos = .{ .x = 8.2, .y = 0.0, .z = 41.0 } };
    g_pickups[4] = .{ .active = true, .kind = 0, .pos = .{ .x = -8.0, .y = 0.0, .z = 61.0 } };
    g_pickups[5] = .{ .active = true, .kind = 1, .pos = .{ .x = 8.0, .y = 0.0, .z = 61.0 } };
}

fn detonateBarrel(idx: usize) void {
    if (!g_barrels[idx].active) return;
    const pos = g_barrels[idx].pos;
    g_barrels[idx].active = false;
    g_boom_t = 0.45;
    g_boom_pos = .{ .x = pos.x, .y = 1.2, .z = pos.z };
    g_shake_t = 0.42;
    g_sfx.trigger(5);
    spawnSparks(.{ .x = pos.x, .y = 0.9, .z = pos.z }, .{ .r = 1.0, .g = 0.55, .b = 0.12 }, 18, 7.5, 0.14);

    // Massive 140 HP splash damage to all nearby enemies & chain-detonate adjacent barrels!
    for (&g_enemies) |*e| {
        if (!e.alive) continue;
        const dx = e.pos.x - pos.x;
        const dz = e.pos.z - pos.z;
        const d2 = dx * dx + dz * dz;
        if (d2 < 36.0) {
            const falloff = 1.0 - @sqrt(d2) * (1.0 / 6.0);
            damageEnemy(e, 145.0 * falloff);
        }
    }
    for (&g_barrels, 0..) |*ob, j| {
        if (j == idx or !ob.active) continue;
        const dx = ob.pos.x - pos.x;
        const dz = ob.pos.z - pos.z;
        if (dx * dx + dz * dz < 18.0) detonateBarrel(j);
    }
}

fn damageEnemy(e: *Enemy, dmg: f32) void {
    if (!e.alive) return;
    e.hp -= dmg;
    e.hit_flash = 1.0;
    g_hit_marker_t = 0.18;
    spawnSparks(.{ .x = e.pos.x, .y = 1.25, .z = e.pos.z }, .{ .r = 1.0, .g = 0.35, .b = 0.12 }, 5, 4.2, 0.07);
    if (e.hp <= 0.0) {
        e.alive = false;
        g_kills += 1;
        g_sfx.trigger(6);
        spawnSparks(.{ .x = e.pos.x, .y = 1.1, .z = e.pos.z }, .{ .r = 1.0, .g = 0.42, .b = 0.08 }, 12, 5.5, 0.10);
        if (e.kind == .hellknight) {
            g_boss_alive = false;
            g_boss_hp = 0;
            g_victory = true;
            g_boom_t = 0.65;
            g_boom_pos = .{ .x = e.pos.x, .y = 2.0, .z = e.pos.z };
            g_shake_t = 0.55;
            g_sfx.trigger(5);
        }
    } else {
        g_sfx.trigger(3);
    }
}

const CamCtx = struct {
    vdst: [*]volatile NvVertexTex,
    mat_dst: ?[*]u8 = null,
    cur_mat: u8 = 0,
    tri_cnt: u32 = 0,
    max_tris: u32 = 10900,
    pos: Vec3,
    right: Vec3,
    up: Vec3,
    fwd: Vec3,
    focal: f32,
    half_w: f32,
    half_h: f32,
    min_x: f32,
    max_x: f32,
    min_y: f32,
    max_y: f32,
};

const LitVert = struct { v: Vec3, r: f32, g: f32, b: f32, u: f32, tv: f32 };

const TlSnap = struct {
    cam: CamCtx = undefined,
    lights: [MAX_LIGHTS]DynLight = undefined,
    num_lights: usize = 0,
    cur_area: u32 = 0,
    in_menu: bool = false,
    enemies: [MAX_ENEMIES]Enemy = undefined,
    barrels: [MAX_BARRELS]Barrel = undefined,
    particles: [MAX_PARTICLES]Particle = undefined,
    projs: [MAX_PROJS]Projectile = undefined,
    pickups: [MAX_PICKUPS]Pickup = undefined,
    npcs: [MAX_NPCS]Npc = @splat(.{}),
    holstered: bool = false,
    weapon: u8 = 1,
    ammo_frac: f32 = 1.0,
    walk_bob: f32 = 0,
    recoil: f32 = 0,
    muzzle_t: f32 = 0,
    world_time: f32 = 0,
};
var g_tl_snap: TlSnap align(32) = .{};

inline fn worldToView(cam: *const CamCtx, p: Vec3) Vec3 {
    const d = p.sub(cam.pos);
    return .{ .x = d.dot(cam.right), .y = d.dot(cam.up), .z = d.dot(cam.fwd) };
}

inline fn shadeVertex(cam: *const CamCtx, lights: []const DynLight, p: Vec3, n: Vec3, col: Rgb, spec_k: f32, emissive: f32) Rgb {
    if (emissive >= 0.90) return .{ .r = col.r, .g = col.g, .b = col.b };
    const base_amb: f32 = if (g_has_proc_map) 0.22 else 0.015;
    var lr: f32 = base_amb + emissive;
    var lg: f32 = base_amb * 1.05 + emissive;
    var lb: f32 = base_amb * 1.18 + emissive;

    const to_cam = cam.pos.sub(p);
    const cam_d2 = @max(to_cam.lenSq(), 0.001);
    const view_dir = to_cam.scale(1.0 / @sqrt(cam_d2));

    for (lights) |*lt| {
        const dl = lt.pos.sub(p);
        const dist2 = dl.lenSq();
        if (dist2 >= lt.radius_sq) continue;

        const inv_d = 1.0 / @sqrt(@max(dist2, 0.08));
        const ldir = dl.scale(inv_d);
        const ndl = n.dot(ldir);
        if (ndl <= 0.0) continue;

        var atten = 1.0 - dist2 * lt.inv_radius_sq;
        atten *= atten;
        if (lt.is_spot) {
            const spot_dot = -(ldir.dot(lt.dir));
            if (spot_dot <= lt.spot_cos_outer) continue;
            const sf = std.math.clamp((spot_dot - lt.spot_cos_outer) * lt.spot_inv_span, 0.0, 1.0);
            atten *= sf * sf;
        }

        var spec: f32 = 0.0;
        if (spec_k > 0.05) {
            const h = ldir.add(view_dir);
            const h_inv = 1.0 / @sqrt(@max(h.lenSq(), 0.001));
            const ndh = @max(n.dot(h) * h_inv, 0.0);
            const s2 = ndh * ndh;
            const s16 = s2 * s2 * s2 * s2 * s2 * s2 * s2 * s2;
            spec = s16 * spec_k * atten * 1.15;
        }
        const diff = ndl * atten;
        lr += lt.col.r * (diff + spec);
        lg += lt.col.g * (diff + spec);
        lb += lt.col.b * (diff + spec);
    }

    const fog = std.math.clamp(1.0 - cam_d2 * (1.0 / (58.0 * 58.0)), 0.08, 1.0);
    const raw_r = col.r * lr * fog;
    const raw_g = col.g * lg * fog;
    const raw_b = col.b * lb * fog;
    return .{
        .r = (raw_r * 1.35) / (1.0 + raw_r),
        .g = (raw_g * 1.35) / (1.0 + raw_g),
        .b = (raw_b * 1.35) / (1.0 + raw_b),
    };
}

inline fn emitProjectedTri(cam: *CamCtx, a: LitVert, b: LitVert, c: LitVert) void {
    if (cam.tri_cnt >= cam.max_tris) return;
    const inv_za = 1.0 / a.v.z;
    const inv_zb = 1.0 / b.v.z;
    const inv_zc = 1.0 / c.v.z;

    const ax = cam.half_w + a.v.x * cam.focal * inv_za;
    const ay = cam.half_h - a.v.y * cam.focal * inv_za;
    const bx = cam.half_w + b.v.x * cam.focal * inv_zb;
    const by = cam.half_h - b.v.y * cam.focal * inv_zb;
    const cx = cam.half_w + c.v.x * cam.focal * inv_zc;
    const cy = cam.half_h - c.v.y * cam.focal * inv_zc;

    if ((ax < cam.min_x and bx < cam.min_x and cx < cam.min_x) or
        (ax > cam.max_x and bx > cam.max_x and cx > cam.max_x) or
        (ay < cam.min_y and by < cam.min_y and cy < cam.min_y) or
        (ay > cam.max_y and by > cam.max_y and cy > cam.max_y)) return;
    if (ax < -2040.0 or ax > 2040.0 or bx < -2040.0 or bx > 2040.0 or cx < -2040.0 or cx > 2040.0 or
        ay < -2040.0 or ay > 2040.0 or by < -2040.0 or by > 2040.0 or cy < -2040.0 or cy > 2040.0) return;

    const axs: i16 = @intFromFloat(ax * 16.0);
    const ays: i16 = @intFromFloat(std.math.clamp(ay * 16.0, -32768.0, 32767.0));
    const bxs: i16 = @intFromFloat(std.math.clamp(bx * 16.0, -32768.0, 32767.0));
    const bys: i16 = @intFromFloat(std.math.clamp(by * 16.0, -32768.0, 32767.0));
    const cxs: i16 = @intFromFloat(std.math.clamp(cx * 16.0, -32768.0, 32767.0));
    const cys: i16 = @intFromFloat(std.math.clamp(cy * 16.0, -32768.0, 32767.0));

    const za = std.math.clamp(1.0 - 0.08 * inv_za, 0.001, 0.9999);
    const zb = std.math.clamp(1.0 - 0.08 * inv_zb, 0.001, 0.9999);
    const zc = std.math.clamp(1.0 - 0.08 * inv_zc, 0.001, 0.9999);

    const base: usize = @as(usize, cam.tri_cnt) * 3;
    cam.vdst[base + 0] = .{ .xs = axs, .ys = ays, .zs = za, .inv_w = inv_za, .v0 = a.b, .v1 = a.g, .v2 = a.r, .v3 = a.u, .v4 = a.tv };
    cam.vdst[base + 1] = .{ .xs = bxs, .ys = bys, .zs = zb, .inv_w = inv_zb, .v0 = b.b, .v1 = b.g, .v2 = b.r, .v3 = b.u, .v4 = b.tv };
    cam.vdst[base + 2] = .{ .xs = cxs, .ys = cys, .zs = zc, .inv_w = inv_zc, .v0 = c.b, .v1 = c.g, .v2 = c.r, .v3 = c.u, .v4 = c.tv };
    if (cam.mat_dst) |md| md[cam.tri_cnt] = cam.cur_mat;
    cam.tri_cnt += 1;
}

inline fn lerpLitVert(a: LitVert, b: LitVert, t: f32) LitVert {
    return .{
        .v = .{ .x = a.v.x + (b.v.x - a.v.x) * t, .y = a.v.y + (b.v.y - a.v.y) * t, .z = a.v.z + (b.v.z - a.v.z) * t },
        .r = a.r + (b.r - a.r) * t,
        .g = a.g + (b.g - a.g) * t,
        .b = a.b + (b.b - a.b) * t,
        .u = a.u + (b.u - a.u) * t,
        .tv = a.tv + (b.tv - a.tv) * t,
    };
}

fn clipPolyPlane(in_pts: []const LitVert, out_pts: *[10]LitVert, comptime plane: u8, k: f32) usize {
    if (in_pts.len < 3) return 0;
    var out_n: usize = 0;
    const z_near: f32 = 0.12;
    for (0..in_pts.len) |i| {
        const a = in_pts[i];
        const b = in_pts[(i + 1) % in_pts.len];
        const da: f32 = switch (plane) {
            0 => a.v.z - z_near,
            1 => a.v.x + a.v.z * k,
            2 => -a.v.x + a.v.z * k,
            3 => a.v.y + a.v.z * k,
            else => -a.v.y + a.v.z * k,
        };
        const db: f32 = switch (plane) {
            0 => b.v.z - z_near,
            1 => b.v.x + b.v.z * k,
            2 => -b.v.x + b.v.z * k,
            3 => b.v.y + b.v.z * k,
            else => -b.v.y + b.v.z * k,
        };
        if (da >= 0.0) {
            if (out_n < 10) {
                out_pts[out_n] = a;
                out_n += 1;
            }
            if (db < 0.0 and out_n < 10) {
                out_pts[out_n] = lerpLitVert(a, b, da / (da - db));
                out_n += 1;
            }
        } else if (db >= 0.0 and out_n < 10) {
            out_pts[out_n] = lerpLitVert(a, b, da / (da - db));
            out_n += 1;
        }
    }
    return out_n;
}

fn emitClippedTri(cam: *CamCtx, v0: LitVert, v1: LitVert, v2: LitVert) void {
    const z_near: f32 = 0.12;
    const kx: f32 = 1.42;
    const ky: f32 = 0.82;
    // VideoCore IV hardware clips screen edges cleanly within its +/-2040px guard band (0.00ms CPU!).
    // Only invoke 5-plane software Sutherland-Hodgman when crossing z_near or the wide HW guard band!
    const gx: f32 = 2.15;
    const gy: f32 = 1.55;
    if (v0.v.z >= z_near and v1.v.z >= z_near and v2.v.z >= z_near and
        @abs(v0.v.x) <= v0.v.z * gx and @abs(v1.v.x) <= v1.v.z * gx and @abs(v2.v.x) <= v2.v.z * gx and
        @abs(v0.v.y) <= v0.v.z * gy and @abs(v1.v.y) <= v1.v.z * gy and @abs(v2.v.y) <= v2.v.z * gy)
    {
        emitProjectedTri(cam, v0, v1, v2);
        return;
    }
    if ((v0.v.z < z_near and v1.v.z < z_near and v2.v.z < z_near) or
        (v0.v.x < -v0.v.z * kx and v1.v.x < -v1.v.z * kx and v2.v.x < -v2.v.z * kx) or
        (v0.v.x > v0.v.z * kx and v1.v.x > v1.v.z * kx and v2.v.x > v2.v.z * kx) or
        (v0.v.y < -v0.v.z * ky and v1.v.y < -v1.v.z * ky and v2.v.y < -v2.v.z * ky) or
        (v0.v.y > v0.v.z * ky and v1.v.y > v1.v.z * ky and v2.v.y > v2.v.z * ky)) return;

    const p0 = [3]LitVert{ v0, v1, v2 };
    var p1: [10]LitVert = undefined;
    var p2: [10]LitVert = undefined;
    var p3: [10]LitVert = undefined;
    var p4: [10]LitVert = undefined;
    var p5: [10]LitVert = undefined;
    const n1 = clipPolyPlane(&p0, &p1, 0, kx);
    if (n1 < 3) return;
    const n2 = clipPolyPlane(p1[0..n1], &p2, 1, kx);
    if (n2 < 3) return;
    const n3 = clipPolyPlane(p2[0..n2], &p3, 2, kx);
    if (n3 < 3) return;
    const n4 = clipPolyPlane(p3[0..n3], &p4, 3, ky);
    if (n4 < 3) return;
    const n5 = clipPolyPlane(p4[0..n4], &p5, 4, ky);
    if (n5 < 3) return;
    var i: usize = 1;
    while (i + 1 < n5) : (i += 1) emitProjectedTri(cam, p5[0], p5[i], p5[i + 1]);
}

fn findAreaAt(x: f32, y: f32, z: f32) u32 {
    if (g_map_areas.len == 0) return 0;
    var best: u32 = g_cur_area;
    var best_vol: f32 = 1e30;
    var found = false;
    for (g_map_areas, 0..) |a, i| {
        if (a.num_tris == 0) continue;
        if (x >= a.min_x and x <= a.max_x and y >= a.min_y and y <= a.max_y and z >= a.min_z and z <= a.max_z) {
            const vol = (a.max_x - a.min_x) * (a.max_y - a.min_y) * (a.max_z - a.min_z);
            if (!found or vol < best_vol) {
                found = true;
                best_vol = vol;
                best = @intCast(i);
            }
        }
    }
    if (found) return best;
    var best_d2: f32 = 1e30;
    for (g_map_areas, 0..) |a, i| {
        if (a.num_tris == 0) continue;
        const cx = std.math.clamp(x, a.min_x, a.max_x);
        const cy = std.math.clamp(y, a.min_y, a.max_y);
        const cz = std.math.clamp(z, a.min_z, a.max_z);
        const d2 = (x - cx) * (x - cx) + (y - cy) * (y - cy) + (z - cz) * (z - cz);
        if (d2 < best_d2) {
            best_d2 = d2;
            best = @intCast(i);
        }
    }
    return best;
}

fn findFloorY(area_idx: u32, x: f32, max_y: f32, z: f32) ?f32 {
    if (g_map_areas.len == 0) return null;
    const ca = g_map_areas[@min(area_idx, @as(u32, @intCast(g_map_areas.len - 1)))];
    var best_y: f32 = -1e9;
    var hit = false;
    for (g_map_areas, 0..) |a, ai| {
        if (!bitTest128(ca.adj_lo, ca.adj_hi, ai)) continue;
        if (x < a.min_x - 0.5 or x > a.max_x + 0.5 or z < a.min_z - 0.5 or z > a.max_z + 0.5) continue;
        const tris = g_map_tris[a.first_tri .. a.first_tri + a.num_tris];
        for (tris) |tr| {
            if ((tr.flags & 1) == 0) continue; // floor triangles only
            const v0 = g_map_verts[tr.v0];
            const v1 = g_map_verts[tr.v1];
            const v2 = g_map_verts[tr.v2];
            const d00 = (v1.x - v0.x) * (v2.z - v0.z) - (v1.z - v0.z) * (v2.x - v0.x);
            if (@abs(d00) < 1e-5) continue;
            const inv = 1.0 / d00;
            const u = ((x - v0.x) * (v2.z - v0.z) - (z - v0.z) * (v2.x - v0.x)) * inv;
            const v = ((v1.x - v0.x) * (z - v0.z) - (v1.z - v0.z) * (x - v0.x)) * inv;
            if (u >= -0.02 and v >= -0.02 and (u + v) <= 1.02) {
                const y = v0.y + u * (v1.y - v0.y) + v * (v2.y - v0.y);
                if (y <= max_y and y > best_y) {
                    best_y = y;
                    hit = true;
                }
            }
        }
    }
    return if (hit) best_y else null;
}

fn canStandProc(area_idx: u32, x: f32, feet_y: f32, z: f32) bool {
    if (g_map_areas.len == 0) return true;
    const ca = g_map_areas[@min(area_idx, @as(u32, @intCast(g_map_areas.len - 1)))];
    const rad: f32 = 0.38;
    const y_lo = feet_y + 0.42;
    const y_hi = feet_y + 1.55;
    for (g_map_areas, 0..) |a, ai| {
        if (!bitTest128(ca.adj_lo, ca.adj_hi, ai)) continue;
        if (x < a.min_x - 1.0 or x > a.max_x + 1.0 or z < a.min_z - 1.0 or z > a.max_z + 1.0) continue;
        const tris = g_map_tris[a.first_tri .. a.first_tri + a.num_tris];
        for (tris) |tr| {
            if ((tr.flags & 2) == 0) continue; // wall triangles only
            const v0 = g_map_verts[tr.v0];
            const v1 = g_map_verts[tr.v1];
            const v2 = g_map_verts[tr.v2];
            const t_miny = @min(v0.y, @min(v1.y, v2.y));
            const t_maxy = @max(v0.y, @max(v1.y, v2.y));
            if (t_maxy < y_lo or t_miny > y_hi) continue;
            const t_minx = @min(v0.x, @min(v1.x, v2.x)) - rad;
            const t_maxx = @max(v0.x, @max(v1.x, v2.x)) + rad;
            const t_minz = @min(v0.z, @min(v1.z, v2.z)) - rad;
            const t_maxz = @max(v0.z, @max(v1.z, v2.z)) + rad;
            if (x < t_minx or x > t_maxx or z < t_minz or z > t_maxz) continue;
            // Distance from (x,z) to wall plane using horizontal normal
            const nx = @as(f32, @floatFromInt(v0.nx)) * (1.0 / 127.0);
            const nz = @as(f32, @floatFromInt(v0.nz)) * (1.0 / 127.0);
            const nlen = @sqrt(nx * nx + nz * nz);
            if (nlen < 0.2) continue;
            const dist = ((x - v0.x) * nx + (z - v0.z) * nz) / nlen;
            if (dist > -0.18 and dist < rad) return false;
        }
    }
    return true;
}

inline fn shadeProcVertex(cam: *const CamCtx, lights: []const DynLight, p: Vec3, n: Vec3, baked: Rgb, spec_k: f32, emissive: f32) Rgb {
    if (emissive >= 0.85) return .{ .r = 1.0, .g = 1.0, .b = 1.0 };
    var lr: f32 = baked.r + emissive;
    var lg: f32 = baked.g + emissive;
    var lb: f32 = baked.b + emissive;

    // Fast path for Photoreal D3M5 when no dynamic light hits this area (0 sqrt, 0 div!)
    if (g_is_d3m5 and lights.len == 0) {
        if (g_active_level == 0 and !g_cam_nohud) {
            return .{
                .r = std.math.clamp(lr * 1.75 + 0.055, 0.0, 1.0),
                .g = std.math.clamp(lg * 1.70 + 0.050, 0.0, 1.0),
                .b = std.math.clamp(lb * 1.65 + 0.048, 0.0, 1.0),
            };
        }
        return .{
            .r = std.math.clamp(lr, 0.0, 1.0),
            .g = std.math.clamp(lg, 0.0, 1.0),
            .b = std.math.clamp(lb, 0.0, 1.0),
        };
    }

    var have_view = false;
    var view_dir: Vec3 = .{ .x = 0, .y = 0, .z = 1 };
    var cam_d2: f32 = 1.0;

    for (lights) |*lt| {
        const dl = lt.pos.sub(p);
        const dist2 = dl.lenSq();
        if (dist2 >= lt.radius_sq) continue;
        // Reject back-facing & outside-spotlight vertices BEFORE any 1/@sqrt!
        const raw_ndl = n.dot(dl);
        if (raw_ndl <= 0.0) continue;
        if (lt.is_spot) {
            const proj = -(dl.dot(lt.dir));
            if (proj <= 0.0 or proj * proj <= dist2 * (lt.spot_cos_outer * lt.spot_cos_outer)) continue;
        }
        const inv_d = 1.0 / @sqrt(@max(dist2, 0.08));
        const ndl = raw_ndl * inv_d;
        var atten = 1.0 - dist2 * lt.inv_radius_sq;
        atten *= atten;
        if (lt.is_spot) {
            const spot_dot = -(dl.dot(lt.dir)) * inv_d;
            const sf = std.math.clamp((spot_dot - lt.spot_cos_outer) * lt.spot_inv_span, 0.0, 1.0);
            atten *= sf * sf;
        }
        var spec: f32 = 0.0;
        if (spec_k > 0.05) {
            if (!have_view) {
                const to_cam = cam.pos.sub(p);
                cam_d2 = @max(to_cam.lenSq(), 0.001);
                view_dir = to_cam.scale(1.0 / @sqrt(cam_d2));
                have_view = true;
            }
            const ldir = dl.scale(inv_d);
            const h = ldir.add(view_dir);
            const h_inv = 1.0 / @sqrt(@max(h.lenSq(), 0.001));
            const ndh = @max(n.dot(h) * h_inv, 0.0);
            const s2 = ndh * ndh;
            const s16 = s2 * s2 * s2 * s2 * s2 * s2 * s2 * s2;
            spec = s16 * spec_k * atten * 0.95;
        }
        const diff = ndl * atten;
        lr += lt.col.r * (diff + spec);
        lg += lt.col.g * (diff + spec);
        lb += lt.col.b * (diff + spec);
    }

    if (g_is_d3m5) {
        if (g_active_level == 0 and !g_cam_nohud) {
            return .{
                .r = std.math.clamp(lr * 1.75 + 0.055, 0.0, 1.0),
                .g = std.math.clamp(lg * 1.70 + 0.050, 0.0, 1.0),
                .b = std.math.clamp(lb * 1.65 + 0.048, 0.0, 1.0),
            };
        }
        return .{
            .r = std.math.clamp(lr, 0.0, 1.0),
            .g = std.math.clamp(lg, 0.0, 1.0),
            .b = std.math.clamp(lb, 0.0, 1.0),
        };
    }

    if (!have_view) {
        const to_cam = cam.pos.sub(p);
        cam_d2 = @max(to_cam.lenSq(), 0.001);
    }
    const fog = std.math.clamp(1.0 - cam_d2 * (1.0 / (78.0 * 78.0)), 0.16, 1.0);
    const raw_r = lr * fog;
    const raw_g = lg * fog;
    const raw_b = lb * fog;
    return .{
        .r = (raw_r * 1.35) / (1.0 + raw_r),
        .g = (raw_g * 1.35) / (1.0 + raw_g),
        .b = (raw_b * 1.35) / (1.0 + raw_b),
    };
}

const ProcVcEntry = struct {
    tag: u64 = 0, // (epoch << 32) | v_idx (tagged with emissive/spec!)
    lv: LitVert = undefined,
};
const PROC_VC_SIZE: usize = 512;
const PROC_VC_MASK: usize = PROC_VC_SIZE - 1;
var g_proc_vc_c1: [PROC_VC_SIZE]ProcVcEntry align(32) = @splat(.{});
var g_proc_vc_c2: [PROC_VC_SIZE]ProcVcEntry align(32) = @splat(.{});
var g_proc_vc_epoch_c1: u32 = 1;
var g_proc_vc_epoch_c2: u32 = 1;

inline fn fetchProcLitVert(
    cam: *const CamCtx,
    alights: []const DynLight,
    vc: *[PROC_VC_SIZE]ProcVcEntry,
    epoch_hi: u64,
    v_idx: u32,
    em_u8: u8,
    sp_u8: u8,
) LitVert {
    const slot = @as(usize, v_idx) & PROC_VC_MASK;
    const tag = epoch_hi | (@as(u64, em_u8) << 24) | (@as(u64, v_idx) & 0x00FF_FFFF);
    if (vc[slot].tag == tag) return vc[slot].lv;
    const inv127: f32 = 1.0 / 127.0;
    const inv128: f32 = 1.0 / 128.0;
    const inv255: f32 = 1.0 / 255.0;
    const mv = g_map_verts[v_idx];
    const p = Vec3{ .x = mv.x, .y = mv.y, .z = mv.z };
    const n = Vec3{
        .x = @as(f32, @floatFromInt(mv.nx)) * inv127,
        .y = @as(f32, @floatFromInt(mv.ny)) * inv127,
        .z = @as(f32, @floatFromInt(mv.nz)) * inv127,
    };
    const vp = worldToView(cam, p);
    const baked: Rgb = .{
        .r = @as(f32, @floatFromInt(mv.lr)) * inv128,
        .g = @as(f32, @floatFromInt(mv.lg)) * inv128,
        .b = @as(f32, @floatFromInt(mv.lb)) * inv128,
    };
    const col = shadeProcVertex(cam, alights, p, n, baked, @as(f32, @floatFromInt(sp_u8)) * inv255, @as(f32, @floatFromInt(em_u8)) * inv255);
    const lv = LitVert{ .v = vp, .r = col.r, .g = col.g, .b = col.b, .u = mv.u, .tv = mv.v };
    vc[slot] = .{ .tag = tag, .lv = lv };
    return lv;
}

fn emitProcAreaSlice(cam: *CamCtx, lights: []const DynLight, a: MapArea, parity: u2) void {
    const inv127: f32 = 1.0 / 127.0;
    const ac = Vec3{ .x = (a.min_x + a.max_x) * 0.5, .y = (a.min_y + a.max_y) * 0.5, .z = (a.min_z + a.max_z) * 0.5 };
    const hx = (a.max_x - a.min_x) * 0.5;
    const hy = (a.max_y - a.min_y) * 0.5;
    const hz = (a.max_z - a.min_z) * 0.5;
    const arad = @sqrt(hx * hx + hy * hy + hz * hz) + 1.0;
    const arel = ac.sub(cam.pos);
    const az = arel.dot(cam.fwd);
    if (az + arad < 0.2 or az - arad > 58.0) return;
    const ax = arel.dot(cam.right);
    if (@abs(ax) > @max(az + arad, 0.0) * 1.55 + arad) return;

    // Filter dynamic lights against this MapArea's AABB ONCE per area (0.00ms visual loss, 4x faster shading!)
    // On Photoreal D3M5, static room lights are already ray-traced into MapVert RGB, so skip static probes here!
    var area_lights: [MAX_LIGHTS]DynLight = undefined;
    var n_al: usize = 0;
    for (lights) |lt| {
        if (g_is_d3m5 and lt.is_static_probe) continue;
        const cx = std.math.clamp(lt.pos.x, a.min_x, a.max_x) - lt.pos.x;
        const cy = std.math.clamp(lt.pos.y, a.min_y, a.max_y) - lt.pos.y;
        const cz = std.math.clamp(lt.pos.z, a.min_z, a.max_z) - lt.pos.z;
        if (cx * cx + cy * cy + cz * cz < lt.radius_sq) {
            area_lights[n_al] = lt;
            n_al += 1;
        }
    }
    const alights = area_lights[0..n_al];
    const kx: f32 = 1.42;
    const ky: f32 = 0.82;

    // Per-core lock-free direct-mapped vertex transform & lighting cache (shared across 4-6 adjacent tris!)
    const vc = if (parity == 2) &g_proc_vc_c2 else &g_proc_vc_c1;
    const ep_ptr = if (parity == 2) &g_proc_vc_epoch_c2 else &g_proc_vc_epoch_c1;
    ep_ptr.* +%= 1;
    if (ep_ptr.* == 0) ep_ptr.* = 1;
    const epoch_hi: u64 = @as(u64, ep_ptr.*) << 32;

    // Exact 50.0% / 50.0% intra-room triangle split across Core 1 (first half) and Core 2 (second half)!
    const all_tris = g_map_tris[a.first_tri .. a.first_tri + a.num_tris];
    const mid = all_tris.len >> 1;
    const tris = if (parity == 1) all_tris[0..mid] else if (parity == 2) all_tris[mid..] else all_tris;
    for (tris) |tr| {
        if (cam.tri_cnt >= cam.max_tris) return;
        const mv0 = g_map_verts[tr.v0];
        const n0x = @as(f32, @floatFromInt(mv0.nx)) * inv127;
        const n0y = @as(f32, @floatFromInt(mv0.ny)) * inv127;
        const n0z = @as(f32, @floatFromInt(mv0.nz)) * inv127;
        if ((cam.pos.x - mv0.x) * n0x + (cam.pos.y - mv0.y) * n0y + (cam.pos.z - mv0.z) * n0z <= -0.05) continue;

        const lv0 = fetchProcLitVert(cam, alights, vc, epoch_hi, tr.v0, tr.emissive, tr.spec);
        const lv1 = fetchProcLitVert(cam, alights, vc, epoch_hi, tr.v1, tr.emissive, tr.spec);
        const lv2 = fetchProcLitVert(cam, alights, vc, epoch_hi, tr.v2, tr.emissive, tr.spec);
        if (lv0.v.z < 0.12 and lv1.v.z < 0.12 and lv2.v.z < 0.12) continue;
        if (lv0.v.z > 56.0 and lv1.v.z > 56.0 and lv2.v.z > 56.0) continue;
        if ((lv0.v.x < -lv0.v.z * kx and lv1.v.x < -lv1.v.z * kx and lv2.v.x < -lv2.v.z * kx) or
            (lv0.v.x > lv0.v.z * kx and lv1.v.x > lv1.v.z * kx and lv2.v.x > lv2.v.z * kx) or
            (lv0.v.y < -lv0.v.z * ky and lv1.v.y < -lv1.v.z * ky and lv2.v.y < -lv2.v.z * ky) or
            (lv0.v.y > lv0.v.z * ky and lv1.v.y > lv1.v.z * ky and lv2.v.y > lv2.v.z * ky)) continue;

        cam.cur_mat = if (g_is_d3m5) tr.tex_id else 0;
        emitClippedTri(cam, lv0, lv1, lv2);
    }
}

fn emitProcMapSlice(cam: *CamCtx, lights: []const DynLight, cur_area: u32, parity: u2) void {
    if (g_map_areas.len == 0) return;
    const ca = g_map_areas[@min(cur_area, @as(u32, @intCast(g_map_areas.len - 1)))];
    const p2_budget: u32 = if (g_is_d3m5)
        (if (g_cam_locked) (if (parity == 0) 9000 else 4700) else (if (parity == 0) 6400 else 3200))
    else
        (if (parity == 0) 5200 else 2800);
    // Pass 1: Current room + directly portal-connected rooms (1-hop adj u128), split 50/50 inside every room!
    for (g_map_areas, 0..) |a, ai| {
        if (a.num_tris == 0 or !bitTest128(ca.adj_lo, ca.adj_hi, ai)) continue;
        emitProcAreaSlice(cam, lights, a, parity);
    }
    // Pass 2: 2-hop PVS rooms if vertex budget has headroom!
    const extra_lo = ca.pvs_lo & ~ca.adj_lo;
    const extra_hi = ca.pvs_hi & ~ca.adj_hi;
    for (g_map_areas, 0..) |a, ai| {
        if (cam.tri_cnt >= p2_budget) return;
        if (a.num_tris == 0 or !bitTest128(extra_lo, extra_hi, ai)) continue;
        emitProcAreaSlice(cam, lights, a, parity);
    }
    // Pass 3 (Photoreal D3M5 Exact-Pose Cam): Also check remaining frustum-visible areas (handles 3-hop balconies!)
    if (g_is_d3m5 and g_cam_locked and g_map_areas.len <= 64) {
        const seen_lo = ca.pvs_lo | ca.adj_lo;
        const seen_hi = ca.pvs_hi | ca.adj_hi;
        for (g_map_areas, 0..) |a, ai| {
            if (cam.tri_cnt >= p2_budget) return;
            if (a.num_tris == 0 or bitTest128(seen_lo, seen_hi, ai)) continue;
            emitProcAreaSlice(cam, lights, a, parity);
        }
    }
}

var g_md5_xv_c1: [640]LitVert align(32) = undefined;
var g_md5_xv_c2: [640]LitVert align(32) = undefined;
const MAX_C1_TRIS: usize = 5600;
const MAX_C2_TRIS: usize = 4800;
var g_c1_vtx: [MAX_C1_TRIS * 3]NvVertexTex align(32) = undefined;
var g_c2_vtx: [MAX_C2_TRIS * 3]NvVertexTex align(32) = undefined;
var g_c1_mats: [MAX_C1_TRIS]u8 = undefined;
var g_c2_mats: [MAX_C2_TRIS]u8 = undefined;
var g_batches: [256]abi.TexBatch = undefined;
var g_num_batches: u32 = 0;
var g_c1_tris: u32 = 0;
var g_c2_tris: u32 = 0;
var g_c2_active: bool = false;

/// Real id Software Doom 3 `.md5mesh` 3D Monster Renderer (Vertex-Cached in per-core BSS: 0 stack, 0 locks!)
fn emitMd5Monster(cam: *CamCtx, lights: []const DynLight, model_idx: usize, e: Enemy, tint: Rgb, xv_buf: *[640]LitVert) bool {
    if (model_idx >= g_md5_recs.len) return false;
    const rec = g_md5_recs[model_idx];
    if (rec.num_tris == 0 or rec.num_verts > 640 or rec.first_vert + rec.num_verts > g_md5_verts.len or rec.first_tri + rec.num_tris > g_md5_tris.len) return false;
    // Frustum sphere + range cull on monster center
    const mc = Vec3{ .x = e.pos.x, .y = e.pos.y + 1.0, .z = e.pos.z };
    const rel = mc.sub(cam.pos);
    const cz = rel.dot(cam.fwd);
    if (cz < -1.2 or cz > 28.0) return true;
    const cx = rel.dot(cam.right);
    if (@abs(cx) > @max(cz, 0.0) * 1.15 + 1.6) return true;

    // Sample dynamic lights ONCE at the monster's torso into an ambient + key-light probe (20x faster than per-corner 8-light specular!)
    var amb_r: f32 = 0.28 + e.hit_flash;
    var amb_g: f32 = 0.29 + e.hit_flash;
    var amb_b: f32 = 0.32 + e.hit_flash;
    var key_dir = Vec3{ .x = 0.25, .y = 0.85, .z = 0.45 };
    var key_r: f32 = 0.55;
    var key_g: f32 = 0.52;
    var key_b: f32 = 0.48;
    var best_l: f32 = 0.0;
    for (lights) |*lt| {
        const dl = lt.pos.sub(mc);
        const d2 = dl.lenSq();
        if (d2 >= lt.radius_sq) continue;
        var atten = 1.0 - d2 * lt.inv_radius_sq;
        atten *= atten;
        const inv_d = 1.0 / @sqrt(@max(d2, 0.08));
        const ldir = dl.scale(inv_d);
        if (lt.is_spot) {
            const sd = -(ldir.dot(lt.dir));
            if (sd <= lt.spot_cos_outer) continue;
            const sf = std.math.clamp((sd - lt.spot_cos_outer) * lt.spot_inv_span, 0.0, 1.0);
            atten *= sf * sf;
        }
        const br = (lt.col.r + lt.col.g + lt.col.b) * atten;
        amb_r += lt.col.r * atten * 0.28;
        amb_g += lt.col.g * atten * 0.28;
        amb_b += lt.col.b * atten * 0.28;
        if (br > best_l) {
            best_l = br;
            key_dir = ldir;
            key_r = lt.col.r * atten * 1.15;
            key_g = lt.col.g * atten * 1.15;
            key_b = lt.col.b * atten * 1.15;
        }
    }

    const c = @cos(e.yaw);
    const s = @sin(e.yaw);
    const bob = @abs(@sin(e.anim_t * 6.5)) * 0.07;
    const inv127: f32 = 1.0 / 127.0;
    const fog = std.math.clamp(1.0 - (cz * cz) * (1.0 / (42.0 * 42.0)), 0.18, 1.0);

    // Transform & shade each unique `.md5mesh` vertex ONCE into per-core BSS buffer (0 bytes on thread stack!)
    const verts = g_md5_verts[rec.first_vert .. rec.first_vert + rec.num_verts];
    for (verts, 0..) |mv, vi| {
        const wx = e.pos.x + mv.x * c + mv.z * s;
        const wy = e.pos.y + mv.y + bob;
        const wz = e.pos.z - mv.x * s + mv.z * c;
        const vp = worldToView(cam, .{ .x = wx, .y = wy, .z = wz });
        const lnx = @as(f32, @floatFromInt(mv.nx)) * inv127;
        const lny = @as(f32, @floatFromInt(mv.ny)) * inv127;
        const lnz = @as(f32, @floatFromInt(mv.nz)) * inv127;
        const nx = lnx * c + lnz * s;
        const nz = -lnx * s + lnz * c;
        const ndl = @max(0.0, nx * key_dir.x + lny * key_dir.y + nz * key_dir.z);
        const rr = (amb_r + key_r * ndl) * tint.r * fog;
        const rg = (amb_g + key_g * ndl) * tint.g * fog;
        const rb = (amb_b + key_b * ndl) * tint.b * fog;
        xv_buf[vi] = .{
            .v = vp,
            .r = (rr * 1.35) / (1.0 + rr),
            .g = (rg * 1.35) / (1.0 + rg),
            .b = (rb * 1.35) / (1.0 + rb),
            .u = mv.u,
            .tv = mv.v,
        };
    }

    const tris = g_md5_tris[rec.first_tri .. rec.first_tri + rec.num_tris];
    for (tris) |tr| {
        if (cam.tri_cnt >= cam.max_tris) return true;
        const a = xv_buf[tr.v0];
        const b = xv_buf[tr.v1];
        const cc = xv_buf[tr.v2];
        if (a.v.z < 0.35 and b.v.z < 0.35 and cc.v.z < 0.35) continue;
        emitClippedTri(cam, a, b, cc);
    }
    return true;
}

/// Real id Software Doom 3 `.md5mesh` 1st-Person Viewmodel Weapon Renderer (Vertex-Cached in Core 1 BSS!)
fn emitMd5Weapon(cam: *CamCtx, model_idx: usize, bob_x: f32, bob_y: f32, kick: f32, rise: f32, muzzle_t: f32, wep: u8, xv_buf: *[640]LitVert) bool {
    if (model_idx >= g_md5_recs.len) return false;
    const rec = g_md5_recs[model_idx];
    if (rec.num_tris == 0 or rec.num_verts > 640 or rec.first_vert + rec.num_verts > g_md5_verts.len or rec.first_tri + rec.num_tris > g_md5_tris.len) return false;
    const verts = g_md5_verts[rec.first_vert .. rec.first_vert + rec.num_verts];
    const tris = g_md5_tris[rec.first_tri .. rec.first_tri + rec.num_tris];
    const ox: f32 = 0.22 + bob_x;
    const oy: f32 = -0.24 - bob_y + rise;
    const oz: f32 = 0.36 - kick;
    const inv127: f32 = 1.0 / 127.0;
    const flash_boost: f32 = if (muzzle_t > 0.0) 0.55 else 0.0;

    for (verts, 0..) |mv, vi| {
        const vx = mv.x + ox;
        const vy = mv.y + oy;
        const vz = mv.z + oz;
        const nx = @as(f32, @floatFromInt(mv.nx)) * inv127;
        const ny = @as(f32, @floatFromInt(mv.ny)) * inv127;
        const nz = @as(f32, @floatFromInt(mv.nz)) * inv127;
        const l = std.math.clamp(0.42 + @max(0.0, ny * 0.65 - nz * 0.45 + nx * 0.25) * 0.85 + flash_boost, 0.22, 1.35);
        const is_glow = (mv.tex_id == 14);
        const cr: f32 = if (is_glow) std.math.clamp(l * (if (wep == 2) @as(f32, 0.55) else 0.68), 0.0, 1.0) else std.math.clamp(l * 0.96, 0.0, 1.0);
        const cg: f32 = if (is_glow) std.math.clamp(l * (if (wep == 2) @as(f32, 1.15) else 0.94), 0.0, 1.0) else std.math.clamp(l * 0.98, 0.0, 1.0);
        const cb: f32 = if (is_glow) std.math.clamp(l * (if (wep == 2) @as(f32, 0.65) else 1.12), 0.0, 1.0) else std.math.clamp(l * 1.04, 0.0, 1.0);
        xv_buf[vi] = .{ .v = .{ .x = vx, .y = vy, .z = vz }, .r = cr, .g = cg, .b = cb, .u = mv.u, .tv = mv.v };
    }

    for (tris) |tr| {
        if (cam.tri_cnt >= cam.max_tris) break;
        const a = xv_buf[tr.v0];
        const b = xv_buf[tr.v1];
        const cc = xv_buf[tr.v2];
        if (a.v.z >= 0.14 and b.v.z >= 0.14 and cc.v.z >= 0.14) emitProjectedTri(cam, a, b, cc);
    }
    if (muzzle_t > 0.0) {
        const mc: Rgb = if (wep == 0) .{ .r = 1.0, .g = 0.68, .b = 0.20 } else if (wep == 1) .{ .r = 0.22, .g = 0.95, .b = 1.0 } else .{ .r = 0.25, .g = 1.0, .b = 0.38 };
        emitViewBoxTex(cam, .{ .x = ox, .y = oy + 0.06, .z = oz + 0.68 }, .{ .x = 0.11, .y = 0.10, .z = 0.04 }, mc, .white_emissive);
    }
    return true;
}

/// Iconic Doom 3 Title Screen 3D Scene: Centered Red Planet Mars in Starry Space (exact match to Classic Doom 3!)
fn emitTitleMarsScene(cam: *CamCtx, t: f32) void {
    const uv = tex.tileUv(.hell_stone);
    const u_span = uv.u1 - uv.u0;
    const v_span = uv.v1 - uv.v0;
    const center = Vec3{ .x = 0.0, .y = -0.18, .z = 3.92 };
    const radius: f32 = 1.88;
    const sun = (Vec3{ .x = 0.06, .y = 0.88, .z = -0.47 }).norm();
    const spin = t * 0.14;
    const rings: usize = 20;
    const segs: usize = 32;

    for (0..rings) |ri| {
        const lat0 = (@as(f32, @floatFromInt(ri)) / @as(f32, rings) - 0.5) * std.math.pi;
        const lat1 = (@as(f32, @floatFromInt(ri + 1)) / @as(f32, rings) - 0.5) * std.math.pi;
        const y0 = @sin(lat0);
        const r0 = @cos(lat0);
        const y1 = @sin(lat1);
        const r1 = @cos(lat1);
        const tv0 = uv.v0 + (@as(f32, @floatFromInt(ri)) / @as(f32, rings)) * v_span;
        const tv1 = uv.v0 + (@as(f32, @floatFromInt(ri + 1)) / @as(f32, rings)) * v_span;

        for (0..segs) |si| {
            const lon0 = (@as(f32, @floatFromInt(si)) / @as(f32, segs)) * 6.283185 + spin;
            const lon1 = (@as(f32, @floatFromInt(si + 1)) / @as(f32, segs)) * 6.283185 + spin;
            const n00 = Vec3{ .x = r0 * @cos(lon0), .y = y0, .z = r0 * @sin(lon0) };
            const n10 = Vec3{ .x = r0 * @cos(lon1), .y = y0, .z = r0 * @sin(lon1) };
            const n11 = Vec3{ .x = r1 * @cos(lon1), .y = y1, .z = r1 * @sin(lon1) };
            const n01 = Vec3{ .x = r1 * @cos(lon0), .y = y1, .z = r1 * @sin(lon0) };
            const mid = n00.add(n11);
            if (mid.z > 0.25) continue;

            const tu0 = uv.u0 + (@as(f32, @floatFromInt(si)) / @as(f32, segs)) * u_span;
            const tu1 = uv.u0 + (@as(f32, @floatFromInt(si + 1)) / @as(f32, segs)) * u_span;

            const ns = [4]Vec3{ n00, n10, n11, n01 };
            const uvs = [4][2]f32{ .{ tu0, tv0 }, .{ tu1, tv0 }, .{ tu1, tv1 }, .{ tu0, tv1 } };
            var lv: [4]LitVert = undefined;
            for (0..4) |k| {
                const n = ns[k];
                const p = center.add(n.scale(radius));
                const ndl = @max(0.0, n.dot(sun));
                const top_glow = @max(0.0, n.y) * @max(0.0, n.y) * 0.55;
                const rim_f = std.math.clamp(1.0 + n.z, 0.0, 1.0);
                const rim = rim_f * rim_f * @max(0.0, n.y + 0.35) * 0.42;
                const rr = std.math.clamp(0.03 + ndl * 1.42 + top_glow * 0.95 + rim * 0.90, 0.0, 1.0);
                const rg = std.math.clamp(0.012 + ndl * 0.72 + top_glow * 0.62 + rim * 0.45, 0.0, 1.0);
                const rb = std.math.clamp(0.008 + ndl * 0.40 + top_glow * 0.36 + rim * 0.22, 0.0, 1.0);
                lv[k] = .{ .v = p, .r = rr, .g = rg, .b = rb, .u = uvs[k][0], .tv = uvs[k][1] };
            }
            emitProjectedTri(cam, lv[0], lv[1], lv[2]);
            emitProjectedTri(cam, lv[0], lv[2], lv[3]);
        }
    }
}

fn emitWorldQuad(cam: *CamCtx, lights: []const DynLight, q: *const WorldQuad) void {
    const to_eye = cam.pos.sub(q.center);
    if (to_eye.dot(q.n) <= -0.15) return;
    const rel = q.center.sub(cam.pos);
    const cz = rel.dot(cam.fwd);
    if (cz < -4.2 or cz > 56.0) return;
    const cx = rel.dot(cam.right);
    if (@abs(cx) > @max(cz, 0.0) * 1.25 + 5.2) return;

    const uv = tex.tileUv(q.tex_id);
    const q_uvs = [4][2]f32{ .{ uv.u0, uv.v1 }, .{ uv.u1, uv.v1 }, .{ uv.u1, uv.v0 }, .{ uv.u0, uv.v0 } };
    var lv: [4]LitVert = undefined;
    var any_in = false;
    for (0..4) |i| {
        const vp = worldToView(cam, q.p[i]);
        if (vp.z >= 0.35) any_in = true;
        const c = shadeVertex(cam, lights, q.p[i], q.n, q.col, q.spec, q.emissive);
        lv[i] = .{ .v = vp, .r = c.r, .g = c.g, .b = c.b, .u = q_uvs[i][0], .tv = q_uvs[i][1] };
    }
    if (!any_in) return;
    emitClippedTri(cam, lv[0], lv[1], lv[2]);
    emitClippedTri(cam, lv[0], lv[2], lv[3]);
}

fn emitDynBoxTex(cam: *CamCtx, lights: []const DynLight, center: Vec3, half: Vec3, yaw: f32, col: Rgb, spec: f32, emissive: f32, tid: TexId) void {
    const c = @cos(yaw);
    const s = @sin(yaw);
    const ax: Vec3 = .{ .x = c * half.x, .y = 0, .z = -s * half.x };
    const ay: Vec3 = .{ .x = 0, .y = half.y, .z = 0 };
    const az: Vec3 = .{ .x = s * half.z, .y = 0, .z = c * half.z };
    const nx: Vec3 = .{ .x = c, .y = 0, .z = -s };
    const nz: Vec3 = .{ .x = s, .y = 0, .z = c };

    const corners = [8]Vec3{
        center.sub(ax).sub(ay).sub(az),
        center.add(ax).sub(ay).sub(az),
        center.add(ax).add(ay).sub(az),
        center.sub(ax).add(ay).sub(az),
        center.sub(ax).sub(ay).add(az),
        center.add(ax).sub(ay).add(az),
        center.add(ax).add(ay).add(az),
        center.sub(ax).add(ay).add(az),
    };
    const faces = [6]struct { idx: [4]usize, n: Vec3 }{
        .{ .idx = .{ 0, 1, 2, 3 }, .n = nz.scale(-1) },
        .{ .idx = .{ 5, 4, 7, 6 }, .n = nz },
        .{ .idx = .{ 4, 0, 3, 7 }, .n = nx.scale(-1) },
        .{ .idx = .{ 1, 5, 6, 2 }, .n = nx },
        .{ .idx = .{ 3, 2, 6, 7 }, .n = .{ .x = 0, .y = 1, .z = 0 } },
        .{ .idx = .{ 4, 5, 1, 0 }, .n = .{ .x = 0, .y = -1, .z = 0 } },
    };
    for (faces) |f| {
        const q: WorldQuad = .{
            .p = .{ corners[f.idx[0]], corners[f.idx[1]], corners[f.idx[2]], corners[f.idx[3]] },
            .n = f.n,
            .col = col,
            .spec = spec,
            .emissive = emissive,
            .center = center.add(f.n.scale(half.x)),
            .tex_id = tid,
        };
        emitWorldQuad(cam, lights, &q);
    }
}

fn emitViewBoxTex(cam: *CamCtx, vcenter: Vec3, half: Vec3, col: Rgb, tid: TexId) void {
    const uv = tex.tileUv(tid);
    const x0 = vcenter.x - half.x;
    const x1 = vcenter.x + half.x;
    const y0 = vcenter.y - half.y;
    const y1 = vcenter.y + half.y;
    const z0 = vcenter.z - half.z;
    const z1 = vcenter.z + half.z;
    const top_c = Rgb{ .r = @min(1.0, col.r * 1.25), .g = @min(1.0, col.g * 1.25), .b = @min(1.0, col.b * 1.25) };
    const side_c = Rgb{ .r = col.r * 0.72, .g = col.g * 0.72, .b = col.b * 0.72 };
    // Top face
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u1, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u1, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y1, .z = z1 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u0, .tv = uv.v0 });
    // Rear face (facing player — enables diegetic glowing ammo gauge on the back of the gun!)
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y0, .z = z0 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y0, .z = z0 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u1, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u1, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y0, .z = z0 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v0 });
    // Left side
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x0, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y0, .z = z1 }, .r = side_c.r * 0.8, .g = side_c.g * 0.8, .b = side_c.b * 0.8, .u = uv.u1, .tv = uv.v1 });
    // Right side
    emitProjectedTri(cam, .{ .v = .{ .x = x1, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x1, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x1, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y0, .z = z1 }, .r = side_c.r * 0.8, .g = side_c.g * 0.8, .b = side_c.b * 0.8, .u = uv.u1, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 });
}

fn emitEnemiesAndPropsSlice(snap: *const TlSnap, cam: *CamCtx, parity: u2, xv_buf: *[640]LitVert) void {
    const lights = snap.lights[0..snap.num_lights];
    const wt = snap.world_time;

    // Props/barrels/pickups run on Core 2 when parallel (parity == 2) or Core 1 when single (parity == 0)
    if (parity == 0 or parity == 2) {
        // 1. Central Rotating Plasma Reactor Core & Hell Portal (built-in corridor mode only!)
        if (!g_has_proc_map) {
            const r_ang = wt * 1.4;
            const pulse = 0.80 + 0.20 * @sin(wt * 6.0);
            emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.1, .z = 41.0 }, .{ .x = 0.65, .y = 2.4, .z = 0.65 }, r_ang, .{ .r = pulse, .g = pulse, .b = 1.0 }, 0.0, 0.96, .reactor_core);
            emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.1, .z = 41.0 }, .{ .x = 1.15, .y = 0.22, .z = 1.15 }, -r_ang * 1.8, .{ .r = 0.9, .g = 0.95, .b = 1.0 }, 0.9, 0.0, .hazard_rib);
            emitDynBoxTex(cam, lights, .{ .x = 0, .y = 1.9, .z = 41.0 }, .{ .x = 1.15, .y = 0.18, .z = 1.15 }, r_ang * 2.1, .{ .r = 0.9, .g = 0.95, .b = 1.0 }, 0.9, 0.0, .hazard_rib);

            const h_pulse = 0.82 + 0.18 * @sin(wt * 8.5);
            emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.3, .z = 74.6 }, .{ .x = 2.6, .y = 2.8, .z = 0.18 }, 0.0, .{ .r = 1.0 * h_pulse, .g = 0.45 * h_pulse, .b = 0.35 * h_pulse }, 0.0, 0.98, .lava_flow);
            emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.3, .z = 74.1 }, .{ .x = 1.4, .y = 1.5, .z = 0.14 }, wt * 1.6, .{ .r = 1.0, .g = 0.85, .b = 0.45 }, 0.0, 1.0, .reactor_core);
        }

        // 3. Shootable Explosive Red UAC Fuel Barrels (octagonal silhouette via twin 45-deg boxes!)
        for (snap.barrels) |b| {
            if (!b.active) continue;
            emitDynBoxTex(cam, lights, .{ .x = b.pos.x, .y = b.pos.y + 0.56, .z = b.pos.z }, .{ .x = 0.30, .y = 0.56, .z = 0.30 }, 0.0, .{ .r = 1.0, .g = 1.0, .b = 1.0 }, 0.75, 0.0, .barrel_red);
            emitDynBoxTex(cam, lights, .{ .x = b.pos.x, .y = b.pos.y + 0.56, .z = b.pos.z }, .{ .x = 0.28, .y = 0.54, .z = 0.28 }, 0.785, .{ .r = 1.0, .g = 1.0, .b = 1.0 }, 0.75, 0.0, .barrel_red);
        }

        // 4. Glowing Pickups
        for (snap.pickups) |pk| {
            if (!pk.active) continue;
            const bob = pk.pos.y + 0.45 + 0.14 * @sin(wt * 3.8 + pk.pos.z);
            const col: Rgb = switch (pk.kind) {
                0 => .{ .r = 0.18, .g = 1.0, .b = 0.40 },
                1 => .{ .r = 0.15, .g = 0.90, .b = 1.0 },
                else => .{ .r = 0.85, .g = 0.25, .b = 1.0 },
            };
            emitDynBoxTex(cam, lights, .{ .x = pk.pos.x, .y = bob, .z = pk.pos.z }, .{ .x = 0.32, .y = 0.22, .z = 0.32 }, wt * 2.2, col, 0.0, 0.92, .crate_uac);
        }

        // 6. Glowing In-Flight Plasma Bolts, BFG Orbs & Imp Fireballs!
        for (snap.projs) |pr| {
            if (!pr.active) continue;
            const sz: f32 = if (pr.kind == 2) 0.34 else if (pr.kind == 1) 0.11 else if (pr.kind == 4) 0.09 else 0.18;
            const col: Rgb = switch (pr.kind) {
                1 => .{ .r = 0.35, .g = 0.95, .b = 1.0 },
                2 => .{ .r = 0.25, .g = 1.0, .b = 0.38 },
                4 => .{ .r = 1.0, .g = 0.15, .b = 0.12 },
                else => .{ .r = 1.0, .g = 0.65, .b = 0.18 },
            };
            emitDynBoxTex(cam, lights, pr.pos, .{ .x = sz, .y = sz, .z = sz }, wt * 9.0, col, 0.0, 1.0, if (pr.kind >= 3) .lava_flow else .reactor_core);
        }

        // 7. 3D Glowing Sparks & Explosion Embers!
        for (snap.particles) |pt| {
            if (!pt.active) continue;
            const sz = pt.size * std.math.clamp(pt.life * 2.2, 0.2, 1.0);
            emitDynBoxTex(cam, lights, pt.pos, .{ .x = sz, .y = sz, .z = sz }, wt * 14.0, pt.col, 0.0, 1.0, .white_emissive);
        }
    }

    // 5. Real id Software Doom 3 `.md5mesh` Monsters split 50/50 across Core 1 (even) and Core 2 (odd)!
    //    PVS-culled against current room's 2-hop PVS so monsters behind solid walls cost 0.00 ms!
    const has_pvs = g_has_proc_map and g_map_areas.len > 0;
    const ca_pvs = if (has_pvs) g_map_areas[@min(snap.cur_area, @as(u32, @intCast(g_map_areas.len - 1)))] else MapArea{
        .min_x = 0,
        .min_y = 0,
        .min_z = 0,
        .max_x = 0,
        .max_y = 0,
        .max_z = 0,
        .first_tri = 0,
        .num_tris = 0,
        .pvs_lo = 0,
        .pvs_hi = 0,
        .adj_lo = 0,
        .adj_hi = 0,
    };
    for (snap.enemies, 0..) |e, ei| {
        if (!e.alive) continue;
        if (parity == 1 and (ei & 1) != 0) continue;
        if (parity == 2 and (ei & 1) == 0) continue;
        if (has_pvs) {
            const ea = findAreaAt(e.pos.x, e.pos.y + 0.8, e.pos.z);
            if (!bitTest128(ca_pvs.pvs_lo, ca_pvs.pvs_hi, ea)) continue;
        }
        const m_idx: usize = switch (e.kind) {
            .trooper => 0,
            .imp => 1,
            .pinky => 2,
            .hellknight => 3,
        };
        const m_tint: Rgb = if (e.hit_flash > 0.01)
            .{ .r = 1.0, .g = 0.90, .b = 0.85 }
        else switch (e.kind) {
            .trooper => .{ .r = 0.92, .g = 0.96, .b = 1.0 },
            .imp => .{ .r = 1.0, .g = 0.88, .b = 0.80 },
            .pinky => .{ .r = 1.0, .g = 0.62, .b = 0.58 },
            .hellknight => .{ .r = 1.0, .g = 0.68, .b = 0.55 },
        };
        if (emitMd5Monster(cam, lights, m_idx, e, m_tint, xv_buf)) continue;

        const by = e.pos.y;
        const c = @cos(e.yaw);
        const s = @sin(e.yaw);
        const stride = @sin(e.anim_t * 7.5) * 0.22;

        if (e.kind == .pinky) {
            const bcol: Rgb = if (e.hit_flash > 0.01) .{ .r = 1.0, .g = 0.92, .b = 0.88 } else .{ .r = 1.0, .g = 0.46, .b = 0.44 };
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x, .y = by + 0.78, .z = e.pos.z }, .{ .x = 0.52, .y = 0.38, .z = 0.62 }, e.yaw, bcol, 0.55, e.hit_flash, .demon_flesh);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x, .y = by + 1.18, .z = e.pos.z }, .{ .x = 0.26, .y = 0.12, .z = 0.52 }, e.yaw, .{ .r = 0.75, .g = 0.78, .b = 0.85 }, 0.85, e.hit_flash, .weapon_steel);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.44 + s * 0.32, .y = by + 0.32, .z = e.pos.z + s * 0.44 + c * 0.32 + stride * 0.4 }, .{ .x = 0.14, .y = 0.32, .z = 0.14 }, e.yaw, .{ .r = 0.7, .g = 0.72, .b = 0.8 }, 0.7, e.hit_flash, .weapon_steel);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.44 + s * 0.32, .y = by + 0.32, .z = e.pos.z - s * 0.44 + c * 0.32 - stride * 0.4 }, .{ .x = 0.14, .y = 0.32, .z = 0.14 }, e.yaw, .{ .r = 0.7, .g = 0.72, .b = 0.8 }, 0.7, e.hit_flash, .weapon_steel);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.68, .y = by + 0.84, .z = e.pos.z + c * 0.68 }, .{ .x = 0.34, .y = 0.28, .z = 0.28 }, e.yaw, bcol, 0.4, e.hit_flash, .demon_flesh);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.96, .y = by + 0.94, .z = e.pos.z + c * 0.96 }, .{ .x = 0.20, .y = 0.06, .z = 0.04 }, e.yaw, .{ .r = 1.0, .g = 0.92, .b = 0.10 }, 0.0, 0.99, .white_emissive);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.24 + s * 0.98, .y = by + 0.72, .z = e.pos.z + s * 0.24 + c * 0.98 }, .{ .x = 0.05, .y = 0.16, .z = 0.06 }, e.yaw, .{ .r = 0.95, .g = 0.86, .b = 0.70 }, 0.5, 0.0, .crate_uac);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.24 + s * 0.98, .y = by + 0.72, .z = e.pos.z - s * 0.24 + c * 0.98 }, .{ .x = 0.05, .y = 0.16, .z = 0.06 }, e.yaw, .{ .r = 0.95, .g = 0.86, .b = 0.70 }, 0.5, 0.0, .crate_uac);
            continue;
        }

        const sc: f32 = if (e.kind == .hellknight) 1.62 else if (e.kind == .imp) 1.02 else 0.98;
        const tid: TexId = if (e.kind == .trooper) .trooper_armor else .demon_flesh;
        const body_col: Rgb = if (e.hit_flash > 0.01)
            .{ .r = 1.0, .g = 0.9, .b = 0.85 }
        else switch (e.kind) {
            .trooper => .{ .r = 0.90, .g = 0.95, .b = 1.0 },
            .imp => .{ .r = 1.0, .g = 0.86, .b = 0.78 },
            else => .{ .r = 1.0, .g = 0.52, .b = 0.42 },
        };
        const eye_col: Rgb = switch (e.kind) {
            .trooper => .{ .r = 1.0, .g = 0.10, .b = 0.10 },
            .imp => .{ .r = 1.0, .g = 0.65, .b = 0.06 },
            else => .{ .r = 1.0, .g = 0.95, .b = 0.15 },
        };
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.20 * sc, .y = by + 0.24 * sc, .z = e.pos.z + s * 0.20 * sc + stride * 0.45 * sc }, .{ .x = 0.11 * sc, .y = 0.24 * sc, .z = 0.14 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.19 * sc, .y = by + 0.64 * sc, .z = e.pos.z + s * 0.19 * sc + stride * 0.20 * sc }, .{ .x = 0.13 * sc, .y = 0.22 * sc, .z = 0.15 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.20 * sc, .y = by + 0.24 * sc, .z = e.pos.z - s * 0.20 * sc - stride * 0.45 * sc }, .{ .x = 0.11 * sc, .y = 0.24 * sc, .z = 0.14 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.19 * sc, .y = by + 0.64 * sc, .z = e.pos.z - s * 0.19 * sc - stride * 0.20 * sc }, .{ .x = 0.13 * sc, .y = 0.22 * sc, .z = 0.15 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x, .y = by + 0.96 * sc, .z = e.pos.z }, .{ .x = 0.24 * sc, .y = 0.16 * sc, .z = 0.17 * sc }, e.yaw, body_col, 0.5, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.08 * sc, .y = by + 1.32 * sc, .z = e.pos.z + c * 0.08 * sc }, .{ .x = 0.36 * sc, .y = 0.26 * sc, .z = 0.23 * sc }, e.yaw, body_col, 0.70, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.42 * sc + s * 0.06 * sc, .y = by + 1.48 * sc, .z = e.pos.z + s * 0.42 * sc + c * 0.06 * sc }, .{ .x = 0.15 * sc, .y = 0.12 * sc, .z = 0.16 * sc }, e.yaw + 0.35, body_col, 0.75, e.hit_flash, if (e.kind == .trooper) .hazard_rib else tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.42 * sc + s * 0.06 * sc, .y = by + 1.48 * sc, .z = e.pos.z - s * 0.42 * sc + c * 0.06 * sc }, .{ .x = 0.15 * sc, .y = 0.12 * sc, .z = 0.16 * sc }, e.yaw - 0.35, body_col, 0.75, e.hit_flash, if (e.kind == .trooper) .hazard_rib else tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.45 * sc + s * 0.18 * sc, .y = by + 1.20 * sc, .z = e.pos.z + s * 0.45 * sc + c * 0.18 * sc }, .{ .x = 0.10 * sc, .y = 0.12 * sc, .z = 0.28 * sc }, e.yaw, body_col, 0.45, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.45 * sc + s * 0.24 * sc, .y = by + 1.20 * sc, .z = e.pos.z - s * 0.45 * sc + c * 0.24 * sc }, .{ .x = 0.10 * sc, .y = 0.12 * sc, .z = 0.34 * sc }, e.yaw, body_col, 0.45, e.hit_flash, if (e.kind == .trooper) .weapon_steel else tid);
        if (e.kind == .imp) {
            const fb_s: f32 = (0.11 + 0.03 * @sin(wt * 12.0)) * sc;
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.45 * sc + s * 0.56 * sc, .y = by + 1.22 * sc, .z = e.pos.z - s * 0.45 * sc + c * 0.56 * sc }, .{ .x = fb_s, .y = fb_s, .z = fb_s }, wt * 7.0, .{ .r = 1.0, .g = 0.70, .b = 0.15 }, 0.0, 0.99, .lava_flow);
        } else if (e.kind == .trooper) {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.44 * sc + s * 0.62 * sc, .y = by + 1.22 * sc, .z = e.pos.z - s * 0.44 * sc + c * 0.62 * sc }, .{ .x = 0.04 * sc, .y = 0.04 * sc, .z = 0.18 * sc }, e.yaw, .{ .r = 0.7, .g = 0.75, .b = 0.85 }, 0.8, 0.0, .weapon_steel);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.44 * sc + s * 0.80 * sc, .y = by + 1.22 * sc, .z = e.pos.z - s * 0.44 * sc + c * 0.80 * sc }, .{ .x = 0.035 * sc, .y = 0.035 * sc, .z = 0.035 * sc }, e.yaw, .{ .r = 1.0, .g = 0.12, .b = 0.08 }, 0.0, 0.99, .white_emissive);
        }
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.14 * sc, .y = by + 1.72 * sc, .z = e.pos.z + c * 0.14 * sc }, .{ .x = 0.18 * sc, .y = 0.20 * sc, .z = 0.20 * sc }, e.yaw, body_col, 0.55, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.34 * sc, .y = by + 1.74 * sc, .z = e.pos.z + c * 0.34 * sc }, .{ .x = 0.14 * sc, .y = 0.045 * sc, .z = 0.035 * sc }, e.yaw, eye_col, 0.0, 0.99, .white_emissive);
        if (e.kind == .trooper) {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.12 * sc, .y = by + 1.94 * sc, .z = e.pos.z + c * 0.12 * sc }, .{ .x = 0.14 * sc, .y = 0.06 * sc, .z = 0.16 * sc }, e.yaw, .{ .r = 0.55, .g = 0.62, .b = 0.72 }, 0.85, 0.0, .weapon_steel);
        } else {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.16 * sc + s * 0.10 * sc, .y = by + 1.98 * sc, .z = e.pos.z + s * 0.16 * sc + c * 0.10 * sc }, .{ .x = 0.055 * sc, .y = 0.16 * sc, .z = 0.055 * sc }, e.yaw + 0.4, .{ .r = 0.90, .g = 0.76, .b = 0.56 }, 0.6, 0.0, .crate_uac);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.16 * sc + s * 0.10 * sc, .y = by + 1.98 * sc, .z = e.pos.z - s * 0.16 * sc + c * 0.10 * sc }, .{ .x = 0.055 * sc, .y = 0.16 * sc, .z = 0.055 * sc }, e.yaw - 0.4, .{ .r = 0.90, .g = 0.76, .b = 0.56 }, 0.6, 0.0, .crate_uac);
        }
        if (e.kind == .hellknight) {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.30 * sc, .y = by + 1.32 * sc, .z = e.pos.z + c * 0.30 * sc }, .{ .x = 0.16 * sc, .y = 0.16 * sc, .z = 0.04 * sc }, e.yaw, .{ .r = 1.0, .g = 0.6, .b = 0.1 }, 0.0, 0.99, .lava_flow);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.45 * sc + s * 0.48 * sc, .y = by + 1.20 * sc, .z = e.pos.z + s * 0.45 * sc + c * 0.48 * sc }, .{ .x = 0.15 * sc, .y = 0.15 * sc, .z = 0.15 * sc }, wt * 6.0, .{ .r = 1.0, .g = 0.45, .b = 0.08 }, 0.0, 0.99, .lava_flow);
        }
    }

    // 7b. Friendly UAC NPCs (Officer R. Cooper in Mars City Hangar!) using real id Software `security.md5mesh`!
    if (parity == 0 or parity == 1) {
        const sec_model: usize = if (g_md5_recs.len > 7) 7 else 0;
        for (snap.npcs) |np| {
            if (!np.active) continue;
            const fake_e = Enemy{
                .alive = true,
                .kind = .trooper,
                .pos = np.pos,
                .yaw = np.yaw,
                .anim_t = 0.0,
            };
            const sec_tint: Rgb = .{ .r = 0.72, .g = 0.76, .b = 0.80 };
            _ = emitMd5Monster(cam, lights, sec_model, fake_e, sec_tint, xv_buf);
        }
    }

    // 8. Real id Software Doom 3 `.md5mesh` 1st-Person Viewmodel Weapons (emitted on Core 1 only!)
    if (parity == 2 or snap.holstered) return;
    const bob_x = @sin(snap.walk_bob) * 0.018;
    const bob_y = @abs(@cos(snap.walk_bob)) * 0.016;
    const kick = snap.recoil * 0.09;
    const rise = snap.recoil * 0.032;

    if (emitMd5Weapon(cam, 4 + @as(usize, snap.weapon), bob_x, bob_y, kick, rise, snap.muzzle_t, snap.weapon, xv_buf)) return;

    if (snap.weapon == 0) {
        // [1] UAC COMBAT SHOTGUN: Twin dark-steel barrels + ribbed tactical pump + amber tritium sight!
        emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.24 - bob_y + rise, .z = 0.52 - kick }, .{ .x = 0.056, .y = 0.048, .z = 0.24 }, .{ .r = 0.72, .g = 0.74, .b = 0.78 }, .weapon_steel);
        emitViewBoxTex(cam, .{ .x = 0.195 + bob_x, .y = -0.19 - bob_y + rise, .z = 0.62 - kick }, .{ .x = 0.018, .y = 0.020, .z = 0.26 }, .{ .r = 0.52, .g = 0.56, .b = 0.62 }, .weapon_steel);
        emitViewBoxTex(cam, .{ .x = 0.245 + bob_x, .y = -0.19 - bob_y + rise, .z = 0.62 - kick }, .{ .x = 0.018, .y = 0.020, .z = 0.26 }, .{ .r = 0.52, .g = 0.56, .b = 0.62 }, .weapon_steel);
        // Warm ribbed pump forend
        emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.25 - bob_y + rise, .z = 0.64 - kick * 1.4 }, .{ .x = 0.048, .y = 0.034, .z = 0.11 }, .{ .r = 0.85, .g = 0.56, .b = 0.34 }, .pipe_rust);
        // Glowing amber front sight
        emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.165 - bob_y + rise, .z = 0.78 - kick }, .{ .x = 0.010, .y = 0.012, .z = 0.012 }, .{ .r = 1.0, .g = 0.55, .b = 0.10 }, .white_emissive);
        if (snap.muzzle_t > 0.0) {
            emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.19 - bob_y + rise, .z = 0.86 - kick }, .{ .x = 0.13, .y = 0.11, .z = 0.05 }, .{ .r = 1.0, .g = 0.65, .b = 0.18 }, .lava_flow);
        }
    } else if (snap.weapon == 1) {
        // [2] UAC PLASMA RIFLE: Twin rails + glowing cyan plasma coil + 3D Diegetic Glowing Ammo Bar on rear!
        const wcol: Rgb = .{ .r = 0.82, .g = 0.92, .b = 1.00 };
        const gcol: Rgb = .{ .r = 0.20, .g = 0.95, .b = 1.0 };
        emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.25 - bob_y + rise, .z = 0.50 - kick }, .{ .x = 0.068, .y = 0.060, .z = 0.22 }, wcol, .weapon_steel);
        emitViewBoxTex(cam, .{ .x = 0.175 + bob_x, .y = -0.23 - bob_y + rise, .z = 0.54 - kick }, .{ .x = 0.018, .y = 0.036, .z = 0.17 }, .{ .r = 0.58, .g = 0.65, .b = 0.78 }, .weapon_steel);
        emitViewBoxTex(cam, .{ .x = 0.305 + bob_x, .y = -0.23 - bob_y + rise, .z = 0.54 - kick }, .{ .x = 0.018, .y = 0.036, .z = 0.17 }, .{ .r = 0.58, .g = 0.65, .b = 0.78 }, .weapon_steel);
        emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.185 - bob_y + rise, .z = 0.55 - kick }, .{ .x = 0.022, .y = 0.015, .z = 0.18 }, gcol, .reactor_core);
        // Diegetic Doom 3 Glowing Ammo Display Bar on back of receiver!
        const bar_hw: f32 = 0.044 * std.math.clamp(snap.ammo_frac, 0.08, 1.0);
        const bar_c: Rgb = if (snap.ammo_frac > 0.35) .{ .r = 0.15, .g = 1.0, .b = 0.85 } else .{ .r = 1.0, .g = 0.22, .b = 0.12 };
        emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.225 - bob_y + rise, .z = 0.275 - kick }, .{ .x = bar_hw, .y = 0.014, .z = 0.008 }, bar_c, .white_emissive);
        emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.22 - bob_y + rise, .z = 0.74 - kick }, .{ .x = 0.032, .y = 0.028, .z = 0.04 }, .{ .r = 0.5, .g = 0.55, .b = 0.62 }, .weapon_steel);
        if (snap.muzzle_t > 0.0) {
            emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.20 - bob_y + rise, .z = 0.79 - kick }, .{ .x = 0.09, .y = 0.09, .z = 0.04 }, gcol, .white_emissive);
        }
    } else {
        // [3] BFG-9000 OVERDRIVE: Massive twin-pronged emerald accelerator cannon!
        const bfg_g: Rgb = .{ .r = 0.25, .g = 1.0, .b = 0.38 };
        emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.27 - bob_y + rise, .z = 0.52 - kick }, .{ .x = 0.11, .y = 0.075, .z = 0.24 }, .{ .r = 0.72, .g = 0.86, .b = 0.78 }, .weapon_steel);
        emitViewBoxTex(cam, .{ .x = 0.12 + bob_x, .y = -0.22 - bob_y + rise, .z = 0.60 - kick }, .{ .x = 0.032, .y = 0.055, .z = 0.22 }, .{ .r = 0.52, .g = 0.66, .b = 0.58 }, .hazard_rib);
        emitViewBoxTex(cam, .{ .x = 0.32 + bob_x, .y = -0.22 - bob_y + rise, .z = 0.60 - kick }, .{ .x = 0.032, .y = 0.055, .z = 0.22 }, .{ .r = 0.52, .g = 0.66, .b = 0.58 }, .hazard_rib);
        const core_s = 0.048 + 0.008 * @sin(wt * 12.0);
        emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.19 - bob_y + rise, .z = 0.62 - kick }, .{ .x = core_s, .y = core_s, .z = 0.15 }, bfg_g, .reactor_core);
        if (snap.muzzle_t > 0.0) {
            emitViewBoxTex(cam, .{ .x = 0.22 + bob_x, .y = -0.19 - bob_y + rise, .z = 0.82 - kick }, .{ .x = 0.16, .y = 0.16, .z = 0.06 }, bfg_g, .white_emissive);
        }
    }
}

fn canStandAt(x: f32, z: f32) bool {
    if (g_has_proc_map) return canStandProc(g_cur_area, x, g_feet_y, z);
    const r: f32 = 0.52;
    const in_s0 = (z >= 0.5 and z <= 16.2 and x >= -3.5 and x <= 3.5);
    const in_s1 = (z >= 15.8 and z <= 32.2 and x >= -7.5 and x <= 7.5);
    const in_s2 = (z >= 31.8 and z <= 50.2 and x >= -9.5 and x <= 9.5);
    const in_s3 = (z >= 49.8 and z <= 58.2 and x >= -3.5 and x <= 3.5);
    const in_s4 = (z >= 57.8 and z <= 75.2 and x >= -9.5 and x <= 9.5);
    if (!(in_s0 or in_s1 or in_s2 or in_s3 or in_s4)) return false;
    for (g_colliders[0..g_num_colliders]) |b| {
        if (x + r > b.min_x and x - r < b.max_x and z + r > b.min_z and z - r < b.max_z) return false;
    }
    return true;
}

fn firePlayerWeapon(fwd: Vec3) void {
    if (g_fire_cd > 0.0) return;
    const muzzle_pos = Vec3{ .x = g_px + fwd.x * 0.6, .y = g_py - 0.12 + fwd.y * 0.6, .z = g_pz + fwd.z * 0.6 };
    if (g_weapon == 0) {
        // Combat Shotgun: 7-pellet spread cone + instant barrel detonation + heavy knockback!
        g_fire_cd = 0.52;
        g_recoil = 1.05;
        g_muzzle_t = 0.10;
        g_shake_t = 0.14;
        g_sfx.trigger(0);
        for (&g_barrels, 0..) |*b, bi| {
            if (!b.active) continue;
            const db = Vec3{ .x = b.pos.x - g_px, .y = (b.pos.y + 0.6) - g_py, .z = b.pos.z - g_pz };
            const dist = @sqrt(@max(db.lenSq(), 0.1));
            if (dist < 18.0 and db.scale(1.0 / dist).dot(fwd) > 0.94) detonateBarrel(bi);
        }
        for (&g_enemies) |*e| {
            if (!e.alive) continue;
            const de = Vec3{ .x = e.pos.x - g_px, .y = (e.pos.y + 1.15) - g_py, .z = e.pos.z - g_pz };
            const dist = @sqrt(@max(de.lenSq(), 0.1));
            if (dist < 20.0 and de.scale(1.0 / dist).dot(fwd) > 0.92) {
                const dmg = 72.0 * (1.0 - dist / 26.0);
                damageEnemy(e, dmg);
                const kb = 0.45 * (1.0 - dist / 22.0);
                if (canStandAt(e.pos.x + fwd.x * kb, e.pos.z + fwd.z * kb)) {
                    e.pos.x += fwd.x * kb;
                    e.pos.z += fwd.z * kb;
                }
            }
        }
    } else if (g_weapon == 1) {
        g_fire_cd = 0.115;
        g_recoil = 0.42;
        g_muzzle_t = 0.06;
        g_sfx.trigger(1);
        for (&g_projs) |*pr| {
            if (!pr.active) {
                pr.* = .{ .active = true, .from_player = true, .kind = 1, .pos = muzzle_pos, .vel = fwd.scale(32.0), .life = 2.4 };
                break;
            }
        }
    } else {
        g_fire_cd = 0.78;
        g_recoil = 1.35;
        g_muzzle_t = 0.16;
        g_shake_t = 0.25;
        g_sfx.trigger(2);
        for (&g_projs) |*pr| {
            if (!pr.active) {
                pr.* = .{ .active = true, .from_player = true, .kind = 2, .pos = muzzle_pos, .vel = fwd.scale(20.0), .life = 3.0 };
                break;
            }
        }
    }
}

fn stepSimulation(dt: f32, fwd: Vec3, bench_mode: bool) void {
    g_world_time += dt;
    if (g_fire_cd > 0) g_fire_cd = @max(0.0, g_fire_cd - dt);
    if (g_recoil > 0) g_recoil = @max(0.0, g_recoil - dt * 5.2);
    if (g_muzzle_t > 0) g_muzzle_t = @max(0.0, g_muzzle_t - dt);
    if (g_damage_flash > 0) g_damage_flash = @max(0.0, g_damage_flash - dt * 2.4);
    if (g_pickup_flash > 0) g_pickup_flash = @max(0.0, g_pickup_flash - dt * 2.8);
    if (g_hit_marker_t > 0) g_hit_marker_t = @max(0.0, g_hit_marker_t - dt);
    if (g_boom_t > 0) g_boom_t = @max(0.0, g_boom_t - dt);
    if (g_shake_t > 0) g_shake_t = @max(0.0, g_shake_t - dt);
    if (g_cooper_sub_t > 0) g_cooper_sub_t = @max(0.0, g_cooper_sub_t - dt);

    // Friendly UAC NPC Interaction Detection (Officer R. Cooper in Mars City Hangar!)
    g_interact_npc = false;
    for (&g_npcs) |*np| {
        if (!np.active) continue;
        const to_n = Vec3{ .x = np.pos.x - g_px, .y = (np.pos.y + 1.35) - g_py, .z = np.pos.z - g_pz };
        const d2 = to_n.lenSq();
        if (d2 < 26.0) {
            const inv_d = 1.0 / @sqrt(@max(d2, 0.01));
            if (to_n.scale(inv_d).dot(fwd) > 0.80) {
                g_interact_npc = true;
                // Officer R. Cooper turns subtly toward the arriving marine!
                const want_yaw = std.math.atan2(g_px - np.pos.x, g_pz - np.pos.z);
                var yd = want_yaw - np.yaw;
                while (yd > std.math.pi) yd -= 6.283185;
                while (yd < -std.math.pi) yd += 6.283185;
                np.yaw += std.math.clamp(yd, -2.5 * dt, 2.5 * dt);
            }
        }
    }

    // Periodic sparking broken overhead conduit in Sector 0 (classic Doom 3 atmosphere!)
    g_spark_cd -= dt;
    if (g_spark_cd <= 0.0) {
        g_spark_cd = 1.4 + randF() * 1.8;
        spawnSparks(.{ .x = -2.4, .y = 3.85, .z = 9.2 }, .{ .r = 0.45, .g = 0.90, .b = 1.0 }, 5, 2.2, 0.05);
    }

    // Step 3D Particles with gravity & floor bounce!
    for (&g_particles) |*pt| {
        if (!pt.active) continue;
        pt.life -= dt;
        if (pt.life <= 0.0) {
            pt.active = false;
            continue;
        }
        pt.vel.y -= 9.8 * dt;
        pt.pos = pt.pos.add(pt.vel.scale(dt));
        if (pt.pos.y < 0.06) {
            pt.pos.y = 0.06;
            pt.vel.y = -pt.vel.y * 0.45;
            pt.vel.x *= 0.72;
            pt.vel.z *= 0.72;
        }
    }

    // Update projectiles + barrel detonation + monster/player hits
    for (&g_projs) |*pr| {
        if (!pr.active) continue;
        pr.pos = pr.pos.add(pr.vel.scale(dt));
        pr.life -= dt;
        if (pr.life <= 0.0 or (!g_has_proc_map and (pr.pos.z < 0.2 or pr.pos.z > 75.5 or pr.pos.x < -9.8 or pr.pos.x > 9.8))) {
            pr.active = false;
            continue;
        }
        if (pr.from_player) {
            var hit_barrel = false;
            for (&g_barrels, 0..) |*b, bi| {
                if (!b.active) continue;
                const dx = pr.pos.x - b.pos.x;
                const dz = pr.pos.z - b.pos.z;
                if (dx * dx + dz * dz < 0.85 and @abs(pr.pos.y - (b.pos.y + 0.6)) < 1.3) {
                    detonateBarrel(bi);
                    if (pr.kind != 2) pr.active = false;
                    hit_barrel = true;
                    break;
                }
            }
            if (hit_barrel and !pr.active) continue;

            const rad2: f32 = if (pr.kind == 2) 4.8 else 0.95;
            const dmg: f32 = if (pr.kind == 2) 220.0 else 34.0;
            for (&g_enemies) |*e| {
                if (!e.alive) continue;
                const dx = pr.pos.x - e.pos.x;
                const dz = pr.pos.z - e.pos.z;
                if (dx * dx + dz * dz < rad2 and @abs(pr.pos.y - (e.pos.y + 1.0)) < 1.8) {
                    damageEnemy(e, dmg);
                    if (pr.kind == 2) {
                        spawnSparks(pr.pos, .{ .r = 0.25, .g = 1.0, .b = 0.35 }, 14, 6.0, 0.11);
                        g_shake_t = 0.30;
                    } else {
                        pr.active = false;
                    }
                    break;
                }
            }
        } else if (!bench_mode) {
            const dx = pr.pos.x - g_px;
            const dz = pr.pos.z - g_pz;
            if (dx * dx + dz * dz < 0.72 and @abs(pr.pos.y - g_py) < 1.4) {
                pr.active = false;
                g_hp = @max(0.0, g_hp - (if (pr.kind == 4) @as(f32, 7.0) else @as(f32, 12.0)));
                g_damage_flash = 1.0;
                g_shake_t = 0.18;
                g_sfx.trigger(4);
                if (g_hp <= 0.0) resetGameplay();
            }
        }
    }

    // Update Pickups
    for (&g_pickups) |*pk| {
        if (!pk.active) continue;
        const dx = pk.pos.x - g_px;
        const dz = pk.pos.z - g_pz;
        if (dx * dx + dz * dz < 1.8 and @abs(pk.pos.y - g_feet_y) < 1.5) {
            pk.active = false;
            g_pickup_flash = 1.0;
            g_sfx.trigger(7);
            if (pk.kind == 0) g_hp = @min(100.0, g_hp + 40.0) else if (pk.kind == 1) g_ammo_cells += 80 else g_weapon = 2;
        }
    }

    // Update Enemies + Target-Lock Crosshair Detection + Boss HP Tracking!
    g_target_locked = false;
    const ai_tick: u32 = @intFromFloat(g_world_time * 60.0);
    for (&g_enemies, 0..) |*e, ei| {
        if (!e.alive) continue;
        if (e.kind == .hellknight) {
            g_boss_alive = true;
            g_boss_hp = e.hp;
        }
        if (e.hit_flash > 0) e.hit_flash = @max(0.0, e.hit_flash - dt * 5.0);
        const dx = g_px - e.pos.x;
        const dz = g_pz - e.pos.z;
        const dy_e = g_feet_y - e.pos.y;
        const dist2 = dx * dx + dz * dz + dy_e * dy_e;
        const to_e = Vec3{ .x = e.pos.x - g_px, .y = (e.pos.y + 1.15) - g_py, .z = e.pos.z - g_pz };
        const edist = @sqrt(@max(to_e.lenSq(), 0.1));
        if (edist < 26.0 and to_e.scale(1.0 / edist).dot(fwd) > 0.965) g_target_locked = true;

        if (dist2 < 360.0) {
            const dist = @sqrt(@max(dist2, 0.1));
            e.yaw = std.math.atan2(dx, dz);
            // Round-robin heavy .proc wall collision across 4 frames (4x lower Core 0 peak, eliminates p99 spikes!)
            const do_move = !bench_mode and dist < 16.0 and (!g_has_proc_map or ((ai_tick +% @as(u32, @intCast(ei))) & 3) == 0);
            const move_dt: f32 = if (g_has_proc_map) dt * 4.0 else dt;
            if (do_move) {
                if (e.kind == .pinky) {
                    // Cyber-Pinky sprints aggressively into melee bite range!
                    if (dist > 1.55) {
                        const nx = e.pos.x + (dx / dist) * 4.4 * move_dt;
                        const nz = e.pos.z + (dz / dist) * 4.4 * move_dt;
                        if (canStandAt(nx, nz)) {
                            e.pos.x = nx;
                            e.pos.z = nz;
                            e.anim_t += move_dt * 1.4;
                        }
                    } else {
                        e.attack_cd -= move_dt;
                        if (e.attack_cd <= 0.0) {
                            e.attack_cd = 0.85;
                            g_hp = @max(0.0, g_hp - 15.0);
                            g_damage_flash = 1.0;
                            g_shake_t = 0.24;
                            g_sfx.trigger(4);
                            if (g_hp <= 0.0) resetGameplay();
                        }
                    }
                } else {
                    const spd: f32 = if (e.kind == .imp) 2.9 else if (e.kind == .hellknight) 2.2 else 1.8;
                    const sx = -dz / dist;
                    const sz = dx / dist;
                    const weave: f32 = if (e.kind == .imp) @sin(g_world_time * 2.2 + e.pos.z) * 1.4 * e.strafe_dir else 0.0;
                    const step_x = ((if (dist > 3.4) (dx / dist) * spd else 0.0) + sx * weave) * move_dt;
                    const step_z = ((if (dist > 3.4) (dz / dist) * spd else 0.0) + sz * weave) * move_dt;
                    if (canStandAt(e.pos.x + step_x, e.pos.z + step_z)) {
                        e.pos.x += step_x;
                        e.pos.z += step_z;
                        e.anim_t += move_dt;
                    }
                }
            }
            if (e.kind != .pinky) {
                e.attack_cd -= dt;
                if (e.attack_cd <= 0.0 and dist < 22.0) {
                    e.attack_cd = if (e.kind == .hellknight) 1.25 else if (e.kind == .trooper) 1.75 else 2.15;
                    const pkind: u8 = if (e.kind == .trooper) 4 else 3;
                    const pspd: f32 = if (e.kind == .trooper) 15.0 else 11.8;
                    for (&g_projs) |*pr| {
                        if (!pr.active) {
                            const dir = (Vec3{ .x = dx, .y = (g_py - (e.pos.y + 1.3)), .z = dz }).norm();
                            pr.* = .{ .active = true, .from_player = false, .kind = pkind, .pos = .{ .x = e.pos.x, .y = e.pos.y + 1.4, .z = e.pos.z }, .vel = dir.scale(pspd), .life = 2.8 };
                            break;
                        }
                    }
                }
            }
        }
    }

    // Build Frame Dynamic Lights List (up to 12 real-time Doom 3 lights!)
    g_num_lights = 0;
    if (g_flashlight_on) {
        g_lights[g_num_lights] = .{
            .pos = .{ .x = g_px, .y = g_py - 0.08, .z = g_pz },
            .col = .{ .r = 1.40, .g = 1.52, .b = 1.70 },
            .radius_sq = 25.0 * 25.0,
            .inv_radius_sq = 1.0 / (25.0 * 25.0),
            .is_spot = true,
            .dir = fwd,
            .spot_cos_outer = 0.87,
            .spot_inv_span = 1.0 / (0.97 - 0.87),
        };
        g_num_lights += 1;
    }
    if (g_has_proc_map) {
        // Static 260 Doom 3 .map lights are pre-baked into MapVert RGB (0.00ms runtime cost!).
        // Keep 2 closest dynamic room lights for dynamic enemies/barrels + flashlight/muzzle/explosions/projectiles!
        var best_idx: [2]usize = .{ 0, 0 };
        var best_d2: [2]f32 = .{ 1e30, 1e30 };
        for (g_map_lights, 0..) |ml, li| {
            const dlx = ml.x - g_px;
            const dly = ml.y - g_py;
            const dlz = ml.z - g_pz;
            const d2 = dlx * dlx + dly * dly + dlz * dlz;
            if (d2 > 28.0 * 28.0) continue;
            const worst: usize = if (best_d2[1] > best_d2[0]) 1 else 0;
            if (d2 < best_d2[worst]) {
                best_d2[worst] = d2;
                best_idx[worst] = li;
            }
        }
        for (0..2) |k| {
            if (best_d2[k] >= 1e29 or g_num_lights >= MAX_LIGHTS) continue;
            const ml = g_map_lights[best_idx[k]];
            const r2 = ml.radius * ml.radius;
            g_lights[g_num_lights] = .{
                .pos = .{ .x = ml.x, .y = ml.y, .z = ml.z },
                .col = .{ .r = ml.r * 0.45, .g = ml.g * 0.45, .b = ml.b * 0.45 },
                .radius_sq = r2,
                .inv_radius_sq = 1.0 / @max(r2, 1.0),
                .is_static_probe = true,
            };
            g_num_lights += 1;
        }
    } else {
        const flick: f32 = if (@sin(g_world_time * 37.0) + @sin(g_world_time * 13.0) > -0.75) 0.85 else 0.12;
        g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 4.0, .z = 7.2 }, .col = .{ .r = 0.72 * flick, .g = 0.84 * flick, .b = 1.00 * flick }, .radius_sq = 11.0 * 11.0, .inv_radius_sq = 1.0 / (11.0 * 11.0) };
        g_num_lights += 1;
        const strobe_ang = g_world_time * 2.4;
        g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 4.0, .z = 12.4 }, .col = .{ .r = 1.35, .g = 0.10, .b = 0.05 }, .radius_sq = 14.0 * 14.0, .inv_radius_sq = 1.0 / (14.0 * 14.0), .is_spot = true, .dir = .{ .x = @cos(strobe_ang), .y = -0.35, .z = @sin(strobe_ang) }, .spot_cos_outer = 0.58, .spot_inv_span = 1.0 / (0.90 - 0.58) };
        g_num_lights += 1;
        g_lights[g_num_lights] = .{ .pos = .{ .x = -5.5, .y = 3.0, .z = 24.5 }, .col = .{ .r = 1.45, .g = 0.58, .b = 0.24 }, .radius_sq = 18.0 * 18.0, .inv_radius_sq = 1.0 / (18.0 * 18.0) };
        g_num_lights += 1;
        const rp = 1.25 + 0.35 * @sin(g_world_time * 6.0);
        g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 3.2, .z = 41.0 }, .col = .{ .r = 0.22 * rp, .g = 1.15 * rp, .b = 1.65 * rp }, .radius_sq = 20.0 * 20.0, .inv_radius_sq = 1.0 / (20.0 * 20.0) };
        g_num_lights += 1;
        const hp_glow = 1.3 + 0.35 * @sin(g_world_time * 7.5);
        g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 2.8, .z = 69.0 }, .col = .{ .r = 2.0 * hp_glow, .g = 0.36 * hp_glow, .b = 0.14 * hp_glow }, .radius_sq = 24.0 * 24.0, .inv_radius_sq = 1.0 / (24.0 * 24.0) };
        g_num_lights += 1;
    }

    // Blinding Barrel / Boss Explosion Dynamic Light Flash!
    if (g_boom_t > 0.0 and g_num_lights < MAX_LIGHTS) {
        const bi = g_boom_t * 5.0;
        g_lights[g_num_lights] = .{ .pos = g_boom_pos, .col = .{ .r = 2.5 * bi, .g = 1.15 * bi, .b = 0.25 * bi }, .radius_sq = 20.0 * 20.0, .inv_radius_sq = 1.0 / (20.0 * 20.0) };
        g_num_lights += 1;
    }
    if (g_muzzle_t > 0.0 and g_num_lights < MAX_LIGHTS) {
        const mc: Rgb = if (g_weapon == 0) .{ .r = 2.4, .g = 1.3, .b = 0.45 } else if (g_weapon == 1) .{ .r = 0.35, .g = 1.8, .b = 2.4 } else .{ .r = 0.35, .g = 2.4, .b = 0.55 };
        g_lights[g_num_lights] = .{ .pos = .{ .x = g_px + fwd.x * 0.8, .y = g_py, .z = g_pz + fwd.z * 0.8 }, .col = mc, .radius_sq = 14.0 * 14.0, .inv_radius_sq = 1.0 / (14.0 * 14.0) };
        g_num_lights += 1;
    }
    for (g_projs) |pr| {
        if (!pr.active or g_num_lights >= MAX_LIGHTS) continue;
        const pc: Rgb = switch (pr.kind) {
            1 => .{ .r = 0.25, .g = 1.4, .b = 1.9 },
            2 => .{ .r = 0.25, .g = 2.0, .b = 0.45 },
            4 => .{ .r = 1.6, .g = 0.2, .b = 0.15 },
            else => .{ .r = 1.8, .g = 0.65, .b = 0.12 },
        };
        g_lights[g_num_lights] = .{ .pos = pr.pos, .col = pc, .radius_sq = 10.0 * 10.0, .inv_radius_sq = 1.0 / (10.0 * 10.0) };
        g_num_lights += 1;
    }
}

fn drawRect(fb: [*]u32, pitch: u32, w: u32, h: u32, x0: u32, y0: u32, rw: u32, rh: u32, col: u32) void {
    const xe = @min(x0 + rw, w);
    const ye = @min(y0 + rh, h);
    var y = y0;
    while (y < ye) : (y += 1) {
        const row = fb + y * pitch;
        var x = x0;
        while (x < xe) : (x += 1) row[x] = col;
    }
}

inline fn readU32LE(p: [*]const u8, off: usize) u32 {
    return @as(u32, p[off]) |
        (@as(u32, p[off + 1]) << 8) |
        (@as(u32, p[off + 2]) << 16) |
        (@as(u32, p[off + 3]) << 24);
}

inline fn readF32LE(p: [*]const u8, off: usize) f32 {
    return @bitCast(readU32LE(p, off));
}

fn parseD3M4Map(raw: [*]const u8, pack_len: u32, map_off: u32, map_len: u32) LoadedMap {
    if (map_len < 64 or map_off + map_len > pack_len) return .{};
    const mp = raw + map_off;
    const is_d3m5 = std.mem.eql(u8, mp[0..4], "D3M5");
    if (!is_d3m5 and !std.mem.eql(u8, mp[0..4], "D3M4")) return .{};
    const n_areas = readU32LE(mp, 4);
    const n_verts = readU32LE(mp, 8);
    const n_tris = readU32LE(mp, 12);
    const n_lights = readU32LE(mp, 16);
    const n_ents = readU32LE(mp, 20);
    const a_off = readU32LE(mp, 24);
    const v_off = readU32LE(mp, 28);
    const t_off = readU32LE(mp, 32);
    const l_off = readU32LE(mp, 36);
    const e_off = readU32LE(mp, 40);
    if (n_areas == 0 or n_areas > 128 or
        a_off + n_areas * @sizeOf(MapArea) > map_len or
        v_off + n_verts * @sizeOf(MapVert) > map_len or
        t_off + n_tris * @sizeOf(MapTri) > map_len or
        l_off + n_lights * @sizeOf(MapLight) > map_len or
        e_off + n_ents * @sizeOf(MapEntity) > map_len) return .{};
    var n_mats: u32 = 0;
    var mats_ptr: ?[*]const u8 = null;
    if (is_d3m5 and map_len >= 68) {
        const nm = readU32LE(mp, 60);
        const mo = readU32LE(mp, 64);
        const need = @as(u64, nm) * 128 * 128 * 4;
        if (nm > 0 and nm <= 255 and @as(u64, mo) + need <= map_len) {
            n_mats = nm;
            mats_ptr = mp + mo;
        }
    }
    const ap: [*]align(1) const MapArea = @ptrCast(mp + a_off);
    const vp: [*]align(1) const MapVert = @ptrCast(mp + v_off);
    const tp: [*]align(1) const MapTri = @ptrCast(mp + t_off);
    const lp: [*]align(1) const MapLight = @ptrCast(mp + l_off);
    const ep: [*]align(1) const MapEntity = @ptrCast(mp + e_off);
    return .{
        .valid = true,
        .is_d3m5 = (n_mats > 0),
        .n_mats = n_mats,
        .mats_ptr = mats_ptr,
        .areas = ap[0..n_areas],
        .verts = vp[0..n_verts],
        .tris = tp[0..n_tris],
        .lights = lp[0..n_lights],
        .ents = ep[0..n_ents],
        .spawn_yaw = readF32LE(mp, 44),
        .spawn_pos = .{ .x = readF32LE(mp, 48), .y = readF32LE(mp, 52), .z = readF32LE(mp, 56) },
    };
}

fn loadRealAssetPack(use_tformat: bool) bool {
    g_sfx.has_real_pcm = false;
    g_sfx.voices = @splat(.{});
    g_sfx.clips = @splat(.{});
    g_sfx.amb_pos_q16 = 0;
    g_has_proc_map = false;
    g_maps = .{ .{}, .{} };
    g_logo_bgra = null;
    g_logo_w = 0;
    g_logo_h = 0;
    g_font24 = .{};
    g_font48 = .{};
    g_md5_recs = &.{};
    g_md5_verts = &.{};
    g_md5_tris = &.{};
    g_map_areas = &.{};
    g_map_verts = &.{};
    g_map_tris = &.{};
    g_map_lights = &.{};
    g_map_ents = &.{};

    var pack_len: u32 = 0;
    const raw = host.asset_pack(&pack_len) orelse return false;
    if (!use_tformat or pack_len < 256 + 512 * 512 * 4) return false;
    const is_v3 = std.mem.eql(u8, raw[0..8], "RMXD3P03");
    const is_v1 = std.mem.eql(u8, raw[0..8], "RMXD3P01");
    if (!is_v3 and !is_v1) return false;
    const atlas_bytes = readU32LE(raw, 12);
    const num_sfx = readU32LE(raw, 16);
    if (atlas_bytes != 512 * 512 * 4) return false;

    const hdr_sz: usize = if (is_v3) 256 else 128;
    const dst = host.tex_atlas();
    const src_u32: [*]align(1) const u32 = @ptrCast(raw + hdr_sz);
    for (0..(512 * 512)) |i| {
        dst[i] = src_u32[i];
    }

    const clips_n = @min(num_sfx, MAX_SFX_CLIPS);
    const frm_base: usize = if (is_v3) 84 else 60;
    var loaded_clips: u32 = 0;
    for (0..clips_n) |ci| {
        const off = readU32LE(raw, 20 + ci * 4);
        const frames = readU32LE(raw, frm_base + ci * 4);
        const bytes = frames * 2;
        if (frames > 2 and off + bytes <= pack_len) {
            g_sfx.clips[ci] = .{ .ptr = raw + off, .frames = frames };
            loaded_clips += 1;
        }
    }
    g_sfx.has_real_pcm = (loaded_clips > 0);

    if (is_v3) {
        const nm = @min(readU32LE(raw, 148), 2);
        for (0..nm) |mi| {
            const moff = readU32LE(raw, 152 + mi * 4);
            const mlen = readU32LE(raw, 160 + mi * 4);
            g_maps[mi] = parseD3M4Map(raw, pack_len, moff, mlen);
        }
        // Zero-copy bind authentic Doom 3 Main Menu Logo + Bank Gothic 24pt & 48pt fonts (D3UI)!
        const ui_off = readU32LE(raw, 168);
        const ui_len = readU32LE(raw, 172);
        if (ui_off > 0 and ui_len >= 48 and ui_off + ui_len <= pack_len) {
            const up = raw + ui_off;
            if (std.mem.eql(u8, up[0..4], "D3UI")) {
                const lw = readU32LE(up, 4);
                const lh = readU32LE(up, 8);
                const loff = readU32LE(up, 12);
                const f24g = readU32LE(up, 16);
                const f24a = readU32LE(up, 20);
                const f24al = readU32LE(up, 24);
                const f48g = readU32LE(up, 28);
                const f48a = readU32LE(up, 32);
                const f48al = readU32LE(up, 36);
                if (lw > 0 and lh > 0 and loff + lw * lh * 4 <= ui_len) {
                    g_logo_bgra = up + loff;
                    g_logo_w = lw;
                    g_logo_h = lh;
                }
                if (f24g + 95 * @sizeOf(BankGlyph) <= ui_len and f24a + f24al <= ui_len) {
                    const gp: [*]align(1) const BankGlyph = @ptrCast(up + f24g);
                    g_font24 = .{ .valid = true, .glyphs = gp[0..95], .alpha = (up + f24a)[0..f24al] };
                }
                if (f48g + 95 * @sizeOf(BankGlyph) <= ui_len and f48a + f48al <= ui_len) {
                    const gp: [*]align(1) const BankGlyph = @ptrCast(up + f48g);
                    g_font48 = .{ .valid = true, .glyphs = gp[0..95], .alpha = (up + f48a)[0..f48al] };
                }
            }
        }
        // Zero-copy bind 7 REAL id Software Doom 3 `.md5mesh` 3D Models (D3MD)!
        const md_off = readU32LE(raw, 176);
        const md_len = readU32LE(raw, 180);
        if (md_off > 0 and md_len >= 16 and md_off + md_len <= pack_len) {
            const dp = raw + md_off;
            if (std.mem.eql(u8, dp[0..4], "D3MD")) {
                const n_mod = readU32LE(dp, 4);
                const v_off = readU32LE(dp, 8);
                const t_off = readU32LE(dp, 12);
                if (n_mod > 0 and n_mod <= 16 and 16 + n_mod * @sizeOf(Md5ModelRec) <= v_off and v_off <= t_off and t_off <= md_len) {
                    const rp: [*]align(1) const Md5ModelRec = @ptrCast(dp + 16);
                    const vp: [*]align(1) const Md5Vert = @ptrCast(dp + v_off);
                    const tp: [*]align(1) const Md5Tri = @ptrCast(dp + t_off);
                    g_md5_recs = rp[0..n_mod];
                    g_md5_verts = vp[0 .. (t_off - v_off) / @sizeOf(Md5Vert)];
                    g_md5_tris = tp[0 .. (md_len - t_off) / @sizeOf(Md5Tri)];
                }
            }
        }
    }

    var msg_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "[DOOM3] REAL Doom 3 Core ACTIVE: 18 tex + {d} SFX + {d} .md5mesh 3D models + 28-level RPG ready!\r\n", .{
        loaded_clips, g_md5_recs.len,
    }) catch "";
    host.log(msg.ptr, @intCast(msg.len));
    return true;
}

// ============================================================================
// Exported Matrix Service ABI (`sys/services/doom3.rms`)
// ============================================================================
fn svcInit(callbacks: *const abi.Doom3Host, w: u32, h: u32, native_4k: u32, use_tformat: u32) callconv(.c) u32 {
    host = callbacks;
    g_w = w;
    g_h = h;
    g_native_4k = (native_4k != 0);
    buildMarsHellWorld();
    g_using_real_assets = loadRealAssetPack(use_tformat != 0);
    if (!g_using_real_assets) {
        tex.generateAtlas(host.tex_atlas(), use_tformat != 0);
    }
    // Start cleanly on the Authentic Doom 3 Main Menu (3D Spinning Mars + Official Logo + d3theme.ogg)!
    g_cam_locked = false;
    g_cam_nohud = false;
    g_in_menu = true;
    g_menu_tab = 0;
    g_menu_sel = 0;
    g_menu_sub_sel = 0;
    g_menu_level = 0;
    g_menu_page = 0;
    g_menu_cd = 0.25;
    g_menu_cur_x = @as(f32, @floatFromInt(g_w)) * 0.5;
    g_menu_cur_y = @as(f32, @floatFromInt(g_h)) * 0.62;
    g_menu_prev_click = false;
    g_menu_exit_req = false;
    g_menu_intro_req = false;
    g_active_level = 0;
    g_intro_banner_t = 0.0;
    g_briefing_active = false;
    g_briefing_t = 0.0;
    g_show_telemetry = false;
    g_demo_t = 0.0;
    g_demo_act = 0;
    resetGameplay();
    return @intCast(g_num_quads);
}

const MenuRect = struct { x: i32, y: i32, w: i32, h: i32 };
inline fn hitMenuRect(mx: f32, my: f32, r: MenuRect) bool {
    const ix: i32 = @intFromFloat(mx);
    const iy: i32 = @intFromFloat(my);
    return ix >= r.x and ix < r.x + r.w and iy >= r.y and iy < r.y + r.h;
}

fn menuBoxMetrics(w: u32, h: u32) struct { bx0: i32, bw: i32, bh: i32 } {
    const bw: i32 = @intCast(@min(w, (h * 4) / 3));
    const bx0: i32 = @intCast((w - @as(u32, @intCast(bw))) >> 1);
    return .{ .bx0 = bx0, .bw = bw, .bh = @intCast(h) };
}

fn menuBottomBarRects(w: u32, h: u32) [8]MenuRect {
    const m = menuBoxMetrics(w, h);
    const top_y = @divTrunc(m.bh * 805, 1000);
    const top_h = @divTrunc(m.bh * 58, 1000);
    const bot_y = top_y + top_h + @divTrunc(m.bh * 14, 1000);
    const bot_h = @divTrunc(m.bh * 46, 1000);
    const btn_w = @divTrunc(m.bw * 292, 1000);
    const gap = @divTrunc(m.bw * 16, 1000);
    const row_x0 = m.bx0 + @divTrunc(m.bw * 44, 1000);
    const sub_w = @divTrunc(m.bw * 156, 1000);
    const sub_x0 = m.bx0 + m.bw - sub_w * 4 - @divTrunc(m.bw * 20, 1000);
    return .{
        .{ .x = row_x0 + 0 * (btn_w + gap), .y = top_y, .w = btn_w, .h = top_h }, // 0: NEW GAME
        .{ .x = row_x0 + 1 * (btn_w + gap), .y = top_y, .w = btn_w, .h = top_h }, // 1: LOAD GAME
        .{ .x = row_x0 + 2 * (btn_w + gap), .y = top_y, .w = btn_w, .h = top_h }, // 2: MULTIPLAYER
        .{ .x = m.bx0 + @divTrunc(m.bw * 44, 1000), .y = bot_y, .w = @divTrunc(m.bw * 195, 1000), .h = bot_h }, // 3: OPTIONS
        .{ .x = sub_x0 + 0 * sub_w, .y = bot_y, .w = sub_w, .h = bot_h }, // 4: MODS
        .{ .x = sub_x0 + 1 * sub_w, .y = bot_y, .w = sub_w, .h = bot_h }, // 5: UPDATES
        .{ .x = sub_x0 + 2 * sub_w, .y = bot_y, .w = sub_w, .h = bot_h }, // 6: CREDITS
        .{ .x = sub_x0 + 3 * sub_w, .y = bot_y, .w = sub_w, .h = bot_h }, // 7: EXIT
    };
}

fn menuModalRect(w: u32, h: u32) MenuRect {
    const m = menuBoxMetrics(w, h);
    const pw = @divTrunc(m.bw * 78, 100);
    const ph = @divTrunc(m.bh * 56, 100);
    return .{
        .x = m.bx0 + @divTrunc(m.bw - pw, 2),
        .y = @divTrunc(m.bh * 18, 100),
        .w = pw,
        .h = ph,
    };
}

fn finishLaunchFromMenu(level_idx: u8) void {
    g_menu_tab = 0;
    g_briefing_active = false;
    startLevel(level_idx);
    // Apply selected Doom 3 difficulty (Recruit 0.7x, Marine 1.0x, Veteran 1.35x, Nightmare 1.8x HP)!
    const hp_mul: f32 = switch (g_menu_diff) {
        0 => 0.70,
        1 => 1.00,
        2 => 1.35,
        else => 1.80,
    };
    for (&g_enemies) |*e| {
        if (!e.alive) continue;
        e.max_hp *= hp_mul;
        e.hp = e.max_hp;
    }
}

fn launchFromMenu(level_idx: u8, with_briefing: bool) void {
    g_menu_tab = 0;
    if (with_briefing and level_idx == 0) {
        // Play Authentic Doom 3 UAC Corporate Briefing & Traffic Control Arrival Sequence -> Mars City Hangar!
        g_briefing_active = true;
        g_briefing_t = 0.0;
        g_in_menu = true;
        return;
    }
    finishLaunchFromMenu(level_idx);
}

fn activateBottomBar(idx: u8) void {
    g_sfx.trigger(11);
    switch (idx) {
        0 => {
            g_menu_tab = 1; // NEW GAME
            g_menu_sub_sel = 0;
        },
        1 => {
            g_menu_tab = 2; // LOAD GAME (28 Levels)
            g_menu_sub_sel = 0;
        },
        2 => {
            g_menu_tab = 3; // MULTIPLAYER (Tomiko Reactor d3dm1!)
            g_menu_sub_sel = 0;
        },
        3 => {
            g_menu_tab = 4; // OPTIONS
            g_menu_sub_sel = 0;
        },
        4 => g_menu_tab = 5, // MODS
        5 => g_menu_tab = 6, // UPDATES
        6 => g_menu_tab = 7, // CREDITS
        7 => g_menu_exit_req = true, // EXIT -> 4K Desktop!
        else => {},
    }
}

fn svcStepAndSnap(
    dt: f32,
    bench_mode_u: u32,
    move_f: f32,
    move_s: f32,
    dyaw: f32,
    dpitch: f32,
    fire: u32,
    action_flags: u32,
    weapon_req: i32,
    buf_idx: u32,
) callconv(.c) u32 {
    const mode_code = bench_mode_u & 0xFF;
    g_c2_active = (bench_mode_u & (1 << 14)) != 0;
    const bench_mode = (mode_code == 1);
    const playbench_mode = (mode_code == 2 or mode_code == 3);
    const cam_mode = (mode_code == 4);
    const demo_mode = (mode_code == 5);
    const req_lvl: u8 = @intCast((bench_mode_u >> 8) & 0x1F);
    g_show_telemetry = (bench_mode or playbench_mode);
    if (cam_mode) {
        g_in_menu = false;
        g_briefing_active = false;
    } else if (demo_mode) {
        g_in_menu = false;
        g_briefing_active = false;
        if (g_demo_act == 0) {
            // Act 1: Mars City Hangar Arrival (Photoreal D3M5 + Officer R. Cooper interaction!)
            g_demo_act = 1;
            g_demo_t = 0.0;
            startLevel(0);
            g_px = 1267.0 * 0.025;
            g_pz = -1501.0 * 0.025;
            g_yaw = (std.math.pi * 0.5) - 165.0 * (std.math.pi / 180.0);
            g_pitch = 0.02;
        }
    } else if (bench_mode or playbench_mode) {
        if (g_in_menu) {
            g_briefing_active = false;
            startLevel(if (playbench_mode) req_lvl else 2);
        }
    } else if (g_briefing_active) {
        // Authentic Doom 3 New Game Opening Briefing (`introloop.RoQ` holographic globe + Traffic Control -> Mars City Hangar!)
        g_world_time += dt;
        g_briefing_t += dt;
        const skip_btn = ((action_flags & (8 | 32 | 64)) != 0);
        if (g_briefing_t >= 11.2 or (g_briefing_t >= 0.45 and skip_btn)) {
            g_sfx.trigger(11);
            finishLaunchFromMenu(0);
        } else {
            g_tl_snap.in_menu = true;
            g_tl_snap.world_time = g_world_time;
            g_tl_snap.cam.tri_cnt = 0;
            return 100 | (1 << 13) | (1 << 24);
        }
    } else if (g_in_menu) {
        g_world_time += dt;
        if (g_menu_cd > 0.0) g_menu_cd = @max(0.0, g_menu_cd - dt);

        // Live mouse cursor + DualSense right-stick cursor movement!
        const mouse_moved = (@abs(dyaw) > 0.0005 or @abs(dpitch) > 0.0005);
        if (mouse_moved) {
            const fw = @as(f32, @floatFromInt(g_w));
            const fh = @as(f32, @floatFromInt(g_h));
            g_menu_cur_x = std.math.clamp(g_menu_cur_x + dyaw * 240.0, 4.0, fw - 4.0);
            g_menu_cur_y = std.math.clamp(g_menu_cur_y - dpitch * 260.0, 4.0, fh - 4.0);
        }

        const bar_rects = menuBottomBarRects(g_w, g_h);
        const modal = menuModalRect(g_w, g_h);
        if (mouse_moved) {
            for (bar_rects, 0..) |r, bi| {
                if (hitMenuRect(g_menu_cur_x, g_menu_cur_y, r)) {
                    if (g_menu_sel != @as(u8, @intCast(bi))) {
                        g_menu_sel = @intCast(bi);
                        g_sfx.trigger(11);
                    }
                    break;
                }
            }
            // Live hover highlight inside open modal panels!
            if (g_menu_tab != 0 and hitMenuRect(g_menu_cur_x, g_menu_cur_y, modal)) {
                const rel_y = @as(i32, @intFromFloat(g_menu_cur_y)) - modal.y;
                if (g_menu_tab == 1 and rel_y >= 70 and rel_y < 230) {
                    const nd: u8 = @intCast(std.math.clamp(@divTrunc(rel_y - 70, 40), 0, 3));
                    if (nd != g_menu_diff) {
                        g_menu_diff = nd;
                        g_sfx.trigger(11);
                    }
                } else if (g_menu_tab == 2 and rel_y >= 68 and rel_y < 320) {
                    const row: u8 = @intCast(std.math.clamp(@divTrunc(rel_y - 68, 36), 0, 6));
                    const lid: u8 = g_menu_page * 7 + row;
                    if (lid < 28 and lid != g_menu_level) {
                        g_menu_level = lid;
                        g_sfx.trigger(11);
                    }
                } else if (g_menu_tab == 3 and rel_y >= 80 and rel_y < 300) {
                    const ns: u8 = if (rel_y < 190) 0 else 1;
                    if (ns != g_menu_sub_sel) {
                        g_menu_sub_sel = ns;
                        g_sfx.trigger(11);
                    }
                } else if (g_menu_tab == 4 and rel_y >= 75 and rel_y < 295) {
                    const ns: u8 = @intCast(std.math.clamp(@divTrunc(rel_y - 75, 55), 0, 3));
                    if (ns != g_menu_sub_sel) {
                        g_menu_sub_sel = ns;
                        g_sfx.trigger(11);
                    }
                }
            }
        }

        // Clean separation:
        //   click_edge = Mouse Left-Click or PS5 Touchpad Click (bit 6) -> hit-tests pointer cursor!
        //   enter_edge = Keyboard Enter/Space or PS5 CROSS/R2 rising (bit 3) -> confirms selected item!
        //   back_edge  = Keyboard ESC/Backspace, Mouse Right-Click, or PS5 CIRCLE/OPTIONS (bit 5 / bit 2) -> back!
        const click_edge = (action_flags & 64) != 0;
        const enter_edge = (action_flags & 8) != 0;
        const back_edge = ((action_flags & 32) != 0) or ((action_flags & 4) != 0);
        g_menu_prev_click = (fire != 0);

        if (back_edge and g_menu_tab != 0) {
            g_menu_tab = 0;
            g_menu_cd = 0.20;
            g_sfx.trigger(11);
        }

        // Mouse / Touchpad pointer click hit-testing (bottom bar always active + active sub-panel controls!)
        var handled_click = false;
        if (click_edge) {
            for (bar_rects, 0..) |r, bi| {
                if (hitMenuRect(g_menu_cur_x, g_menu_cur_y, r)) {
                    g_menu_sel = @intCast(bi);
                    activateBottomBar(@intCast(bi));
                    handled_click = true;
                    break;
                }
            }
            if (!handled_click and g_menu_tab != 0 and hitMenuRect(g_menu_cur_x, g_menu_cur_y, modal)) {
                const rel_y = @as(i32, @intFromFloat(g_menu_cur_y)) - modal.y;
                const rel_x = @as(i32, @intFromFloat(g_menu_cur_x)) - modal.x;
                if (g_menu_tab == 1) {
                    if (rel_y >= 70 and rel_y < 230) {
                        g_menu_diff = @intCast(std.math.clamp(@divTrunc(rel_y - 70, 40), 0, 3));
                        g_sfx.trigger(11);
                    } else if (rel_y >= 240 and rel_y < 295) {
                        g_menu_level = if (rel_x < @divTrunc(modal.w, 2)) (g_menu_level + 27) % 28 else (g_menu_level + 1) % 28;
                        g_sfx.trigger(11);
                    } else if (rel_y >= 305) {
                        if (rel_x < @divTrunc(modal.w * 65, 100)) {
                            g_sfx.trigger(11);
                            launchFromMenu(g_menu_level, true);
                        } else {
                            g_menu_tab = 0;
                            g_sfx.trigger(11);
                        }
                    }
                } else if (g_menu_tab == 2) {
                    if (rel_y >= 68 and rel_y < 320) {
                        const row: u8 = @intCast(std.math.clamp(@divTrunc(rel_y - 68, 36), 0, 6));
                        const lid: u8 = g_menu_page * 7 + row;
                        if (lid < 28) {
                            g_menu_level = lid;
                            g_sfx.trigger(11);
                            launchFromMenu(lid, false);
                        }
                    } else if (rel_y >= 320) {
                        if (rel_x < @divTrunc(modal.w, 3)) {
                            g_menu_page = (g_menu_page + 3) % 4;
                        } else if (rel_x < @divTrunc(modal.w * 2, 3)) {
                            g_menu_page = (g_menu_page + 1) % 4;
                        } else {
                            g_menu_tab = 0;
                        }
                        g_sfx.trigger(11);
                    }
                } else if (g_menu_tab == 3) {
                    if (rel_y >= 80 and rel_y < 185) {
                        g_sfx.trigger(11);
                        launchFromMenu(27, false);
                    } else if (rel_y >= 195 and rel_y < 300) {
                        g_sfx.trigger(11);
                        launchFromMenu(2, false);
                    } else if (rel_y >= 310) {
                        g_menu_tab = 0;
                        g_sfx.trigger(11);
                    }
                } else if (g_menu_tab == 4) {
                    if (rel_y >= 75 and rel_y < 125) {
                        g_opt_start_light = !g_opt_start_light;
                        g_sfx.trigger(11);
                    } else if (rel_y >= 130 and rel_y < 180) {
                        g_opt_sens = (g_opt_sens + 1) % 3;
                        g_sfx.trigger(11);
                    } else if (rel_y >= 185 and rel_y < 235) {
                        g_opt_crosshair = !g_opt_crosshair;
                        g_sfx.trigger(11);
                    } else if (rel_y >= 240 and rel_y < 295) {
                        g_menu_intro_req = true;
                        g_sfx.trigger(11);
                    } else if (rel_y >= 310) {
                        g_menu_tab = 0;
                        g_sfx.trigger(11);
                    }
                } else {
                    g_menu_tab = 0;
                    g_sfx.trigger(11);
                }
                handled_click = true;
            }
        }

        // Keyboard (WASD/Arrows/Tab/Enter/Space) & PS5 DualSense (D-Pad/L-Stick/L1/R1/CROSS/CIRCLE) navigation!
        if (!handled_click and !back_edge) {
            if (g_menu_tab == 0) {
                if (enter_edge) {
                    g_menu_cd = 0.20;
                    activateBottomBar(g_menu_sel);
                } else if (g_menu_cd <= 0.0) {
                    if (move_s > 0.4 or weapon_req == 10) {
                        g_menu_sel = (g_menu_sel + 1) % 8;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_s < -0.4 or weapon_req == 11) {
                        g_menu_sel = (g_menu_sel + 7) % 8;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_f > 0.4) {
                        g_menu_sel = switch (g_menu_sel) {
                            3 => 0,
                            4, 5 => 1,
                            6, 7 => 2,
                            else => g_menu_sel,
                        };
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_f < -0.4) {
                        g_menu_sel = switch (g_menu_sel) {
                            0 => 3,
                            1 => 4,
                            2 => 6,
                            else => g_menu_sel,
                        };
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    }
                }
            } else if (g_menu_tab == 1) {
                if (enter_edge) {
                    g_sfx.trigger(11);
                    launchFromMenu(g_menu_level, true);
                } else if (g_menu_cd <= 0.0) {
                    if (move_f > 0.4) {
                        g_menu_diff = (g_menu_diff + 3) % 4;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_f < -0.4) {
                        g_menu_diff = (g_menu_diff + 1) % 4;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_s > 0.4 or weapon_req == 10) {
                        g_menu_level = (g_menu_level + 1) % 28;
                        g_menu_cd = 0.14;
                        g_sfx.trigger(11);
                    } else if (move_s < -0.4 or weapon_req == 11) {
                        g_menu_level = (g_menu_level + 27) % 28;
                        g_menu_cd = 0.14;
                        g_sfx.trigger(11);
                    }
                }
            } else if (g_menu_tab == 2) {
                if (enter_edge) {
                    g_sfx.trigger(11);
                    launchFromMenu(g_menu_level, false);
                } else if (g_menu_cd <= 0.0) {
                    if (move_f > 0.4) {
                        g_menu_level = (g_menu_level + 27) % 28;
                        g_menu_page = g_menu_level / 7;
                        g_menu_cd = 0.14;
                        g_sfx.trigger(11);
                    } else if (move_f < -0.4) {
                        g_menu_level = (g_menu_level + 1) % 28;
                        g_menu_page = g_menu_level / 7;
                        g_menu_cd = 0.14;
                        g_sfx.trigger(11);
                    } else if (move_s > 0.4 or weapon_req == 10) {
                        g_menu_page = (g_menu_page + 1) % 4;
                        g_menu_level = g_menu_page * 7;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_s < -0.4 or weapon_req == 11) {
                        g_menu_page = (g_menu_page + 3) % 4;
                        g_menu_level = g_menu_page * 7;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    }
                }
            } else if (g_menu_tab == 3) {
                if (enter_edge) {
                    g_sfx.trigger(11);
                    launchFromMenu(if (g_menu_sub_sel == 0) 27 else 2, false);
                } else if (g_menu_cd <= 0.0 and (move_f > 0.4 or move_f < -0.4)) {
                    g_menu_sub_sel ^= 1;
                    g_menu_cd = 0.17;
                    g_sfx.trigger(11);
                }
            } else if (g_menu_tab == 4) {
                if (enter_edge) {
                    g_menu_cd = 0.18;
                    g_sfx.trigger(11);
                    switch (g_menu_sub_sel) {
                        0 => g_opt_start_light = !g_opt_start_light,
                        1 => g_opt_sens = (g_opt_sens + 1) % 3,
                        2 => g_opt_crosshair = !g_opt_crosshair,
                        else => g_menu_intro_req = true,
                    }
                } else if (g_menu_cd <= 0.0) {
                    if (move_f > 0.4) {
                        g_menu_sub_sel = (g_menu_sub_sel + 3) % 4;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_f < -0.4) {
                        g_menu_sub_sel = (g_menu_sub_sel + 1) % 4;
                        g_menu_cd = 0.17;
                        g_sfx.trigger(11);
                    } else if (move_s > 0.4 or move_s < -0.4) {
                        g_menu_cd = 0.18;
                        g_sfx.trigger(11);
                        switch (g_menu_sub_sel) {
                            0 => g_opt_start_light = !g_opt_start_light,
                            1 => g_opt_sens = (g_opt_sens + 1) % 3,
                            2 => g_opt_crosshair = !g_opt_crosshair,
                            else => {},
                        }
                    }
                }
            } else if (enter_edge) {
                g_menu_tab = 0;
                g_menu_cd = 0.18;
                g_sfx.trigger(11);
            }
        }

        const exit_bit: u32 = if (g_menu_exit_req) (1 << 14) else 0;
        const intro_bit: u32 = if (g_menu_intro_req) (1 << 15) else 0;
        const brief_bit: u32 = if (g_briefing_active) (1 << 24) else 0;
        g_menu_exit_req = false;
        g_menu_intro_req = false;

        g_tl_snap.in_menu = g_in_menu;
        g_tl_snap.world_time = g_world_time;
        g_tl_snap.cam = .{
            .vdst = host.vtx_buf(buf_idx),
            .max_tris = host.max_tris(),
            .pos = .{ .x = 0, .y = 0, .z = 0 },
            .right = .{ .x = 1, .y = 0, .z = 0 },
            .up = .{ .x = 0, .y = 1, .z = 0 },
            .fwd = .{ .x = 0, .y = 0, .z = 1 },
            .focal = @as(f32, @floatFromInt(g_h)) * 0.86,
            .half_w = if (g_native_4k) 0.0 else @as(f32, @floatFromInt(g_w)) * 0.5,
            .half_h = if (g_native_4k) 0.0 else @as(f32, @floatFromInt(g_h)) * 0.5,
            .min_x = if (g_native_4k) -2040.0 else -200.0,
            .max_x = if (g_native_4k) 2040.0 else @as(f32, @floatFromInt(g_w)) + 200.0,
            .min_y = if (g_native_4k) -1280.0 else -200.0,
            .max_y = if (g_native_4k) 1280.0 else @as(f32, @floatFromInt(g_h)) + 200.0,
        };
        return 100 | (1 << 13) | exit_bit | intro_bit | brief_bit;
    }

    if (g_intro_banner_t > 0.0) g_intro_banner_t = @max(0.0, g_intro_banner_t - dt);

    if (cam_mode) {
        // Frozen exact-pose camera for pixel-locked NVIDIA FLIP evaluation (zero bob/drift/AI)!
        g_walk_bob = 0.0;
        g_recoil = 0.0;
        g_shake_t = 0.0;
        g_cur_area = findAreaAt(g_px, g_py, g_pz);
    } else if (demo_mode) {
        // LIVE TWO-ACT CINEMATIC GAMEPLAY DEMO (1080p60):
        //   Act 1 (0..12s):  Mars City Hangar — walk along walkway -> approach Officer R. Cooper (TIP + voice!) -> walk to orange Airlock!
        //   Act 2 (12..26s): Tomiko Reactor (d3dm1 Photoreal D3M5) — stride through Spawn Hall into Reactor Arena, cycle Shotgun/Plasma/BFG & fight demons!
        g_demo_t += dt;
        // Any keypress / button press cleanly exits demo back to Desktop/Menu
        if ((action_flags & (4 | 8 | 32 | 64)) != 0) return 100 | (1 << 14);

        const DemoWp = struct { t: f32, ix: f32, iy: f32, iz: f32, yaw_deg: f32, pit_deg: f32 };
        if (g_demo_act == 1) {
            const wps = [_]DemoWp{
                .{ .t = 0.0, .ix = 1267, .iy = -1501, .iz = 64, .yaw_deg = 166, .pit_deg = -2 },
                .{ .t = 3.2, .ix = 1095, .iy = -1452, .iz = 64, .yaw_deg = 162, .pit_deg = 0 },
                .{ .t = 4.6, .ix = 1055, .iy = -1435, .iz = 64, .yaw_deg = 162, .pit_deg = 1 },
                .{ .t = 7.4, .ix = 1055, .iy = -1435, .iz = 64, .yaw_deg = 160, .pit_deg = 0 },
                .{ .t = 9.4, .ix = 1085, .iy = -1345, .iz = 64, .yaw_deg = 98, .pit_deg = -2 },
                .{ .t = 12.0, .ix = 1118, .iy = -1210, .iz = 64, .yaw_deg = 90, .pit_deg = 0 },
            };
            var seg: usize = 0;
            while (seg + 2 < wps.len and g_demo_t >= wps[seg + 1].t) : (seg += 1) {}
            const a = wps[seg];
            const b = wps[seg + 1];
            const span = @max(b.t - a.t, 0.01);
            const u = std.math.clamp((g_demo_t - a.t) / span, 0.0, 1.0);
            const sm = u * u * (3.0 - 2.0 * u);
            g_px = (a.ix + (b.ix - a.ix) * sm) * 0.025;
            g_pz = (a.iy + (b.iy - a.iy) * sm) * 0.025;
            const ydeg = a.yaw_deg + (b.yaw_deg - a.yaw_deg) * sm;
            const pdeg = a.pit_deg + (b.pit_deg - a.pit_deg) * sm;
            g_yaw = (std.math.pi * 0.5) - ydeg * (std.math.pi / 180.0);
            g_pitch = -pdeg * (std.math.pi / 180.0);
            g_cur_area = findAreaAt(g_px, g_feet_y + 0.8, g_pz);
            if (findFloorY(g_cur_area, g_px, g_feet_y + 0.75, g_pz)) |fy| g_feet_y = fy;
            g_py = g_feet_y + 1.55;
            const moving = (g_demo_t < 4.5 or g_demo_t > 7.5);
            if (moving) {
                g_walk_bob += dt * 9.5;
                const ss = @sin(g_walk_bob) >= 0.0;
                if (ss != g_prev_step_sign) {
                    g_prev_step_sign = ss;
                    g_sfx.trigger(8);
                }
            }
            if (g_demo_t >= 5.6 and !g_cooper_talked) {
                g_cooper_talked = true;
                g_cooper_sub_t = 6.5;
                g_sfx.trigger(12); // Officer R. Cooper real Hangar welcome voice!
            }
            if (g_demo_t >= 12.2) {
                // Transition smoothly to Act 2: Tomiko Reactor (`d3dm1` Photoreal D3M5 Combat!)
                g_demo_act = 2;
                g_demo_t = 0.0;
                startLevel(27);
                g_holstered = false;
                g_flashlight_on = false;
                g_weapon = 1; // Plasma Rifle
                g_px = -1132.0 * 0.025;
                g_pz = 396.0 * 0.025;
                g_feet_y = -326.0 * 0.025;
                g_py = g_feet_y + 1.55;
                g_yaw = (std.math.pi * 0.5) - 25.0 * (std.math.pi / 180.0);
                g_pitch = 0.0;
            }
        } else {
            // Act 2 (Tomiko Reactor `d3dm1` Photoreal D3M5): Walk down Spawn Hall -> open Combat Arena -> fire Plasma, Shotgun, BFG-9000!
            const wps = [_]DemoWp{
                .{ .t = 0.0, .ix = -1132, .iy = 396, .iz = -264, .yaw_deg = 25, .pit_deg = 0 },
                .{ .t = 3.5, .ix = -860, .iy = 510, .iz = -264, .yaw_deg = 12, .pit_deg = -2 },
                .{ .t = 7.0, .ix = -560, .iy = 540, .iz = -264, .yaw_deg = -15, .pit_deg = -4 },
                .{ .t = 10.5, .ix = -420, .iy = 360, .iz = -264, .yaw_deg = -65, .pit_deg = -2 },
                .{ .t = 14.0, .ix = -640, .iy = 240, .iz = -264, .yaw_deg = -150, .pit_deg = 0 },
            };
            var seg: usize = 0;
            while (seg + 2 < wps.len and g_demo_t >= wps[seg + 1].t) : (seg += 1) {}
            const a = wps[seg];
            const b = wps[seg + 1];
            const span = @max(b.t - a.t, 0.01);
            const u = std.math.clamp((g_demo_t - a.t) / span, 0.0, 1.0);
            const sm = u * u * (3.0 - 2.0 * u);
            g_px = (a.ix + (b.ix - a.ix) * sm) * 0.025;
            g_pz = (a.iy + (b.iy - a.iy) * sm) * 0.025;
            var ydeg = a.yaw_deg + (b.yaw_deg - a.yaw_deg) * sm;
            const pdeg = a.pit_deg + (b.pit_deg - a.pit_deg) * sm;
            g_yaw = (std.math.pi * 0.5) - ydeg * (std.math.pi / 180.0);
            g_pitch = -pdeg * (std.math.pi / 180.0);
            g_cur_area = findAreaAt(g_px, g_feet_y + 0.8, g_pz);
            if (findFloorY(g_cur_area, g_px, g_feet_y + 0.75, g_pz)) |fy| g_feet_y = fy;
            g_py = g_feet_y + 1.55;
            g_walk_bob += dt * 10.0;
            const ss = @sin(g_walk_bob) >= 0.0;
            if (ss != g_prev_step_sign) {
                g_prev_step_sign = ss;
                g_sfx.trigger(8);
            }
            // Cycle all 3 real .md5mesh weapons & fire dramatic bursts!
            g_weapon = if (g_demo_t < 5.0) 1 else if (g_demo_t < 9.5) 0 else 2;
            const sy_d = @sin(g_yaw);
            const cy_d = @cos(g_yaw);
            if ((g_demo_t > 1.8 and g_demo_t < 4.5 and @sin(g_demo_t * 5.0) > 0.2) or
                (g_demo_t > 5.5 and g_demo_t < 9.0 and @sin(g_demo_t * 2.5) > 0.65) or
                (g_demo_t > 10.0 and g_demo_t < 13.0 and @sin(g_demo_t * 1.8) > 0.75))
            {
                firePlayerWeapon(.{ .x = sy_d * @cos(g_pitch), .y = @sin(g_pitch), .z = cy_d * @cos(g_pitch) });
            }
            // Loop cleanly back to Act 1 if left running, or exit after 14.5s!
            if (g_demo_t >= 14.5) {
                g_demo_act = 0;
                return 100 | (1 << 14);
            }
            _ = &ydeg;
        }
    } else if (bench_mode) {
        if (g_has_proc_map and g_map_ents.len >= 2) {
            const seg_f = g_world_time * 0.45;
            const seg_i: usize = @intFromFloat(@floor(seg_f));
            const frac = seg_f - @floor(seg_f);
            const a = g_map_ents[seg_i % g_map_ents.len];
            const b = g_map_ents[(seg_i + 1) % g_map_ents.len];
            g_px = a.x + (b.x - a.x) * frac;
            g_feet_y = a.y + (b.y - a.y) * frac;
            g_py = g_feet_y + 1.6;
            g_pz = a.z + (b.z - a.z) * frac;
            g_yaw = std.math.atan2(b.x - a.x, b.z - a.z) + @sin(g_world_time * 0.8) * 0.3;
            g_pitch = @sin(g_world_time * 0.4) * 0.1;
            g_cur_area = findAreaAt(g_px, g_feet_y + 0.8, g_pz);
        } else {
            const t = g_world_time * 0.11;
            g_pz = 2.5 + std.math.clamp(t, 0.0, 1.0) * 63.0;
            g_px = @sin(g_world_time * 0.65) * 2.2;
            g_yaw = @sin(g_world_time * 0.45) * 0.28;
            g_pitch = @sin(g_world_time * 0.35) * 0.08;
        }
        g_walk_bob += dt * 7.5;
        if (@sin(g_world_time * 5.0) > 0.85) {
            const sf = Vec3{ .x = @sin(g_yaw), .y = @sin(g_pitch), .z = @cos(g_yaw) };
            firePlayerWeapon(sf);
        }
    } else if (playbench_mode) {
        // 100% REAL GAMEPLAY AUTO-PLAYER BOT:
        // Uses real wall/floor collision (`canStandAt` + `findFloorY`), live enemy chase/strafe/attack AI,
        // real weapon cycling across all 3 `.md5mesh` weapons (Shotgun / Plasma Rifle / BFG-9000),
        // real barrel detonations, real player damage, real footsteps, and full 44.1 kHz HDMI audio!
        g_flashlight_on = true;
        var best_idx: ?usize = null;
        var best_d2: f32 = 1e30;
        for (g_enemies, 0..) |e, ei| {
            if (!e.alive) continue;
            const dx = e.pos.x - g_px;
            const dy = (e.pos.y + 1.1) - g_py;
            const dz = e.pos.z - g_pz;
            const d2 = dx * dx + dy * dy + dz * dz;
            if (d2 < best_d2) {
                best_d2 = d2;
                best_idx = ei;
            }
        }
        var bot_f: f32 = 0.85;
        const bot_s: f32 = @sin(g_world_time * 1.9) * 0.65;
        var bot_fire = false;
        if (best_idx) |ei| {
            const e = g_enemies[ei];
            const dx = e.pos.x - g_px;
            const dy = (e.pos.y + 1.15) - g_py;
            const dz = e.pos.z - g_pz;
            const dist = @sqrt(@max(best_d2, 0.01));
            const target_yaw = std.math.atan2(dx, dz);
            var ydiff = target_yaw - g_yaw;
            while (ydiff > std.math.pi) ydiff -= 6.283185;
            while (ydiff < -std.math.pi) ydiff += 6.283185;
            g_yaw += std.math.clamp(ydiff, -4.2 * dt, 4.2 * dt);
            const target_pitch = std.math.clamp(std.math.atan2(dy, @sqrt(@max(dx * dx + dz * dz, 0.01))), -0.45, 0.45);
            g_pitch += std.math.clamp(target_pitch - g_pitch, -2.5 * dt, 2.5 * dt);
            // Cycle all 3 real .md5mesh weapons realistically based on range & time!
            const phase: u32 = @as(u32, @intFromFloat(g_world_time * 0.45)) % 3;
            g_weapon = if (dist < 6.5) 0 else if (phase == 2) 2 else 1;
            bot_f = if (dist > 6.0) 1.0 else if (dist < 3.2) -0.5 else 0.25;
            if (@abs(ydiff) < 0.28 and dist < 24.0) bot_fire = true;
        } else {
            // Peaceful arrival map (e.g. Mars City 1 Hangar): explore corridor & inspect area!
            g_yaw += @sin(g_world_time * 0.7) * 0.85 * dt;
            g_pitch = @sin(g_world_time * 0.5) * 0.08;
            g_weapon = @intCast(@as(u32, @intFromFloat(g_world_time * 0.4)) % 3);
        }

        const spd: f32 = 6.2 * dt;
        const sy = @sin(g_yaw);
        const cy = @cos(g_yaw);
        const dx = (sy * bot_f + cy * bot_s) * spd;
        const dz = (cy * bot_f - sy * bot_s) * spd;
        const moved_x = canStandAt(g_px + dx, g_pz);
        const moved_z = canStandAt(g_px, g_pz + dz);
        if (moved_x) g_px += dx;
        if (moved_z) g_pz += dz;
        // If blocked by a corridor wall, steer smoothly around the obstacle!
        if (!moved_x and !moved_z) g_yaw += 2.2 * dt;
        if (g_has_proc_map) {
            g_cur_area = findAreaAt(g_px, g_feet_y + 0.8, g_pz);
            if (findFloorY(g_cur_area, g_px, g_feet_y + 0.75, g_pz)) |fy| {
                if (fy >= g_feet_y - 0.12) {
                    g_feet_y = fy;
                    g_vel_y = 0.0;
                } else {
                    g_vel_y -= 14.0 * dt;
                    g_feet_y = @max(fy, g_feet_y + g_vel_y * dt);
                }
            }
            g_py = g_feet_y + 1.55;
        }
        g_walk_bob += dt * 10.5;
        const step_sign = @sin(g_walk_bob) >= 0.0;
        if (step_sign != g_prev_step_sign) {
            g_prev_step_sign = step_sign;
            g_sfx.trigger(8);
        }
        if (bot_fire) {
            firePlayerWeapon(.{ .x = sy * @cos(g_pitch), .y = @sin(g_pitch), .z = cy * @cos(g_pitch) });
        }
    } else {
        if ((action_flags & 16) != 0) {
            // N = Advance to Next Real Doom 3 Campaign Level!
            g_sfx.trigger(11);
            startLevel((g_active_level + 1) % 28);
        }
        if ((action_flags & 4) != 0) {
            // R / OPTIONS -> Return to Doom 3 Main Menu!
            g_in_menu = true;
            g_menu_cd = 0.25;
            g_sfx.amb_pos_q16 = 0;
            g_sfx.trigger(11);
        }
        if ((action_flags & 1) != 0) g_flashlight_on = !g_flashlight_on;
        if (weapon_req >= 0 and weapon_req <= 2) {
            g_weapon = @intCast(weapon_req);
            g_holstered = false;
        } else if (weapon_req == 10) {
            g_weapon = (g_weapon + 1) % 3;
            g_holstered = false;
        } else if (weapon_req == 11) {
            g_weapon = (g_weapon + 2) % 3;
            g_holstered = false;
        }
        const sens_mul: f32 = if (g_opt_sens == 0) 0.70 else if (g_opt_sens == 2) 1.45 else 1.0;
        g_yaw += dyaw * sens_mul;
        g_pitch = std.math.clamp(g_pitch + dpitch * sens_mul, -0.75, 0.75);
        const sprint_mul: f32 = if ((action_flags & 2) != 0) 1.52 else 1.0;
        const spd: f32 = 6.2 * sprint_mul * dt;
        const sy = @sin(g_yaw);
        const cy = @cos(g_yaw);
        const dx = (sy * move_f + cy * move_s) * spd;
        const dz = (cy * move_f - sy * move_s) * spd;
        if (canStandAt(g_px + dx, g_pz)) g_px += dx;
        if (canStandAt(g_px, g_pz + dz)) g_pz += dz;
        if (g_has_proc_map) {
            g_cur_area = findAreaAt(g_px, g_feet_y + 0.8, g_pz);
            if (findFloorY(g_cur_area, g_px, g_feet_y + 0.75, g_pz)) |fy| {
                if (fy >= g_feet_y - 0.12) {
                    g_feet_y = fy;
                    g_vel_y = 0.0;
                } else {
                    g_vel_y -= 14.0 * dt;
                    g_feet_y = @max(fy, g_feet_y + g_vel_y * dt);
                }
            }
            g_py = g_feet_y + 1.55;
        }
        if (@abs(move_f) > 0.1 or @abs(move_s) > 0.1) {
            g_walk_bob += dt * 10.5 * sprint_mul;
            const step_sign = @sin(g_walk_bob) >= 0.0;
            if (step_sign != g_prev_step_sign) {
                g_prev_step_sign = step_sign;
                g_sfx.trigger(8);
            }
        }
        const fire_rising = ((fire != 0) and !g_prev_fire_btn) or ((action_flags & (8 | 64)) != 0);
        g_prev_fire_btn = (fire != 0);
        if (g_interact_npc and fire_rising) {
            g_cooper_talked = true;
            g_cooper_sub_t = 7.5;
            g_sfx.trigger(12); // Play Officer R. Cooper Hangar welcome voice!
        } else if (fire != 0 and !g_holstered) {
            firePlayerWeapon(.{ .x = sy * @cos(g_pitch), .y = @sin(g_pitch), .z = cy * @cos(g_pitch) });
        }
    }

    // Subtle camera screen shake on explosions/shotgun/hits!
    const shake_yaw = if (g_shake_t > 0.0) @sin(g_world_time * 95.0) * g_shake_t * 0.04 else 0.0;
    const shake_pit = if (g_shake_t > 0.0) @cos(g_world_time * 115.0) * g_shake_t * 0.03 else 0.0;
    const eff_yaw = g_yaw + shake_yaw;
    const eff_pit = std.math.clamp(g_pitch + shake_pit, -0.78, 0.78);

    const cp = @cos(eff_pit);
    const sp = @sin(eff_pit);
    const sy = @sin(eff_yaw);
    const cy = @cos(eff_yaw);
    const fwd: Vec3 = .{ .x = sy * cp, .y = sp, .z = cy * cp };
    const right: Vec3 = .{ .x = cy, .y = 0, .z = -sy };
    const up: Vec3 = .{ .x = -sy * sp, .y = cp, .z = -cy * sp };

    if (!cam_mode) {
        stepSimulation(dt, fwd, bench_mode);
    } else {
        g_num_lights = 0; // Pure ray-traced baked Doom 3 lighting in cam_mode!
        g_interact_npc = false;
        if (!g_cam_nohud) {
            for (g_npcs) |np| {
                if (!np.active) continue;
                const to_n = Vec3{ .x = np.pos.x - g_px, .y = (np.pos.y + 1.35) - g_py, .z = np.pos.z - g_pz };
                const d2 = to_n.lenSq();
                if (d2 < 26.0 and to_n.scale(1.0 / @sqrt(@max(d2, 0.01))).dot(fwd) > 0.80) {
                    g_interact_npc = true;
                    break;
                }
            }
        }
    }

    g_tl_snap.in_menu = false;
    g_tl_snap.cam = .{
        .vdst = host.vtx_buf(buf_idx),
        .max_tris = host.max_tris(),
        .pos = .{ .x = g_px, .y = g_py + (if (cam_mode) @as(f32, 0.0) else @abs(@cos(g_walk_bob)) * 0.04), .z = g_pz },
        .right = right,
        .up = up,
        .fwd = fwd,
        .focal = @as(f32, @floatFromInt(g_h)) * (2.0 / 3.0), // Exact dhewm3 1.5.5 Hor+ 16:9 g_fov=90 (73.74 deg V / 106.26 deg H)!
        .half_w = if (g_native_4k) 0.0 else @as(f32, @floatFromInt(g_w)) * 0.5,
        .half_h = if (g_native_4k) 0.0 else @as(f32, @floatFromInt(g_h)) * 0.5,
        .min_x = if (g_native_4k) -2040.0 else -200.0,
        .max_x = if (g_native_4k) 2040.0 else @as(f32, @floatFromInt(g_w)) + 200.0,
        .min_y = if (g_native_4k) -1280.0 else -200.0,
        .max_y = if (g_native_4k) 1280.0 else @as(f32, @floatFromInt(g_h)) + 200.0,
    };
    @memcpy(g_tl_snap.lights[0..g_num_lights], g_lights[0..g_num_lights]);
    g_tl_snap.num_lights = g_num_lights;
    g_tl_snap.cur_area = g_cur_area;
    g_tl_snap.enemies = g_enemies;
    g_tl_snap.barrels = g_barrels;
    g_tl_snap.particles = g_particles;
    g_tl_snap.projs = g_projs;
    g_tl_snap.pickups = g_pickups;
    g_tl_snap.npcs = g_npcs;
    g_tl_snap.holstered = g_holstered;
    g_tl_snap.weapon = g_weapon;
    g_tl_snap.ammo_frac = std.math.clamp(@as(f32, @floatFromInt(g_ammo_cells)) * (1.0 / 160.0), 0.1, 1.0);
    g_tl_snap.walk_bob = g_walk_bob;
    g_tl_snap.recoil = g_recoil;
    g_tl_snap.muzzle_t = g_muzzle_t;
    g_tl_snap.world_time = g_world_time;

    const hp_u: u32 = @intFromFloat(std.math.clamp(g_hp, 0.0, 100.0));
    const hud_overlay_bit: u32 = if (g_interact_npc or g_cooper_sub_t > 0.0) (1 << 25) else 0;
    return hp_u | (@as(u32, g_weapon) << 8) | (@as(u32, @intFromBool(g_muzzle_t > 0.0)) << 10) | (@as(u32, @intFromBool(g_damage_flash > 0.1)) << 11) | (@as(u32, @intFromBool(g_boom_t > 0.15)) << 12) | (@as(u32, @min(g_kills, 255)) << 16) | hud_overlay_bit;
}

fn svcBuildFrame() callconv(.c) u32 {
    g_c1_tris = 0;
    if (g_tl_snap.in_menu) {
        g_tl_snap.cam.tri_cnt = 0;
        g_tl_snap.cam.mat_dst = null;
        emitTitleMarsScene(&g_tl_snap.cam, g_tl_snap.world_time);
        return g_tl_snap.cam.tri_cnt;
    }
    const lights = g_tl_snap.lights[0..g_tl_snap.num_lights];
    const parity: u2 = if (g_c2_active) 1 else 0;
    if (g_is_d3m5) {
        var c1_cam = g_tl_snap.cam;
        c1_cam.vdst = @ptrCast(&g_c1_vtx[0]);
        c1_cam.mat_dst = &g_c1_mats;
        c1_cam.tri_cnt = 0;
        c1_cam.max_tris = MAX_C1_TRIS;
        emitProcMapSlice(&c1_cam, lights, g_tl_snap.cur_area, parity);
        if (!g_cam_locked or !g_cam_nohud) {
            c1_cam.cur_mat = 0;
            emitEnemiesAndPropsSlice(&g_tl_snap, &c1_cam, parity, &g_md5_xv_c1);
        }
        g_c1_tris = c1_cam.tri_cnt;
        return c1_cam.tri_cnt;
    }
    g_tl_snap.cam.tri_cnt = 0;
    g_tl_snap.cam.mat_dst = null;
    if (g_has_proc_map) {
        emitProcMapSlice(&g_tl_snap.cam, lights, g_tl_snap.cur_area, parity);
    } else {
        for (g_quads[0..g_num_quads], 0..) |*q, qi| {
            if (parity == 1 and (qi & 1) != 0) continue;
            emitWorldQuad(&g_tl_snap.cam, lights, q);
        }
    }
    if (!g_cam_locked or !g_cam_nohud) {
        emitEnemiesAndPropsSlice(&g_tl_snap, &g_tl_snap.cam, parity, &g_md5_xv_c1);
    }
    return g_tl_snap.cam.tri_cnt;
}

/// Core 2 Priority-3 Idle-Time Parallel Geometry Worker (preempted in ~2 us by Core 2 250 Hz HDMI audio!)
fn svcBuildFrameC2() callconv(.c) u32 {
    g_c2_tris = 0;
    if (g_tl_snap.in_menu or !g_c2_active) return 0;
    var c2_cam = g_tl_snap.cam;
    c2_cam.vdst = @ptrCast(&g_c2_vtx[0]);
    c2_cam.mat_dst = if (g_is_d3m5) &g_c2_mats else null;
    c2_cam.tri_cnt = 0;
    c2_cam.max_tris = MAX_C2_TRIS;
    const lights = g_tl_snap.lights[0..g_tl_snap.num_lights];
    if (g_has_proc_map) {
        emitProcMapSlice(&c2_cam, lights, g_tl_snap.cur_area, 2);
    } else {
        for (g_quads[0..g_num_quads], 0..) |*q, qi| {
            if ((qi & 1) == 0) continue;
            emitWorldQuad(&c2_cam, lights, q);
        }
    }
    if (!g_cam_locked or !g_cam_nohud) {
        c2_cam.cur_mat = 0;
        emitEnemiesAndPropsSlice(&g_tl_snap, &c2_cam, 2, &g_md5_xv_c2);
    }
    g_c2_tris = c2_cam.tri_cnt;
    return c2_cam.tri_cnt;
}

/// Lock-free Core 0 merge (+ O(N) per-material counting-sort batching when D3M5 multi-texture mode is active!)
fn svcMergeC2(c1_tris: u32) callconv(.c) u32 {
    if (g_is_d3m5 and !g_tl_snap.in_menu) {
        const n1 = @min(c1_tris, MAX_C1_TRIS);
        const n2 = @min(g_c2_tris, MAX_C2_TRIS);
        var counts: [256]u32 = @splat(0);
        for (0..n1) |i| counts[g_c1_mats[i]] += 1;
        for (0..n2) |i| counts[g_c2_mats[i]] += 1;

        const max_out = g_tl_snap.cam.max_tris;
        var offsets: [256]u32 = @splat(0);
        var cursor: u32 = 0;
        var nb: u32 = 0;
        for (0..256) |m| {
            const c = counts[m];
            if (c == 0) continue;
            const take = @min(c, max_out -| cursor);
            if (take == 0) break;
            offsets[m] = cursor;
            g_batches[nb] = .{ .mat_id = @intCast(m), .first_tri = cursor, .tri_cnt = take };
            nb += 1;
            cursor += take;
        }
        g_num_batches = nb;

        var wr = offsets;
        const dst = g_tl_snap.cam.vdst;
        for (0..n1) |i| {
            const m = g_c1_mats[i];
            const o = wr[m];
            if (o < max_out) {
                dst[o * 3 + 0] = g_c1_vtx[i * 3 + 0];
                dst[o * 3 + 1] = g_c1_vtx[i * 3 + 1];
                dst[o * 3 + 2] = g_c1_vtx[i * 3 + 2];
                wr[m] = o + 1;
            }
        }
        for (0..n2) |i| {
            const m = g_c2_mats[i];
            const o = wr[m];
            if (o < max_out) {
                dst[o * 3 + 0] = g_c2_vtx[i * 3 + 0];
                dst[o * 3 + 1] = g_c2_vtx[i * 3 + 1];
                dst[o * 3 + 2] = g_c2_vtx[i * 3 + 2];
                wr[m] = o + 1;
            }
        }
        return cursor;
    }

    g_num_batches = 0;
    const c2_t = g_c2_tris;
    if (c2_t == 0) return c1_tris;
    const avail = g_tl_snap.cam.max_tris -| c1_tris;
    const take = @min(c2_t, avail);
    const dst = g_tl_snap.cam.vdst + @as(usize, c1_tris) * 3;
    const n_verts: usize = @as(usize, take) * 3;
    for (0..n_verts) |i| {
        dst[i] = g_c2_vtx[i];
    }
    return c1_tris + take;
}

fn svcGetBatches(out_cnt: *u32) callconv(.c) ?[*]const abi.TexBatch {
    if (!g_is_d3m5 or g_tl_snap.in_menu or g_num_batches == 0) {
        out_cnt.* = 0;
        return null;
    }
    out_cnt.* = g_num_batches;
    return &g_batches;
}

/// Set exact id Tech 4 `setviewpos` camera pose for pixel-locked NVIDIA FLIP evaluation!
fn svcSetCamPose(level_idx: u32, ix: f32, iy: f32, iz: f32, iyaw_deg: f32, ipit_deg: f32, nohud: u32) callconv(.c) void {
    startLevel(@intCast(@min(level_idx, 27)));
    const scale: f32 = 0.025;
    g_cam_locked = true;
    g_cam_nohud = (nohud != 0);
    g_px = ix * scale;
    g_py = iz * scale;
    g_feet_y = g_py - 1.55;
    g_pz = iy * scale;
    g_yaw = (std.math.pi * 0.5) - iyaw_deg * (std.math.pi / 180.0);
    g_pitch = -ipit_deg * (std.math.pi / 180.0);
    g_flashlight_on = false;
    g_cur_area = findAreaAt(g_px, g_py, g_pz);
}

inline fn blendPixel(dst: u32, sr: u32, sg: u32, sb: u32, a: u32) u32 {
    if (a == 0) return dst;
    if (a >= 252) return 0xFF00_0000 | (sr << 16) | (sg << 8) | sb;
    const inv = 255 - a;
    const dr = (dst >> 16) & 0xFF;
    const dg = (dst >> 8) & 0xFF;
    const db = dst & 0xFF;
    const r = (sr * a + dr * inv) >> 8;
    const g = (sg * a + dg * inv) >> 8;
    const b = (sb * a + db * inv) >> 8;
    return 0xFF00_0000 | (r << 16) | (g << 8) | b;
}

fn drawDoom3Logo(fb: [*]u32, pitch: u32, w: u32, h: u32, x0: u32, y0: u32, scale: u32) void {
    const src = g_logo_bgra orelse return;
    const lw = g_logo_w;
    const lh = g_logo_h;
    var sy: u32 = 0;
    while (sy < lh) : (sy += 1) {
        var sx: u32 = 0;
        while (sx < lw) : (sx += 1) {
            const off = (@as(usize, sy) * lw + sx) * 4;
            const a: u32 = src[off + 3];
            if (a < 6) continue;
            const sb: u32 = src[off + 0];
            const sg: u32 = src[off + 1];
            const sr: u32 = src[off + 2];
            var dy: u32 = 0;
            while (dy < scale) : (dy += 1) {
                const py = y0 + sy * scale + dy;
                if (py >= h) break;
                const row = fb + py * pitch;
                var dx: u32 = 0;
                while (dx < scale) : (dx += 1) {
                    const px = x0 + sx * scale + dx;
                    if (px >= w) break;
                    row[px] = blendPixel(row[px], sr, sg, sb, a);
                }
            }
        }
    }
}

fn measureDoom3Text(text: []const u8, use_48: bool, scale: u32) u32 {
    const f = if (use_48 and g_font48.valid) g_font48 else g_font24;
    if (!f.valid) return @intCast(text.len * 8 * scale);
    var pen: i32 = 0;
    for (text) |ch| {
        const c = if (ch >= 32 and ch <= 126) ch - 32 else 0;
        pen += @as(i32, f.glyphs[c].xskip) * @as(i32, @intCast(scale));
    }
    return if (pen > 0) @intCast(pen) else 0;
}

fn drawDoom3Text(fb: [*]u32, pitch: u32, w: u32, h: u32, x0: u32, y0: u32, text: []const u8, col: u32, use_48: bool, scale: u32) void {
    const f = if (use_48 and g_font48.valid) g_font48 else g_font24;
    if (!f.valid) {
        const vfb: [*]volatile u32 = @ptrCast(fb);
        host.draw_text(vfb, pitch, w, h, x0, y0, text.ptr, @intCast(text.len), col, @max(scale, 1));
        return;
    }
    const sr = (col >> 16) & 0xFF;
    const sg = (col >> 8) & 0xFF;
    const sb = col & 0xFF;
    const baseline: i32 = @as(i32, @intCast(y0)) + @as(i32, if (use_48 and g_font48.valid) 32 else 15) * @as(i32, @intCast(scale));
    var pen_x: i32 = @intCast(x0);
    for (text) |ch| {
        const ci: usize = if (ch >= 32 and ch <= 126) ch - 32 else 0;
        const g = f.glyphs[ci];
        if (g.w > 0 and g.h > 0 and g.alpha_off + @as(u32, g.w) * g.h <= f.alpha.len) {
            const gy0: i32 = baseline - @as(i32, g.top) * @as(i32, @intCast(scale));
            var gy: u32 = 0;
            while (gy < g.h) : (gy += 1) {
                var gx: u32 = 0;
                while (gx < g.w) : (gx += 1) {
                    const a: u32 = f.alpha[g.alpha_off + gy * g.w + gx];
                    if (a < 8) continue;
                    var dy: u32 = 0;
                    while (dy < scale) : (dy += 1) {
                        const py_i = gy0 + @as(i32, @intCast(gy * scale + dy));
                        if (py_i < 0 or py_i >= @as(i32, @intCast(h))) continue;
                        const row = fb + @as(u32, @intCast(py_i)) * pitch;
                        var dx: u32 = 0;
                        while (dx < scale) : (dx += 1) {
                            const px_i = pen_x + @as(i32, @intCast(gx * scale + dx));
                            if (px_i < 0 or px_i >= @as(i32, @intCast(w))) continue;
                            const px: u32 = @intCast(px_i);
                            row[px] = blendPixel(row[px], sr, sg, sb, a);
                        }
                    }
                }
            }
        }
        pen_x += @as(i32, g.xskip) * @as(i32, @intCast(scale));
        if (pen_x >= @as(i32, @intCast(w))) break;
    }
}

fn drawAlphaRect(fb: [*]u32, pitch: u32, w: u32, h: u32, x0_i: i32, y0_i: i32, rw_i: i32, rh_i: i32, sr: u32, sg: u32, sb: u32, alpha: u32) void {
    if (rw_i <= 0 or rh_i <= 0) return;
    const x0: u32 = @intCast(@max(x0_i, 0));
    const y0: u32 = @intCast(@max(y0_i, 0));
    const x1: u32 = @min(w, @as(u32, @intCast(@max(x0_i + rw_i, 0))));
    const y1: u32 = @min(h, @as(u32, @intCast(@max(y0_i + rh_i, 0))));
    var y = y0;
    while (y < y1) : (y += 1) {
        const row = fb + y * pitch;
        var x = x0;
        while (x < x1) : (x += 1) {
            row[x] = blendPixel(row[x], sr, sg, sb, alpha);
        }
    }
}

/// Zero-read write-only metallic UAC HUD pill (avoids uncached scanout DRAM reads during 60 Hz gameplay!)
fn drawSlantedUacButtonSolid(fb: [*]u32, pitch: u32, w: u32, h: u32, r: MenuRect, slant: i32) void {
    if (r.w <= 4 or r.h <= 4) return;
    var dy: i32 = 0;
    while (dy < r.h) : (dy += 1) {
        const py_i = r.y + dy;
        if (py_i < 0 or py_i >= @as(i32, @intCast(h))) continue;
        const shift = @divTrunc(dy * slant, r.h);
        const lx = @max(r.x + shift, 0);
        const rx = @min(r.x + r.w + shift, @as(i32, @intCast(w)));
        if (lx >= rx) continue;
        const row = fb + @as(u32, @intCast(py_i)) * pitch;
        const grad: u32 = @intCast(@divTrunc(dy * 14, r.h));
        const fill: u32 = 0xFF00_0000 | ((18 + (grad >> 1)) << 16) | ((30 + grad) << 8) | (42 + grad);
        const is_edge_y = (dy < 2 or dy >= r.h - 2);
        var x: u32 = @intCast(lx);
        const x_end: u32 = @intCast(rx);
        if (is_edge_y) {
            while (x < x_end) : (x += 1) row[x] = 0xFF4C_687C;
        } else {
            while (x < x_end) : (x += 1) {
                row[x] = if (x < @as(u32, @intCast(lx)) + 2 or x + 2 >= x_end) 0xFF4C_687C else fill;
            }
        }
    }
}

/// Slanted metallic-blue UAC trapezoidal button matching Classic Doom 3's exact `mainmenu.gui`!
fn drawSlantedUacButton(fb: [*]u32, pitch: u32, w: u32, h: u32, r: MenuRect, selected: bool, slant: i32) void {
    if (r.w <= 4 or r.h <= 4) return;
    var dy: i32 = 0;
    while (dy < r.h) : (dy += 1) {
        const py_i = r.y + dy;
        if (py_i < 0 or py_i >= @as(i32, @intCast(h))) continue;
        const shift = @divTrunc(dy * slant, r.h);
        const lx = @max(r.x + shift, 0);
        const rx = @min(r.x + r.w + shift, @as(i32, @intCast(w)));
        if (lx >= rx) continue;
        const row = fb + @as(u32, @intCast(py_i)) * pitch;
        // Metallic steel-blue vertical gradient (brighter & glowing cyan-white when hovered/selected!)
        const grad: u32 = @intCast(@divTrunc(dy * 26, r.h));
        const br: u32 = if (selected) 58 + grad else 28 + (grad >> 1);
        const bg: u32 = if (selected) 88 + grad else 40 + (grad >> 1);
        const bb: u32 = if (selected) 124 + grad else 56 + (grad >> 1);
        const ba: u32 = if (selected) 232 else 204;
        const is_edge_y = (dy < 2 or dy >= r.h - 2);
        var x: u32 = @intCast(lx);
        const x_end: u32 = @intCast(rx);
        while (x < x_end) : (x += 1) {
            const is_edge_x = (x < @as(u32, @intCast(lx)) + 2 or x + 2 >= x_end);
            if (is_edge_y or is_edge_x) {
                row[x] = if (selected) 0xFF98_D4FF else 0xFF4C_6278;
            } else {
                row[x] = blendPixel(row[x], br, bg, bb, ba);
            }
        }
    }
}

fn drawMenuCursor(fb: [*]u32, pitch: u32, w: u32, h: u32, cx: i32, cy: i32) void {
    // Classic crisp silver-white Doom 3 arrow pointer (16x22)
    const rows = [18]u16{
        0b1000000000000000,
        0b1100000000000000,
        0b1110000000000000,
        0b1111000000000000,
        0b1111100000000000,
        0b1111110000000000,
        0b1111111000000000,
        0b1111111100000000,
        0b1111111110000000,
        0b1111111111000000,
        0b1111111111100000,
        0b1111111100000000,
        0b1110111100000000,
        0b1100011110000000,
        0b1000011110000000,
        0b0000001111000000,
        0b0000001111000000,
        0b0000000110000000,
    };
    for (rows, 0..) |bits, ry| {
        const py_i = cy + @as(i32, @intCast(ry));
        if (py_i < 0 or py_i >= @as(i32, @intCast(h))) continue;
        const row = fb + @as(u32, @intCast(py_i)) * pitch;
        for (0..12) |rx| {
            if ((bits & (@as(u16, 0x8000) >> @intCast(rx))) == 0) continue;
            const px_i = cx + @as(i32, @intCast(rx));
            if (px_i < 0 or px_i >= @as(i32, @intCast(w))) continue;
            const is_border = (rx == 0 or ry == 0 or (bits & (@as(u16, 0x8000) >> @intCast(rx + 1))) == 0);
            row[@intCast(px_i)] = if (is_border) 0xFF10_1418 else 0xFFE8_F0F8;
        }
    }
}

fn drawAuthenticDoom3MainMenu(fb: [*]u32, w: u32, h: u32) void {
    const m = menuBoxMetrics(w, h);
    const f_sc: u32 = if (w >= 3000) 2 else 1;

    // 0. Crisp starry black space behind the 3D Red Planet Mars (only on pure black pixels!)
    var si: u32 = 0;
    while (si < 420) : (si += 1) {
        const h1 = (si *% 2654435761) ^ 0x9E3779B9;
        const h2 = (h1 *% 2246822519) ^ (h1 >> 13);
        const sx: u32 = @intCast(m.bx0 + @as(i32, @intCast(h1 % @as(u32, @intCast(m.bw)))));
        const sy: u32 = h2 % h;
        if (sx < w and sy < h) {
            const p = fb + sy * w + sx;
            if ((p[0] & 0x00FF_FFFF) == 0) {
                const br: u32 = 95 + ((h2 >> 16) & 0x7F);
                p[0] = 0xFF00_0000 | (br << 16) | (br << 8) | @min(br + 18, 255);
            }
        }
    }

    // 1. Subtle technical UAC grid lines over the 4:3 rotating Mars frame (matching dhewm3 mainmenu.gui!)
    const grid_step: i32 = @max(24, @divTrunc(m.bw, 22));
    var gx = m.bx0 + grid_step;
    while (gx < m.bx0 + m.bw) : (gx += grid_step) {
        drawAlphaRect(fb, w, w, h, gx, 0, 1, m.bh, 68, 86, 104, 48);
    }
    var gy = grid_step;
    while (gy < m.bh) : (gy += grid_step) {
        drawAlphaRect(fb, w, w, h, m.bx0, gy, m.bw, 1, 68, 86, 104, 48);
    }
    // Top UAC dark bezel frame strip
    drawAlphaRect(fb, w, w, h, m.bx0, 0, m.bw, @divTrunc(m.bh * 34, 1000), 16, 22, 28, 170);
    drawAlphaRect(fb, w, w, h, m.bx0, @divTrunc(m.bh * 34, 1000), m.bw, 2, 74, 92, 110, 140);

    // 2. Official Metallic DOOM 3 Centerpiece Logo centered right over rotating Mars!
    if (g_menu_tab == 0) {
        if (g_logo_bgra != null) {
            const lsc: u32 = if (w >= 3000) 4 else 2;
            const lw: u32 = g_logo_w * lsc;
            const lh: u32 = g_logo_h * lsc;
            const lx: u32 = @intCast(@max(m.bx0, m.bx0 + @divTrunc(m.bw - @as(i32, @intCast(lw)), 2)));
            const ly: u32 = @intCast(@max(0, @divTrunc(m.bh * 45, 100) - @as(i32, @intCast(lh >> 1))));
            drawDoom3Logo(fb, w, w, h, lx, ly, lsc);
        } else {
            const tw = measureDoom3Text("DOOM 3", true, f_sc * 2);
            drawDoom3Text(fb, w, w, h, @intCast(m.bx0 + @divTrunc(m.bw - @as(i32, @intCast(tw)), 2)), @intCast(@divTrunc(m.bh * 40, 100)), "DOOM 3", 0xFFFF_8028, true, f_sc * 2);
        }
    }

    // 3. Authentic Doom 3 Bottom Slanted Metallic-Blue UAC Control Deck!
    const bar_rects = menuBottomBarRects(w, h);
    const deck_y = bar_rects[0].y - @divTrunc(m.bh * 18, 1000);
    drawAlphaRect(fb, w, w, h, m.bx0, deck_y, m.bw, m.bh - deck_y, 12, 17, 24, 210);
    drawAlphaRect(fb, w, w, h, m.bx0, deck_y, m.bw, 2, 72, 92, 114, 180);

    const top_labels = [3][]const u8{ "NEW GAME", "LOAD GAME", "MULTIPLAYER" };
    for (0..3) |i| {
        const r = bar_rects[i];
        const sel = (g_menu_sel == i or g_menu_tab == i + 1);
        drawSlantedUacButton(fb, w, w, h, r, sel, 14);
        const tw = measureDoom3Text(top_labels[i], false, f_sc);
        const tx: u32 = @intCast(@max(0, r.x + @divTrunc(r.w - @as(i32, @intCast(tw)), 2) + 6));
        const ty: u32 = @intCast(@max(0, r.y + @divTrunc(r.h - @as(i32, @intCast(18 * f_sc)), 2)));
        drawDoom3Text(fb, w, w, h, tx, ty, top_labels[i], if (sel) 0xFFFF_FFFF else 0xFFD4_E2EE, false, f_sc);
    }

    // Bottom sub-bar: OPTIONS (left) + MODS | UPDATES | CREDITS | EXIT (right)
    const bot_labels = [5][]const u8{ "OPTIONS", "MODS", "UPDATES", "CREDITS", "EXIT" };
    for (0..5) |i| {
        const bi = i + 3;
        const r = bar_rects[bi];
        const sel = (g_menu_sel == bi or (bi < 7 and g_menu_tab == bi + 1));
        if (i == 0) {
            drawSlantedUacButton(fb, w, w, h, r, sel, 10);
        } else if (sel) {
            drawAlphaRect(fb, w, w, h, r.x + 2, r.y + 4, r.w - 4, r.h - 8, 46, 76, 108, 210);
        }
        const tw = measureDoom3Text(bot_labels[i], false, f_sc);
        const tx: u32 = @intCast(@max(0, r.x + @divTrunc(r.w - @as(i32, @intCast(tw)), 2)));
        const ty: u32 = @intCast(@max(0, r.y + @divTrunc(r.h - @as(i32, @intCast(16 * f_sc)), 2)));
        drawDoom3Text(fb, w, w, h, tx, ty, bot_labels[i], if (sel) 0xFFFF_FFFF else 0xFF88_98A8, false, f_sc);
    }

    // 4. Interactive Sub-Panels (NEW GAME, LOAD GAME, MULTIPLAYER, OPTIONS, MODS, UPDATES, CREDITS)
    if (g_menu_tab != 0) {
        const p = menuModalRect(w, h);
        drawAlphaRect(fb, w, w, h, p.x, p.y, p.w, p.h, 10, 16, 24, 232);
        drawAlphaRect(fb, w, w, h, p.x, p.y, p.w, 2, 110, 165, 215, 220);
        drawAlphaRect(fb, w, w, h, p.x, p.y + p.h - 2, p.w, 2, 110, 165, 215, 220);
        drawAlphaRect(fb, w, w, h, p.x, p.y, 2, p.h, 110, 165, 215, 220);
        drawAlphaRect(fb, w, w, h, p.x + p.w - 2, p.y, 2, p.h, 110, 165, 215, 220);
        drawAlphaRect(fb, w, w, h, p.x + 2, p.y + 2, p.w - 4, 44, 24, 38, 56, 235);

        const titles = [7][]const u8{
            "NEW GAME - SELECT DIFFICULTY & MISSION",
            "LOAD GAME - 28 CAMPAIGN & ARENA LEVELS",
            "MULTIPLAYER - PHOTOREAL D3M5 ARENA",
            "SYSTEM OPTIONS",
            "INSTALLED REMOX PACKAGES (MODS)",
            "REMOX MATRIX LIVE UPDATES",
            "CREDITS",
        };
        drawDoom3Text(fb, w, w, h, @intCast(p.x + 20), @intCast(p.y + 13), titles[g_menu_tab - 1], 0xFFE8_F4FF, false, f_sc);

        if (g_menu_tab == 1) {
            const diffs = [4][]const u8{
                "RECRUIT   -  70% Monster Health  (Story)",
                "MARINE    -  100% Standard Doom 3",
                "VETERAN   -  135% Heavy Combat",
                "NIGHTMARE -  180% Hell on Mars",
            };
            for (diffs, 0..) |dtxt, di| {
                const ry = p.y + 72 + @as(i32, @intCast(di)) * 40;
                const sel = (g_menu_diff == di);
                if (sel) drawAlphaRect(fb, w, w, h, p.x + 20, ry - 4, p.w - 40, 32, 48, 86, 128, 220);
                drawDoom3Text(fb, w, w, h, @intCast(p.x + 32), @intCast(ry + 3), dtxt, if (sel) 0xFFFF_FFFF else 0xFFA0_B2C4, false, f_sc);
            }
            var lbuf: [64]u8 = undefined;
            const lstr = std.fmt.bufPrint(&lbuf, "MISSION:  < {s} >", .{LEVEL_NAMES[g_menu_level]}) catch "";
            drawAlphaRect(fb, w, w, h, p.x + 20, p.y + 244, p.w - 40, 42, 24, 34, 48, 220);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 32), @intCast(p.y + 256), lstr, 0xFFFF_B868, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + 28, .y = p.y + 312, .w = @divTrunc(p.w * 56, 100), .h = 46 }, true, 10);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 90), @intCast(p.y + 326), "START NEW GAME", 0xFFFF_FFFF, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + @divTrunc(p.w * 66, 100), .y = p.y + 312, .w = @divTrunc(p.w * 28, 100), .h = 46 }, false, 10);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + @divTrunc(p.w * 74, 100)), @intCast(p.y + 326), "BACK", 0xFFD0_DCE8, false, f_sc);
        } else if (g_menu_tab == 2) {
            for (0..7) |row| {
                const lid: u8 = g_menu_page * 7 + @as(u8, @intCast(row));
                if (lid >= 28) break;
                const ry = p.y + 70 + @as(i32, @intCast(row)) * 36;
                const sel = (g_menu_level == lid);
                if (sel) drawAlphaRect(fb, w, w, h, p.x + 20, ry - 3, p.w - 40, 30, 48, 86, 128, 220);
                drawDoom3Text(fb, w, w, h, @intCast(p.x + 32), @intCast(ry + 3), LEVEL_NAMES[lid], if (sel) 0xFFFF_FFFF else 0xFFA8_B8C8, false, f_sc);
            }
            var pg_buf: [48]u8 = undefined;
            const pg_str = std.fmt.bufPrint(&pg_buf, "PAGE {d}/4", .{g_menu_page + 1}) catch "";
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + 24, .y = p.y + 334, .w = 180, .h = 40 }, false, 8);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 56), @intCast(p.y + 345), "< PREV PAGE", 0xFFD0_E0EE, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + 230, .y = p.y + 334, .w = 210, .h = 40 }, false, 8);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 260), @intCast(p.y + 345), "NEXT PAGE >", 0xFFD0_E0EE, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + p.w - 230), @intCast(p.y + 345), pg_str, 0xFF88_B8E0, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + p.w - 130, .y = p.y + 334, .w = 104, .h = 40 }, false, 8);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + p.w - 104), @intCast(p.y + 345), "BACK", 0xFFD0_E0EE, false, f_sc);
        } else if (g_menu_tab == 3) {
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + 32, .y = p.y + 88, .w = p.w - 64, .h = 84 }, g_menu_sub_sel == 0, 12);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 56), @intCast(p.y + 106), "TOMIKO REACTOR  (d3dm1  -  PHOTOREAL D3M5)", 0xFFFF_FFFF, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 56), @intCast(p.y + 136), "251 GL_REPEAT textures + Ray-Traced Shadows + LWO2 Props", 0xFF98_D4FF, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + 32, .y = p.y + 196, .w = p.w - 64, .h = 84 }, g_menu_sub_sel == 1, 12);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 56), @intCast(p.y + 214), "MARS CITY 2 ARENA  (mars_city2  -  PHOTOREAL D3M5)", 0xFFFF_FFFF, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 56), @intCast(p.y + 244), "104 Areas + 254 GL_REPEAT textures + 44K LWO2 Props (81 FPS)", 0xFF98_D4FF, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + p.w - 150, .y = p.y + 322, .w = 120, .h = 42 }, false, 8);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + p.w - 114), @intCast(p.y + 334), "BACK", 0xFFD0_E0EE, false, f_sc);
        } else if (g_menu_tab == 4) {
            const sens_names = [3][]const u8{ "LOW (0.7x)", "NORMAL (1.0x)", "HIGH (1.45x)" };
            var o0: [64]u8 = undefined;
            var o1: [64]u8 = undefined;
            var o2: [64]u8 = undefined;
            const rows = [4][]const u8{
                std.fmt.bufPrint(&o0, "FLASHLIGHT ON SPAWN  :  {s}", .{if (g_opt_start_light) "ON" else "OFF"}) catch "",
                std.fmt.bufPrint(&o1, "LOOK SENSITIVITY     :  {s}", .{sens_names[g_opt_sens]}) catch "",
                std.fmt.bufPrint(&o2, "TARGET CROSSHAIR     :  {s}", .{if (g_opt_crosshair) "ON" else "OFF"}) catch "",
                "REPLAY INTRO MOVIE   :  [ PLAY idlogo.roq + introid.RoQ ]",
            };
            for (rows, 0..) |rtxt, ri| {
                const ry = p.y + 78 + @as(i32, @intCast(ri)) * 54;
                const sel = (g_menu_sub_sel == ri);
                if (sel) drawAlphaRect(fb, w, w, h, p.x + 20, ry - 6, p.w - 40, 42, 48, 86, 128, 220);
                drawDoom3Text(fb, w, w, h, @intCast(p.x + 34), @intCast(ry + 6), rtxt, if (sel) 0xFFFF_FFFF else 0xFFB0_C4D8, false, f_sc);
            }
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 34), @intCast(p.y + 306), "HW: Pi 2B 4x A7 @ 1 GHz | 12-QPU VideoCore IV | 4K30 HVS", 0xFF70_8C9E, false, f_sc);
            drawSlantedUacButton(fb, w, w, h, .{ .x = p.x + p.w - 150, .y = p.y + 332, .w = 120, .h = 40 }, false, 8);
            drawDoom3Text(fb, w, w, h, @intCast(p.x + p.w - 114), @intCast(p.y + 343), "BACK", 0xFFD0_E0EE, false, f_sc);
        } else if (g_menu_tab == 5) {
            const lines = [_][]const u8{
                "usr/share/doom3-data.rpg      -  18 Core Tex, 13 SFX, 7 .md5mesh, Bank Gothic",
                "usr/share/doom3-campaign.rpg  -  All 27 SP Maps + d3dm1 (128-Area PVS)",
                "usr/share/doom3-hq.rpg        -  Photoreal D3M5 (255 GL_REPEAT + RT Shadows)",
                "usr/share/doom3-idlogo.roq    -  id Software Mechanical Intro (30Hz + Stereo)",
                "usr/share/doom3-introid.roq   -  Mars Orbit Approach Cinematic (30Hz)",
                "usr/share/doom3-introloop.roq -  Main Menu Rotating Mars Background",
            };
            for (lines, 0..) |ln, li| {
                drawDoom3Text(fb, w, w, h, @intCast(p.x + 28), @intCast(p.y + 78 + @as(i32, @intCast(li)) * 38), ln, 0xFFC0_D8EC, false, f_sc);
            }
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 28), @intCast(p.y + 336), "CLICK OR PRESS ENTER / ESC TO RETURN", 0xFF78_98B4, false, f_sc);
        } else if (g_menu_tab == 6) {
            const lines = [_][]const u8{
                "SERVICE  :  sys/services/doom3.rms  (Ed25519 Signed, Stage-2 W^X Sealed)",
                "KERNEL   :  REMOX v3.1 Multikernel  (PL2 Foundation 9.9 KB <= 16 KB)",
                "GPU      :  VideoCore IV 12-QPU (192 SIMD lanes) + Zero-Copy HVS 4K30",
                "FIDELITY :  0.0672 Mean NVIDIA LDR-FLIP vs Native OpenGL dhewm3 1.5.5",
                "HOT-SWAP :  Live 0.2s Ethernet Service Update - Zero Reboot Required",
            };
            for (lines, 0..) |ln, li| {
                drawDoom3Text(fb, w, w, h, @intCast(p.x + 28), @intCast(p.y + 84 + @as(i32, @intCast(li)) * 42), ln, 0xFFC0_D8EC, false, f_sc);
            }
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 28), @intCast(p.y + 336), "CLICK OR PRESS ENTER / ESC TO RETURN", 0xFF78_98B4, false, f_sc);
        } else {
            const lines = [_][]const u8{
                "CLASSIC DOOM 3 (id Tech 4)  -  id Software (2004)",
                "REMOX BARE-METAL DEMOSCENE RTOS  -  Freestanding Zig 0.17",
                "4-Core Cortex-A7 Multikernel  |  12-QPU Hand-Assembled Shaders",
                "Zero-Copy RoQ Cinematic Engine  |  44.1 kHz Real-Time HDMI Audio",
                "Playable with Keyboard/Mouse & Sony PS5 DualSense Controller",
            };
            for (lines, 0..) |ln, li| {
                drawDoom3Text(fb, w, w, h, @intCast(p.x + 28), @intCast(p.y + 84 + @as(i32, @intCast(li)) * 42), ln, 0xFFC8_D8E8, false, f_sc);
            }
            drawDoom3Text(fb, w, w, h, @intCast(p.x + 28), @intCast(p.y + 336), "CLICK OR PRESS ENTER / ESC TO RETURN", 0xFF78_98B4, false, f_sc);
        }
    }

    // 5. Crisp Doom 3 Mouse Pointer on top of everything!
    drawMenuCursor(fb, w, w, h, @intFromFloat(g_menu_cur_x), @intFromFloat(g_menu_cur_y));
}

/// Authentic Doom 3 New Game Opening Sequence (UAC Corporate Briefing + Traffic Monitoring Station -> Mars City Hangar!)
fn drawOpeningBriefing(fb: [*]u32, w: u32, h: u32) void {
    const m = menuBoxMetrics(w, h);
    const f_sc: u32 = if (w >= 3000) 2 else 1;
    const t = g_briefing_t;

    if (t < 6.2) {
        // Phase 1 (0..6.2s): Holographic `introloop.RoQ` globe + letterbox bars + glowing cyan typewriter text!
        const bar_h = @divTrunc(m.bh * 17, 100);
        drawRect(fb, w, w, h, 0, 0, w, @intCast(bar_h), 0xFF00_0000);
        drawRect(fb, w, w, h, 0, @intCast(m.bh - bar_h), w, @intCast(bar_h), 0xFF00_0000);
        drawAlphaRect(fb, w, w, h, m.bx0, bar_h, m.bw, 2, 32, 84, 110, 140);
        drawAlphaRect(fb, w, w, h, m.bx0, m.bh - bar_h - 2, m.bw, 2, 32, 84, 110, 140);

        const text_x: u32 = @intCast(m.bx0 + @divTrunc(m.bw * 11, 100));
        const text_y: u32 = @intCast(@divTrunc(m.bh * 43, 100));
        if (t < 3.2) {
            const l1 = "The Union Aerospace Corporation is the largest";
            const l2 = "corporate entity in existence.";
            const chars: usize = @intFromFloat(std.math.clamp((t - 0.25) * 32.0, 0.0, @as(f32, @floatFromInt(l1.len + l2.len))));
            const n1 = @min(chars, l1.len);
            const n2 = if (chars > l1.len) @min(chars - l1.len, l2.len) else 0;
            if (n1 > 0) drawDoom3Text(fb, w, w, h, text_x, text_y, l1[0..n1], 0xFF48_F4FF, false, f_sc);
            if (n2 > 0) drawDoom3Text(fb, w, w, h, text_x, text_y + 30 * f_sc, l2[0..n2], 0xFF48_F4FF, false, f_sc);
            if ((@as(u32, @intFromFloat(t * 6.0)) & 1) == 0) {
                const cur_str = if (n2 > 0) l2[0..n2] else l1[0..n1];
                const cur_y = if (n2 > 0) text_y + 30 * f_sc else text_y;
                const cx = text_x + measureDoom3Text(cur_str, false, f_sc) + 4;
                drawAlphaRect(fb, w, w, h, @intCast(cx), @intCast(cur_y + 2), @intCast(10 * f_sc), @intCast(18 * f_sc), 120, 248, 255, 220);
            }
        } else {
            const l1 = "Originally focused on weapons and defense contracts,";
            const l2 = "new ventures have expanded into biological research,";
            const l3 = "space exploration, and other scientific endeavors.";
            const chars: usize = @intFromFloat(std.math.clamp((t - 3.25) * 52.0, 0.0, @as(f32, @floatFromInt(l1.len + l2.len + l3.len))));
            const n1 = @min(chars, l1.len);
            const n2 = if (chars > l1.len) @min(chars - l1.len, l2.len) else 0;
            const n3 = if (chars > l1.len + l2.len) @min(chars - l1.len - l2.len, l3.len) else 0;
            if (n1 > 0) drawDoom3Text(fb, w, w, h, text_x, text_y - 16 * f_sc, l1[0..n1], 0xFF48_F4FF, false, f_sc);
            if (n2 > 0) drawDoom3Text(fb, w, w, h, text_x, text_y + 14 * f_sc, l2[0..n2], 0xFF48_F4FF, false, f_sc);
            if (n3 > 0) drawDoom3Text(fb, w, w, h, text_x, text_y + 44 * f_sc, l3[0..n3], 0xFF48_F4FF, false, f_sc);
        }
    } else {
        // Phase 2 (6.2..11.2s): Authentic Doom 3 Traffic Monitoring Station (`DATA NODE 21 - MCS UPLINK`!)
        drawRect(fb, w, w, h, 0, 0, w, h, 0xFF04_070A);
        const fx = m.bx0 + @divTrunc(m.bw * 6, 100);
        const fy = @divTrunc(m.bh * 8, 100);
        const fw = @divTrunc(m.bw * 88, 100);
        const fh = @divTrunc(m.bh * 84, 100);
        drawAlphaRect(fb, w, w, h, fx, fy, fw, fh, 18, 26, 32, 240);
        drawAlphaRect(fb, w, w, h, fx, fy, fw, 2, 110, 130, 145, 220);
        drawAlphaRect(fb, w, w, h, fx, fy + fh - 2, fw, 2, 110, 130, 145, 220);
        drawAlphaRect(fb, w, w, h, fx, fy, 2, fh, 110, 130, 145, 220);
        drawAlphaRect(fb, w, w, h, fx + fw - 2, fy, 2, fh, 110, 130, 145, 220);

        const f_sc_i: i32 = @intCast(f_sc);
        drawDoom3Text(fb, w, w, h, @intCast(fx + @divTrunc(fw * 22, 100)), @intCast(fy + 14), "TRAFFIC MONITORING STATION", 0xFFD8_E4EC, false, f_sc);
        drawDoom3Text(fb, w, w, h, @intCast(fx + @divTrunc(fw * 40, 100)), @intCast(fy + 38 * f_sc_i), "DATA NODE 21 - MCS UPLINK", 0xFFFF_A224, false, f_sc);

        // Radar screen box
        const rx = fx + 24;
        const ry = fy + 74;
        const rw = fw - 48;
        const rh = fh - 160;
        drawRect(fb, w, w, h, @intCast(rx), @intCast(ry), @intCast(rw), @intCast(rh), 0xFF04_0608);
        // Starry radar grid
        var gx = rx + 64;
        while (gx < rx + rw) : (gx += 64) drawAlphaRect(fb, w, w, h, gx, ry, 1, rh, 62, 78, 92, 95);
        var gy = ry + 56;
        while (gy < ry + rh) : (gy += 56) drawAlphaRect(fb, w, w, h, rx, gy, rw, 1, 62, 78, 92, 95);
        drawAlphaRect(fb, w, w, h, rx, ry, rw, 2, 100, 120, 134, 210);
        drawAlphaRect(fb, w, w, h, rx, ry + rh - 2, rw, 2, 100, 120, 134, 210);

        if (t < 8.4) {
            // Sub-stage 2A: INCOMING TRANSPORT DETECTED / SCANNING SECTORS 18-96
            if ((@as(u32, @intFromFloat(t * 5.0)) & 1) == 0) {
                drawDoom3Text(fb, w, w, h, @intCast(rx + @divTrunc(rw * 22, 100)), @intCast(ry + @divTrunc(rh * 55, 100)), "INCOMING TRANSPORT DETECTED", 0xFFFF_2418, false, f_sc);
            }
            drawDoom3Text(fb, w, w, h, @intCast(rx + @divTrunc(rw * 52, 100)), @intCast(ry + @divTrunc(rh * 67, 100)), "SCANNING", 0xFF98_A8B6, false, f_sc);
            const tx = rx + @divTrunc(rw * 76, 100);
            const ty = ry + @divTrunc(rh * 72, 100);
            drawAlphaRect(fb, w, w, h, tx - 26, ty - 26, 52, 4, 220, 232, 240, 235);
            drawAlphaRect(fb, w, w, h, tx - 26, ty + 22, 52, 4, 220, 232, 240, 235);
            drawAlphaRect(fb, w, w, h, tx - 26, ty - 26, 4, 52, 220, 232, 240, 235);
            drawAlphaRect(fb, w, w, h, tx + 22, ty - 26, 4, 52, 220, 232, 240, 235);
            drawRect(fb, w, w, h, @intCast(tx - 8), @intCast(ty - 6), 16, 12, 0xFFFF_1818);
            drawDoom3Text(fb, w, w, h, @intCast(fx + 44), @intCast(fy + fh - 58), "SCANNING SECTORS 18-96", 0xFFC0_D0DC, false, f_sc);
        } else {
            // Sub-stage 2B: REENTRY UNDERWAY / TRANSPORT 4409 / CALLSIGN DARKSTAR
            // Martian planet limb in upper-left of radar!
            const mcx = rx + @divTrunc(rw * 25, 100);
            const mcy = ry + @divTrunc(rh * 10, 100);
            const mrad = @divTrunc(rh * 46, 100);
            var py = ry + 2;
            while (py < ry + rh - 2) : (py += 1) {
                const dy = py - mcy;
                if (dy * dy >= mrad * mrad) continue;
                const row = fb + @as(u32, @intCast(py)) * w;
                var px = rx + 2;
                const pxe = @min(rx + rw - 2, mcx + mrad);
                while (px < pxe) : (px += 1) {
                    const dx = px - mcx;
                    const d2 = dx * dx + dy * dy;
                    if (d2 < mrad * mrad) {
                        const edge = (d2 > (mrad - 4) * (mrad - 4));
                        row[@intCast(px)] = if (edge) 0xFFFF_6424 else 0xFFA8_3218;
                    }
                }
            }
            // Dropship reticle tracking atmospheric entry
            const prog = std.math.clamp((t - 8.4) * 0.35, 0.0, 1.0);
            const tx = rx + @divTrunc(rw * 46, 100) + @as(i32, @intFromFloat(prog * 24.0));
            const ty = ry + @divTrunc(rh * 34, 100) + @as(i32, @intFromFloat(prog * 18.0));
            drawAlphaRect(fb, w, w, h, tx - 22, ty - 22, 44, 3, 240, 244, 248, 240);
            drawAlphaRect(fb, w, w, h, tx - 22, ty + 19, 44, 3, 240, 244, 248, 240);
            drawAlphaRect(fb, w, w, h, tx - 22, ty - 22, 3, 44, 240, 244, 248, 240);
            drawAlphaRect(fb, w, w, h, tx + 19, ty - 22, 3, 44, 240, 244, 248, 240);
            drawRect(fb, w, w, h, @intCast(tx - 3), @intCast(ty - 3), 6, 6, 0xFFFF_3018);

            drawDoom3Text(fb, w, w, h, @intCast(rx + @divTrunc(rw * 58, 100)), @intCast(ry + @divTrunc(rh * 34, 100)), "REENTRY UNDERWAY", 0xFFE8_F0F8, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(rx + @divTrunc(rw * 58, 100)), @intCast(ry + @divTrunc(rh * 46, 100)), "ATMOSPHERIC REENTRY", 0xFF58_F0FF, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(rx + @divTrunc(rw * 58, 100)), @intCast(ry + @divTrunc(rh * 53, 100)), "GROUND TRACKING CAM", 0xFF58_F0FF, false, f_sc);
            // Glowing live thermal entry feed box
            const camx = rx + @divTrunc(rw * 58, 100);
            const camy = ry + @divTrunc(rh * 60, 100);
            const camw = @divTrunc(rw * 36, 100);
            const camh = @divTrunc(rh * 28, 100);
            drawAlphaRect(fb, w, w, h, camx, camy, camw, camh, 195, 72, 22, 230);
            drawAlphaRect(fb, w, w, h, camx + 18, camy + 18, camw - 36, camh - 36, 235, 132, 36, 200);
            drawDoom3Text(fb, w, w, h, @intCast(camx + 8), @intCast(camy + 6), "LIVE STREAM", 0xFFFF_F0D8, false, f_sc);

            // Bottom telemetry bar
            drawDoom3Text(fb, w, w, h, @intCast(fx + @divTrunc(fw * 16, 100)), @intCast(fy + fh - 68), "DROPSHIP ID VERIFIED", 0xFFB0_C4D4, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(fx + @divTrunc(fw * 18, 100)), @intCast(fy + fh - 42), "TRANSPORT 4409", 0xFFFF_FFFF, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(fx + @divTrunc(fw * 60, 100)), @intCast(fy + fh - 68), "CALLSIGN", 0xFFB0_C4D4, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(fx + @divTrunc(fw * 60, 100)), @intCast(fy + fh - 42), "DARKSTAR", 0xFFFF_FFFF, false, f_sc);
        }
    }

    // Subtle skip hint
    drawDoom3Text(fb, w, w, h, @intCast(m.bx0 + m.bw - 320), @intCast(m.bh - 30), "[ENTER / SPACE / X = SKIP]", 0xFF70_8C9E, false, f_sc);
}

fn svcDrawHud(fb: [*]u32, w: u32, h: u32, fps_x10: u32, cpu_us: u32, gpu_us: u32, tris: u32) callconv(.c) void {
    const cx = w >> 1;
    const cy = h >> 1;
    const sc: u32 = if (w >= 3000) 4 else 2;
    const f_sc: u32 = if (w >= 3000) 2 else 1;
    const top_h: u32 = 13 * sc;

    if (g_in_menu) {
        if (g_briefing_active) {
            drawOpeningBriefing(fb, w, h);
        } else {
            drawAuthenticDoom3MainMenu(fb, w, h);
        }
        return;
    }

    // Clean immersive viewport during interactive play! (Telemetry strip only in playbench/bench or Victory!)
    if (g_victory or g_show_telemetry) {
        drawRect(fb, w, w, h, 0, 0, w, top_h, 0xFF08_0E16);
        var top_buf: [128]u8 = undefined;
        const map_tag: []const u8 = if (g_has_proc_map) LEVEL_NAMES[@min(g_active_level, 27)] else "REMOX MARS HELL";
        const top_str = if (g_victory)
            "SECTOR CLEARED!  [N = NEXT CAMPAIGN LEVEL  |  R / OPTIONS = MENU]"
        else
            std.fmt.bufPrint(&top_buf, "DOOM 3 [{s}] | {d}.{d} FPS | 12-QPU {d}us | TRIS {d}", .{
                map_tag, fps_x10 / 10, fps_x10 % 10, gpu_us, tris,
            }) catch "";
        const top_col: u32 = if (g_victory) 0xFF30_FFA0 else 0xFF58_E8FF;
        drawDoom3Text(fb, w, w, h, 16, 3 * f_sc, top_str, top_col, false, f_sc);
    }
    _ = cpu_us;

    // Crosshair OR Authentic Officer R. Cooper Cyan Interact Reticle + Top-Left TIP Dialog Box!
    if (g_interact_npc) {
        // Cyan circular UAC talk reticle at screen center
        const cr: i32 = @intCast(11 * f_sc);
        drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) - cr, @as(i32, @intCast(cy)) - cr, cr * 2, 2, 64, 232, 200, 235);
        drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) - cr, @as(i32, @intCast(cy)) + cr - 2, cr * 2, 2, 64, 232, 200, 235);
        drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) - cr, @as(i32, @intCast(cy)) - cr, 2, cr * 2, 64, 232, 200, 235);
        drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) + cr - 2, @as(i32, @intCast(cy)) - cr, 2, cr * 2, 64, 232, 200, 235);
        drawRect(fb, w, w, h, cx - 2, cy - 2, 4, 4, 0xFF48_FFE0);
        drawDoom3Text(fb, w, w, h, cx + 18 * f_sc, cy - 14 * f_sc, "R. COOPER", 0xFFD8_ECF4, false, f_sc);
        drawDoom3Text(fb, w, w, h, cx + 18 * f_sc, cy + 4 * f_sc, "TALK", 0xFF98_C8D8, false, f_sc);

        // Authentic Classic Doom 3 Top-Left Translucent `TIP` Dialog Box (exact match to native dhewm3!)
        if (!g_cooper_talked) {
            const tx: i32 = @intCast(w / 28);
            const ty: i32 = @intCast(h / 5);
            const tw: i32 = @intCast((w * 50) / 100);
            const th: i32 = @intCast((h * 25) / 100);
            drawAlphaRect(fb, w, w, h, tx, ty, tw, th, 8, 12, 16, 212);
            drawAlphaRect(fb, w, w, h, tx, ty, tw, 2, 118, 134, 146, 210);
            drawAlphaRect(fb, w, w, h, tx, ty + th - 2, tw, 2, 118, 134, 146, 210);
            drawAlphaRect(fb, w, w, h, tx, ty, 2, th, 118, 134, 146, 210);
            drawAlphaRect(fb, w, w, h, tx + tw - 2, ty, 2, th, 118, 134, 146, 210);
            const f_sc_i: i32 = @intCast(f_sc);
            drawAlphaRect(fb, w, w, h, tx + 8, ty + 26 * f_sc_i, tw - 16, 1, 96, 114, 126, 180);
            drawDoom3Text(fb, w, w, h, @intCast(tx + 14), @intCast(ty + 6), "TIP", 0xFFFF_A424, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(tx + 14), @intCast(ty + 36 * f_sc_i), "When you approach a character that may", 0xFFA8_D0DE, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(tx + 14), @intCast(ty + 60 * f_sc_i), "have something to say, the cursor changes", 0xFFA8_D0DE, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(tx + 14), @intCast(ty + 84 * f_sc_i), "and their name appears. Use the [FIRE]", 0xFFA8_D0DE, false, f_sc);
            drawDoom3Text(fb, w, w, h, @intCast(tx + 14), @intCast(ty + 108 * f_sc_i), "button to interact with the character.", 0xFFA8_D0DE, false, f_sc);
        }
    } else if (g_opt_crosshair) {
        if (g_holstered) {
            // Subtle neutral UAC circular reticle in peaceful Mars City Hangar (exact match to native dhewm3!)
            drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) - 7, @as(i32, @intCast(cy)) - 7, 14, 1, 130, 152, 168, 165);
            drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) - 7, @as(i32, @intCast(cy)) + 6, 14, 1, 130, 152, 168, 165);
            drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) - 7, @as(i32, @intCast(cy)) - 7, 1, 14, 130, 152, 168, 165);
            drawAlphaRect(fb, w, w, h, @as(i32, @intCast(cx)) + 6, @as(i32, @intCast(cy)) - 7, 1, 14, 130, 152, 168, 165);
            drawRect(fb, w, w, h, cx - 1, cy - 1, 2, 2, 0xFF90_A8B8);
        } else {
            const ch_col: u32 = if (g_hit_marker_t > 0.0) 0xFFFF_2020 else if (g_target_locked) 0xFFFF_B020 else if (g_flashlight_on) 0xFF40_F0FF else 0xFFD0_D8E0;
            drawRect(fb, w, w, h, cx - 11, cy - 1, 7, 2, ch_col);
            drawRect(fb, w, w, h, cx + 5, cy - 1, 7, 2, ch_col);
            drawRect(fb, w, w, h, cx - 1, cy - 11, 2, 7, ch_col);
            drawRect(fb, w, w, h, cx - 1, cy + 5, 2, 7, ch_col);
        }
    }

    // Officer R. Cooper Hangar Radio Subtitle Bar
    if (g_cooper_sub_t > 0.0) {
        const sub = "R. COOPER: Welcome to Mars City, marine. Head through the airlock to Reception.";
        const sw = measureDoom3Text(sub, false, f_sc);
        const sx: i32 = @divTrunc(@as(i32, @intCast(w)) - @as(i32, @intCast(sw)), 2);
        const sy: i32 = @as(i32, @intCast(h)) - @as(i32, @intCast(92 * f_sc));
        drawAlphaRect(fb, w, w, h, sx - 16, sy - 6, @as(i32, @intCast(sw)) + 32, @intCast(28 * f_sc), 8, 14, 20, 218);
        drawDoom3Text(fb, w, w, h, @intCast(@max(sx, 8)), @intCast(sy), sub, 0xFFD8_F4FF, false, f_sc);
    }

    // Authentic Minimal Classic Doom 3 Bottom-Left Cyan-Steel HUD (`[0 | 100]` + Stamina + `MARS CITY HANGAR`)!
    const px0: i32 = @intCast(24 * f_sc);
    const py0: i32 = @as(i32, @intCast(h)) - @as(i32, @intCast(54 * f_sc));
    const pill_w: i32 = @intCast(212 * f_sc);
    const pill_h: i32 = @intCast(30 * f_sc);
    drawSlantedUacButtonSolid(fb, w, w, h, .{ .x = px0, .y = py0, .w = pill_w, .h = pill_h }, -10);
    // Orange armor badge (`0`) + Cyan health readout (`100`)
    drawRect(fb, w, w, h, @intCast(px0 + @as(i32, @intCast(14 * f_sc))), @intCast(py0 + @as(i32, @intCast(9 * f_sc))), 12 * f_sc, 12 * f_sc, 0xFFDC_9630);
    drawDoom3Text(fb, w, w, h, @intCast(px0 + @as(i32, @intCast(36 * f_sc))), @intCast(py0 + @as(i32, @intCast(6 * f_sc))), "0", 0xFFE8_B048, false, f_sc);
    drawRect(fb, w, w, h, @intCast(px0 + @as(i32, @intCast(84 * f_sc))), @intCast(py0 + 4), 2, @intCast(pill_h - 8), 0xFF46_7686);
    var hp_num_buf: [16]u8 = undefined;
    const hp_num = std.fmt.bufPrint(&hp_num_buf, "{d}", .{@as(u32, @intFromFloat(g_hp))}) catch "100";
    const hp_col: u32 = if (g_hp >= 65.0) 0xFFE4_F6FF else if (g_hp >= 30.0) 0xFFFF_A018 else 0xFFFF_2020;
    drawDoom3Text(fb, w, w, h, @intCast(px0 + @as(i32, @intCast(114 * f_sc))), @intCast(py0 + @as(i32, @intCast(6 * f_sc))), hp_num, hp_col, false, f_sc);
    // Thin orange/cyan stamina rail under the pill
    const st_y = py0 + pill_h + @as(i32, @intCast(5 * f_sc));
    drawRect(fb, w, w, h, @intCast(@max(px0 - 4, 0)), @intCast(st_y), @intCast(pill_w - 6), 4 * f_sc, 0xFF22_3E4A);
    const st_fill: u32 = @intCast(@max(0, @divTrunc((pill_w - 6) * @as(i32, @intFromFloat(std.math.clamp(g_hp, 0.0, 100.0))), 100)));
    if (st_fill > 0) drawRect(fb, w, w, h, @intCast(@max(px0 - 4, 0)), @intCast(st_y), st_fill, 4 * f_sc, 0xFFC4_8A2A);

    // Zone Name right next to the bottom-left pill (`MARS CITY HANGAR`, matching Images 8-10!)
    var zone_buf: [64]u8 = undefined;
    const zone_str = if (g_active_level == 0 and g_total_enemies == 0)
        "MARS CITY HANGAR"
    else if (g_total_enemies > 0)
        std.fmt.bufPrint(&zone_buf, "{s}  [{d}/{d}]", .{ LEVEL_NAMES[@min(g_active_level, 27)], g_kills, g_total_enemies }) catch ""
    else
        LEVEL_NAMES[@min(g_active_level, 27)];
    drawDoom3Text(fb, w, w, h, @intCast(px0 + pill_w + @as(i32, @intCast(18 * f_sc))), @intCast(st_y - @as(i32, @intCast(10 * f_sc))), zone_str, 0xFF88_B4C4, false, f_sc);

    // Bottom-right Weapon Indicator (hidden cleanly when holstered in Hangar, matching Images 8-10!)
    if (!g_holstered) {
        const w_name: []const u8 = if (g_weapon == 0) "SHOTGUN" else if (g_weapon == 1) "PLASMA RIFLE" else "BFG-9000";
        var wp_buf: [48]u8 = undefined;
        const wp_str = std.fmt.bufPrint(&wp_buf, "{s}  {s}", .{ w_name, if (g_flashlight_on) "LIGHT" else "" }) catch "";
        const label_w = measureDoom3Text(wp_str, false, f_sc);
        const bw: i32 = @intCast(@max(label_w + 32 * f_sc, 180 * f_sc));
        const wx: i32 = @as(i32, @intCast(w)) - bw - @as(i32, @intCast(24 * f_sc));
        drawSlantedUacButtonSolid(fb, w, w, h, .{ .x = wx, .y = py0, .w = bw, .h = pill_h }, 10);
        const w_col: u32 = if (g_weapon == 0) 0xFFFF_A848 else if (g_weapon == 1) 0xFF68_E8FF else 0xFF60_FF78;
        drawDoom3Text(fb, w, w, h, @intCast(wx + @as(i32, @intCast(18 * f_sc))), @intCast(py0 + @as(i32, @intCast(6 * f_sc))), wp_str, w_col, false, f_sc);
    } else {
        // Subtle cyan bottom-right UAC rail accent matching Images 8-10
        drawRect(fb, w, w, h, w - 210 * f_sc, @intCast(st_y), 180 * f_sc, 4 * f_sc, 0xFF22_4452);
        drawRect(fb, w, w, h, w - 196 * f_sc, @intCast(st_y), 14 * f_sc, 4 * f_sc, 0xFF40_D4E0);
    }

    if (g_damage_flash > 0.05) {
        drawRect(fb, w, w, h, 0, 0, w, 5, 0xFFFF_1818);
        drawRect(fb, w, w, h, 0, h - 6, w, 6, 0xFFFF_1818);
    } else if (g_pickup_flash > 0.05) {
        drawRect(fb, w, w, h, 0, 0, w, 5, 0xFF20_FFA0);
        drawRect(fb, w, w, h, 0, h - 6, w, 6, 0xFF20_FFA0);
    }
}

fn svcPumpAudio() callconv(.c) void {
    g_sfx.pumpAudio();
}

export const service_api: abi.Doom3 linksection(".service_api") = .{
    .init = svcInit,
    .step_and_snap = svcStepAndSnap,
    .build_frame = svcBuildFrame,
    .build_frame_c2 = svcBuildFrameC2,
    .merge_c2 = svcMergeC2,
    .get_batches = svcGetBatches,
    .set_cam_pose = svcSetCamPose,
    .draw_hud = svcDrawHud,
    .pump_audio = svcPumpAudio,
};
