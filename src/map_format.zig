//! Zero-copy views of D3M4 and D3M5 map files. Views expire when the host reuses the buffer.
const std = @import("std");

// Zero-copy real id Tech 4 .proc/.map binary structures (D3M4: 128-area u128 PVS + real .map entities!)
pub const MapArea = extern struct {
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
pub inline fn bitTest128(lo: u64, hi: u64, idx: usize) bool {
    if (idx < 64) return (lo & (@as(u64, 1) << @intCast(idx))) != 0;
    if (idx < 128) return (hi & (@as(u64, 1) << @intCast(idx - 64))) != 0;
    return false;
}
pub const MapVert = extern struct {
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
pub const MapTri = extern struct {
    v0: u32,
    v1: u32,
    v2: u32,
    tex_id: u8,
    emissive: u8,
    spec: u8,
    flags: u8,
};
pub const MapLight = extern struct {
    x: f32,
    y: f32,
    z: f32,
    r: f32,
    g: f32,
    b: f32,
    radius: f32,
};
pub const MapEntity = extern struct {
    x: f32,
    y: f32,
    z: f32,
    yaw: f32,
    kind: u8, // 0=zsec/zombie, 1=imp, 2=pinky, 3=hellknight/boss, 10=barrel, 20..22=pickups, 30=waypoint
    subtype: u8,
    pad: u16,
    hp: f32,
};
pub const Md5ModelRec = extern struct {
    first_vert: u32,
    num_verts: u32,
    first_tri: u32,
    num_tris: u32,
};
pub const Md5Vert = extern struct {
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
pub const Md5Tri = extern struct {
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

pub const LoadedMap = struct {
    valid: bool = false,
    is_d3m5: bool = false,
    n_mats: u32 = 0,
    mats_ptr: ?[*]const u8 = null,
    areas: []align(1) const MapArea = &.{},
    verts: []align(1) const MapVert = &.{},
    tris: []align(1) const MapTri = &.{},
    lights: []align(1) const MapLight = &.{},
    ents: []align(1) const MapEntity = &.{},
    spawn_pos: struct { x: f32, y: f32, z: f32 } = .{ .x = 0, .y = 0, .z = 0 },
    spawn_yaw: f32 = 0.0,
};
pub inline fn readU32LE(p: [*]const u8, off: usize) u32 {
    return @as(u32, p[off]) |
        (@as(u32, p[off + 1]) << 8) |
        (@as(u32, p[off + 2]) << 16) |
        (@as(u32, p[off + 3]) << 24);
}

inline fn readF32LE(p: [*]const u8, off: usize) f32 {
    return @bitCast(readU32LE(p, off));
}

pub fn parseD3M4Map(raw: [*]const u8, pack_len: u32, map_off: u32, map_len: u32) LoadedMap {
    if (map_len < 64 or @as(u64, map_off) + map_len > pack_len) return .{};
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
        a_off + @as(u64, n_areas) * @sizeOf(MapArea) > map_len or
        v_off + @as(u64, n_verts) * @sizeOf(MapVert) > map_len or
        t_off + @as(u64, n_tris) * @sizeOf(MapTri) > map_len or
        l_off + @as(u64, n_lights) * @sizeOf(MapLight) > map_len or
        e_off + @as(u64, n_ents) * @sizeOf(MapEntity) > map_len) return .{};
    var n_mats: u32 = 0;
    var mats_ptr: ?[*]const u8 = null;
    if (is_d3m5) {
        if (map_len < 68) return .{};
        const nm = readU32LE(mp, 60);
        const mo = readU32LE(mp, 64);
        const need = @as(u64, nm) * 128 * 128 * 4;
        if (nm > 255 or @as(u64, mo) + need > map_len) return .{};
        if (nm > 0) {
            n_mats = nm;
            mats_ptr = mp + mo;
        }
    }
    const ap: [*]align(1) const MapArea = @ptrCast(mp + a_off);
    const vp: [*]align(1) const MapVert = @ptrCast(mp + v_off);
    const tp: [*]align(1) const MapTri = @ptrCast(mp + t_off);
    const lp: [*]align(1) const MapLight = @ptrCast(mp + l_off);
    const ep: [*]align(1) const MapEntity = @ptrCast(mp + e_off);
    for (ap[0..n_areas]) |area| {
        if (@as(u64, area.first_tri) + area.num_tris > n_tris) return .{};
    }
    for (tp[0..n_tris]) |tri| {
        if (tri.v0 >= n_verts or tri.v1 >= n_verts or tri.v2 >= n_verts) return .{};
    }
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

test "empty area, truncated header and inconsistent ranges" {
    const t = std.testing;
    var file: [128]u8 = @splat(0);
    @memcpy(file[0..4], "D3M4");
    file[4] = 1;
    file[24] = 64;
    try t.expect(parseD3M4Map(&file, file.len, 0, file.len).valid);
    try t.expect(!parseD3M4Map(&file, file.len, 0, 127).valid);
    file[64 + 28] = 1;
    try t.expect(!parseD3M4Map(&file, file.len, 0, file.len).valid);
    file[64 + 28] = 0;
    @memset(file[8..12], 0xff);
    try t.expect(!parseD3M4Map(&file, file.len, 0, file.len).valid);
    try t.expect(!parseD3M4Map(&file, file.len, 0xffff_ffff, 64).valid);
}
