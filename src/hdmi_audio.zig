const std = @import("std");
const hw = @import("hw.zig");

// BCM2835/2836/2837 HD block (PERIPH_BASE + 0x808000)
const HD_MAI_CTL: u32 = hw.HD_BASE + 0x14;
const HD_MAI_THR: u32 = hw.HD_BASE + 0x18;
const HD_MAI_FMT: u32 = hw.HD_BASE + 0x1C;
const HD_MAI_DATA: u32 = hw.HD_BASE + 0x20;
const HD_MAI_SMP: u32 = hw.HD_BASE + 0x2C;

// BCM2835/2836/2837 HDMI block (PERIPH_BASE + 0x902000)
const HDMI_CORE_REV: u32 = hw.HDMI_BASE + 0x000;
const HDMI_MAI_CHANNEL_MAP: u32 = hw.HDMI_BASE + 0x090;
const HDMI_MAI_CONFIG: u32 = hw.HDMI_BASE + 0x094;
const HDMI_AUDIO_PACKET_CONFIG: u32 = hw.HDMI_BASE + 0x09C;
const HDMI_RAM_PACKET_CONFIG: u32 = hw.HDMI_BASE + 0x0A0;
const HDMI_RAM_PACKET_STATUS: u32 = hw.HDMI_BASE + 0x0A4;
const HDMI_CRP_CFG: u32 = hw.HDMI_BASE + 0x0A8;
const HDMI_CTS_0: u32 = hw.HDMI_BASE + 0x0AC;
const HDMI_CTS_1: u32 = hw.HDMI_BASE + 0x0B0;
const HDMI_SCHEDULER_CONTROL: u32 = hw.HDMI_BASE + 0x0C0;
const HDMI_TX_PHY_CTL_0: u32 = hw.HDMI_BASE + 0x2C4;
const HDMI_RAM_PACKET_AUDIO_0: u32 = hw.HDMI_BASE + 0x490;

// Clock Manager / A2W registers for HSM & PLLH pixel clock
const CM_HSMCTL: u32 = hw.CM_BASE + 0x088;
const CM_HSMDIV: u32 = hw.CM_BASE + 0x08C;
const A2W_PLLH_ANA1: u32 = hw.CM_BASE + 0x1074;
const A2W_PLLH_CTRLR: u32 = hw.CM_BASE + 0x1960;
const A2W_PLLH_FRACR: u32 = hw.CM_BASE + 0x1A60;

// BCM DMA registers (using DMA Channel 5: safe, normal channel, not used by VC)
const DMA_CH: u32 = 5;
const DMA_CH_BASE: u32 = hw.DMA_BASE + DMA_CH * 0x100;
const DMA_CS: u32 = DMA_CH_BASE + 0x00;
const DMA_CONBLK_AD: u32 = DMA_CH_BASE + 0x04;
const DMA_ENABLE: u32 = hw.DMA_BASE + 0xFF0;
const DMA_DREQ_HDMI: u32 = 17;

// MAI_CTL bits
const MAI_CTL_RESET: u32 = 1 << 0;
const MAI_CTL_ERRORF: u32 = 1 << 1;
const MAI_CTL_ERRORE: u32 = 1 << 2;
const MAI_CTL_ENABLE: u32 = 1 << 3;
const MAI_CTL_FLUSH: u32 = 1 << 9;
const MAI_CTL_WHOLSMP: u32 = 1 << 12;
const MAI_CTL_CHALIGN: u32 = 1 << 13;
const MAI_CTL_DLATE: u32 = 1 << 15;

// RAM_PACKET bits
const RAM_PKT_AUDIO_ID: u32 = 1 << 4;
const RAM_PKT_ENABLE: u32 = 1 << 16;

// IEC958 framing constants
const B_FRAME_PREAMBLE: u32 = 0x8;
const IEC958_FRAMES_PER_BLOCK: usize = 192;

// Cyclic DMA ring: 4 chunks x 1536 stereo frames (exact multiple of 192!) = ~139 ms buffer
pub const NUM_CHUNKS: usize = 4;
pub const FRAMES_PER_CHUNK: usize = 1536; // 8 * 192 frames (~34.8 ms at 44100 Hz)
pub const WORDS_PER_CHUNK: usize = FRAMES_PER_CHUNK * 2; // Stereo L + R u32 IEC958 subframes
pub const SAMPLE_RATE: u32 = 44100;

const DmaControlBlock = extern struct {
    ti: u32,
    source_ad: u32,
    dest_ad: u32,
    txfr_len: u32,
    stride: u32,
    nextconbk: u32,
    reserved0: u32,
    reserved1: u32,
};

var dma_cbs: [NUM_CHUNKS]DmaControlBlock align(32) linksection(".dma_uncached") = undefined;
var dma_bufs: [NUM_CHUNKS][WORDS_PER_CHUNK]u32 align(32) linksection(".dma_uncached") = undefined;
var pcm_scratch: [WORDS_PER_CHUNK]i16 = undefined;

// Lock-free SPSC 44.1 kHz Stereo PCM Tap Ring for Core 3 Live HLS AAC-LC Audio Streaming!
// 16384 stereo frames (~371 ms buffer, 64 KB total). Core 2/0 writes in fillChunkFromPcm; Core 3 reads 1024-sample AAC frames.
const TAP_FRAMES: usize = 16384;
const TAP_MASK: usize = TAP_FRAMES - 1;
var tap_l: [TAP_FRAMES]i16 align(32) = @splat(0);
var tap_r: [TAP_FRAMES]i16 align(32) = @splat(0);
var tap_wr: u32 align(32) = 0;
var tap_rd: u32 align(32) = 0;

// Begin close to the samples playing over HDMI. Allow one DMA ring
// of headroom for chunks arriving in bursts between video frames.
const tap_preroll = NUM_CHUNKS * FRAMES_PER_CHUNK;
pub var tap_overruns: u32 = 0;
pub fn primeTap() void {
    const wr = @atomicLoad(u32, &tap_wr, .acquire);
    const rd = @atomicLoad(u32, &tap_rd, .monotonic);
    @atomicStore(u32, &tap_rd, wr -% @min(wr -% rd, tap_preroll), .release);
}

/// Pop 1024 stereo 44.1 kHz PCM frames from the live HDMI audio tap (Core 3 consumer).
/// Returns true if real audio samples were available; fills clean silence if HDMI audio is paused/idle.
pub fn popTapStereo1024(out_l: *[1024]i16, out_r: *[1024]i16) bool {
    const wr = @atomicLoad(u32, &tap_wr, .acquire);
    var rd = @atomicLoad(u32, &tap_rd, .monotonic);
    var avail = wr -% rd;
    // Leave room for an in-flight DMA refill and its successor.
    if (avail > TAP_FRAMES - 2 * FRAMES_PER_CHUNK) {
        _ = @atomicRmw(u32, &tap_overruns, .Add, 1, .monotonic);
        rd = wr -% tap_preroll;
        avail = tap_preroll;
    }
    if (avail < 1024) {
        @memset(out_l, 0);
        @memset(out_r, 0);
        return false;
    }
    for (0..1024) |i| {
        const idx: usize = @intCast((rd +% @as(u32, @intCast(i))) & TAP_MASK);
        out_l[i] = tap_l[idx];
        out_r[i] = tap_r[idx];
    }
    @atomicStore(u32, &tap_rd, rd +% 1024, .release);
    return true;
}

// Lock-free SPSC User-Space `/dev/audio0` 44.1 kHz Stereo PCM Ring (8192 stereo frames = ~185 ms).
// Standalone PL0 POSIX apps write stereo i16 PCM frames via `/dev/audio0`; Core 2 mixes them smoothly into HDMI MAI!
const USER_PCM_FRAMES: usize = 8192;
const USER_PCM_MASK: usize = USER_PCM_FRAMES - 1;
var user_pcm_l: [USER_PCM_FRAMES]i16 align(32) = @splat(0);
var user_pcm_r: [USER_PCM_FRAMES]i16 align(32) = @splat(0);
var user_pcm_wr: u32 align(32) = 0;
var user_pcm_rd: u32 align(32) = 0;
pub var user_pcm_writes: u32 = 0;
pub var user_pcm_underruns: u32 = 0;
pub var user_pcm_overruns: u32 = 0;
pub var user_pcm_clips: u32 = 0;
pub var user_pcm_peak: u16 = 0;

pub fn resetAudioQuality() void {
    @atomicStore(u32, &user_pcm_underruns, 0, .release);
    @atomicStore(u32, &user_pcm_overruns, 0, .release);
    @atomicStore(u32, &user_pcm_clips, 0, .release);
    @atomicStore(u16, &user_pcm_peak, 0, .release);
}

pub fn userPcmBufferedFrames() usize {
    const wr = @atomicLoad(u32, &user_pcm_wr, .acquire);
    const rd = @atomicLoad(u32, &user_pcm_rd, .acquire);
    return @intCast((wr -% rd) & USER_PCM_MASK);
}

pub fn formatQuality(out: []u8) []const u8 {
    const buf = userPcmBufferedFrames();
    const und = @atomicLoad(u32, &user_pcm_underruns, .acquire);
    const ovr = @atomicLoad(u32, &user_pcm_overruns, .acquire);
    const clp = @atomicLoad(u32, &user_pcm_clips, .acquire);
    const pk = @atomicLoad(u16, &user_pcm_peak, .acquire);
    const ok = (und == 0 and ovr == 0 and clp == 0);
    return std.fmt.bufPrint(out, "Audio Quality: {s} | buf={d}/{d} frames ({d}ms) | underruns={d} overruns={d} clips={d} | peak={d}/32767\n", .{
        if (ok) "CLEAN" else "GLITCH",
        buf,
        USER_PCM_FRAMES,
        (buf * 1000) / 44100,
        und,
        ovr,
        clp,
        pk,
    }) catch out[0..0];
}

pub fn pushUserPcmBytes(bytes: []const u8) usize {
    const frames = bytes.len / 4; // 4 bytes per stereo i16 frame (L, R)
    if (frames == 0) return 0;
    var wr = @atomicLoad(u32, &user_pcm_wr, .monotonic);
    const rd = @atomicLoad(u32, &user_pcm_rd, .acquire);
    const free: usize = USER_PCM_FRAMES - 1 - @as(usize, @intCast((wr -% rd) & USER_PCM_MASK));
    if (frames > free) _ = @atomicRmw(u32, &user_pcm_overruns, .Add, 1, .monotonic);
    const n = @min(frames, free);
    var i: usize = 0;
    var local_peak: u16 = 0;
    while (i < n) : (i += 1) {
        const idx: usize = @intCast((wr +% @as(u32, @intCast(i))) & USER_PCM_MASK);
        const l = std.mem.readInt(i16, bytes[i * 4 ..][0..2], .little);
        const r = std.mem.readInt(i16, bytes[i * 4 + 2 ..][0..2], .little);
        user_pcm_l[idx] = l;
        user_pcm_r[idx] = r;
        const al: u16 = @intCast(@min(@abs(l), 32767));
        const ar: u16 = @intCast(@min(@abs(r), 32767));
        const mp = @max(al, ar);
        if (mp > local_peak) local_peak = mp;
        if (mp >= 32760) _ = @atomicRmw(u32, &user_pcm_clips, .Add, 1, .monotonic);
    }
    _ = @atomicRmw(u16, &user_pcm_peak, .Max, local_peak, .monotonic);
    wr +%= @intCast(n);
    @atomicStore(u32, &user_pcm_wr, wr, .release);
    if (n > 0) _ = @atomicRmw(u32, &user_pcm_writes, .Add, 1, .monotonic);
    return n * 4;
}

pub fn popUserPcmMix(out: []i16) void {
    const frames = out.len / 2;
    const wr = @atomicLoad(u32, &user_pcm_wr, .acquire);
    var rd = @atomicLoad(u32, &user_pcm_rd, .monotonic);
    const avail: usize = @intCast((wr -% rd) & USER_PCM_MASK);
    const n = @min(frames, avail);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx: usize = @intCast((rd +% @as(u32, @intCast(i))) & USER_PCM_MASK);
        out[i * 2] = user_pcm_l[idx];
        out[i * 2 + 1] = user_pcm_r[idx];
    }
    if (n < frames and @atomicLoad(u32, &user_pcm_writes, .monotonic) > 4) {
        _ = @atomicRmw(u32, &user_pcm_underruns, .Add, 1, .monotonic);
    }
    while (i < frames) : (i += 1) {
        out[i * 2] = 0;
        out[i * 2 + 1] = 0;
    }
    if (n > 0) {
        rd +%= @intCast(n);
        @atomicStore(u32, &user_pcm_rd, rd, .release);
    }
}

pub fn tapAvailFrames() u32 {
    const wr = @atomicLoad(u32, &tap_wr, .acquire);
    const rd = @atomicLoad(u32, &tap_rd, .monotonic);
    return wr -% rd;
}

pub const Status = enum {
    not_initialized,
    no_hdmi_packet_ram,
    no_clocks,
    infoframe_timeout,
    running,
};

pub const HdmiDiagnostics = struct {
    status: Status = .not_initialized,
    core_rev: u32 = 0,
    sched_ctl: u32 = 0,
    ram_pkt_cfg_before: u32 = 0,
    ram_pkt_cfg_after: u32 = 0,
    ram_pkt_stat_after: u32 = 0,
    cm_hsmctl: u32 = 0,
    cm_hsmdiv: u32 = 0,
    hsm_hz: u32 = 0,
    pixel_hz: u32 = 0,
    mai_smp_reg: u32 = 0,
    crp_cfg_reg: u32 = 0,
    cts_reg: u32 = 0,
    mai_ctl_after: u32 = 0,
    dma_cs: u32 = 0,
    dma_cb_cur: u32 = 0,
    chunks_filled: u32 = 0,
};

pub const HdmiAudio = struct {
    diag: HdmiDiagnostics = .{},
    next_fill_chunk: usize = 0,
    iec_frame: usize = 0,
    active: bool = false,
    tone_phase: u32 = 0,

    pub fn computeHsmClockHz() u32 {
        // Parent of HSM on BCM2835/2836/2837 is PLLD = 500 MHz
        const plld_hz: u64 = 500_000_000;
        const raw_div = hw.read32(CM_HSMDIV);
        const div = (raw_div >> 4) & 0xFFF; // 4 int bits + 8 frac bits
        if (div == 0) return 0;
        return @intCast((plld_hz << 8) / div);
    }

    pub fn computePixelClockHz(mbox_pixel_hz: u32) u32 {
        // Prefer direct PLLH calculation from A2W registers (oscillator = 19.2 MHz)
        const osc_hz: u64 = 19_200_000;
        const a2wctrl = hw.read32(A2W_PLLH_CTRLR);
        var fdiv: u64 = hw.read32(A2W_PLLH_FRACR) & 0xFFFFF;
        var ndiv: u64 = a2wctrl & 0x3FF;
        const pdiv: u64 = (a2wctrl >> 12) & 0x7;
        if (pdiv != 0 and ndiv != 0) {
            if ((hw.read32(A2W_PLLH_ANA1) & (1 << 11)) != 0) {
                ndiv *= 2;
                fdiv *= 2;
            }
            const vco = (osc_hz * ((ndiv << 20) + fdiv)) / pdiv;
            const rate: u32 = @intCast((vco >> 20) / 10);
            if (rate >= 10_000_000 and rate <= 300_000_000) {
                return rate;
            }
        }
        return mbox_pixel_hz;
    }

    /// Continued-fraction best rational approximation n/d <= (max_n, max_d).
    fn rationalBestApprox(
        given_n: u64,
        given_d: u64,
        max_n: u64,
        max_d: u64,
    ) struct { n: u32, d: u32 } {
        var n: u64 = given_n;
        var d: u64 = given_d;
        var n0: u64 = 0;
        var d1: u64 = 0;
        var n1: u64 = 1;
        var d0: u64 = 1;

        while (d != 0) {
            const dp = d;
            const a = n / d;
            d = n % d;
            n = dp;

            const n2 = n0 + a * n1;
            const d2 = d0 + a * d1;
            if (n2 > max_n or d2 > max_d) {
                const k1 = if (n1 != 0) (max_n - n0) / n1 else 0;
                const k2 = if (d1 != 0) (max_d - d0) / d1 else 0;
                const k = @min(k1, k2);
                const n_cand = n0 + k * n1;
                const d_cand = d0 + k * d1;
                if (d_cand != 0 and (d1 == 0 or (n_cand * d1 > n1 * d_cand))) {
                    return .{ .n = @intCast(n_cand), .d = @intCast(d_cand) };
                }
                return .{ .n = @intCast(n1), .d = @intCast(d1) };
            }
            n0 = n1;
            d0 = d1;
            n1 = n2;
            d1 = d2;
        }
        return .{ .n = @intCast(n1), .d = @intCast(if (d1 == 0) 1 else d1) };
    }

    fn waitBit(reg: u32, mask: u32, want_set: bool, timeout_ms: u32) bool {
        var ms: u32 = 0;
        while (ms < timeout_ms) : (ms += 1) {
            const is_set = (hw.read32(reg) & mask) != 0;
            if (is_set == want_set) return true;
            hw.delayMs(1);
        }
        return false;
    }

    fn writeAudioInfoFrame() bool {
        // Stop existing Audio InfoFrame
        const cfg = hw.read32(HDMI_RAM_PACKET_CONFIG);
        hw.write32(HDMI_RAM_PACKET_CONFIG, cfg & ~RAM_PKT_AUDIO_ID);
        if (!waitBit(HDMI_RAM_PACKET_STATUS, RAM_PKT_AUDIO_ID, false, 100)) {
            return false;
        }

        // CEA-861 Audio InfoFrame: 2ch stereo, refer to stream header
        hw.write32(HDMI_RAM_PACKET_AUDIO_0 + 0x00, 0x000A_0184); // type=0x84, ver=1, len=10
        hw.write32(HDMI_RAM_PACKET_AUDIO_0 + 0x04, 0x0000_0170); // checksum=0x70, CC=1 (2ch)
        var off: u32 = 0x08;
        while (off <= 0x20) : (off += 4) {
            hw.write32(HDMI_RAM_PACKET_AUDIO_0 + off, 0);
        }

        // Enable Audio InfoFrame transmission
        hw.write32(HDMI_RAM_PACKET_CONFIG, hw.read32(HDMI_RAM_PACKET_CONFIG) | RAM_PKT_AUDIO_ID);
        return waitBit(HDMI_RAM_PACKET_STATUS, RAM_PKT_AUDIO_ID, true, 100);
    }

    /// Encode one 16-bit PCM sample into a 32-bit IEC958 subframe for BCM2835 MAI.
    inline fn encodeIec958(sample: i16, frame_idx: usize, is_left: bool) u32 {
        // 16-bit signed PCM placed in bits [27:12] (top 16 bits of 24-bit audio slot [27:4])
        const sample_u16: u16 = @bitCast(sample);
        var word: u32 = (@as(u32, sample_u16) << 12);

        // Channel status bits (consumer, 2ch linear PCM, 44.1 kHz, 16-bit)
        // Byte 0 = 0x04 (bit 2: copy permitted)
        // Byte 3 = 0x00 (44.1 kHz)
        // Byte 4 = 0x02 (bit 33: 16-bit word length)
        const c_bit: u32 = if (frame_idx == 2 or frame_idx == 33) 1 else 0;
        word |= (c_bit << 30);

        // Even parity over bits [30:4]
        const parity: u32 = @as(u32, @popCount(word & 0x7FFF_FFF0)) & 1;
        word |= (parity << 31);

        // B-frame preamble on frame 0 left subframe
        if (frame_idx == 0 and is_left) {
            word |= B_FRAME_PREAMBLE;
        }
        return word;
    }

    fn fillChunkFromPcm(self: *HdmiAudio, chunk_idx: usize, pcm: []const i16) void {
        const dst = &dma_bufs[chunk_idx];
        const base_wr = @atomicLoad(u32, &tap_wr, .monotonic);
        var f: usize = 0;
        while (f < FRAMES_PER_CHUNK) : (f += 1) {
            const left = pcm[f * 2];
            const right = pcm[f * 2 + 1];
            const tidx: usize = @intCast((base_wr +% @as(u32, @intCast(f))) & TAP_MASK);
            tap_l[tidx] = left;
            tap_r[tidx] = right;
            const idx = self.iec_frame;
            dst[f * 2] = encodeIec958(left, idx, true);
            dst[f * 2 + 1] = encodeIec958(right, idx, false);
            self.iec_frame = if (idx + 1 == IEC958_FRAMES_PER_BLOCK) 0 else idx + 1;
        }
        hw.dsb();
        @atomicStore(u32, &tap_wr, base_wr +% @as(u32, FRAMES_PER_CHUNK), .release);
        self.diag.chunks_filled +%= 1;
    }

    fn fillChunkSilence(self: *HdmiAudio, chunk_idx: usize) void {
        @memset(&pcm_scratch, 0);
        self.fillChunkFromPcm(chunk_idx, &pcm_scratch);
    }

    pub fn fillChunkTestBeep(self: *HdmiAudio, chunk_idx: usize) void {
        // Gentle 440 Hz stereo triangle-ish test tone (-18 dB)
        var f: usize = 0;
        while (f < FRAMES_PER_CHUNK) : (f += 1) {
            self.tone_phase +%= 42_861_774; // ~440 Hz at 44100 Hz (phase / 2^32)
            const p = self.tone_phase >> 24; // 0..255
            const tri: i32 = if (p < 128) @as(i32, @intCast(p)) - 64 else 191 - @as(i32, @intCast(p));
            const s: i16 = @intCast(tri * 48);
            pcm_scratch[f * 2] = s;
            pcm_scratch[f * 2 + 1] = s;
        }
        self.fillChunkFromPcm(chunk_idx, &pcm_scratch);
    }

    pub fn init(self: *HdmiAudio, mbox_pixel_hz: u32) bool {
        self.* = .{};
        hw.dsb();

        self.diag.core_rev = hw.read32(HDMI_CORE_REV);
        self.diag.sched_ctl = hw.read32(HDMI_SCHEDULER_CONTROL);
        self.diag.ram_pkt_cfg_before = hw.read32(HDMI_RAM_PACKET_CONFIG);
        self.diag.cm_hsmctl = hw.read32(CM_HSMCTL);
        self.diag.cm_hsmdiv = hw.read32(CM_HSMDIV);

        const hsm_hz = computeHsmClockHz();
        const pixel_hz = computePixelClockHz(mbox_pixel_hz);
        self.diag.hsm_hz = hsm_hz;
        self.diag.pixel_hz = pixel_hz;

        // Require HDMI Packet RAM enabled (means HDMI mode, not DVI / QEMU stub)
        if ((self.diag.ram_pkt_cfg_before & RAM_PKT_ENABLE) == 0) {
            self.diag.status = .no_hdmi_packet_ram;
            return false;
        }
        if (hsm_hz == 0 or pixel_hz == 0) {
            self.diag.status = .no_clocks;
            return false;
        }

        // Compute MAI sample-rate rational divider: hsm_hz / 44100
        const ratio = rationalBestApprox(hsm_hz, SAMPLE_RATE, 0x00FF_FFFF, 0x100);
        const mai_smp = (ratio.n << 8) | ((ratio.d - 1) & 0xFF);
        self.diag.mai_smp_reg = mai_smp;

        // Compute HDMI Audio Clock Regeneration N & CTS
        // For 44.1 kHz, standard HDMI N = 6272 (or 128 * 44100 / 1000 = 5644)
        const n_val: u32 = 6272;
        const cts_val: u32 = @intCast((@as(u64, pixel_hz) * @as(u64, n_val)) / (@as(u64, 128) * SAMPLE_RATE));
        const crp_cfg: u32 = (1 << 24) | n_val; // External CTS enable + N
        self.diag.crp_cfg_reg = crp_cfg;
        self.diag.cts_reg = cts_val;

        // 1. Reset & flush MAI
        hw.write32(HD_MAI_CTL, MAI_CTL_RESET | MAI_CTL_FLUSH | MAI_CTL_DLATE | MAI_CTL_ERRORE | MAI_CTL_ERRORF);
        hw.write32(HD_MAI_SMP, mai_smp);
        // MAI_FMT: PCM (2 << 16) | 44.1 kHz (8 << 8: 8000=1..44100=8)
        hw.write32(HD_MAI_FMT, (2 << 16) | (8 << 8));
        // MAI_THR: panic_hi=16, panic_lo=16, dreq_hi=16, dreq_lo=16
        hw.write32(HD_MAI_THR, (16 << 24) | (16 << 16) | (16 << 8) | 16);

        // 2. Configure HDMI MAI input & audio packets
        // MAI_CONFIG: BIT_REVERSE(26) | FORMAT_REVERSE(27) | CH_MASK=0b11
        hw.write32(HDMI_MAI_CONFIG, (1 << 27) | (1 << 26) | 0x3);
        // MAI_CHANNEL_MAP: ch0->0, ch1->1 => 0b001000
        hw.write32(HDMI_MAI_CHANNEL_MAP, 0x08);
        // AUDIO_PACKET_CONFIG: ZERO_FLAT(29) | ZERO_INACTIVE(24) | B_FRAME(10) | CEA_MASK=0b11
        hw.write32(
            HDMI_AUDIO_PACKET_CONFIG,
            (1 << 29) | (1 << 24) | (B_FRAME_PREAMBLE << 10) | 0x3,
        );
        hw.write32(HDMI_CRP_CFG, crp_cfg);
        hw.write32(HDMI_CTS_0, cts_val);
        hw.write32(HDMI_CTS_1, cts_val);

        // 3. Write CEA-861 Audio InfoFrame
        if (!writeAudioInfoFrame()) {
            self.diag.ram_pkt_cfg_after = hw.read32(HDMI_RAM_PACKET_CONFIG);
            self.diag.ram_pkt_stat_after = hw.read32(HDMI_RAM_PACKET_STATUS);
            self.diag.status = .infoframe_timeout;
            return false;
        }
        self.diag.ram_pkt_cfg_after = hw.read32(HDMI_RAM_PACKET_CONFIG);
        self.diag.ram_pkt_stat_after = hw.read32(HDMI_RAM_PACKET_STATUS);

        // 4. Pre-fill all 4 cyclic DMA chunks with valid silent IEC958 frames
        for (0..NUM_CHUNKS) |c| {
            self.fillChunkSilence(c);
        }
        self.next_fill_chunk = 0;

        // 5. Build cyclic chain of 4 DMA Control Blocks -> HD_MAI_DATA (DREQ 17)
        // TI: PERMAP=17 (bits 20:16) | SRC_INC (bit 8) | DEST_DREQ (bit 6) | WAIT_RESP (bit 3)
        const dma_ti: u32 = (DMA_DREQ_HDMI << 16) | (1 << 8) | (1 << 6) | (1 << 3);
        for (0..NUM_CHUNKS) |c| {
            const next_c = (c + 1) % NUM_CHUNKS;
            dma_cbs[c] = .{
                .ti = dma_ti,
                .source_ad = hw.toBusUncached(@intFromPtr(&dma_bufs[c])),
                .dest_ad = hw.BUS_HD_MAI_DATA,
                .txfr_len = WORDS_PER_CHUNK * 4,
                .stride = 0,
                .nextconbk = hw.toBusUncached(@intFromPtr(&dma_cbs[next_c])),
                .reserved0 = 0,
                .reserved1 = 0,
            };
        }
        hw.dsb();

        // 6. Enable & start DMA channel 5
        hw.write32(DMA_ENABLE, hw.read32(DMA_ENABLE) | (1 << DMA_CH));
        hw.write32(DMA_CS, 1 << 31); // Reset DMA channel
        hw.delayUs(10);
        hw.write32(DMA_CS, (1 << 2) | (1 << 1)); // Clear INT & END flags
        hw.write32(DMA_CONBLK_AD, hw.toBusUncached(@intFromPtr(&dma_cbs[0])));
        hw.dsb();
        // Start DMA (ACTIVE=1, priority=8, panic_priority=8)
        hw.write32(DMA_CS, (8 << 20) | (8 << 16) | (1 << 0));

        // 7. Power up HDMI TX PHY audio RNG & enable MAI
        hw.write32(HDMI_TX_PHY_CTL_0, hw.read32(HDMI_TX_PHY_CTL_0) & ~@as(u32, 1 << 25));
        hw.write32(HD_MAI_CTL, (2 << 4) | MAI_CTL_WHOLSMP | MAI_CTL_CHALIGN | MAI_CTL_ENABLE);
        hw.dsb();

        self.diag.mai_ctl_after = hw.read32(HD_MAI_CTL);
        self.diag.dma_cs = hw.read32(DMA_CS);
        self.diag.dma_cb_cur = hw.read32(DMA_CONBLK_AD);
        self.diag.status = .running;
        self.active = true;
        return true;
    }

    fn currentDmaChunkIndex() usize {
        const cur_cb_bus = hw.read32(DMA_CONBLK_AD);
        for (0..NUM_CHUNKS) |c| {
            if (cur_cb_bus == hw.toBusUncached(@intFromPtr(&dma_cbs[c]))) {
                return c;
            }
        }
        return 0;
    }

    /// Top up any DMA chunks that hardware has already moved past.
    pub fn pumpEngine(self: *HdmiAudio, ctx: anytype, comptime mix_fn: fn (@TypeOf(ctx), []i16) void) void {
        if (!self.active) return;
        const hw_chunk = currentDmaChunkIndex();
        self.diag.dma_cs = hw.read32(DMA_CS);
        self.diag.dma_cb_cur = @intCast(hw_chunk);
        self.diag.mai_ctl_after = hw.read32(HD_MAI_CTL);

        // Refill all chunks up to (but not including) the chunk DMA is currently reading
        var guard: usize = 0;
        while (self.next_fill_chunk != hw_chunk and guard < NUM_CHUNKS) : (guard += 1) {
            mix_fn(ctx, &pcm_scratch);
            self.fillChunkFromPcm(self.next_fill_chunk, &pcm_scratch);
            self.next_fill_chunk = (self.next_fill_chunk + 1) % NUM_CHUNKS;
        }
    }

    pub fn pumpTestBeep(self: *HdmiAudio) void {
        if (!self.active) return;
        const hw_chunk = currentDmaChunkIndex();
        self.diag.dma_cs = hw.read32(DMA_CS);
        self.diag.dma_cb_cur = @intCast(hw_chunk);
        self.diag.mai_ctl_after = hw.read32(HD_MAI_CTL);

        var guard: usize = 0;
        while (self.next_fill_chunk != hw_chunk and guard < NUM_CHUNKS) : (guard += 1) {
            self.fillChunkTestBeep(self.next_fill_chunk);
            self.next_fill_chunk = (self.next_fill_chunk + 1) % NUM_CHUNKS;
        }
    }

    pub fn stop(self: *HdmiAudio) void {
        if (!self.active) return;
        self.active = false;
        emergencyMute();
    }
};

/// Unconditionally halt BCM DMA Channel 5 and flush/mute HDMI MAI audio hardware!
/// Safe to invoke from Core 3 Immortal Debugger or panic/abort handlers to kill repeating crash noise instantly.
pub fn emergencyMute() void {
    hw.write32(DMA_CS, 1 << 31);
    hw.write32(HD_MAI_CTL, MAI_CTL_RESET | MAI_CTL_FLUSH | MAI_CTL_DLATE | MAI_CTL_ERRORE | MAI_CTL_ERRORF);
    hw.dsb();
}

// BCM2836 HDMI state machine. Only adjust the existing PLLD peripheral
// divider while audio is stopped. Keep the 500 MHz parent and PLLs intact.
const cm_key = 0x5a000000;
const cm_enabled = 1 << 4;
const cm_busy = 1 << 7;
const cm_fractional = 1 << 9;
const plld_per = 6;
const hsm_mask = 0xfff0;
var saved_hsm: u32 = 0;

fn writeHsmDivider(div: u32) bool {
    const ctl = hw.read32(CM_HSMCTL) & 0x00ffffff;
    if (ctl & 15 != plld_per or ctl & cm_enabled == 0) return false;
    hw.write32(CM_HSMCTL, cm_key | (ctl & ~@as(u32, cm_enabled)));
    const start = hw.nowUs();
    while (hw.read32(CM_HSMCTL) & cm_busy != 0) {
        if (hw.nowUs() -% start > 1000) {
            hw.write32(CM_HSMCTL, cm_key | ctl);
            return false;
        }
    }
    const frac: u32 = if (div & 0xff0 != 0) cm_fractional else 0;
    hw.write32(CM_HSMDIV, cm_key | div);
    hw.write32(CM_HSMCTL, cm_key | (ctl & ~@as(u32, cm_fractional)) | frac);
    hw.dsb();
    hw.delayUs(10);
    return hw.read32(CM_HSMDIV) & hsm_mask == div and hw.read32(CM_HSMCTL) & cm_busy != 0;
}

pub fn saveHsm() void {
    saved_hsm = hw.read32(CM_HSMDIV) & hsm_mask;
}
pub fn restoreHsm() bool {
    if (saved_hsm == 0) return true;
    if (hw.read32(CM_HSMDIV) & hsm_mask != saved_hsm and !writeHsmDivider(saved_hsm)) return false;
    saved_hsm = 0;
    return true;
}
pub fn prepareHsm(pixel_khz: u32) bool {
    if (saved_hsm == 0 or pixel_khz < 148500 or pixel_khz > 266750) return false;
    // Maintain at least 1% headroom for the HDMI state machine.
    const min_khz = pixel_khz * 101 / 100;
    if (HdmiAudio.computeHsmClockHz() / 1000 >= min_khz) return true;
    const div = (500000 * 256 / min_khz) << 4;
    return writeHsmDivider(div) and HdmiAudio.computeHsmClockHz() / 1000 >= min_khz;
}
