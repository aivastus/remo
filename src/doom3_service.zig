//! REMOX: MARS HELL — Ed25519-Signed, Stage-2 W^X Live-Reloadable Matrix Service (`sys/services/doom3.rms`)!
//! Zero kernel dependencies: talks exclusively via `abi.Doom3Host` so the ENTIRE Doom 3 engine
//! (512x512 T-format texture atlas, 12-light Blinn-Phong + OLED fog + Reinhard lighting, 3D frustum clipper,
//! sculpted monsters/AI, weapons, HUD, 44.1 kHz audio synth) can be hot-swapped live in 0.1s with ZERO reboot!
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
    dir: Vec3 = .{ .x = 0, .y = 0, .z = 1 },
    spot_cos_outer: f32 = 0.85,
    spot_inv_span: f32 = 10.0,
};

const EnemyKind = enum(u8) { trooper, imp, hellknight };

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
    death_t: f32 = 0,
};

const Projectile = struct {
    active: bool = false,
    from_player: bool = true,
    kind: u8 = 1,
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    vel: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    life: f32 = 0,
};

const Pickup = struct {
    active: bool = false,
    kind: u8 = 0,
    pos: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
};

const Box2D = struct { min_x: f32, max_x: f32, min_z: f32, max_z: f32 };

const MAX_QUADS = 2600;
const MAX_COLLIDERS = 64;
const MAX_ENEMIES = 16;
const MAX_PROJS = 24;
const MAX_PICKUPS = 12;
const MAX_LIGHTS = 12;

var g_quads: [MAX_QUADS]WorldQuad = undefined;
var g_num_quads: usize = 0;
var g_colliders: [MAX_COLLIDERS]Box2D = undefined;
var g_num_colliders: usize = 0;
var g_enemies: [MAX_ENEMIES]Enemy = undefined;
var g_projs: [MAX_PROJS]Projectile = undefined;
var g_pickups: [MAX_PICKUPS]Pickup = undefined;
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
var g_ammo_cells: i32 = 120;
var g_weapon: u8 = 1;
var g_flashlight_on: bool = true;
var g_fire_cd: f32 = 0.0;
var g_recoil: f32 = 0.0;
var g_muzzle_t: f32 = 0.0;
var g_damage_flash: f32 = 0.0;
var g_hit_marker_t: f32 = 0.0;
var g_walk_bob: f32 = 0.0;
var g_kills: u32 = 0;
var g_world_time: f32 = 0.0;

const SfxState = struct {
    drone_ph0: f32 = 0,
    drone_ph1: f32 = 0,
    shot_env: f32 = 0,
    shot_ph: f32 = 0,
    plasma_env: f32 = 0,
    plasma_ph: f32 = 0,
    bfg_env: f32 = 0,
    bfg_ph: f32 = 0,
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
            4 => self.pain_env = 0.80,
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
                self.drone_ph0 += 55.0 * 6.283185 * inv_sr;
                if (self.drone_ph0 > 6.283185) self.drone_ph0 -= 6.283185;
                self.drone_ph1 += 110.0 * 6.283185 * inv_sr;
                if (self.drone_ph1 > 6.283185) self.drone_ph1 -= 6.283185;
                var mix: f32 = (@sin(self.drone_ph0) * 0.055 + @sin(self.drone_ph1) * 0.018);

                if (self.shot_env > 0.002) {
                    const freq = 35.0 + self.shot_env * 85.0;
                    self.shot_ph += freq * 6.283185 * inv_sr;
                    const body = @sin(self.shot_ph) * 0.55 + self.nextNoise() * 0.55;
                    mix += body * self.shot_env * 0.65;
                    self.shot_env *= 0.99945;
                }
                if (self.plasma_env > 0.002) {
                    const freq = 240.0 + self.plasma_env * 920.0;
                    self.plasma_ph += freq * 6.283185 * inv_sr;
                    const wave = @sin(self.plasma_ph + @sin(self.plasma_ph * 2.0) * 0.9);
                    mix += wave * self.plasma_env * 0.36;
                    self.plasma_env *= 0.99915;
                }
                if (self.bfg_env > 0.002) {
                    const freq = 48.0 + self.bfg_env * 130.0;
                    self.bfg_ph += freq * 6.283185 * inv_sr;
                    const wave = @sin(self.bfg_ph) * 0.6 + @sin(self.bfg_ph * 3.0) * 0.30;
                    mix += wave * self.bfg_env * 0.60;
                    self.bfg_env *= 0.99972;
                }
                if (self.hit_env > 0.003) {
                    mix += (self.nextNoise() * 0.4 + @sin(self.drone_ph1 * 2.5) * 0.35) * self.hit_env * 0.35;
                    self.hit_env *= 0.9986;
                }
                if (self.pain_env > 0.003) {
                    mix += @sin(self.drone_ph0 * 1.4) * self.pain_env * 0.45;
                    self.pain_env *= 0.9992;
                }

                const clamped = std.math.clamp(mix, -0.88, 0.88);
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

    // SECTOR 1: Main Security Hall
    addRoomShellTex(-8.0, 8.0, 0.0, 5.2, 16.0, 32.0, steel_w, steel_f, steel_c, true, true, false, false, .uac_wall, .floor_grate, .tech_ceil);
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

    // SECTOR 4: The Hell Breach Sanctum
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

fn resetGameplay() void {
    g_px = 0.0;
    g_py = 1.65;
    g_pz = 2.5;
    g_yaw = 0.0;
    g_pitch = 0.0;
    g_hp = 100.0;
    g_ammo_shells = 32;
    g_ammo_cells = 140;
    g_weapon = 1;
    g_flashlight_on = true;
    g_fire_cd = 0;
    g_recoil = 0;
    g_muzzle_t = 0;
    g_damage_flash = 0;
    g_hit_marker_t = 0;
    g_kills = 0;
    g_world_time = 0;

    for (&g_projs) |*p| p.active = false;
    for (&g_enemies) |*e| e.alive = false;

    const spawns = [_]struct { k: EnemyKind, x: f32, z: f32, hp: f32 }{
        .{ .k = .trooper, .x = -1.6, .z = 12.5, .hp = 55 },
        .{ .k = .imp, .x = 2.2, .z = 19.5, .hp = 85 },
        .{ .k = .trooper, .x = -2.4, .z = 25.0, .hp = 55 },
        .{ .k = .imp, .x = 5.8, .z = 24.0, .hp = 85 },
        .{ .k = .imp, .x = -5.8, .z = 29.5, .hp = 85 },
        .{ .k = .imp, .x = -4.2, .z = 36.5, .hp = 95 },
        .{ .k = .imp, .x = 4.5, .z = 44.5, .hp = 95 },
        .{ .k = .trooper, .x = 0.0, .z = 47.5, .hp = 65 },
        .{ .k = .imp, .x = -4.5, .z = 62.0, .hp = 100 },
        .{ .k = .imp, .x = 4.5, .z = 62.0, .hp = 100 },
        .{ .k = .hellknight, .x = 0.0, .z = 69.5, .hp = 420 },
    };
    for (spawns, 0..) |sp, i| {
        g_enemies[i] = .{
            .alive = true,
            .kind = sp.k,
            .pos = .{ .x = sp.x, .y = 0, .z = sp.z },
            .yaw = std.math.pi,
            .hp = sp.hp,
            .max_hp = sp.hp,
            .attack_cd = 1.2 + @as(f32, @floatFromInt(i % 4)) * 0.4,
        };
    }

    for (&g_pickups) |*pk| pk.active = false;
    g_pickups[0] = .{ .active = true, .kind = 0, .pos = .{ .x = -6.5, .y = 0.5, .z = 18.0 } };
    g_pickups[1] = .{ .active = true, .kind = 1, .pos = .{ .x = 6.5, .y = 0.5, .z = 18.0 } };
    g_pickups[2] = .{ .active = true, .kind = 0, .pos = .{ .x = -8.2, .y = 0.5, .z = 41.0 } };
    g_pickups[3] = .{ .active = true, .kind = 2, .pos = .{ .x = 8.2, .y = 0.5, .z = 41.0 } };
    g_pickups[4] = .{ .active = true, .kind = 0, .pos = .{ .x = -8.0, .y = 0.5, .z = 61.0 } };
}

const CamCtx = struct {
    vdst: [*]volatile NvVertexTex,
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
    enemies: [MAX_ENEMIES]Enemy = undefined,
    projs: [MAX_PROJS]Projectile = undefined,
    pickups: [MAX_PICKUPS]Pickup = undefined,
    weapon: u8 = 1,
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
    var lr: f32 = 0.015 + emissive;
    var lg: f32 = 0.018 + emissive;
    var lb: f32 = 0.025 + emissive;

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

    const za = std.math.clamp(1.0 - 0.16 * inv_za, 0.001, 0.9999);
    const zb = std.math.clamp(1.0 - 0.16 * inv_zb, 0.001, 0.9999);
    const zc = std.math.clamp(1.0 - 0.16 * inv_zc, 0.001, 0.9999);

    const base: usize = @as(usize, cam.tri_cnt) * 3;
    cam.vdst[base + 0] = .{ .xs = axs, .ys = ays, .zs = za, .inv_w = inv_za, .v0 = a.b, .v1 = a.g, .v2 = a.r, .v3 = a.u, .v4 = a.tv };
    cam.vdst[base + 1] = .{ .xs = bxs, .ys = bys, .zs = zb, .inv_w = inv_zb, .v0 = b.b, .v1 = b.g, .v2 = b.r, .v3 = b.u, .v4 = b.tv };
    cam.vdst[base + 2] = .{ .xs = cxs, .ys = cys, .zs = zc, .inv_w = inv_zc, .v0 = c.b, .v1 = c.g, .v2 = c.r, .v3 = c.u, .v4 = c.tv };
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

fn clipPolyPlane(in_pts: []const LitVert, out_pts: *[8]LitVert, comptime plane: u8, k: f32) usize {
    if (in_pts.len < 3) return 0;
    var out_n: usize = 0;
    const z_near: f32 = 0.35;
    for (0..in_pts.len) |i| {
        const a = in_pts[i];
        const b = in_pts[(i + 1) % in_pts.len];
        const da: f32 = switch (plane) {
            0 => a.v.z - z_near,
            1 => a.v.x + a.v.z * k,
            else => -a.v.x + a.v.z * k,
        };
        const db: f32 = switch (plane) {
            0 => b.v.z - z_near,
            1 => b.v.x + b.v.z * k,
            else => -b.v.x + b.v.z * k,
        };
        if (da >= 0.0) {
            if (out_n < 8) {
                out_pts[out_n] = a;
                out_n += 1;
            }
            if (db < 0.0 and out_n < 8) {
                out_pts[out_n] = lerpLitVert(a, b, da / (da - db));
                out_n += 1;
            }
        } else if (db >= 0.0 and out_n < 8) {
            out_pts[out_n] = lerpLitVert(a, b, da / (da - db));
            out_n += 1;
        }
    }
    return out_n;
}

fn emitClippedTri(cam: *CamCtx, v0: LitVert, v1: LitVert, v2: LitVert) void {
    const z_near: f32 = 0.35;
    const k: f32 = 1.07;
    if (v0.v.z >= z_near and v1.v.z >= z_near and v2.v.z >= z_near and
        @abs(v0.v.x) <= v0.v.z * k and @abs(v1.v.x) <= v1.v.z * k and @abs(v2.v.x) <= v2.v.z * k)
    {
        emitProjectedTri(cam, v0, v1, v2);
        return;
    }
    if ((v0.v.z < z_near and v1.v.z < z_near and v2.v.z < z_near) or
        (v0.v.x < -v0.v.z * k and v1.v.x < -v1.v.z * k and v2.v.x < -v2.v.z * k) or
        (v0.v.x > v0.v.z * k and v1.v.x > v1.v.z * k and v2.v.x > v2.v.z * k)) return;

    const p0 = [3]LitVert{ v0, v1, v2 };
    var p1: [8]LitVert = undefined;
    var p2: [8]LitVert = undefined;
    var p3: [8]LitVert = undefined;
    const n1 = clipPolyPlane(&p0, &p1, 0, k);
    if (n1 < 3) return;
    const n2 = clipPolyPlane(p1[0..n1], &p2, 1, k);
    if (n2 < 3) return;
    const n3 = clipPolyPlane(p2[0..n2], &p3, 2, k);
    if (n3 < 3) return;
    var i: usize = 1;
    while (i + 1 < n3) : (i += 1) emitProjectedTri(cam, p3[0], p3[i], p3[i + 1]);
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
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u1, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u1, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y1, .z = z1 }, .r = col.r, .g = col.g, .b = col.b, .u = uv.u0, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x0, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x0, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x0, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x0, .y = y0, .z = z1 }, .r = side_c.r * 0.8, .g = side_c.g * 0.8, .b = side_c.b * 0.8, .u = uv.u1, .tv = uv.v1 });
    emitProjectedTri(cam, .{ .v = .{ .x = x1, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 }, .{ .v = .{ .x = x1, .y = y1, .z = z0 }, .r = top_c.r, .g = top_c.g, .b = top_c.b, .u = uv.u0, .tv = uv.v0 });
    emitProjectedTri(cam, .{ .v = .{ .x = x1, .y = y0, .z = z0 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u0, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y0, .z = z1 }, .r = side_c.r * 0.8, .g = side_c.g * 0.8, .b = side_c.b * 0.8, .u = uv.u1, .tv = uv.v1 }, .{ .v = .{ .x = x1, .y = y1, .z = z1 }, .r = side_c.r, .g = side_c.g, .b = side_c.b, .u = uv.u1, .tv = uv.v0 });
}

fn emitEnemiesAndProps(snap: *TlSnap) void {
    const cam = &snap.cam;
    const lights = snap.lights[0..snap.num_lights];
    const wt = snap.world_time;
    const r_ang = wt * 1.4;
    const pulse = 0.80 + 0.20 * @sin(wt * 6.0);
    emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.1, .z = 41.0 }, .{ .x = 0.65, .y = 2.4, .z = 0.65 }, r_ang, .{ .r = pulse, .g = pulse, .b = 1.0 }, 0.0, 0.96, .reactor_core);
    emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.1, .z = 41.0 }, .{ .x = 1.15, .y = 0.22, .z = 1.15 }, -r_ang * 1.8, .{ .r = 0.9, .g = 0.95, .b = 1.0 }, 0.9, 0.0, .hazard_rib);
    emitDynBoxTex(cam, lights, .{ .x = 0, .y = 1.9, .z = 41.0 }, .{ .x = 1.15, .y = 0.18, .z = 1.15 }, r_ang * 2.1, .{ .r = 0.9, .g = 0.95, .b = 1.0 }, 0.9, 0.0, .hazard_rib);

    const h_pulse = 0.82 + 0.18 * @sin(wt * 8.5);
    emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.3, .z = 74.6 }, .{ .x = 2.6, .y = 2.8, .z = 0.18 }, 0.0, .{ .r = 1.0 * h_pulse, .g = 0.45 * h_pulse, .b = 0.35 * h_pulse }, 0.0, 0.98, .lava_flow);
    emitDynBoxTex(cam, lights, .{ .x = 0, .y = 3.3, .z = 74.1 }, .{ .x = 1.4, .y = 1.5, .z = 0.14 }, wt * 1.6, .{ .r = 1.0, .g = 0.85, .b = 0.45 }, 0.0, 1.0, .reactor_core);

    for (snap.pickups) |pk| {
        if (!pk.active) continue;
        const bob = 0.45 + 0.14 * @sin(wt * 3.8 + pk.pos.z);
        const col: Rgb = switch (pk.kind) {
            0 => .{ .r = 0.18, .g = 1.0, .b = 0.40 },
            1 => .{ .r = 0.15, .g = 0.90, .b = 1.0 },
            else => .{ .r = 0.85, .g = 0.25, .b = 1.0 },
        };
        emitDynBoxTex(cam, lights, .{ .x = pk.pos.x, .y = bob, .z = pk.pos.z }, .{ .x = 0.32, .y = 0.22, .z = 0.32 }, wt * 2.2, col, 0.0, 0.92, .crate_uac);
    }

    for (snap.enemies) |e| {
        if (!e.alive) continue;
        const sc: f32 = if (e.kind == .hellknight) 1.55 else if (e.kind == .imp) 1.02 else 0.98;
        const tid: TexId = if (e.kind == .trooper) .trooper_armor else .demon_flesh;
        const body_col: Rgb = if (e.hit_flash > 0.01)
            .{ .r = 1.0, .g = 0.9, .b = 0.85 }
        else switch (e.kind) {
            .trooper => .{ .r = 0.90, .g = 0.95, .b = 1.0 },
            .imp => .{ .r = 1.0, .g = 0.86, .b = 0.78 },
            .hellknight => .{ .r = 1.0, .g = 0.55, .b = 0.45 },
        };
        const eye_col: Rgb = switch (e.kind) {
            .trooper => .{ .r = 1.0, .g = 0.10, .b = 0.10 },
            .imp => .{ .r = 1.0, .g = 0.65, .b = 0.06 },
            .hellknight => .{ .r = 1.0, .g = 0.95, .b = 0.15 },
        };
        const stride = @sin(e.anim_t * 6.5) * 0.20 * sc;
        const c = @cos(e.yaw);
        const s = @sin(e.yaw);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.20 * sc, .y = 0.24 * sc, .z = e.pos.z + s * 0.20 * sc + stride * 0.45 }, .{ .x = 0.11 * sc, .y = 0.24 * sc, .z = 0.14 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.19 * sc, .y = 0.64 * sc, .z = e.pos.z + s * 0.19 * sc + stride * 0.20 }, .{ .x = 0.13 * sc, .y = 0.22 * sc, .z = 0.15 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.20 * sc, .y = 0.24 * sc, .z = e.pos.z - s * 0.20 * sc - stride * 0.45 }, .{ .x = 0.11 * sc, .y = 0.24 * sc, .z = 0.14 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.19 * sc, .y = 0.64 * sc, .z = e.pos.z - s * 0.19 * sc - stride * 0.20 }, .{ .x = 0.13 * sc, .y = 0.22 * sc, .z = 0.15 * sc }, e.yaw, body_col, 0.4, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x, .y = 0.96 * sc, .z = e.pos.z }, .{ .x = 0.24 * sc, .y = 0.16 * sc, .z = 0.17 * sc }, e.yaw, body_col, 0.5, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.08 * sc, .y = 1.32 * sc, .z = e.pos.z + c * 0.08 * sc }, .{ .x = 0.36 * sc, .y = 0.26 * sc, .z = 0.23 * sc }, e.yaw, body_col, 0.70, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.42 * sc + s * 0.06 * sc, .y = 1.48 * sc, .z = e.pos.z + s * 0.42 * sc + c * 0.06 * sc }, .{ .x = 0.15 * sc, .y = 0.12 * sc, .z = 0.16 * sc }, e.yaw + 0.35, body_col, 0.75, e.hit_flash, if (e.kind == .trooper) .hazard_rib else tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.42 * sc + s * 0.06 * sc, .y = 1.48 * sc, .z = e.pos.z - s * 0.42 * sc + c * 0.06 * sc }, .{ .x = 0.15 * sc, .y = 0.12 * sc, .z = 0.16 * sc }, e.yaw - 0.35, body_col, 0.75, e.hit_flash, if (e.kind == .trooper) .hazard_rib else tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.45 * sc + s * 0.18 * sc, .y = 1.20 * sc, .z = e.pos.z + s * 0.45 * sc + c * 0.18 * sc }, .{ .x = 0.10 * sc, .y = 0.12 * sc, .z = 0.28 * sc }, e.yaw, body_col, 0.45, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.45 * sc + s * 0.24 * sc, .y = 1.20 * sc, .z = e.pos.z - s * 0.45 * sc + c * 0.24 * sc }, .{ .x = 0.10 * sc, .y = 0.12 * sc, .z = 0.34 * sc }, e.yaw, body_col, 0.45, e.hit_flash, if (e.kind == .trooper) .weapon_steel else tid);
        if (e.kind == .imp) {
            const fb_s: f32 = (0.11 + 0.03 * @sin(wt * 12.0)) * sc;
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.45 * sc + s * 0.56 * sc, .y = 1.22 * sc, .z = e.pos.z - s * 0.45 * sc + c * 0.56 * sc }, .{ .x = fb_s, .y = fb_s, .z = fb_s }, wt * 7.0, .{ .r = 1.0, .g = 0.70, .b = 0.15 }, 0.0, 0.99, .lava_flow);
        } else if (e.kind == .trooper) {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.44 * sc + s * 0.62 * sc, .y = 1.22 * sc, .z = e.pos.z - s * 0.44 * sc + c * 0.62 * sc }, .{ .x = 0.04 * sc, .y = 0.04 * sc, .z = 0.18 * sc }, e.yaw, .{ .r = 0.7, .g = 0.75, .b = 0.85 }, 0.8, 0.0, .weapon_steel);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.44 * sc + s * 0.80 * sc, .y = 1.22 * sc, .z = e.pos.z - s * 0.44 * sc + c * 0.80 * sc }, .{ .x = 0.035 * sc, .y = 0.035 * sc, .z = 0.035 * sc }, e.yaw, .{ .r = 1.0, .g = 0.12, .b = 0.08 }, 0.0, 0.99, .white_emissive);
        }
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.14 * sc, .y = 1.72 * sc, .z = e.pos.z + c * 0.14 * sc }, .{ .x = 0.18 * sc, .y = 0.20 * sc, .z = 0.20 * sc }, e.yaw, body_col, 0.55, e.hit_flash, tid);
        emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.34 * sc, .y = 1.74 * sc, .z = e.pos.z + c * 0.34 * sc }, .{ .x = 0.14 * sc, .y = 0.045 * sc, .z = 0.035 * sc }, e.yaw, eye_col, 0.0, 0.99, .white_emissive);
        if (e.kind == .trooper) {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.12 * sc, .y = 1.94 * sc, .z = e.pos.z + c * 0.12 * sc }, .{ .x = 0.14 * sc, .y = 0.06 * sc, .z = 0.16 * sc }, e.yaw, .{ .r = 0.55, .g = 0.62, .b = 0.72 }, 0.85, 0.0, .weapon_steel);
        } else {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x - c * 0.16 * sc + s * 0.10 * sc, .y = 1.98 * sc, .z = e.pos.z + s * 0.16 * sc + c * 0.10 * sc }, .{ .x = 0.055 * sc, .y = 0.16 * sc, .z = 0.055 * sc }, e.yaw + 0.4, .{ .r = 0.90, .g = 0.76, .b = 0.56 }, 0.6, 0.0, .crate_uac);
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + c * 0.16 * sc + s * 0.10 * sc, .y = 1.98 * sc, .z = e.pos.z - s * 0.16 * sc + c * 0.10 * sc }, .{ .x = 0.055 * sc, .y = 0.16 * sc, .z = 0.055 * sc }, e.yaw - 0.4, .{ .r = 0.90, .g = 0.76, .b = 0.56 }, 0.6, 0.0, .crate_uac);
        }
        if (e.kind == .hellknight) {
            emitDynBoxTex(cam, lights, .{ .x = e.pos.x + s * 0.30 * sc, .y = 1.32 * sc, .z = e.pos.z + c * 0.30 * sc }, .{ .x = 0.16 * sc, .y = 0.16 * sc, .z = 0.04 * sc }, e.yaw, .{ .r = 1.0, .g = 0.6, .b = 0.1 }, 0.0, 0.99, .lava_flow);
        }
    }

    for (snap.projs) |pr| {
        if (!pr.active) continue;
        const sz: f32 = if (pr.kind == 2) 0.34 else if (pr.kind == 1) 0.12 else 0.18;
        const col: Rgb = switch (pr.kind) {
            1 => .{ .r = 0.35, .g = 0.95, .b = 1.0 },
            2 => .{ .r = 0.25, .g = 1.0, .b = 0.38 },
            else => .{ .r = 1.0, .g = 0.65, .b = 0.18 },
        };
        emitDynBoxTex(cam, lights, pr.pos, .{ .x = sz, .y = sz, .z = sz }, wt * 9.0, col, 0.0, 1.0, if (pr.kind == 3) .lava_flow else .reactor_core);
    }

    const bob_x = @sin(snap.walk_bob) * 0.018;
    const bob_y = @abs(@cos(snap.walk_bob)) * 0.016;
    const kick = snap.recoil * 0.08;
    const wcol: Rgb = switch (snap.weapon) {
        0 => .{ .r = 0.85, .g = 0.82, .b = 0.78 },
        1 => .{ .r = 0.82, .g = 0.92, .b = 1.00 },
        else => .{ .r = 0.78, .g = 0.98, .b = 0.82 },
    };
    const glow_col: Rgb = switch (snap.weapon) {
        0 => .{ .r = 1.0, .g = 0.45, .b = 0.10 },
        1 => .{ .r = 0.20, .g = 0.95, .b = 1.0 },
        else => .{ .r = 0.25, .g = 1.0, .b = 0.35 },
    };
    emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.25 - bob_y, .z = 0.50 - kick }, .{ .x = 0.068, .y = 0.060, .z = 0.22 }, wcol, .weapon_steel);
    emitViewBoxTex(cam, .{ .x = 0.175 + bob_x, .y = -0.23 - bob_y, .z = 0.54 - kick }, .{ .x = 0.018, .y = 0.036, .z = 0.17 }, .{ .r = wcol.r * 0.7, .g = wcol.g * 0.7, .b = wcol.b * 0.78 }, .weapon_steel);
    emitViewBoxTex(cam, .{ .x = 0.305 + bob_x, .y = -0.23 - bob_y, .z = 0.54 - kick }, .{ .x = 0.018, .y = 0.036, .z = 0.17 }, .{ .r = wcol.r * 0.7, .g = wcol.g * 0.7, .b = wcol.b * 0.78 }, .weapon_steel);
    emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.185 - bob_y, .z = 0.55 - kick }, .{ .x = 0.022, .y = 0.015, .z = 0.18 }, glow_col, .reactor_core);
    emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.22 - bob_y, .z = 0.74 - kick }, .{ .x = 0.032, .y = 0.028, .z = 0.04 }, .{ .r = 0.5, .g = 0.55, .b = 0.62 }, .weapon_steel);
    if (snap.muzzle_t > 0.0) {
        emitViewBoxTex(cam, .{ .x = 0.24 + bob_x, .y = -0.20 - bob_y, .z = 0.79 - kick }, .{ .x = 0.09, .y = 0.09, .z = 0.04 }, glow_col, .white_emissive);
    }
}

fn canStandAt(x: f32, z: f32) bool {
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
        g_fire_cd = 0.52;
        g_recoil = 1.0;
        g_muzzle_t = 0.09;
        g_sfx.trigger(0);
        for (&g_enemies) |*e| {
            if (!e.alive) continue;
            const de = Vec3{ .x = e.pos.x - g_px, .y = 1.15 - g_py, .z = e.pos.z - g_pz };
            const dist = @sqrt(@max(de.lenSq(), 0.1));
            if (dist < 18.0 and de.scale(1.0 / dist).dot(fwd) > 0.93) {
                e.hp -= 55.0 * (1.0 - dist / 24.0);
                e.hit_flash = 1.0;
                g_hit_marker_t = 0.18;
                g_sfx.trigger(3);
                if (e.hp <= 0) {
                    e.alive = false;
                    g_kills += 1;
                }
            }
        }
    } else if (g_weapon == 1) {
        g_fire_cd = 0.13;
        g_recoil = 0.45;
        g_muzzle_t = 0.06;
        g_sfx.trigger(1);
        for (&g_projs) |*pr| {
            if (!pr.active) {
                pr.* = .{ .active = true, .from_player = true, .kind = 1, .pos = muzzle_pos, .vel = fwd.scale(28.0), .life = 2.4 };
                break;
            }
        }
    } else {
        g_fire_cd = 0.78;
        g_recoil = 1.3;
        g_muzzle_t = 0.15;
        g_sfx.trigger(2);
        for (&g_projs) |*pr| {
            if (!pr.active) {
                pr.* = .{ .active = true, .from_player = true, .kind = 2, .pos = muzzle_pos, .vel = fwd.scale(18.0), .life = 3.0 };
                break;
            }
        }
    }
}

fn stepSimulation(dt: f32, fwd: Vec3, bench_mode: bool) void {
    g_world_time += dt;
    if (g_fire_cd > 0) g_fire_cd = @max(0.0, g_fire_cd - dt);
    if (g_recoil > 0) g_recoil = @max(0.0, g_recoil - dt * 5.5);
    if (g_muzzle_t > 0) g_muzzle_t = @max(0.0, g_muzzle_t - dt);
    if (g_damage_flash > 0) g_damage_flash = @max(0.0, g_damage_flash - dt * 2.4);
    if (g_hit_marker_t > 0) g_hit_marker_t = @max(0.0, g_hit_marker_t - dt);

    for (&g_projs) |*pr| {
        if (!pr.active) continue;
        pr.pos = pr.pos.add(pr.vel.scale(dt));
        pr.life -= dt;
        if (pr.life <= 0.0 or pr.pos.z < 0.2 or pr.pos.z > 75.5 or pr.pos.x < -9.8 or pr.pos.x > 9.8) {
            pr.active = false;
            continue;
        }
        if (pr.from_player) {
            const rad2: f32 = if (pr.kind == 2) 2.8 else 0.95;
            const dmg: f32 = if (pr.kind == 2) 180.0 else 32.0;
            for (&g_enemies) |*e| {
                if (!e.alive) continue;
                const dx = pr.pos.x - e.pos.x;
                const dz = pr.pos.z - e.pos.z;
                if (dx * dx + dz * dz < rad2) {
                    e.hp -= dmg;
                    e.hit_flash = 1.0;
                    g_hit_marker_t = 0.16;
                    g_sfx.trigger(3);
                    if (e.hp <= 0) {
                        e.alive = false;
                        g_kills += 1;
                    }
                    if (pr.kind != 2) pr.active = false;
                    break;
                }
            }
        } else if (!bench_mode) {
            const dx = pr.pos.x - g_px;
            const dz = pr.pos.z - g_pz;
            if (dx * dx + dz * dz < 0.75) {
                pr.active = false;
                g_hp = @max(0.0, g_hp - 12.0);
                g_damage_flash = 1.0;
                g_sfx.trigger(4);
                if (g_hp <= 0.0) resetGameplay();
            }
        }
    }

    for (&g_pickups) |*pk| {
        if (!pk.active) continue;
        const dx = pk.pos.x - g_px;
        const dz = pk.pos.z - g_pz;
        if (dx * dx + dz * dz < 1.6) {
            pk.active = false;
            if (pk.kind == 0) g_hp = @min(100.0, g_hp + 35.0) else if (pk.kind == 1) g_ammo_cells += 60 else g_weapon = 2;
        }
    }

    for (&g_enemies) |*e| {
        if (!e.alive) continue;
        if (e.hit_flash > 0) e.hit_flash = @max(0.0, e.hit_flash - dt * 5.0);
        const dx = g_px - e.pos.x;
        const dz = g_pz - e.pos.z;
        const dist2 = dx * dx + dz * dz;
        if (dist2 < 580.0) {
            const dist = @sqrt(@max(dist2, 0.1));
            e.yaw = std.math.atan2(dx, dz);
            if (dist > 3.2 and !bench_mode) {
                const spd: f32 = if (e.kind == .imp) 2.9 else if (e.kind == .hellknight) 2.1 else 1.8;
                const nx = e.pos.x + (dx / dist) * spd * dt;
                const nz = e.pos.z + (dz / dist) * spd * dt;
                if (canStandAt(nx, nz)) {
                    e.pos.x = nx;
                    e.pos.z = nz;
                    e.anim_t += dt;
                }
            }
            e.attack_cd -= dt;
            if (e.attack_cd <= 0.0 and dist < 20.0) {
                e.attack_cd = if (e.kind == .hellknight) 1.35 else 2.2;
                for (&g_projs) |*pr| {
                    if (!pr.active) {
                        const dir = (Vec3{ .x = dx, .y = (g_py - 1.3), .z = dz }).norm();
                        pr.* = .{ .active = true, .from_player = false, .kind = 3, .pos = .{ .x = e.pos.x, .y = 1.4, .z = e.pos.z }, .vel = dir.scale(11.5), .life = 2.8 };
                        break;
                    }
                }
            }
        }
    }

    g_num_lights = 0;
    if (g_flashlight_on) {
        g_lights[g_num_lights] = .{
            .pos = .{ .x = g_px, .y = g_py - 0.08, .z = g_pz },
            .col = .{ .r = 1.35, .g = 1.48, .b = 1.65 },
            .radius_sq = 24.0 * 24.0,
            .inv_radius_sq = 1.0 / (24.0 * 24.0),
            .is_spot = true,
            .dir = fwd,
            .spot_cos_outer = 0.87,
            .spot_inv_span = 1.0 / (0.97 - 0.87),
        };
        g_num_lights += 1;
    }
    const flick: f32 = if (@sin(g_world_time * 37.0) + @sin(g_world_time * 13.0) > -0.75) 0.85 else 0.12;
    g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 4.0, .z = 7.2 }, .col = .{ .r = 0.72 * flick, .g = 0.84 * flick, .b = 1.00 * flick }, .radius_sq = 11.0 * 11.0, .inv_radius_sq = 1.0 / (11.0 * 11.0) };
    g_num_lights += 1;
    const strobe_ang = g_world_time * 2.4;
    g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 4.0, .z = 12.4 }, .col = .{ .r = 1.35, .g = 0.10, .b = 0.05 }, .radius_sq = 14.0 * 14.0, .inv_radius_sq = 1.0 / (14.0 * 14.0), .is_spot = true, .dir = .{ .x = @cos(strobe_ang), .y = -0.35, .z = @sin(strobe_ang) }, .spot_cos_outer = 0.58, .spot_inv_span = 1.0 / (0.90 - 0.58) };
    g_num_lights += 1;
    g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 4.6, .z = 24.0 }, .col = .{ .r = 1.25, .g = 0.72, .b = 0.30 }, .radius_sq = 17.0 * 17.0, .inv_radius_sq = 1.0 / (17.0 * 17.0) };
    g_num_lights += 1;
    const rp = 1.25 + 0.35 * @sin(g_world_time * 6.0);
    g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 3.2, .z = 41.0 }, .col = .{ .r = 0.22 * rp, .g = 1.15 * rp, .b = 1.65 * rp }, .radius_sq = 20.0 * 20.0, .inv_radius_sq = 1.0 / (20.0 * 20.0) };
    g_num_lights += 1;
    const hp_glow = 1.3 + 0.35 * @sin(g_world_time * 7.5);
    g_lights[g_num_lights] = .{ .pos = .{ .x = 0.0, .y = 2.8, .z = 69.0 }, .col = .{ .r = 2.0 * hp_glow, .g = 0.36 * hp_glow, .b = 0.14 * hp_glow }, .radius_sq = 24.0 * 24.0, .inv_radius_sq = 1.0 / (24.0 * 24.0) };
    g_num_lights += 1;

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

// ============================================================================
// Exported Matrix Service ABI (`sys/services/doom3.rms`)
// ============================================================================
fn svcInit(callbacks: *const abi.Doom3Host, w: u32, h: u32, native_4k: u32, use_tformat: u32) callconv(.c) u32 {
    host = callbacks;
    g_w = w;
    g_h = h;
    g_native_4k = (native_4k != 0);
    buildMarsHellWorld();
    tex.generateAtlas(host.tex_atlas(), use_tformat != 0);
    resetGameplay();
    return @intCast(g_num_quads);
}

fn svcStepAndSnap(
    dt: f32,
    bench_mode_u: u32,
    move_f: f32,
    move_s: f32,
    dyaw: f32,
    dpitch: f32,
    fire: u32,
    toggle_light: u32,
    weapon_req: i32,
    buf_idx: u32,
) callconv(.c) u32 {
    const bench_mode = (bench_mode_u != 0);
    if (bench_mode) {
        const t = g_world_time * 0.11;
        g_pz = 2.5 + std.math.clamp(t, 0.0, 1.0) * 63.0;
        g_px = @sin(g_world_time * 0.65) * 2.2;
        g_yaw = @sin(g_world_time * 0.45) * 0.28;
        g_pitch = @sin(g_world_time * 0.35) * 0.08;
        g_walk_bob += dt * 7.5;
        if (@sin(g_world_time * 5.0) > 0.85) {
            const sf = Vec3{ .x = @sin(g_yaw), .y = @sin(g_pitch), .z = @cos(g_yaw) };
            firePlayerWeapon(sf);
        }
    } else {
        if (toggle_light != 0) g_flashlight_on = !g_flashlight_on;
        if (weapon_req >= 0 and weapon_req <= 2) g_weapon = @intCast(weapon_req);
        g_yaw += dyaw;
        g_pitch = std.math.clamp(g_pitch + dpitch, -0.75, 0.75);
        const spd: f32 = 6.2 * dt;
        const sy = @sin(g_yaw);
        const cy = @cos(g_yaw);
        const dx = (sy * move_f + cy * move_s) * spd;
        const dz = (cy * move_f - sy * move_s) * spd;
        if (canStandAt(g_px + dx, g_pz)) g_px += dx;
        if (canStandAt(g_px, g_pz + dz)) g_pz += dz;
        if (@abs(move_f) > 0.1 or @abs(move_s) > 0.1) g_walk_bob += dt * 10.5;
        if (fire != 0) firePlayerWeapon(.{ .x = sy * @cos(g_pitch), .y = @sin(g_pitch), .z = cy * @cos(g_pitch) });
    }

    const cp = @cos(g_pitch);
    const sp = @sin(g_pitch);
    const sy = @sin(g_yaw);
    const cy = @cos(g_yaw);
    const fwd: Vec3 = .{ .x = sy * cp, .y = sp, .z = cy * cp };
    const right: Vec3 = .{ .x = cy, .y = 0, .z = -sy };
    const up: Vec3 = .{ .x = -sy * sp, .y = cp, .z = -cy * sp };

    stepSimulation(dt, fwd, bench_mode);

    g_tl_snap.cam = .{
        .vdst = host.vtx_buf(buf_idx),
        .max_tris = host.max_tris(),
        .pos = .{ .x = g_px, .y = g_py, .z = g_pz },
        .right = right,
        .up = up,
        .fwd = fwd,
        .focal = @as(f32, @floatFromInt(g_h)) * 0.86,
        .half_w = if (g_native_4k) 0.0 else @as(f32, @floatFromInt(g_w)) * 0.5,
        .half_h = if (g_native_4k) 0.0 else @as(f32, @floatFromInt(g_h)) * 0.5,
        .min_x = if (g_native_4k) -2040.0 else -200.0,
        .max_x = if (g_native_4k) 2040.0 else @as(f32, @floatFromInt(g_w)) + 200.0,
        .min_y = if (g_native_4k) -1280.0 else -200.0,
        .max_y = if (g_native_4k) 1280.0 else @as(f32, @floatFromInt(g_h)) + 200.0,
    };
    @memcpy(g_tl_snap.lights[0..g_num_lights], g_lights[0..g_num_lights]);
    g_tl_snap.num_lights = g_num_lights;
    g_tl_snap.enemies = g_enemies;
    g_tl_snap.projs = g_projs;
    g_tl_snap.pickups = g_pickups;
    g_tl_snap.weapon = g_weapon;
    g_tl_snap.walk_bob = g_walk_bob;
    g_tl_snap.recoil = g_recoil;
    g_tl_snap.muzzle_t = g_muzzle_t;
    g_tl_snap.world_time = g_world_time;

    // Pack DualSense haptic/lightbar telemetry: bits[7:0]=hp, [9:8]=weapon, [10]=muzzle, [11]=damage
    const hp_u: u32 = @intFromFloat(std.math.clamp(g_hp, 0.0, 100.0));
    return hp_u | (@as(u32, g_weapon) << 8) | (@as(u32, @intFromBool(g_muzzle_t > 0.0)) << 10) | (@as(u32, @intFromBool(g_damage_flash > 0.1)) << 11);
}

fn svcBuildFrame() callconv(.c) u32 {
    g_tl_snap.cam.tri_cnt = 0;
    const lights = g_tl_snap.lights[0..g_tl_snap.num_lights];
    for (g_quads[0..g_num_quads]) |*q| emitWorldQuad(&g_tl_snap.cam, lights, q);
    emitEnemiesAndProps(&g_tl_snap);
    return g_tl_snap.cam.tri_cnt;
}

fn svcDrawHud(fb: [*]u32, w: u32, h: u32, fps_x10: u32, cpu_us: u32, gpu_us: u32, tris: u32) callconv(.c) void {
    const vfb: [*]volatile u32 = @ptrCast(fb);
    const cx = w >> 1;
    const cy = h >> 1;
    const sc: u32 = if (w >= 3000) 4 else 2;
    const top_h: u32 = 13 * sc;

    drawRect(fb, w, w, h, 0, 0, w, top_h, 0xFF08_0E16);
    var top_buf: [128]u8 = undefined;
    const top_str = std.fmt.bufPrint(&top_buf, "REMOX MARS HELL .rms | {d}x{d}->4K HVS | {d}.{d} FPS | CPU {d}us | 12-QPU {d}us | TRIS {d}", .{
        w, h, fps_x10 / 10, fps_x10 % 10, cpu_us, gpu_us, tris,
    }) catch "";
    host.draw_text(vfb, w, w, h, 16, 2 * sc, top_str.ptr, @intCast(top_str.len), 0xFF58_E8FF, sc);

    const ch_col: u32 = if (g_hit_marker_t > 0.0) 0xFFFF_2828 else if (g_flashlight_on) 0xFF40_F0FF else 0xFFD0_D8E0;
    drawRect(fb, w, w, h, cx - 10, cy - 1, 7, 2, ch_col);
    drawRect(fb, w, w, h, cx + 4, cy - 1, 7, 2, ch_col);
    drawRect(fb, w, w, h, cx - 1, cy - 10, 2, 7, ch_col);
    drawRect(fb, w, w, h, cx - 1, cy + 4, 2, 7, ch_col);

    const bar_w: u32 = w / 6;
    const bar_h: u32 = @max(14, h / 55);
    const bx: u32 = 28;
    const by: u32 = h - bar_h - 24;
    drawRect(fb, w, w, h, bx - 2, by - 2, bar_w + 4, bar_h + 4, 0xFF1A_222C);
    const hp_fill: u32 = @intFromFloat(std.math.clamp(g_hp * 0.01, 0.0, 1.0) * @as(f32, @floatFromInt(bar_w)));
    const hp_col: u32 = if (g_hp >= 65.0) 0xFF18_E6A0 else if (g_hp >= 30.0) 0xFFFF_A018 else 0xFFFF_2020;
    if (hp_fill > 0) drawRect(fb, w, w, h, bx, by, hp_fill, bar_h, hp_col);
    var hp_buf: [48]u8 = undefined;
    const hp_str = std.fmt.bufPrint(&hp_buf, "HP {d}  KILLS {d}", .{ @as(u32, @intFromFloat(g_hp)), g_kills }) catch "";
    host.draw_text(vfb, w, w, h, bx, by - 13 * sc, hp_str.ptr, @intCast(hp_str.len), hp_col, sc);

    const w_name: []const u8 = if (g_weapon == 0) "SHOTGUN" else if (g_weapon == 1) "PLASMA RIFLE" else "BFG-9000";
    var wp_buf: [48]u8 = undefined;
    const wp_str = std.fmt.bufPrint(&wp_buf, "{s} [{s}]", .{ w_name, if (g_flashlight_on) "LIGHT" else "DARK" }) catch "";
    const label_w: u32 = @intCast(wp_str.len * 8 * sc);
    const box_w: u32 = @max(bar_w, label_w);
    const wx = w - box_w - 28;
    drawRect(fb, w, w, h, wx - 2, by - 2, box_w + 4, bar_h + 4, 0xFF1A_222C);
    const w_col: u32 = if (g_weapon == 0) 0xFFFF_8020 else if (g_weapon == 1) 0xFF20_D8FF else 0xFF30_FF50;
    drawRect(fb, w, w, h, wx, by, box_w, bar_h, w_col);
    host.draw_text(vfb, w, w, h, wx, by - 13 * sc, wp_str.ptr, @intCast(wp_str.len), w_col, sc);

    if (g_damage_flash > 0.05) {
        drawRect(fb, w, w, h, 0, top_h, w, 4, 0xFFFF_1818);
        drawRect(fb, w, w, h, 0, h - 6, w, 6, 0xFFFF_1818);
    }
}

fn svcPumpAudio() callconv(.c) void {
    g_sfx.pumpAudio();
}

export const service_api: abi.Doom3 linksection(".service_api") = .{
    .init = svcInit,
    .step_and_snap = svcStepAndSnap,
    .build_frame = svcBuildFrame,
    .draw_hud = svcDrawHud,
    .pump_audio = svcPumpAudio,
};
