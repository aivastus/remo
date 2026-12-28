//! Zero-copy access to all 56 embedded Nexus 7 binary assets + bundled ES2023 JS engine for QuickJS.
const std = @import("std");

pub const JS_ENGINE_SRC: []const u8 = @embedFile("nexus7_engine.js");

const AssetEntry = struct {
    name: []const u8,
    data: []const u8,
};

const ASSETS = [_]AssetEntry{
    .{ .name = "nexus7.mod", .data = @embedFile("nexus7.mod") },
    .{ .name = "sin_lut.bin", .data = @embedFile("sin_lut.bin") },
    .{ .name = "part01_init.bin", .data = @embedFile("part01_init.bin") },
    .{ .name = "part01_dlta.bin", .data = @embedFile("part01_dlta.bin") },
    .{ .name = "part01_font.bin", .data = @embedFile("part01_font.bin") },
    .{ .name = "part01_fade_curve.bin", .data = @embedFile("part01_fade_curve.bin") },
    .{ .name = "part01_palettes.bin", .data = @embedFile("part01_palettes.bin") },
    .{ .name = "part02_voxel_map.bin", .data = @embedFile("part02_voxel_map.bin") },
    .{ .name = "part02_logo.bin", .data = @embedFile("part02_logo.bin") },
    .{ .name = "part02_sin4k.bin", .data = @embedFile("part02_sin4k.bin") },
    .{ .name = "part02_palette.bin", .data = @embedFile("part02_palette.bin") },
    .{ .name = "part03_title_pixels.bin", .data = @embedFile("part03_title_pixels.bin") },
    .{ .name = "part03_palette.bin", .data = @embedFile("part03_palette.bin") },
    .{ .name = "part04_bg.bin", .data = @embedFile("part04_bg.bin") },
    .{ .name = "part04_sphere_shade.bin", .data = @embedFile("part04_sphere_shade.bin") },
    .{ .name = "part04_palette.bin", .data = @embedFile("part04_palette.bin") },
    .{ .name = "part05_mesh1_verts.bin", .data = @embedFile("part05_mesh1_verts.bin") },
    .{ .name = "part05_mesh1_faces.bin", .data = @embedFile("part05_mesh1_faces.bin") },
    .{ .name = "part05_mesh2_verts.bin", .data = @embedFile("part05_mesh2_verts.bin") },
    .{ .name = "part05_mesh2_faces.bin", .data = @embedFile("part05_mesh2_faces.bin") },
    .{ .name = "part05_palette.bin", .data = @embedFile("part05_palette.bin") },
    .{ .name = "part05_sprites.bin", .data = @embedFile("part05_sprites.bin") },
    .{ .name = "part06_palette.bin", .data = @embedFile("part06_palette.bin") },
    .{ .name = "part07_palette.bin", .data = @embedFile("part07_palette.bin") },
    .{ .name = "part08_palettes.bin", .data = @embedFile("part08_palettes.bin") },
    .{ .name = "part08_bg.bin", .data = @embedFile("part08_bg.bin") },
    .{ .name = "part08_caption.bin", .data = @embedFile("part08_caption.bin") },
    .{ .name = "part08_phaseb_font.bin", .data = @embedFile("part08_phaseb_font.bin") },
    .{ .name = "part08_phaseb_widths.bin", .data = @embedFile("part08_phaseb_widths.bin") },
    .{ .name = "part09_texture.bin", .data = @embedFile("part09_texture.bin") },
    .{ .name = "part09_sprites.bin", .data = @embedFile("part09_sprites.bin") },
    .{ .name = "part10_center.bin", .data = @embedFile("part10_center.bin") },
    .{ .name = "part10_top.bin", .data = @embedFile("part10_top.bin") },
    .{ .name = "part10_bot.bin", .data = @embedFile("part10_bot.bin") },
    .{ .name = "part10_palettes.bin", .data = @embedFile("part10_palettes.bin") },
    .{ .name = "part11a_palette.bin", .data = @embedFile("part11a_palette.bin") },
    .{ .name = "part11a_data.bin", .data = @embedFile("part11a_data.bin") },
    .{ .name = "part11b_texture.bin", .data = @embedFile("part11b_texture.bin") },
    .{ .name = "part11b_bg.bin", .data = @embedFile("part11b_bg.bin") },
    .{ .name = "part11b_palettes.bin", .data = @embedFile("part11b_palettes.bin") },
    .{ .name = "part11b_sphere.bin", .data = @embedFile("part11b_sphere.bin") },
    .{ .name = "part11b_uv.bin", .data = @embedFile("part11b_uv.bin") },
    .{ .name = "part11b_env.bin", .data = @embedFile("part11b_env.bin") },
    .{ .name = "part12_ramps.bin", .data = @embedFile("part12_ramps.bin") },
    .{ .name = "part12_sprites.bin", .data = @embedFile("part12_sprites.bin") },
    .{ .name = "part13_palette.bin", .data = @embedFile("part13_palette.bin") },
    .{ .name = "part13_frames.bin", .data = @embedFile("part13_frames.bin") },
    .{ .name = "part13_vfont.bin", .data = @embedFile("part13_vfont.bin") },
    .{ .name = "part13_widths.bin", .data = @embedFile("part13_widths.bin") },
    .{ .name = "part13_scrolltext.bin", .data = @embedFile("part13_scrolltext.bin") },
    .{ .name = "part14_font.bin", .data = @embedFile("part14_font.bin") },
    .{ .name = "part14_widths.bin", .data = @embedFile("part14_widths.bin") },
    .{ .name = "part14_palette.bin", .data = @embedFile("part14_palette.bin") },
    .{ .name = "part14_triangle.bin", .data = @embedFile("part14_triangle.bin") },
    .{ .name = "part14_fly_ramp.bin", .data = @embedFile("part14_fly_ramp.bin") },
    .{ .name = "part14_fly_verts.bin", .data = @embedFile("part14_fly_verts.bin") },
};

pub fn findAsset(name: []const u8) ?[]const u8 {
    for (ASSETS) |e| {
        if (std.mem.eql(u8, e.name, name)) return e.data;
    }
    return null;
}

pub fn assetCount() usize {
    return ASSETS.len;
}

pub fn assetNameAt(idx: usize) []const u8 {
    return ASSETS[idx].name;
}
