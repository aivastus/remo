//! Native player disk service. The Matrix owns audio and framebuffer delivery.
const std = @import("std");
const abi = @import("service_abi.zig");
const engine = @import("engine");
const layout = @import("nexus7_layout.zig");
pub const nexus7_bank = struct {
    pub fn entry(comptime name: []const u8) layout.Entry {
        @setEvalBranchQuota(10000);
        for (layout.files) |e| if (std.mem.eql(u8, e.name, name)) return e;
        @compileError(name);
    }
    pub fn address(comptime name: []const u8) *const [entry(name).len]u8 {
        return @ptrFromInt(@import("storage_layout.zig").nexus_pack + entry(name).offset);
    }
};
var player: engine.DemoEngine = undefined;
export const service_api: abi.Player linksection(".service_api") = .{
    .init = init,
    .mix = mix,
    .jump = jump,
    .pause = pause,
    .seek = seek,
    .step = step,
    .render = render,
    .sync = sync,
    .label = label,
    .scene = scene,
    .state = .{ .schema = 1, .bytes = @sizeOf(engine.DemoEngine), .base = &player, .pack_hash = layout.sha256.* },
};
fn init() callconv(.c) void {
    player.initInPlace();
}
fn mix(out: [*]i16, n: usize) callconv(.c) void {
    // The mixer consumes interleaved stereo pairs.
    if (n % 2 != 0) return;
    player.mixAudio(out[0..n]);
}
fn pause(on: bool) callconv(.c) void {
    player.paused = on;
}
fn seek(by: i32) callconv(.c) void {
    player.seekSongPosDelta(by);
}
fn step() callconv(.c) u64 {
    player.stepVbl();
    return player.vbl_count;
}
fn render(dst: [*]u32, w: usize, h: usize) callconv(.c) void {
    if (w == 0 or h == 0) return;
    const count = std.math.mul(usize, w, h) catch return;
    player.render(dst[0..count], w, h);
}
fn sync() callconv(.c) u16 {
    return player.syncWord();
}
fn label(n: *usize) callconv(.c) [*]const u8 {
    const value = player.activePartLabel();
    n.* = value.len;
    return value.ptr;
}
fn jump(stage_num: u8) callconv(.c) void {
    const eng = &player;
    switch (stage_num) {
        1 => eng.jumpToStage(.part1_intro),
        2 => eng.jumpToStage(.part2_glitch),
        3 => eng.jumpToStage(.part2_voxel),
        4 => eng.jumpToStage(.part3_title),
        5 => eng.jumpToStage(.part4_sphere),
        6 => eng.jumpToStage(.part5_gouraud),
        7 => eng.jumpToStage(.part6_crack),
        8 => eng.jumpToStage(.part7_beams),
        9 => eng.jumpToStage(.part8_void),
        10 => eng.jumpToPerception(),
        11 => eng.jumpToStage(.part9_warper),
        12 => eng.jumpToStage(.part10_flash),
        13 => eng.jumpToStage(.part11_morph),
        14 => eng.jumpToBall(),
        15 => eng.jumpToStage(.part12_plasma),
        16 => eng.jumpToStage(.part13_scroller),
        17 => eng.jumpToStage(.part14_fly),
        18 => eng.jumpToStage(.part14_end),
        else => {},
    }
}

fn scene(dst: ?[*]volatile abi.Vertex, capacity: usize, w: u32, h: u32) callconv(.c) usize {
    if (player.prev_stage != .part5_gouraud) return 0;
    const ptr = dst orelse return 1;
    return @import("player_scene.zig").draw(&player.part5, ptr[0..capacity], w, h);
}
