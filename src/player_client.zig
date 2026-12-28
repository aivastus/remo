//! Matrix-side handle. Large state and rendering routines live in nexus7.rms.
const abi = @import("service_abi.zig");
const player: *const abi.Player = @ptrFromInt(abi.Role.nexus7.constants());
pub const AUDIO_SAMPLES_PER_VBL = 44100 / 50;

pub const DemoEngine = struct {
    vbl_count: u64 = 0,
    pub fn initInPlace(self: *DemoEngine) void {
        player.init();
        self.vbl_count = 0;
    }
    pub fn mixAudio(_: *DemoEngine, out: []i16) void {
        player.mix(out.ptr, out.len);
    }
    pub fn jumpSelection(_: *DemoEngine, selection: u8) void {
        player.jump(selection);
    }
    pub fn setPaused(_: *DemoEngine, paused: bool) void {
        player.pause(paused);
    }
    pub fn seekSongPosDelta(_: *DemoEngine, by: i32) void {
        player.seek(by);
    }
    pub fn stepVbl(self: *DemoEngine) void {
        self.vbl_count = player.step();
    }
    pub fn render(_: *DemoEngine, dst: []u32, w: usize, h: usize) void {
        player.render(dst.ptr, w, h);
    }
    pub fn syncWord(_: *DemoEngine) u16 {
        return player.sync();
    }
    pub fn activePartLabel(_: *DemoEngine) []const u8 {
        var n: usize = 0;
        const p = player.label(&n);
        return p[0..n];
    }
};
