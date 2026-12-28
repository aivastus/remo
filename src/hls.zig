//! Clean-Room Bare-Metal ISO/IEC 13818-1 MPEG-TS + Apple HLS (RFC 8216) Live Muxer!
//! Wraps VideoCore IV Hardware H.264 Annex-B frames into spec-compliant 188-byte MPEG-TS segments
//! so Apple QuickTime Player (`Cmd+L -> http://remox.local/`), Safari `<video>`, iPhone & VLC
//! decode 1080p Hardware H.264 natively on Apple M1 Media Engine — zero SSH tunnel, zero JS!

const std = @import("std");
const hw = @import("hw.zig");
const vchiq = @import("vchiq.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const aac = @import("aac.zig");

// 12 Rolling 512 KB HLS MPEG-TS segments in untouched high cached RAM (160..166 MB, 6.0 MB total!)
// The client chooses a safe playback offset inside the ten-segment window.
const HLS_RAM_BASE: usize = 0x0A00_0000;
pub const HLS_NUM_SEGS: usize = 12;
pub const HLS_SEG_CAP: usize = 512 * 1024; // 512 KB per ~1.0s 1080p H.264 + AAC-LC segment (zero PES truncation!)
const TS_PKT: usize = 188;

const PID_PAT: u16 = 0x0000;
const PID_PMT: u16 = 0x1000;
const PID_VID: u16 = 0x0100;
const PID_AUD: u16 = 0x0101;

// Foundation-Persistent HLS Handoff Block at 0x07F0_0200 (right above VchiqHandoff @ 0x07F0_0000).
// Survives bare-metal kernel hot-reloads intact alongside the 4.5 MB segment ring at 0x0A00_0000
// so Apple QuickTime Player & Safari keep playing seamlessly across live kernel upgrades!
const HLS_HANDOFF_ADDR: usize = 0x07F0_0200;
const HLS_HANDOFF_MAGIC: u32 = 0x484C_5333; // "HLS3" (512 KB atomic PES slots)

const HlsHandoffSeg = extern struct {
    seq: u32,
    len: u32,
    dur_ms: u32,
    discont_seq: u32,
    flags: u32, // bit 0 = ready, bit 1 = discont_before
};

const HlsHandoff = extern struct {
    magic: u32,
    published_seq: u32,
    cur_slot: u32,
    total_disconts: u32,
    last_pts_90k: u64,
    segs: [HLS_NUM_SEGS]HlsHandoffSeg,
    checksum: u32,
};

pub const SegMeta = struct {
    seq: u32 = 0, // Monotonic HLS media sequence (1, 2, 3, ...)
    len: u32 = 0, // Exact byte length (always a multiple of 188!)
    dur_ms: u32 = 1000, // Actual segment duration in milliseconds
    discont_seq: u32 = 0, // Cumulative discontinuities strictly before this segment
    discont_before: bool = false, // Emit #EXT-X-DISCONTINUITY right before this segment!
    ready: bool = false,
};

pub var segs: [HLS_NUM_SEGS]SegMeta = @splat(.{});
pub var published_seq: u32 align(32) = 0;
pub var seg_lock: u32 align(32) = 0;
pub var hotreload_restored: bool = false;
var total_disconts: u32 = 0;
var pending_discontinuity: bool = false;

// Active builder state (owned exclusively by Core 3!)
var cur_slot: usize = 0;
var cur_len: usize = 0;
var cur_start_us: u64 = 0;
var cur_start_pts: u64 = 0;
var cur_frames: u32 = 0;
var video_width: u32 = 0;
var video_height: u32 = 0;
var cc_pat: u4 = 0;
var cc_pmt: u4 = 0;
var cc_vid: u4 = 0;
var cc_aud: u4 = 0;
var stream_epoch_us: u64 = 0;
var last_pts_90k: u64 = 90_000; // Start at 1.0s (clean non-zero PCR/PTS for QuickTime!)
var last_frame_us: u64 = 0;

// Clean-room MPEG-4 AAC-LC 44.1 kHz Stereo encoder state (owned exclusively by Core 3!)
var aac_enc: aac.StereoAacEncoder = .{};
var audio_epoch_pts: u64 = 0;
var audio_samples_emitted: u64 = 0;
var aac_pcm_l: [1024]i16 = undefined;
var aac_pcm_r: [1024]i16 = undefined;
var aac_pkt_buf: [aac.max_packet]u8 = undefined;
pub var audio_frames: u32 = 0;
pub var audio_padding: u32 = 0;
pub var audio_max_bytes: u32 = 0;

pub inline fn segPtr(slot: usize) [*]u8 {
    return @ptrFromInt(HLS_RAM_BASE + (slot % HLS_NUM_SEGS) * HLS_SEG_CAP);
}

inline fn lockMeta() void {
    while (@cmpxchgWeak(u32, &seg_lock, 0, 1, .acquire, .monotonic) != null) {
        hw.delayUs(5);
    }
}

inline fn unlockMeta() void {
    hw.dsb();
    @atomicStore(u32, &seg_lock, 0, .release);
}

fn handoffChecksum(h: *const HlsHandoff) u32 {
    var sum: u32 = h.magic ^ h.published_seq ^ (h.cur_slot << 8) ^ (h.total_disconts << 16);
    sum ^= @as(u32, @truncate(h.last_pts_90k)) ^ @as(u32, @truncate(h.last_pts_90k >> 32));
    for (h.segs) |s| {
        sum = (sum *% 33) ^ s.seq ^ s.len ^ s.dur_ms ^ s.discont_seq ^ s.flags;
    }
    return sum ^ 0xA55A_3C19;
}

fn saveHandoff() void {
    if (!hw.IS_ARMV7) return;
    const dst: *volatile HlsHandoff = @ptrFromInt(HLS_HANDOFF_ADDR);
    var h: HlsHandoff = .{
        .magic = HLS_HANDOFF_MAGIC,
        .published_seq = @atomicLoad(u32, &published_seq, .monotonic),
        .cur_slot = @intCast(cur_slot % HLS_NUM_SEGS),
        .total_disconts = total_disconts,
        .last_pts_90k = last_pts_90k,
        .segs = undefined,
        .checksum = 0,
    };
    for (segs, 0..) |m, i| {
        h.segs[i] = .{
            .seq = m.seq,
            .len = m.len,
            .dur_ms = m.dur_ms,
            .discont_seq = m.discont_seq,
            .flags = (if (m.ready) @as(u32, 1) else 0) | (if (m.discont_before) @as(u32, 2) else 0),
        };
    }
    h.checksum = handoffChecksum(&h);
    dst.* = h;
    hw.dsb();
}

/// Restore Foundation-Persistent HLS segments + monotonic MEDIA-SEQUENCE across a live kernel hot-reload!
/// Guarantees QuickTime Player & Safari NEVER see MEDIA-SEQUENCE jump backward (zero AVKit crash!).
pub fn initFromHandoff() bool {
    if (!hw.IS_ARMV7) return false;
    const src: *const volatile HlsHandoff = @ptrFromInt(HLS_HANDOFF_ADDR);
    const h: HlsHandoff = src.*;
    if (h.magic != HLS_HANDOFF_MAGIC or h.published_seq == 0 or h.cur_slot >= HLS_NUM_SEGS) {
        return false;
    }
    if (handoffChecksum(&h) != h.checksum) return false;

    lockMeta();
    for (h.segs, 0..) |hs, i| {
        const valid = (hs.flags & 1) != 0 and hs.seq > 0 and hs.len > 0 and hs.len <= HLS_SEG_CAP and (hs.len % TS_PKT) == 0;
        segs[i] = .{
            .seq = if (valid) hs.seq else 0,
            .len = if (valid) hs.len else 0,
            .dur_ms = if (valid and hs.dur_ms >= 200 and hs.dur_ms <= 8000) hs.dur_ms else 1000,
            .discont_seq = hs.discont_seq,
            .discont_before = valid and (hs.flags & 2) != 0,
            .ready = valid,
        };
    }
    @atomicStore(u32, &published_seq, h.published_seq, .release);
    cur_slot = h.cur_slot % HLS_NUM_SEGS;
    total_disconts = h.total_disconts;
    // Advance 90 kHz PTS forward by +3.0s so post-reload timeline is strictly monotonic AND flagged with #EXT-X-DISCONTINUITY!
    last_pts_90k = @max(h.last_pts_90k, 90_000) + 270_000;
    pending_discontinuity = true;
    hotreload_restored = true;
    unlockMeta();
    return true;
}

/// Standard MPEG-2 CRC32 (polynomial 0x04C11DB7, MSB-first, init 0xFFFFFFFF, no final XOR!)
fn mpeg2Crc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= @as(u32, b) << 24;
        var bit: u4 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 0x8000_0000) != 0) {
                crc = (crc << 1) ^ 0x04C1_1DB7;
            } else {
                crc <<= 1;
            }
        }
    }
    return crc;
}

fn emitPat(dst: [*]u8, pos: *usize) void {
    if (pos.* + TS_PKT > HLS_SEG_CAP) return;
    const p = dst + pos.*;
    @memset(p[0..TS_PKT], 0xFF);
    p[0] = 0x47;
    p[1] = 0x40; // PUSI=1, PID=0x0000
    p[2] = 0x00;
    p[3] = 0x10 | @as(u8, cc_pat);
    cc_pat +%= 1;

    p[4] = 0x00; // pointer_field
    // PAT section (16 bytes including 4B CRC)
    p[5] = 0x00; // table_id = PAT
    p[6] = 0xB0; // section_syntax=1, length_hi=0
    p[7] = 0x0D; // section_length = 13 (5B hdr + 4B prog + 4B CRC)
    p[8] = 0x00; // transport_stream_id = 0x0001
    p[9] = 0x01;
    p[10] = 0xC1; // version=0, current_next=1
    p[11] = 0x00; // section_number
    p[12] = 0x00; // last_section_number
    p[13] = 0x00; // program_number = 1
    p[14] = 0x01;
    p[15] = 0xE0 | @as(u8, @truncate((PID_PMT >> 8) & 0x1F));
    p[16] = @truncate(PID_PMT & 0xFF);

    const crc = mpeg2Crc32(p[5..17]);
    std.mem.writeInt(u32, p[17..21], crc, .big);
    pos.* += TS_PKT;
}

fn emitPmt(dst: [*]u8, pos: *usize) void {
    if (pos.* + TS_PKT > HLS_SEG_CAP) return;
    const p = dst + pos.*;
    @memset(p[0..TS_PKT], 0xFF);
    p[0] = 0x47;
    p[1] = 0x40 | @as(u8, @truncate((PID_PMT >> 8) & 0x1F));
    p[2] = @truncate(PID_PMT & 0xFF);
    p[3] = 0x10 | @as(u8, cc_pmt);
    cc_pmt +%= 1;

    p[4] = 0x00; // pointer_field
    // PMT section (26 bytes including 4B CRC): H.264 Video (PID 0x0100) + ADTS AAC-LC Audio (PID 0x0101)!
    p[5] = 0x02; // table_id = PMT
    p[6] = 0xB0;
    p[7] = 0x17; // section_length = 23 (9B hdr + 5B video ES + 5B audio ES + 4B CRC)
    p[8] = 0x00; // program_number = 1
    p[9] = 0x01;
    p[10] = 0xC1; // version=0, current_next=1
    p[11] = 0x00;
    p[12] = 0x00;
    p[13] = 0xE0 | @as(u8, @truncate((PID_VID >> 8) & 0x1F)); // PCR_PID = 0x0100
    p[14] = @truncate(PID_VID & 0xFF);
    p[15] = 0xF0; // program_info_length = 0
    p[16] = 0x00;
    // Video Elementary Stream: H.264 (0x1B) on PID 0x0100
    p[17] = 0x1B; // ISO/IEC 14496-10 AVC / H.264!
    p[18] = 0xE0 | @as(u8, @truncate((PID_VID >> 8) & 0x1F));
    p[19] = @truncate(PID_VID & 0xFF);
    p[20] = 0xF0; // ES_info_length = 0
    p[21] = 0x00;
    // Audio Elementary Stream: ADTS MPEG-4 AAC-LC (0x0F) on PID 0x0101
    p[22] = 0x0F; // ISO/IEC 13818-7 ADTS AAC-LC!
    p[23] = 0xE0 | @as(u8, @truncate((PID_AUD >> 8) & 0x1F));
    p[24] = @truncate(PID_AUD & 0xFF);
    p[25] = 0xF0; // ES_info_length = 0
    p[26] = 0x00;

    const crc = mpeg2Crc32(p[5..27]);
    std.mem.writeInt(u32, p[27..31], crc, .big);
    pos.* += TS_PKT;
}

inline fn writePts(dst: *[5]u8, pts: u64) void {
    const p33 = pts & 0x1_FFFF_FFFF;
    dst[0] = 0x21 | @as(u8, @truncate(((p33 >> 30) & 0x07) << 1));
    dst[1] = @truncate((p33 >> 22) & 0xFF);
    dst[2] = 0x01 | @as(u8, @truncate(((p33 >> 15) & 0x7F) << 1));
    dst[3] = @truncate((p33 >> 7) & 0xFF);
    dst[4] = 0x01 | @as(u8, @truncate((p33 & 0x7F) << 1));
}

inline fn writePcr(dst: *[6]u8, pcr_base: u64) void {
    const b33 = pcr_base & 0x1_FFFF_FFFF;
    dst[0] = @truncate((b33 >> 25) & 0xFF);
    dst[1] = @truncate((b33 >> 17) & 0xFF);
    dst[2] = @truncate((b33 >> 9) & 0xFF);
    dst[3] = @truncate((b33 >> 1) & 0xFF);
    dst[4] = @as(u8, @truncate((b33 & 1) << 7)) | 0x7E;
    dst[5] = 0x00;
}

/// Emit one complete H.264 Annex-B video frame as PES + 188-byte MPEG-TS packets with PCR + AUD!
fn emitVideoFrameTs(dst: [*]u8, pos: *usize, h264: []const u8, is_key: bool, pts: u64) void {
    // 14-byte PES header + 6-byte H.264 Access Unit Delimiter (00 00 00 01 09 F0 — Apple AVFoundation loves AUD!)
    var pes_hdr: [20]u8 = undefined;
    pes_hdr[0] = 0x00;
    pes_hdr[1] = 0x00;
    pes_hdr[2] = 0x01;
    pes_hdr[3] = 0xE0; // Video stream 0
    pes_hdr[4] = 0x00; // Unbounded video PES length = 0
    pes_hdr[5] = 0x00;
    pes_hdr[6] = 0x80; // Marker '10'
    pes_hdr[7] = 0x80; // PTS only
    pes_hdr[8] = 0x05; // Header data len = 5
    writePts(pes_hdr[9..14], pts);
    // H.264 Access Unit Delimiter (AUD) NAL: primary_pic_type = 7 (I/P/B) -> 0xF0
    pes_hdr[14] = 0x00;
    pes_hdr[15] = 0x00;
    pes_hdr[16] = 0x00;
    pes_hdr[17] = 0x01;
    pes_hdr[18] = 0x09;
    pes_hdr[19] = 0xF0;

    const total_es = pes_hdr.len + h264.len;
    // Atomic all-or-nothing PES guard: never emit a truncated video PES packet at segment boundary!
    const max_ts_bytes = ((total_es + 175) / 176 + 1) * TS_PKT;
    if (pos.* + max_ts_bytes > HLS_SEG_CAP) return;
    var off: usize = 0;
    var first = true;

    while (off < total_es) {
        if (pos.* + TS_PKT > HLS_SEG_CAP) return;
        const p = dst + pos.*;
        const rem = total_es - off;

        p[0] = 0x47;
        p[1] = (if (first) @as(u8, 0x40) else @as(u8, 0x00)) | @as(u8, @truncate((PID_VID >> 8) & 0x1F));
        p[2] = @truncate(PID_VID & 0xFF);

        // First packet always carries 8-byte adaptation field with PCR (+ RAI on keyframes)!
        const min_af: usize = if (first) 8 else 0;
        const max_pay_no_stuff = 184 - min_af;

        var pay_off: usize = 4;
        var pay_len: usize = undefined;

        if (first or rem < 184) {
            // Need adaptation field (either for PCR on first packet, or stuffing on final short packet!)
            p[3] = 0x30 | @as(u8, cc_vid); // AF + Payload
            cc_vid +%= 1;

            if (rem >= max_pay_no_stuff and first) {
                // Exact 8-byte AF (1B af_len=7 + 1B flags + 6B PCR; PCR leads PTS by 30ms = 2700 ticks!)
                p[4] = 7;
                p[5] = 0x10 | (if (is_key) @as(u8, 0x40) else @as(u8, 0x00)); // PCR_flag | RAI
                writePcr(p[6..12], pts -| 2700);
                pay_off = 12;
                pay_len = 176;
            } else {
                // Short packet: pad with adaptation field stuffing bytes (0xFF)
                const desired_pay = @min(rem, max_pay_no_stuff);
                const af_total = 184 - desired_pay; // >= 1
                p[4] = @intCast(af_total - 1); // adaptation_field_length
                if (af_total >= 2) {
                    if (first and af_total >= 8) {
                        p[5] = 0x10 | (if (is_key) @as(u8, 0x40) else @as(u8, 0x00));
                        writePcr(p[6..12], pts -| 2700);
                        if (af_total > 8) @memset(p[12 .. 4 + af_total], 0xFF);
                    } else {
                        p[5] = if (first and is_key) 0x40 else 0x00;
                        if (af_total > 2) @memset(p[6 .. 4 + af_total], 0xFF);
                    }
                }
                pay_off = 4 + af_total;
                pay_len = desired_pay;
            }
        } else {
            // Full 184-byte payload packet
            p[3] = 0x10 | @as(u8, cc_vid);
            cc_vid +%= 1;
            pay_off = 4;
            pay_len = 184;
        }

        // Copy `pay_len` bytes spanning `pes_hdr` + `h264`
        var copied: usize = 0;
        while (copied < pay_len) {
            const cur = off + copied;
            if (cur < pes_hdr.len) {
                const take = @min(pay_len - copied, pes_hdr.len - cur);
                @memcpy(p[pay_off + copied .. pay_off + copied + take], pes_hdr[cur .. cur + take]);
                copied += take;
            } else {
                const h_off = cur - pes_hdr.len;
                const take = @min(pay_len - copied, h264.len - h_off);
                @memcpy(p[pay_off + copied .. pay_off + copied + take], h264[h_off .. h_off + take]);
                copied += take;
            }
        }
        off += pay_len;
        pos.* += TS_PKT;
        first = false;
    }
}

/// Emit one complete ADTS MPEG-4 AAC-LC audio frame (1024 stereo samples @ 44.1 kHz) as PES + MPEG-TS on PID 0x0101!
/// Atomic all-or-nothing: NEVER emits a half-written/truncated audio PES packet!
fn emitAudioFrameTs(dst: [*]u8, pos: *usize, adts: []const u8, pts: u64) bool {
    if (adts.len == 0) return false;
    var pes_hdr: [14]u8 = undefined;
    pes_hdr[0] = 0x00;
    pes_hdr[1] = 0x00;
    pes_hdr[2] = 0x01;
    pes_hdr[3] = 0xC0; // Audio stream 0
    const pes_len: u16 = @intCast(@min(8 + adts.len, 0xFFFF));
    std.mem.writeInt(u16, pes_hdr[4..6], pes_len, .big);
    pes_hdr[6] = 0x80; // Marker '10'
    pes_hdr[7] = 0x80; // PTS present
    pes_hdr[8] = 0x05; // Header data length = 5
    writePts(pes_hdr[9..14], pts);

    const total_es = pes_hdr.len + adts.len;
    const need_bytes = ((total_es + 183) / 184) * TS_PKT;
    if (pos.* + need_bytes > HLS_SEG_CAP) return false;
    var off: usize = 0;
    var first = true;

    while (off < total_es) {
        const p = dst + pos.*;
        const rem = total_es - off;

        p[0] = 0x47;
        p[1] = (if (first) @as(u8, 0x40) else @as(u8, 0x00)) | @as(u8, @truncate((PID_AUD >> 8) & 0x1F));
        p[2] = @truncate(PID_AUD & 0xFF);

        var pay_off: usize = 4;
        var pay_len: usize = 184;
        if (rem < 184) {
            p[3] = 0x30 | @as(u8, cc_aud);
            cc_aud +%= 1;
            const af_total = 184 - rem;
            p[4] = @intCast(af_total - 1);
            if (af_total >= 2) {
                p[5] = 0x00;
                if (af_total > 2) @memset(p[6 .. 4 + af_total], 0xFF);
            }
            pay_off = 4 + af_total;
            pay_len = rem;
        } else {
            p[3] = 0x10 | @as(u8, cc_aud);
            cc_aud +%= 1;
        }

        var copied: usize = 0;
        while (copied < pay_len) {
            const cur = off + copied;
            if (cur < pes_hdr.len) {
                const take = @min(pay_len - copied, pes_hdr.len - cur);
                @memcpy(p[pay_off + copied .. pay_off + copied + take], pes_hdr[cur .. cur + take]);
                copied += take;
            } else {
                const a_off = cur - pes_hdr.len;
                const take = @min(pay_len - copied, adts.len - a_off);
                @memcpy(p[pay_off + copied .. pay_off + copied + take], adts[a_off .. a_off + take]);
                copied += take;
            }
        }
        off += pay_len;
        pos.* += TS_PKT;
        first = false;
    }
    return true;
}

/// Encode & interleave 44.1 kHz Stereo AAC-LC frames from the live HDMI PCM tap up to `limit_pts`!
/// Use the sample count to avoid accumulating timestamp rounding errors.
/// Avoids silence dropouts when HDMI DMA chunks arrive slightly after a video frame boundary.
fn drainAudioUpTo(dst: [*]u8, pos: *usize, limit_pts: u64) void {
    if (audio_epoch_pts == 0) return;
    var guard: u32 = 0;
    while (guard < 16) : (guard += 1) {
        // Include the PES header and round up to full transport packets.
        const reserve = ((14 + aac.max_packet + 183) / 184) * TS_PKT;
        if (pos.* + reserve > HLS_SEG_CAP) break;
        const aud_pts: u64 = audio_epoch_pts + (audio_samples_emitted * 90_000) / aac.SAMPLE_RATE;
        if (aud_pts >= limit_pts) break;
        // If we haven't fallen > 180ms behind and HDMI tap is momentarily < 1024 frames, wait for next tick (zero clicks!)
        if (hdmi_audio.tapAvailFrames() < 1024 and (limit_pts -% aud_pts) < 16_200) break;
        if (!hdmi_audio.popTapStereo1024(&aac_pcm_l, &aac_pcm_r))
            _ = @atomicRmw(u32, &audio_padding, .Add, 1, .monotonic);
        const adts = aac_enc.encodeFrame(&aac_pcm_l, &aac_pcm_r, &aac_pkt_buf);
        if (!emitAudioFrameTs(dst, pos, adts, aud_pts)) break;
        _ = @atomicRmw(u32, &audio_frames, .Add, 1, .monotonic);
        _ = @atomicRmw(u32, &audio_max_bytes, .Max, @intCast(adts.len), .monotonic);
        audio_samples_emitted += aac.FRAME_SAMPLES;
    }
}

/// Returns true when Core 3 should force an IDR keyframe to start a fresh ~1.0s HLS segment!
pub fn shouldForceKeyframe() bool {
    if (cur_frames == 0) return true;
    const elapsed_us: u64 = hw.nowUs() -% cur_start_us;
    if (elapsed_us >= 950_000) return true; // ~1.0s segment -> exact 1.0x real-time QuickTime & Safari playback!
    if (cur_len + 192_000 >= HLS_SEG_CAP) return true; // 192 KB headroom -> zero audio/video PES truncation!
    return false;
}

/// Called on Core 3 right after VideoCore IV produces a live H.264 Annex-B frame!
/// `capture_us` is the exact microsecond the framebuffer snapshot was latched (eliminating encoder lag from A/V sync!).
pub fn pushH264Frame(h264: []const u8, flags: u32, capture_us: u64) void {
    const now: u64 = capture_us;
    const is_key = (flags & vchiq.BUF_FLAG_KEYFRAME) != 0;

    // Crystal-locked 90 kHz wall-clock PTS (explicit u64 math — ZERO u19 narrowing wrap & ZERO drift!)
    if (stream_epoch_us == 0) {
        if (hotreload_restored and last_pts_90k > 90_000) {
            // Seamlessly continue forward from pre-hotload PTS!
            const virt_us: u64 = ((last_pts_90k -% 90_000) * 100) / 9;
            stream_epoch_us = now -% virt_us;
        } else {
            stream_epoch_us = now;
            last_pts_90k = 90_000;
        }
        audio_epoch_pts = 0;
        audio_samples_emitted = 0;
        aac_enc.reset();
    } else if (last_frame_us != 0 and (now -% last_frame_us) > 3_000_000) {
        // Stream was idle >3s (no clients connected): re-anchor epoch seamlessly with zero PTS jump!
        const target_pts: u64 = last_pts_90k + 9_000;
        const virt_us: u64 = ((target_pts -% 90_000) * 100) / 9;
        stream_epoch_us = now -% virt_us;
        audio_epoch_pts = 0;
        audio_samples_emitted = 0;
        aac_enc.reset();
        cur_frames = 0;
        cur_len = 0;
    }
    const elapsed_stream_us: u64 = now -% stream_epoch_us;
    var frame_pts: u64 = 90_000 + (elapsed_stream_us * 9) / 100;
    if (last_frame_us != 0 and frame_pts <= last_pts_90k) {
        frame_pts = last_pts_90k + 900; // Strictly monotonic (>= 10ms)
    }
    last_pts_90k = frame_pts;
    last_frame_us = now;

    // A keyframe closes the video segment. A partial audio frame can
    // follow in the next segment with its original sample timestamp.
    // Give each change of coded dimensions its own random-access point.
    // Keep the sample clock and AAC overlap intact across video switches.
    const changed = video_width != vchiq.hw_enc.width or video_height != vchiq.hw_enc.height;
    if (changed and !is_key) return;
    const seg_elapsed: u64 = now -% cur_start_us;
    if (cur_frames > 0 and is_key and (changed or seg_elapsed >= 750_000 or cur_len + h264.len + 4096 >= HLS_SEG_CAP)) {
        drainAudioUpTo(segPtr(cur_slot), &cur_len, frame_pts);
        publishActiveSegment(frame_pts);
    }

    if (changed) {
        if (video_width != 0) pending_discontinuity = true;
        video_width = vchiq.hw_enc.width;
        video_height = vchiq.hw_enc.height;
    }
    // Start a fresh segment (always begins on a Keyframe with PAT + PMT!)
    if (cur_frames == 0) {
        if (!is_key) return; // Wait for IDR keyframe so QuickTime NEVER sees an un-decodable start!
        cur_start_us = now;
        cur_start_pts = frame_pts;
        if (audio_epoch_pts == 0) {
            hdmi_audio.primeTap();
            audio_epoch_pts = frame_pts;
            audio_samples_emitted = 0;
        }
        cur_len = 0;
        const dst = segPtr(cur_slot);
        emitPat(dst, &cur_len);
        emitPmt(dst, &cur_len);
    }

    const dst = segPtr(cur_slot);
    emitVideoFrameTs(dst, &cur_len, h264, is_key, frame_pts);
    // Interleave synchronized 44.1 kHz Stereo AAC-LC audio right alongside the video frame!
    drainAudioUpTo(dst, &cur_len, frame_pts + 2090);
    cur_frames += 1;

    // End the segment only at the next captured keyframe. At 50 fps
    // a fixed 100 ms bootstrap extension would overlap four frames.
}

fn publishActiveSegment(end_pts: u64) void {
    if (cur_len == 0) return;
    // Exact gapless PTS-derived duration (next_seg_start_pts - cur_start_pts) so #EXTINF == real wall clock!
    const pts_span: u64 = end_pts -% cur_start_pts;
    const raw_ms: u64 = pts_span / 90;
    const dur_ms: u32 = @intCast(@min(@max(raw_ms, @as(u64, 400)), @as(u64, 4000)));
    hw.dsb();

    lockMeta();
    const next_seq = @atomicLoad(u32, &published_seq, .monotonic) + 1;
    const discont_now = pending_discontinuity;
    const discont_before_cnt = total_disconts;
    if (discont_now) {
        total_disconts +%= 1;
        pending_discontinuity = false;
    }
    segs[cur_slot] = .{
        .seq = next_seq,
        .len = @intCast(cur_len),
        .dur_ms = dur_ms,
        .discont_seq = discont_before_cnt,
        .discont_before = discont_now,
        .ready = true,
    };
    @atomicStore(u32, &published_seq, next_seq, .release);
    cur_slot = (cur_slot + 1) % HLS_NUM_SEGS;
    saveHandoff();
    unlockMeta();

    cur_len = 0;
    cur_frames = 0;
}

/// Look up a published segment by sequence number; returns its exact RAM byte slice (if still in the 4-slot ring).
pub fn getSegmentSlice(seq: u32) ?[]const u8 {
    lockMeta();
    defer unlockMeta();
    for (segs, 0..) |m, idx| {
        if (m.ready and m.seq == seq and m.len > 0) {
            return segPtr(idx)[0..m.len];
        }
    }
    return null;
}

/// Format a spec-compliant Apple HLS RFC 8216 live sliding-window playlist (`#EXTM3U`) for QuickTime Player & Safari!
/// Omitting `#EXT-X-ENDLIST` explicitly marks the stream as LIVE (unbounded, no future data exists yet).
/// Omit EXT-X-START so AVFoundation chooses the initial buffer from the target duration.
pub fn formatPlaylist(out: []u8) []const u8 {
    lockMeta();
    const snap: [HLS_NUM_SEGS]SegMeta = segs;
    const latest = @atomicLoad(u32, &published_seq, .acquire);
    unlockMeta();

    // Collect up to 10 most recent contiguous ready segments (~11s live sliding window, 2 spare slots for writers!)
    var ordered: [10]SegMeta = undefined;
    var count: usize = 0;
    var max_dur_ms: u32 = 1000;
    if (latest > 0) {
        const first_seq: u32 = if (latest > 10) latest - 9 else 1;
        var s: u32 = first_seq;
        while (s <= latest and count < 10) : (s += 1) {
            for (snap) |m| {
                if (m.ready and m.seq == s and m.len > 0) {
                    ordered[count] = m;
                    if (m.dur_ms > max_dur_ms) max_dur_ms = m.dur_ms;
                    count += 1;
                    break;
                }
            }
        }
    }

    // Steady TARGETDURATION >= 2 so RFC 8216 round(EXTINF) <= TARGETDURATION never fluctuates!
    const target_dur: u32 = @max((max_dur_ms + 500) / 1000, 2);
    var pos: usize = 0;
    const media_seq: u32 = if (count > 0) ordered[0].seq else 1;
    const discont_seq: u32 = if (count > 0) ordered[0].discont_seq else 0;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "#EXTM3U\n" ++
            "#EXT-X-VERSION:3\n" ++
            "#EXT-X-INDEPENDENT-SEGMENTS\n" ++
            "#EXT-X-TARGETDURATION:{d}\n" ++
            "#EXT-X-MEDIA-SEQUENCE:{d}\n" ++
            "#EXT-X-DISCONTINUITY-SEQUENCE:{d}\n",
        .{ target_dur, media_seq, discont_seq },
    ) catch return out[0..0];
    pos += hdr.len;

    for (0..count) |i| {
        const m = ordered[i];
        const sec = m.dur_ms / 1000;
        const ms = m.dur_ms % 1000;
        const line = if (m.discont_before)
            (std.fmt.bufPrint(
                out[pos..],
                "#EXT-X-DISCONTINUITY\n#EXTINF:{d}.{d:0>3},\n/seg/{d}.ts\n",
                .{ sec, ms, m.seq },
            ) catch break)
        else
            (std.fmt.bufPrint(
                out[pos..],
                "#EXTINF:{d}.{d:0>3},\n/seg/{d}.ts\n",
                .{ sec, ms, m.seq },
            ) catch break);
        pos += line.len;
    }
    return out[0..pos];
}
