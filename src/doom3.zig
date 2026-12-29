//! REMOX Matrix Nano-Host Client for Signed Live-Reloadable Doom 3 Service (`sys/services/doom3.rms`)!
//! Keeps `kernel7.img` tiny & immutable while the ENTIRE Doom 3 engine (textures, lighting, 3D world,
//! AI, weapons, HUD, audio synth) lives in `sys/services/doom3.rms` — Ed25519 signature verified,
//! Stage-2 W^X sealed by PL2 Foundation, and hot-swappable in 0.1s via `remo.py fs-put` with ZERO reboot!
const std = @import("std");
const hw = @import("hw.zig");
const abi = @import("service_abi.zig");
const services = @import("matrix_services.zig");
const remoxfs = @import("remoxfs.zig");
const rpg = @import("rpg.zig");
const v3d = @import("v3d.zig");
const mailbox = @import("mailbox.zig");
const uhd = @import("uhd.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const multikernel = @import("multikernel.zig");
const net_mod = @import("net.zig");
const usb_eth = @import("usb_eth.zig");
const log_mod = @import("log.zig");
const console = @import("console.zig");
const sched = @import("sched.zig");
const smp = @import("smp.zig");
const roq = @import("roq.zig");

pub const LaunchMode = enum(u8) {
    play = 0,
    bench = 1,
    playbench = 2,
    playbench_vsync = 3,
    cam = 4,
    intro = 5,
    intro_bench = 6,
    demo = 7,
};

pub var req_mode: LaunchMode = .play;
pub var req_skip_intro: bool = false;
pub var req_width: u32 = 1280;
pub var req_height: u32 = 720;
pub var req_mt_qpu: bool = true;
pub var req_level: u8 = 2; // Default Mars City 2 Invasion (104 areas, 58 real .map monsters!)
pub var req_cam_x: f32 = 0.0;
pub var req_cam_y: f32 = 0.0;
pub var req_cam_z: f32 = 0.0;
pub var req_cam_yaw: f32 = 0.0;
pub var req_cam_pitch: f32 = 0.0;
pub var req_cam_nohud: bool = true;
pub var pending_hotload_sz: usize = 0;

fn api() *const abi.Doom3 {
    return @ptrFromInt(abi.Role.doom3.constants());
}

fn hostNow() callconv(.c) u64 {
    return hw.nowUs();
}

fn hostLog(ptr: [*]const u8, len: u32) callconv(.c) void {
    if (len == 0) return;
    const s = ptr[0..@min(len, 512)];
    hw.uartPuts(s);
    log_mod.append(s);
}

fn hostTexAtlas() callconv(.c) [*]volatile u32 {
    return v3d.texAtlasBuffer();
}

fn hostVtxBuf(buf_idx: u32) callconv(.c) [*]volatile abi.NvVertexTex {
    return v3d.texVertexBuffer(buf_idx);
}

fn hostMaxTris() callconv(.c) u32 {
    return v3d.maxTexTriangles();
}

fn hostDrawText(fb: [*]volatile u32, pitch: u32, w: u32, h: u32, x: u32, y: u32, ptr: [*]const u8, len: u32, col: u32, sc: u32) callconv(.c) void {
    console.drawStringXY(fb, pitch, w, h, x, y, ptr[0..len], col, null, sc, sc);
}

fn hostAudioBuffered() callconv(.c) u32 {
    return @intCast(hdmi_audio.userPcmBufferedFrames());
}

fn hostAudioPush(stereo_44k: [*]const i16, frames: u32) callconv(.c) u32 {
    const bytes: [*]const u8 = @ptrCast(stereo_44k);
    return @intCast(hdmi_audio.pushUserPcmBytes(bytes[0 .. @as(usize, frames) * 4]) / 4);
}

const D3P_RAM_ADDR: usize = 0x2300_0000; // 560 MiB mark (6 MiB unpacked core doom3-data.rpg cache)
const D3P_MAX_BYTES: usize = 6 * 1024 * 1024;
const D3L_RAM_ADDR: usize = 0x2360_0000; // 566 MiB mark (28 MiB on-demand campaign / photoreal HQ level buffer)
const D3L_MAX_BYTES: usize = 28 * 1024 * 1024;
const D3P_SCRATCH_ADDR: usize = 0x2520_0000; // 594 MiB mark (4 MiB XZ decompress scratch)
const D3P_SCRATCH_BYTES: usize = 4 * 1024 * 1024;
const ROQ_WORK_ADDR: usize = 0x2560_0000; // 598 MiB mark (3 MiB WBWA zero-copy 2x 688x512 HVS RoQ pages!)
const ROQ_IDLOGO_ADDR: usize = 0x2590_0000; // 601 MiB mark (14 MiB in-RAM cache for usr/share/doom3-idlogo.roq)
const ROQ_IDLOGO_MAX: usize = 14 * 1024 * 1024;
const ROQ_INTROID_ADDR: usize = 0x2670_0000; // 615 MiB mark (10 MiB in-RAM cache for usr/share/doom3-introid.roq)
const ROQ_INTROID_MAX: usize = 10 * 1024 * 1024;
const ROQ_LOOP_ADDR: usize = 0x2710_0000; // 625 MiB mark (10 MiB in-RAM cache for usr/share/doom3-introloop.roq)
const ROQ_LOOP_MAX: usize = 10 * 1024 * 1024;
var d3p_loaded_len: u32 = 0;
var d3p_loaded_meta: remoxfs.FileMeta = .{};
var d3l_loaded_idx: u32 = 0xFFFF_FFFF;
var d3l_loaded_len: u32 = 0;
var d3l_loaded_meta: remoxfs.FileMeta = .{};
var roq_idlogo_len: u32 = 0;
var roq_introid_len: u32 = 0;
var roq_loop_len: u32 = 0;

fn playIntroCinematics(stats: *net_mod.LiveStats, net_stack: *net_mod.NetStack, bench_uncapped: bool) void {
    // 1. Authentic mechanical id Software logo intro (`video/idlogo.roq`, 12.5s @ 30Hz + synced 44.1 kHz stereo audio!)
    const cont = roq.loadAndPlay(
        "usr/share/doom3-idlogo.roq",
        ROQ_IDLOGO_ADDR,
        ROQ_IDLOGO_MAX,
        &roq_idlogo_len,
        ROQ_WORK_ADDR,
        stats,
        net_stack,
        bench_uncapped,
    );
    if (!cont or bench_uncapped) return;
    // 2. Mars orbital approach intro (`video/intro/introid.RoQ`, 10.0s @ 30Hz)
    _ = roq.loadAndPlay(
        "usr/share/doom3-introid.roq",
        ROQ_INTROID_ADDR,
        ROQ_INTROID_MAX,
        &roq_introid_len,
        ROQ_WORK_ADDR,
        stats,
        net_stack,
        false,
    );
}

const CAMPAIGN_LEVELS = [_][]const u8{
    "maps/00.d3m", // Mars City (Arrival)
    "maps/01.d3m", // Mars City Underground
    "maps/02.d3m", // Mars City 2 (Invasion)
    "maps/03.d3m", // Administration
    "maps/04.d3m", // Alpha Labs - Sector 1
    "maps/05.d3m", // Alpha Labs - Sector 2
    "maps/06.d3m", // Alpha Labs - Sector 3
    "maps/07.d3m", // Alpha Labs - Sector 4
    "maps/08.d3m", // EnPro Plant
    "maps/09.d3m", // Communications Transfer
    "maps/10.d3m", // Communications
    "maps/11.d3m", // Monorail Skybridge (Recycling 1)
    "maps/12.d3m", // Recycling - Sector 2
    "maps/13.d3m", // Monorail
    "maps/14.d3m", // Delta Labs - Level 1
    "maps/15.d3m", // Delta Labs - Level 2a
    "maps/16.d3m", // Delta Labs - Level 2b
    "maps/17.d3m", // Delta Labs - Level 3
    "maps/18.d3m", // Delta Labs - Level 4
    "maps/19.d3m", // Hell
    "maps/20.d3m", // Delta Complex (Delta 5)
    "maps/21.d3m", // Central Processing (CPU)
    "maps/22.d3m", // Central Server Banks (CPU Boss)
    "maps/23.d3m", // Site 3
    "maps/24.d3m", // Caverns - Area 1
    "maps/25.d3m", // Caverns - Area 2
    "maps/26.d3m", // Primary Excavation (Hellhole)
    "maps/27.d3m", // Tomiko Reactor (d3dm1 Arena)
};

fn ensureAssetPackLoaded() void {
    const dst_ptr: [*]u8 = @ptrFromInt(D3P_RAM_ADDR);
    // 1. Primary path: Native REMOX Package (`usr/share/doom3-data.rpg` -> member `doom3.d3p`, XZ + per-chunk CRC32!)
    //    Keyed on (size, CRC32, txg) so even a same-size package replacement invalidates the RAM cache!
    if (remoxfs.statFileMeta("usr/share/doom3-data.rpg")) |meta| {
        if (meta.size > 0 and d3p_loaded_len > 0 and d3p_loaded_meta.eql(meta)) return;
        const t0 = hw.nowUs();
        const scratch_ptr: [*]u8 = @ptrFromInt(D3P_SCRATCH_ADDR);
        multikernel.beat(0);
        if (rpg.loadMember("usr/share/doom3-data.rpg", "doom3.d3p", scratch_ptr[0..D3P_SCRATCH_BYTES], dst_ptr[0..D3P_MAX_BYTES])) |unpacked| {
            d3p_loaded_len = @intCast(unpacked.len);
            d3p_loaded_meta = meta;
            const ms = (hw.nowUs() -% t0) / 1000;
            log_mod.logFmt("[DOOM3] Unpacked usr/share/doom3-data.rpg ({d} B -> {d} B, CRC32={X:0>8} txg={d}) @ 0x{X:0>8} in {d} ms", .{
                meta.size, unpacked.len, meta.crc, meta.txg, D3P_RAM_ADDR, ms,
            });
            return;
        } else |err| {
            log_mod.logFmt("[DOOM3] RPG load failed for usr/share/doom3-data.rpg ({s}), trying assets/doom3.d3p", .{@errorName(err)});
        }
    }

    // 2. Fallback path: raw `assets/doom3.d3p`
    const raw_meta = remoxfs.statFileMeta("assets/doom3.d3p") orelse return;
    const total_sz = raw_meta.size;
    if (total_sz == 0 or total_sz > D3P_MAX_BYTES) return;
    if (d3p_loaded_len == total_sz and d3p_loaded_meta.eql(raw_meta)) return;
    const t0 = hw.nowUs();
    var off: usize = 0;
    const chunk: usize = 256 * 1024;
    while (off < total_sz) {
        multikernel.beat(0);
        const want = @min(chunk, total_sz - off);
        const got = remoxfs.readRange("assets/doom3.d3p", off, dst_ptr[off .. off + want]) orelse {
            log_mod.logFmt("[DOOM3] Failed reading assets/doom3.d3p at off={d}", .{off});
            return;
        };
        if (got == 0) break;
        off += got;
    }
    if (off != total_sz) return;
    d3p_loaded_len = total_sz;
    d3p_loaded_meta = raw_meta;
    const ms = (hw.nowUs() -% t0) / 1000;
    log_mod.logFmt("[DOOM3] Cached real Doom 3 pack assets/doom3.d3p ({d} B) @ 0x{X:0>8} in {d} ms", .{
        total_sz, D3P_RAM_ADDR, ms,
    });
}

fn hostAssetPack(out_len: *u32) callconv(.c) ?[*]const u8 {
    if (d3p_loaded_len == 0) {
        out_len.* = 0;
        return null;
    }
    out_len.* = d3p_loaded_len;
    return @ptrFromInt(D3P_RAM_ADDR);
}

fn hostLoadLevel(level_idx: u32, out_len: *u32) callconv(.c) ?[*]const u8 {
    if (level_idx >= CAMPAIGN_LEVELS.len) {
        out_len.* = 0;
        return null;
    }
    const dst_ptr: [*]u8 = @ptrFromInt(D3L_RAM_ADDR);
    const scratch_ptr: [*]u8 = @ptrFromInt(D3P_SCRATCH_ADDR);
    // 1. Prefer High-Fidelity Photoreal D3M5 package (`usr/share/doom3-hq.rpg`) when present for this level!
    if (remoxfs.statFileMeta("usr/share/doom3-hq.rpg")) |hq_meta| {
        const hq_key = level_idx | 0x8000_0000;
        if (d3l_loaded_idx == hq_key and d3l_loaded_len > 0 and d3l_loaded_meta.eql(hq_meta)) {
            out_len.* = d3l_loaded_len;
            return dst_ptr;
        }
        const t0 = hw.nowUs();
        multikernel.beat(0);
        const member = CAMPAIGN_LEVELS[level_idx];
        if (rpg.loadMember("usr/share/doom3-hq.rpg", member, scratch_ptr[0..D3P_SCRATCH_BYTES], dst_ptr[0..D3L_MAX_BYTES])) |unpacked| {
            d3l_loaded_idx = hq_key;
            d3l_loaded_len = @intCast(unpacked.len);
            d3l_loaded_meta = hq_meta;
            const ms = (hw.nowUs() -% t0) / 1000;
            log_mod.logFmt("[DOOM3] Streamed PHOTOREAL HQ level #{d} ({s}: {d} B, CRC32={X:0>8} txg={d}) in {d} ms", .{
                level_idx, member, unpacked.len, hq_meta.crc, hq_meta.txg, ms,
            });
            out_len.* = d3l_loaded_len;
            return dst_ptr;
        } else |_| {}
    }
    // 2. Standard 28-level campaign package (`usr/share/doom3-campaign.rpg`)
    const pkg_meta = remoxfs.statFileMeta("usr/share/doom3-campaign.rpg") orelse {
        out_len.* = 0;
        return null;
    };
    if (d3l_loaded_idx == level_idx and d3l_loaded_len > 0 and d3l_loaded_meta.eql(pkg_meta)) {
        out_len.* = d3l_loaded_len;
        return dst_ptr;
    }
    const t0 = hw.nowUs();
    multikernel.beat(0);
    const member = CAMPAIGN_LEVELS[level_idx];
    if (rpg.loadMember("usr/share/doom3-campaign.rpg", member, scratch_ptr[0..D3P_SCRATCH_BYTES], dst_ptr[0..D3L_MAX_BYTES])) |unpacked| {
        d3l_loaded_idx = level_idx;
        d3l_loaded_len = @intCast(unpacked.len);
        d3l_loaded_meta = pkg_meta;
        const ms = (hw.nowUs() -% t0) / 1000;
        log_mod.logFmt("[DOOM3] Streamed campaign level #{d} ({s}: {d} B, CRC32={X:0>8} txg={d}) in {d} ms", .{
            level_idx, member, unpacked.len, pkg_meta.crc, pkg_meta.txg, ms,
        });
        out_len.* = d3l_loaded_len;
        return dst_ptr;
    } else |err| {
        log_mod.logFmt("[DOOM3] Failed streaming level #{d} ({s}): {s}", .{ level_idx, member, @errorName(err) });
        out_len.* = 0;
        return null;
    }
}

fn hostBindTexPool(pool_addr: usize, count: u32, tex_dim: u32) callconv(.c) void {
    if (pool_addr == 0 or count == 0 or tex_dim == 0) {
        v3d.setMultiTexPool(0, 0, 128);
        return;
    }
    const byte_len: usize = @as(usize, count) * @as(usize, tex_dim) * @as(usize, tex_dim) * 4;
    cleanInvCacheRange(pool_addr, byte_len);
    v3d.setMultiTexPool(pool_addr, count, tex_dim);
}

const host_table: abi.Doom3Host = .{
    .now = hostNow,
    .log = hostLog,
    .tex_atlas = hostTexAtlas,
    .vtx_buf = hostVtxBuf,
    .max_tris = hostMaxTris,
    .draw_text = hostDrawText,
    .audio_buffered = hostAudioBuffered,
    .audio_push = hostAudioPush,
    .asset_pack = hostAssetPack,
    .load_level = hostLoadLevel,
    .bind_tex_pool = hostBindTexPool,
};

// Lock-free Core 1 + Core 2 (Idle-Harvesting) Async T&L Workers:
// - Core 1 (`doom3-tl`, Prio 2): Even `.proc` areas + even `.md5mesh` monsters + weapon (fair RR with lan9514-rx!)
// - Core 2 (`doom3-tl2`, Prio 3): Odd `.proc` areas + odd `.md5mesh` monsters + props — STRICTLY BELOW `os2-audio` (Prio 1),
//   so 250 Hz hard real-time HDMI audio preempts it in ~2 us (0 underruns) while harvesting ~98% idle Core 2 silicon!
var g_tl_req_seq: u32 align(32) = 0;
var g_tl_done_seq: u32 align(32) = 0;
var g_tl_stop: u32 align(32) = 0;
var g_tl_stopped: u32 align(32) = 0;
var g_tl_out_tris: u32 align(32) = 0;
var g_tl_out_us: u32 align(32) = 0;

var g_tl2_done_seq: u32 align(32) = 0;
var g_tl2_stopped: u32 align(32) = 0;
var g_tl2_out_tris: u32 align(32) = 0;
var g_tl2_out_us: u32 align(32) = 0;
var g_frame_us_hist: [600]u32 = @splat(0);

fn doom3Core1TlWorker(_: usize) callconv(.c) void {
    while (@atomicLoad(u32, &g_tl_stop, .acquire) == 0) {
        if (smp.isParkRequested()) smp.enterParkStub(1);
        const req = @atomicLoad(u32, &g_tl_req_seq, .acquire);
        const done = @atomicLoad(u32, &g_tl_done_seq, .acquire);
        if (req != done) {
            const t0 = hw.nowUs();
            const tris = api().build_frame();
            hw.dsb();
            @atomicStore(u32, &g_tl_out_tris, tris, .release);
            @atomicStore(u32, &g_tl_out_us, @truncate(hw.nowUs() -% t0), .release);
            @atomicStore(u32, &g_tl_done_seq, req, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
        } else {
            sched.posixYield();
        }
    }
    @atomicStore(u32, &g_tl_stopped, 1, .release);
}

fn doom3Core2TlWorker(_: usize) callconv(.c) void {
    while (@atomicLoad(u32, &g_tl_stop, .acquire) == 0) {
        if (smp.isParkRequested()) smp.enterParkStub(2);
        const req = @atomicLoad(u32, &g_tl_req_seq, .acquire);
        const done = @atomicLoad(u32, &g_tl2_done_seq, .acquire);
        if (req != done) {
            const t0 = hw.nowUs();
            const tris = api().build_frame_c2();
            hw.dsb();
            @atomicStore(u32, &g_tl2_out_tris, tris, .release);
            @atomicStore(u32, &g_tl2_out_us, @truncate(hw.nowUs() -% t0), .release);
            @atomicStore(u32, &g_tl2_done_seq, req, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
        } else {
            sched.posixYield();
        }
    }
    @atomicStore(u32, &g_tl2_stopped, 1, .release);
}

inline fn cleanInvCacheRange(start: usize, byte_len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + byte_len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[addr], c7, c14, 1"
            :
            : [addr] "r" (a),
            : .{ .memory = true });
    }
    hw.dsb();
}

inline fn cleanCacheRange(start: usize, byte_len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + byte_len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[addr], c7, c10, 1"
            :
            : [addr] "r" (a),
            : .{ .memory = true });
    }
    hw.dsb();
}

inline fn invCacheRange(start: usize, byte_len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + byte_len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[addr], c7, c6, 1"
            :
            : [addr] "r" (a),
            : .{ .memory = true });
    }
    hw.dsb();
}

pub fn run(stats: *net_mod.LiveStats, net_stack: *net_mod.NetStack) u8 {
    if (!hw.IS_ARMV7) return 0;
    if (req_mode == .intro or req_mode == .intro_bench) {
        net_stack.eth.desktop_pad_mouse = false;
        defer {
            net_stack.eth.desktop_pad_mouse = true;
            _ = mailbox.uhdPlane(mailbox.scanoutSize()[0] == uhd.width);
        }
        playIntroCinematics(stats, net_stack, req_mode == .intro_bench);
        return 0;
    }
    if (!services.acquire(.doom3)) {
        log_mod.logFmt("[DOOM3] sys/services/doom3.rms not installed on REMOXFS v3! Run: remo.py fs-put zig-out/bin/doom3.rms sys/services/doom3.rms", .{});
        return 0;
    }
    if (!v3d.info.available and !v3d.init()) {
        log_mod.logFmt("[DOOM3] VideoCore IV 12-QPU GPU unavailable!", .{});
        return 0;
    }
    if (!net_stack.eth.gamepad.present) {
        _ = net_stack.eth.rescanHidPorts();
    }
    if (req_mode == .play and !req_skip_intro) {
        playIntroCinematics(stats, net_stack, false);
    }

    const w = req_width;
    const h = req_height;
    const native_4k = (w == uhd.width and h == uhd.height);
    const bench_mode = (req_mode == .bench);
    const playbench_mode = (req_mode == .playbench or req_mode == .playbench_vsync);
    const playbench_vsync = (req_mode == .playbench_vsync);
    const cam_mode = (req_mode == .cam);
    const demo_mode = (req_mode == .demo);
    const step_mode_u: u32 = if (bench_mode)
        1
    else if (demo_mode)
        5
    else if (playbench_mode or cam_mode)
        (@as(u32, @intFromEnum(req_mode)) | (@as(u32, req_level) << 8))
    else
        0;
    const mt_qpu = req_mt_qpu;

    const svc = api();
    ensureAssetPackLoaded();
    var menu_roq: roq.LoopStepper = .{};
    if (req_mode == .play and !native_4k) {
        if (roq.loadToCache("usr/share/doom3-introloop.roq", ROQ_LOOP_ADDR, ROQ_LOOP_MAX, &roq_loop_len)) |loop_bytes| {
            menu_roq = roq.LoopStepper.init(loop_bytes, ROQ_WORK_ADDR);
        }
    }
    const quads = svc.init(&host_table, w, h, @intFromBool(native_4k), @intFromBool(v3d.info.tex_mode == 1));
    if (cam_mode) {
        svc.set_cam_pose(req_level, req_cam_x, req_cam_y, req_cam_z, req_cam_yaw, req_cam_pitch, @intFromBool(req_cam_nohud));
    }
    hw.dsb();

    var uhd_second = false;
    if (native_4k) {
        _ = mailbox.flipUhd(false);
        _ = mailbox.uhdPlane(true);
    } else {
        _ = mailbox.setUhdPlaneScaled(uhd.base, w, h, w * 4);
    }
    if (!bench_mode) svc.pump_audio();
    hdmi_audio.resetAudioQuality();
    const scan_sz = mailbox.scanoutSize();
    const is_hd60 = !native_4k and (scan_sz[0] <= 1920);
    stats.testcard_on = false;
    stats.stage_label = if (native_4k)
        "REMOX: MARS HELL .rms NATIVE 4K UHD (3840x2160, 12-QPU)"
    else if (is_hd60)
        "REMOX: MARS HELL .rms 1080p60 (60Hz HVS + 12-QPU)"
    else
        "REMOX: MARS HELL .rms (Live-Swappable Matrix Service + 12-QPU)";

    @atomicStore(u32, &g_tl_req_seq, 0, .release);
    @atomicStore(u32, &g_tl_done_seq, 0, .release);
    @atomicStore(u32, &g_tl2_done_seq, 0, .release);
    @atomicStore(u32, &g_tl_stop, 0, .release);
    @atomicStore(u32, &g_tl_stopped, 0, .release);
    @atomicStore(u32, &g_tl2_stopped, 0, .release);
    const use_c1_tl: bool = smp.isCoreOnline(1) and (sched.spawn("doom3-tl", doom3Core1TlWorker, 0, 2, 1, false) != 0);
    const use_c2_tl: bool = use_c1_tl and smp.isCoreOnline(2) and (sched.spawn("doom3-tl2", doom3Core2TlWorker, 0, 3, 2, false) != 0);
    const step_mode_u_eff: u32 = step_mode_u | (if (use_c2_tl) @as(u32, 1 << 14) else 0);
    var c1_primed = false;
    var c1_in_flight_buf: u32 = 0;

    net_stack.eth.desktop_pad_mouse = false;
    defer {
        if (use_c1_tl) {
            @atomicStore(u32, &g_tl_stop, 1, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
            const wt0 = hw.nowUs();
            while ((@atomicLoad(u32, &g_tl_stopped, .acquire) == 0 or (use_c2_tl and @atomicLoad(u32, &g_tl2_stopped, .acquire) == 0)) and (hw.nowUs() -% wt0) < 100_000) hw.delayUs(100);
        }
        net_stack.eth.desktop_pad_mouse = true;
        net_stack.eth.setDualSenseFeedback(.{ .r = 0, .g = 195, .b = 255, .player_leds = 0x1B }, 0);
        _ = mailbox.uhdPlane(mailbox.scanoutSize()[0] == uhd.width);
    }

    log_mod.logFmt("[DOOM3] MARS HELL .rms ONLINE ({d}x{d} -> {s} HVS, 12-QPU HW-Z+EarlyZ, mt_qpu={d}, c2_idle_tl={d}, quads={d}, mode={s})", .{
        w, h, if (is_hd60) "1080p60" else "4K30", @intFromBool(mt_qpu), @intFromBool(use_c2_tl), quads, @tagName(req_mode),
    });

    var prev_us = hw.nowUs();
    var last_net_us = prev_us;
    var esc_count: u8 = 0;
    var last_esc_us: u64 = 0;
    var prev_ps_down = false;
    var ps_count: u8 = 0;
    var last_ps_us: u64 = 0;
    var prev_pad_btns: u32 = 0;
    var prev_r2_down: bool = false;
    var prev_space_down: bool = false;
    var prev_mouse_l: bool = false;
    var prev_touch_active: bool = false;
    var prev_touch_x: u16 = 0;
    var prev_touch_y: u16 = 0;
    var last_fb_us: u64 = 0;
    var mouse_l = false;

    const bench_frames: u32 = if (playbench_vsync) (if (is_hd60) 360 else 240) else if (playbench_mode) (if (native_4k) 120 else 360) else if (native_4k) 120 else 600;
    const drop_thresh_us: u32 = if (is_hd60) 19_000 else 36_000;
    var frame_idx: u32 = 0;
    var bench_t0: u64 = hw.nowUs();
    var prev_bench_frame_t0: u64 = bench_t0;
    var sum_cpu_us: u64 = 0;
    var sum_bin_us: u64 = 0;
    var sum_ren_us: u64 = 0;
    var sum_hud_us: u64 = 0;
    var sum_tris: u64 = 0;
    var max_frame_us: u32 = 0;
    var dropped_30hz: u32 = 0;
    @memset(&g_frame_us_hist, 0);
    var fps_t0: u64 = prev_us;
    var fps_frames: u32 = 0;
    var live_fps_x10: u32 = 0;
    var vtx_buf_idx: u32 = 0;
    var v3d_err_streak: u32 = 0;

    while (true) {
        multikernel.beat(0);
        const frame_t0 = hw.nowUs();
        const now = frame_t0;
        const raw_dt = @as(f32, @floatFromInt(@min(now -% prev_us, 100_000))) * 1e-6;
        prev_us = now;
        const dt: f32 = if (bench_mode) (1.0 / 60.0) else std.math.clamp(raw_dt, 0.002, 0.05);

        var move_f: f32 = 0;
        var move_s: f32 = 0;
        var dyaw: f32 = 0;
        var dpitch: f32 = 0;
        var want_fire: u32 = 0;
        var action_flags: u32 = 0; // bit0=toggle_light, bit1=sprint, bit2=restart
        var weapon_req: i32 = -1; // -1=keep, 0..2=set, 10=next, 11=prev

        if (!bench_mode and !playbench_mode) {
            // Drain all queued HID events this frame so 500 Hz mouse deltas & fast clicks never drop!
            var mouse_click_edge = false;
            for (0..12) |_| {
                const hid = net_stack.eth.pollHid();
                if (!hid.has_event) break;
                const k = hid.key_pressed;
                if (k == 0x29 and !hid.key_repeat) {
                    action_flags |= 32; // Single ESC = Menu Back
                    if ((now -% last_esc_us) < 600_000) {
                        esc_count += 1;
                        if (esc_count >= 2) return 0;
                    } else esc_count = 1;
                    last_esc_us = now;
                }
                if (k == 0x2A and !hid.key_repeat) action_flags |= 32; // Backspace = Menu Back
                if (k == 0x09 and !hid.key_repeat) action_flags |= 1; // F = Flashlight
                if (k == 0x15 and !hid.key_repeat) action_flags |= 4; // R = Menu / Restart
                if ((k == 0x28 or k == 0x58) and !hid.key_repeat) action_flags |= 8; // ENTER / Numpad Enter = Confirm!
                if (k == 0x2B and !hid.key_repeat) weapon_req = 10; // Tab = Next menu item / weapon
                if (k == 0x11 and !hid.key_repeat) action_flags |= 16; // N = Next Campaign Level!
                if (k == 0x1E) weapon_req = 0; // 1 = Shotgun
                if (k == 0x1F) weapon_req = 1; // 2 = Plasma Rifle
                if (k == 0x20) weapon_req = 2; // 3 = BFG-9000
                if (k == 0x14 and !hid.key_repeat) weapon_req = 10; // Q = Cycle Weapon
                if (k == 0x08 and !hid.key_repeat) weapon_req = 11; // E = Prev page/item
                mouse_l = (hid.mouse_buttons & 1) != 0;
                if (hid.mouse_click_left) mouse_click_edge = true;
                if (hid.mouse_click_right) action_flags |= 1 | 32; // Right click = Flashlight in-game / Back in menu!
                if (hid.mouse_click_mid) weapon_req = 10;
                dyaw += @as(f32, @floatFromInt(hid.mouse_dx)) * 0.0042;
                dpitch -= @as(f32, @floatFromInt(hid.mouse_dy)) * 0.0036;
            }
            if (mouse_click_edge or (mouse_l and !prev_mouse_l)) action_flags |= 64; // bit6 = Mouse Left Click edge!
            prev_mouse_l = mouse_l;

            // Read live 6-key simultaneous HID keyboard state (`prev_keys`) for butter-smooth diagonal WASD + Arrows!
            var kw = false;
            var ks = false;
            var ka = false;
            var kd = false;
            var kspace = false;
            for (net_stack.eth.prev_keys) |pk| {
                if (pk == 0x1A or pk == 0x52) kw = true; // W / Up Arrow
                if (pk == 0x16 or pk == 0x51) ks = true; // S / Down Arrow
                if (pk == 0x04 or pk == 0x50) ka = true; // A / Left Arrow
                if (pk == 0x07 or pk == 0x4F) kd = true; // D / Right Arrow
                if (pk == 0x2C) kspace = true; // Space = Fire / Menu Confirm
            }
            if (kspace and !prev_space_down) action_flags |= 8; // Space rising edge = Menu Confirm!
            prev_space_down = kspace;
            if ((net_stack.eth.prev_modifiers & 0x22) != 0) action_flags |= 2; // Left/Right Shift = Sprint!
            move_f = (if (kw) @as(f32, 1.0) else 0.0) - (if (ks) @as(f32, 1.0) else 0.0);
            move_s = (if (kd) @as(f32, 1.0) else 0.0) - (if (ka) @as(f32, 1.0) else 0.0);
            if (mouse_l or kspace) want_fire = 1;

            // Full Sony PS5 DualSense Controls (Gameplay + Complete Main Menu Navigation!):
            //   Menu: D-Pad / L-Stick = Navigate | R-Stick = Pointer Cursor | CROSS / R2 / TouchClick = Confirm
            //         CIRCLE = Back | L1/R1 = Prev/Next Tab or Level Page | Double-PS = Exit to 4K Desktop
            //   Game: L-Stick = Move | R-Stick = Look | L2 = Gyro Fine Aim | R2 = Fire | R1/L1 = Weapons | OPTIONS = Menu
            if (net_stack.eth.gamepad.present) {
                const pad = net_stack.eth.getGamepadState();
                const ps_down = (pad.buttons & usb_eth.PadBtn.PS) != 0;
                if (ps_down and !prev_ps_down) {
                    if ((now -% last_ps_us) < 700_000) {
                        ps_count += 1;
                        if (ps_count >= 2) return 0;
                    } else ps_count = 1;
                    last_ps_us = now;
                }
                prev_ps_down = ps_down;

                const rising = pad.buttons & ~prev_pad_btns;
                prev_pad_btns = pad.buttons;
                if ((rising & usb_eth.PadBtn.TRIANGLE) != 0) action_flags |= 1;
                if ((rising & usb_eth.PadBtn.OPTIONS) != 0) action_flags |= 4;
                if ((rising & usb_eth.PadBtn.CROSS) != 0) action_flags |= 8; // CROSS rising = Menu Confirm!
                if ((rising & usb_eth.PadBtn.TOUCH_CLICK) != 0) action_flags |= 64; // Touchpad click = Cursor Click!
                if ((rising & usb_eth.PadBtn.CIRCLE) != 0) {
                    action_flags |= 32; // CIRCLE rising = Menu Back!
                    weapon_req = 2; // In-game = BFG-9000
                }
                if ((rising & usb_eth.PadBtn.R1) != 0) weapon_req = 10;
                if ((rising & usb_eth.PadBtn.L1) != 0) weapon_req = 11;
                if ((rising & usb_eth.PadBtn.SQUARE) != 0) weapon_req = 0;
                if ((pad.buttons & (usb_eth.PadBtn.CROSS | usb_eth.PadBtn.L3)) != 0) action_flags |= 2;

                // PS5 D-Pad (0=N,1=NE,2=E,3=SE,4=S,5=SW,6=W,7=NW,8=Neutral) -> full menu & movement control!
                switch (pad.dpad) {
                    0 => move_f += 1.0,
                    1 => {
                        move_f += 1.0;
                        move_s += 1.0;
                    },
                    2 => move_s += 1.0,
                    3 => {
                        move_f -= 1.0;
                        move_s += 1.0;
                    },
                    4 => move_f -= 1.0,
                    5 => {
                        move_f -= 1.0;
                        move_s -= 1.0;
                    },
                    6 => move_s -= 1.0,
                    7 => {
                        move_f += 1.0;
                        move_s -= 1.0;
                    },
                    else => {},
                }

                if (@abs(pad.ly) > 18) move_f -= @as(f32, @floatFromInt(pad.ly)) / 127.0;
                if (@abs(pad.lx) > 18) move_s += @as(f32, @floatFromInt(pad.lx)) / 127.0;
                if (@abs(pad.rx) > 16) {
                    const nx = @as(f32, @floatFromInt(pad.rx)) / 127.0;
                    dyaw += (nx * @abs(nx) * 2.1 + nx * 1.1) * dt;
                }
                if (@abs(pad.ry) > 16) {
                    const ny = @as(f32, @floatFromInt(pad.ry)) / 127.0;
                    dpitch -= (ny * @abs(ny) * 1.5 + ny * 0.8) * dt;
                }
                if (pad.touch_active) {
                    if (prev_touch_active) {
                        const tdx: i32 = @as(i32, pad.touch_x) - @as(i32, prev_touch_x);
                        const tdy: i32 = @as(i32, pad.touch_y) - @as(i32, prev_touch_y);
                        if (@abs(tdx) < 220 and @abs(tdy) < 220) {
                            dyaw += @as(f32, @floatFromInt(tdx)) * 0.0038;
                            dpitch -= @as(f32, @floatFromInt(tdy)) * 0.0038;
                        }
                    }
                    prev_touch_x = pad.touch_x;
                    prev_touch_y = pad.touch_y;
                }
                prev_touch_active = pad.touch_active;
                if (pad.l2 > 40) {
                    dyaw -= @as(f32, @floatFromInt(pad.gyro_yaw)) * 0.000045;
                    dpitch += @as(f32, @floatFromInt(pad.gyro_pitch)) * 0.000040;
                }
                const r2_down = (pad.r2 > 55 or (pad.buttons & usb_eth.PadBtn.R2_DIG) != 0);
                if (r2_down) want_fire = 1;
                if (r2_down and !prev_r2_down) action_flags |= 8; // R2 rising = Menu Confirm!
                prev_r2_down = r2_down;
            }
        }

        // 1. Async Physical Core 1 <-> 12-QPU Double-Buffered Pipeline via Signed Service `doom3.rms`!
        var render_buf: u32 = 0;
        var render_tris: u32 = 0;
        var cpu_us: u32 = 0;
        var feedback_bits: u32 = 0;

        if (!use_c1_tl) {
            vtx_buf_idx ^= 1;
            feedback_bits = svc.step_and_snap(dt, step_mode_u_eff, move_f, move_s, dyaw, dpitch, want_fire, action_flags, weapon_req, vtx_buf_idx);
            const t0 = hw.nowUs();
            render_tris = svc.build_frame();
            hw.dsb();
            cpu_us = @truncate(hw.nowUs() -% t0);
            render_buf = vtx_buf_idx;
        } else {
            if (!c1_primed) {
                feedback_bits = svc.step_and_snap(dt, step_mode_u_eff, move_f, move_s, dyaw, dpitch, want_fire, action_flags, weapon_req, 0);
                // Reset bench clock AFTER initial on-demand level stream completes on frame 0!
                if (bench_mode or playbench_mode) {
                    bench_t0 = hw.nowUs();
                    prev_bench_frame_t0 = bench_t0;
                    hdmi_audio.resetAudioQuality();
                }
                const t0 = hw.nowUs();
                const c1_t = svc.build_frame();
                render_tris = if (use_c2_tl) blk: {
                    _ = svc.build_frame_c2();
                    break :blk svc.merge_c2(c1_t);
                } else c1_t;
                hw.dsb();
                cpu_us = @truncate(hw.nowUs() -% t0);
                render_buf = 0;
                c1_primed = true;
            } else {
                const target_seq = @atomicLoad(u32, &g_tl_req_seq, .acquire);
                const wait_t0 = hw.nowUs();
                while (@atomicLoad(u32, &g_tl_done_seq, .acquire) != target_seq or (use_c2_tl and @atomicLoad(u32, &g_tl2_done_seq, .acquire) != target_seq)) {
                    if ((hw.nowUs() -% wait_t0) > 150_000) {
                        log_mod.logFmt("[DOOM3] Core 1/2 T&L worker timeout (>150ms); exiting safely to Desktop!", .{});
                        return 0;
                    }
                    asm volatile ("nop");
                }
                render_buf = c1_in_flight_buf;
                const c1_t = @atomicLoad(u32, &g_tl_out_tris, .acquire);
                const c1_u = @atomicLoad(u32, &g_tl_out_us, .acquire);
                if (use_c2_tl) {
                    render_tris = svc.merge_c2(c1_t);
                    cpu_us = @max(c1_u, @atomicLoad(u32, &g_tl2_out_us, .acquire));
                } else {
                    render_tris = c1_t;
                    cpu_us = c1_u;
                }
            }
            const next_buf: u32 = render_buf ^ 1;
            c1_in_flight_buf = next_buf;
            feedback_bits = svc.step_and_snap(dt, step_mode_u_eff, move_f, move_s, dyaw, dpitch, want_fire, action_flags, weapon_req, next_buf);
            hw.dsb();
            @atomicStore(u32, &g_tl_req_seq, @atomicLoad(u32, &g_tl_req_seq, .acquire) +% 1, .release);
            if (hw.IS_ARMV7) asm volatile ("sev" ::: .{ .memory = true });
        }

        // Handle clean EXIT (bit 14) or REPLAY INTRO (bit 15) triggered from Doom 3 Main Menu!
        if ((feedback_bits & (1 << 14)) != 0) return 0;
        if ((feedback_bits & (1 << 15)) != 0) {
            playIntroCinematics(stats, net_stack, false);
            if (roq.loadToCache("usr/share/doom3-introloop.roq", ROQ_LOOP_ADDR, ROQ_LOOP_MAX, &roq_loop_len)) |loop_bytes| {
                menu_roq = roq.LoopStepper.init(loop_bytes, ROQ_WORK_ADDR);
            }
            if (!native_4k) _ = mailbox.setUhdPlaneScaled(uhd.base, w, h, w * 4);
            continue;
        }
        const in_menu_fb = (feedback_bits & (1 << 13)) != 0;

        if (!bench_mode and net_stack.eth.gamepad.present and (now -% last_fb_us) >= 45_000) {
            const hp_i = feedback_bits & 0xFF;
            const wep = (feedback_bits >> 8) & 3;
            const muzzle = !in_menu_fb and (feedback_bits & (1 << 10)) != 0;
            const dmg = !in_menu_fb and (feedback_bits & (1 << 11)) != 0;
            const boom = !in_menu_fb and (feedback_bits & (1 << 12)) != 0;
            const state_sig: u32 = (@as(u32, @intFromBool(in_menu_fb)) << 16) |
                (@as(u32, @intFromBool(hp_i < 35)) << 15) |
                (wep << 8) |
                (@as(u32, @intFromBool(muzzle)) << 2) |
                (@as(u32, @intFromBool(dmg)) << 1) |
                @as(u32, @intFromBool(boom));
            const S = struct {
                var prev_sig: u32 = 0xFFFF_FFFF;
            };
            // Only send DualSense USB OUT reports when feedback actually changes (never spam motors at 22 Hz!)
            if (state_sig != S.prev_sig or boom or muzzle or dmg) {
                S.prev_sig = state_sig;
                last_fb_us = now;
                net_stack.eth.setDualSenseFeedback(.{
                    .r = if (in_menu_fb) 220 else if (boom) 255 else if (dmg or hp_i < 35) 255 else if (wep == 0) 255 else if (wep == 1) 20 else 40,
                    .g = if (in_menu_fb) 45 else if (boom) 130 else if (dmg or hp_i < 35) 20 else if (wep == 0) 110 else if (wep == 1) 210 else 255,
                    .b = if (in_menu_fb) 15 else if (boom) 10 else if (dmg or hp_i < 35) 20 else if (wep == 0) 20 else if (wep == 1) 255 else 70,
                    .player_leds = 0x1B,
                    .rumble_right = if (boom) 240 else if (muzzle) 150 else 0,
                    .rumble_left = if (boom) 240 else if (dmg) 200 else if (muzzle and wep != 1) 120 else 0,
                    .r2_mode = if (in_menu_fb) 0x00 else 0x02,
                    .r2_p0 = if (in_menu_fb) 0 else 0x28,
                    .r2_p1 = if (in_menu_fb) 0 else 0x62,
                    .r2_p2 = if (in_menu_fb) 0 else 0xB0,
                    .l2_mode = 0x00,
                }, if (boom) 160 else if (muzzle or dmg) 75 else 0);
            }
        }

        // 2. Render frame: Real looping `introloop.RoQ` UAC holographic globe during Opening Briefing,
        //    or 12-QPU VideoCore IV 3D (Red Planet Mars on Main Menu / Photoreal D3M5 in-game)!
        const draw_second = if (bench_mode) uhd_second else !uhd_second;
        const page_arm: usize = if (draw_second) uhd.back else uhd.base;
        const page_bus: u32 = hw.toBusUncached(page_arm);
        var batch_cnt: u32 = 0;
        const in_briefing = (feedback_bits & (1 << 24)) != 0;
        const used_roq_bg = in_briefing and menu_roq.active and !native_4k and menu_roq.stepAndBlit(@ptrFromInt(page_arm), w, h);
        const ok = if (used_roq_bg or render_tris == 0)
            true
        else if (native_4k)
            v3d.renderDirectUhd4K(page_bus, render_buf, render_tris, true, mt_qpu, true)
        else blk: {
            const batch_ptr = svc.get_batches(&batch_cnt);
            if (batch_ptr != null and batch_cnt > 0)
                break :blk v3d.renderDirectTexturedBatched(page_bus, w, h, render_buf, batch_ptr.?[0..batch_cnt], mt_qpu)
            else
                break :blk v3d.renderDirectTextured(page_bus, w, h, render_buf, render_tris, mt_qpu);
        };
        if (!ok) {
            v3d_err_streak += 1;
            log_mod.logFmt("[DOOM3] V3D timeout/error #{d} ct0=0x{X} ct1=0x{X} off={d}/{d} bin={d}us pcs=0x{X} dbge=0x{X} err=0x{X} tris={d} batches={d}", .{
                v3d_err_streak, v3d.info.last_ct0cs, v3d.info.last_ct1cs, v3d.info.last_ct1_off, v3d.info.last_ct1_len, v3d.info.last_bin_us, v3d.info.last_pcs, v3d.info.last_dbge, v3d.info.last_errstat, render_tris, batch_cnt,
            });
            _ = v3d.hardReset();
            if (v3d_err_streak >= 2) return 0;
            _ = net_stack.poll(stats);
            continue;
        }
        v3d_err_streak = 0;

        // 3. Cache-coherent HUD + Flip Zero-Flicker 4K UHD Plane!
        if (!bench_mode) {
            fps_frames += 1;
            const f_elapsed = hw.nowUs() -% fps_t0;
            if (f_elapsed >= 500_000) {
                live_fps_x10 = @intCast((@as(u64, fps_frames) * 10_000_000) / @max(f_elapsed, 1));
                stats.fps_x10 = live_fps_x10;
                fps_frames = 0;
                fps_t0 = hw.nowUs();
            }
            const sc: u32 = if (w >= 3000) 4 else 2;
            const top_h: u32 = 13 * sc + 6;
            const bot_rows: u32 = 30 * sc;
            const row_bytes: usize = @as(usize, w) * 4;
            const cy = h >> 1;
            const in_menu = (feedback_bits & (1 << 13)) != 0;
            const hud_full_overlay = (feedback_bits & (1 << 25)) != 0;
            const hud_t0 = hw.nowUs();
            if (cam_mode and req_cam_nohud) {
                // Pixel-pure 3D render with zero HUD overlay for exact NVIDIA FLIP evaluation!
            } else if (in_menu or hud_full_overlay) {
                if (!used_roq_bg) invCacheRange(page_arm, @as(usize, h) * row_bytes);
                svc.draw_hud(@ptrFromInt(page_arm), w, h, live_fps_x10, cpu_us, v3d.info.last_bin_us + v3d.info.last_ren_us, render_tris);
                cleanCacheRange(page_arm, @as(usize, h) * row_bytes);
            } else {
                if (playbench_mode) invCacheRange(page_arm, @as(usize, top_h) * row_bytes);
                invCacheRange(page_arm + @as(usize, h - bot_rows) * row_bytes, @as(usize, bot_rows) * row_bytes);
                invCacheRange(page_arm + @as(usize, cy - 14) * row_bytes, 28 * row_bytes);
                svc.draw_hud(@ptrFromInt(page_arm), w, h, live_fps_x10, cpu_us, v3d.info.last_bin_us + v3d.info.last_ren_us, render_tris);
                if (playbench_mode) cleanCacheRange(page_arm, @as(usize, top_h) * row_bytes);
                cleanCacheRange(page_arm + @as(usize, h - bot_rows) * row_bytes, @as(usize, bot_rows) * row_bytes);
                cleanCacheRange(page_arm + @as(usize, cy - 14) * row_bytes, 28 * row_bytes);
            }
            const hud_us: u32 = @truncate(hw.nowUs() -% hud_t0);

            svc.pump_audio();
            uhd_second = draw_second;
            if (native_4k) {
                _ = mailbox.flipUhd(uhd_second);
            } else {
                _ = mailbox.setUhdPlaneScaled(page_arm, w, h, w * 4);
            }
            // Hardware HVS raster-beam VSync lock on interactive play + vsync playbench (uncapped playbench skips waitVSync!)
            if (!playbench_mode or playbench_vsync) {
                _ = mailbox.waitVSync();
            }
            stats.fb_arm_addr = page_arm;
            stats.fb_width = w;
            stats.fb_height = h;
            stats.fb_pitch = w * 4;
            multikernel.publishFb(page_arm, w, h, w * 4);
            stats.page_flips +%= 1;
            svc.pump_audio();

            if (playbench_mode) {
                // Measure COMPLETE wall-clock frame interval (including net_stack.poll, step_and_snap,
                // Core 1/2 T&L sync, merge_c2, V3D 12-QPU, HUD, and HVS VSync!) for honest 1%-low FPS!
                const now_done = hw.nowUs();
                const f_us: u32 = @truncate(now_done -% prev_bench_frame_t0);
                prev_bench_frame_t0 = now_done;
                // Ignore frame 0 (level stream startup spike already excluded from bench_t0!)
                if (frame_idx > 0) {
                    const hi = @min(frame_idx - 1, g_frame_us_hist.len - 1);
                    g_frame_us_hist[hi] = f_us;
                    if (f_us > max_frame_us) max_frame_us = f_us;
                    if (f_us > drop_thresh_us) dropped_30hz += 1;
                }
                sum_cpu_us += cpu_us;
                sum_bin_us += v3d.info.last_bin_us;
                sum_ren_us += v3d.info.last_ren_us;
                sum_hud_us += hud_us;
                sum_tris += render_tris;
                frame_idx += 1;
                if (frame_idx >= bench_frames) {
                    const total_us = @max(hw.nowUs() -% bench_t0, 1);
                    const fps_x10: u32 = @intCast((@as(u64, bench_frames) * 10_000_000) / total_us);
                    // Compute 99th-percentile frame time (1%-Low FPS) via partial selection on g_frame_us_hist!
                    const n_hist: usize = @min(bench_frames - 1, g_frame_us_hist.len);
                    const k_top: usize = @max(1, n_hist / 100);
                    for (0..k_top) |ki| {
                        var best_j = ki;
                        for (ki + 1..n_hist) |ji| {
                            if (g_frame_us_hist[ji] > g_frame_us_hist[best_j]) best_j = ji;
                        }
                        const tmp = g_frame_us_hist[ki];
                        g_frame_us_hist[ki] = g_frame_us_hist[best_j];
                        g_frame_us_hist[best_j] = tmp;
                    }
                    const p99_us: u32 = @max(g_frame_us_hist[k_top - 1], 1);
                    const low1_x10: u32 = @intCast(10_000_000 / @as(u64, p99_us));
                    const kills: u32 = (feedback_bits >> 16) & 0xFF;
                    var abuf: [128]u8 = undefined;
                    const aq = hdmi_audio.formatQuality(&abuf);
                    log_mod.logFmt("[DOOM3-PLAYBENCH] res={d}x{d}->{s} lvl={d} vsync={d} frames={d} | AVG={d}.{d} FPS | 1%-LOW={d}.{d} FPS (p99={d}us max={d}us drops={d}) | CPU_TL={d}us V3D_BIN={d}us V3D_12QPU={d}us HUD={d}us | avg_tris={d} kills={d} | {s}", .{
                        w,
                        h,
                        if (is_hd60) "1080p60" else "4K30",
                        req_level,
                        @intFromBool(playbench_vsync),
                        bench_frames,
                        fps_x10 / 10,
                        fps_x10 % 10,
                        low1_x10 / 10,
                        low1_x10 % 10,
                        p99_us,
                        max_frame_us,
                        dropped_30hz,
                        sum_cpu_us / bench_frames,
                        sum_bin_us / bench_frames,
                        sum_ren_us / bench_frames,
                        sum_hud_us / bench_frames,
                        sum_tris / bench_frames,
                        kills,
                        aq,
                    });
                    return 0;
                }
            }
        } else {
            sum_cpu_us += cpu_us;
            sum_bin_us += v3d.info.last_bin_us;
            sum_ren_us += v3d.info.last_ren_us;
            sum_tris += render_tris;
            frame_idx += 1;
            if (frame_idx >= bench_frames) {
                const total_us = @max(hw.nowUs() -% bench_t0, 1);
                const fps_x10: u32 = @intCast((@as(u64, bench_frames) * 10_000_000) / total_us);
                log_mod.logFmt("[DOOM3-BENCH] RESULT res={d}x{d}->4K-HVS mt_qpu={d} frames={d} | {d}.{d} FPS | CPU_TL={d}us V3D_BIN={d}us V3D_12QPU={d}us | avg_tris={d}", .{
                    w, h, @intFromBool(mt_qpu), bench_frames, fps_x10 / 10, fps_x10 % 10, sum_cpu_us / bench_frames, sum_bin_us / bench_frames, sum_ren_us / bench_frames, sum_tris / bench_frames,
                });
                return 0;
            }
        }

        stats.ren_us = @max(cpu_us, v3d.info.last_bin_us + v3d.info.last_ren_us);
        if (!bench_mode or (now -% last_net_us) >= 25_000) {
            last_net_us = now;
            const max_polls: usize = if (bench_mode) 4 else 48;
            for (0..max_polls) |pi| {
                if (!bench_mode and (pi & 7) == 7) svc.pump_audio();
                switch (net_stack.poll(stats)) {
                    .none => break,
                    .set_app => |m| return m,
                    .reboot => return 254,
                    .exec_hotload => |sz| {
                        pending_hotload_sz = sz;
                        return 255;
                    },
                    else => {},
                }
            }
        }
    }
}
