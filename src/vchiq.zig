//! REMOX Clean-Room Bare-Metal Broadcom VCHIQ + MMAL RPC Driver!
//! Zero Linux, zero userland, zero libc — talks straight to VideoCore IV VPU firmware over:
//!   - Shared 65-slot (260 KB) coherent DMA ring (`VchiqSlotZero` + master/slave states)
//!   - Mailbox Property Tag `0x0004_8010` (`RPI_FIRMWARE_VCHIQ_INIT`)
//!   - BCM283x Hardware Doorbell MMIO (`0x3F00_B840` BELL0 / `0x3F00_B848` BELL2)
//!   - VCHIQ `CONNECT` -> `OPEN("mmal")` -> `MMAL_MSG_TYPE_GET_VERSION` -> `vc.ril.video_encode` (Hardware H.264!)

const std = @import("std");
const hw = @import("hw.zig");
const mailbox = @import("mailbox.zig");
const log_mod = @import("log.zig");

// BCM283x VCHIQ Hardware Doorbell MMIO (0x7E00_B840 -> PERIPH_BASE + 0xB840)
const VCHIQ_REGS_BASE: u32 = hw.PERIPH_BASE + 0x0000_B840;
const BELL0: u32 = VCHIQ_REGS_BASE + 0x00; // Read to clear incoming VC -> ARM doorbell
const BELL2: u32 = VCHIQ_REGS_BASE + 0x08; // Write 0 to ring ARM -> VC doorbell!

const SLOT_SIZE: u32 = 4096;
const SLOT_MASK: u32 = SLOT_SIZE - 1;
const MAX_SLOTS: usize = 128;
const MAX_SLOTS_PER_SIDE: usize = 64;
const SLOT_QUEUE_MASK: usize = MAX_SLOTS_PER_SIDE - 1;
const DEBUG_MAX: usize = 11;
const TOTAL_SLOTS: u32 = 1 + 2 * 32; // Slot 0 + 32 master + 32 slave = 65 slots (266,240 bytes)
const MAX_FRAGMENTS: u32 = 64;
const FRAG_SIZE: u32 = 128; // 2 * 64-byte Cortex-A7 cache line

fn vchiqFourcc(a: u8, b: u8, c: u8, d: u8) i32 {
    const v: u32 = (@as(u32, a) << 24) | (@as(u32, b) << 16) | (@as(u32, c) << 8) | @as(u32, d);
    return @bitCast(v);
}

fn mmalFourcc(a: u8, b: u8, c: u8, d: u8) u32 {
    return @as(u32, a) | (@as(u32, b) << 8) | (@as(u32, c) << 16) | (@as(u32, d) << 24);
}

const VCHIQ_MAGIC: i32 = vchiqFourcc('V', 'C', 'H', 'I');
const FOURCC_MMAL: i32 = vchiqFourcc('m', 'm', 'a', 'l');
const FOURCC_SMEM: i32 = vchiqFourcc('S', 'M', 'E', 'M');
const MMAL_MAGIC: u32 = mmalFourcc('m', 'm', 'a', 'l');

// VideoCore Shared Memory (vc-sm-cma "SMEM") RPC structures (exact vc_sm_defs.h ABI!)
const VC_SM_MSG_TYPE_ALLOC: u32 = 0;
const VC_SM_MSG_TYPE_IMPORT: u32 = 8;
const VC_SM_ALLOC_NON_CACHED: u32 = 1;

const VcSmImportReq = extern struct {
    mtype: u32,
    trans_id: u32,
    alloc_type: u32,
    addr: u32,
    size: u32,
    kernel_id: u32,
    allocator: u32,
    name: [32]u8,
};

const VcSmImportRes = extern struct {
    trans_id: u32,
    res_handle: u32,
};

// VCHIQ Message Types (bits [31:24])
const MSG_PADDING: u32 = 0;
const MSG_CONNECT: u32 = 1;
const MSG_OPEN: u32 = 2;
const MSG_OPENACK: u32 = 3;
const MSG_CLOSE: u32 = 4;
const MSG_DATA: u32 = 5;

inline fn makeMsg(mtype: u32, src_port: u16, dst_port: u16) i32 {
    const v: u32 = (mtype << 24) | (@as(u32, src_port & 0xFFF) << 12) | @as(u32, dst_port & 0xFFF);
    return @bitCast(v);
}

inline fn msgType(msgid: i32) u32 {
    return @as(u32, @bitCast(msgid)) >> 24;
}

inline fn msgSrcPort(msgid: i32) u16 {
    return @truncate((@as(u32, @bitCast(msgid)) >> 12) & 0xFFF);
}

inline fn msgDstPort(msgid: i32) u16 {
    return @truncate(@as(u32, @bitCast(msgid)) & 0xFFF);
}

// Exact binary ABI structures matching Linux drivers/staging/vc04_services/interface/vchiq_arm/vchiq_core.h!
const RemoteEvent = extern struct {
    armed: i32,
    fired: i32,
    unused: u32,
};

const VchiqSlotInfo = extern struct {
    use_count: i16,
    release_count: i16,
};

const VchiqSharedState = extern struct {
    initialised: i32,
    slot_first: i32,
    slot_last: i32,
    slot_sync: i32,
    trigger: RemoteEvent,
    tx_pos: i32,
    recycle: RemoteEvent,
    slot_queue_recycle: i32,
    sync_trigger: RemoteEvent,
    sync_release: RemoteEvent,
    slot_queue: [MAX_SLOTS_PER_SIDE]i32,
    debug: [DEBUG_MAX]i32,
};

const VchiqSlotZero = extern struct {
    magic: i32,
    version: i16,
    version_min: i16,
    slot_zero_size: i32,
    slot_size: i32,
    max_slots: i32,
    max_slots_per_side: i32,
    platform_data: [2]i32,
    master: VchiqSharedState,
    slave: VchiqSharedState,
    slots: [MAX_SLOTS]VchiqSlotInfo,
};

const VchiqHeader = extern struct {
    msgid: i32,
    size: u32,
};

const VchiqOpenPayload = extern struct {
    fourcc: i32,
    client_id: i32,
    version: i16,
    version_min: i16,
};

// MMAL Binary RPC Structures (exact match to Linux mmal-msg.h / mmal-msg-port.h / mmal-msg-format.h)
const MMAL_MSG_TYPE_GET_VERSION: u32 = 3;
const MMAL_MSG_TYPE_COMPONENT_CREATE: u32 = 4;
const MMAL_MSG_TYPE_COMPONENT_DESTROY: u32 = 5;
const MMAL_MSG_TYPE_COMPONENT_ENABLE: u32 = 6;
const MMAL_MSG_TYPE_COMPONENT_DISABLE: u32 = 7;
const MMAL_MSG_TYPE_PORT_INFO_GET: u32 = 8;
const MMAL_MSG_TYPE_PORT_INFO_SET: u32 = 9;
const MMAL_MSG_TYPE_PORT_ACTION: u32 = 10;
const MMAL_MSG_TYPE_BUFFER_FROM_HOST: u32 = 11;
const MMAL_MSG_TYPE_BUFFER_TO_HOST: u32 = 12;
const MMAL_MSG_TYPE_PORT_PARAMETER_SET: u32 = 14;
const MMAL_MSG_TYPE_EVENT_TO_HOST: u32 = 16;

const MMAL_PORT_TYPE_INPUT: u32 = 2;
const MMAL_PORT_TYPE_OUTPUT: u32 = 3;
const MMAL_PORT_ACTION_ENABLE: u32 = 1;
const MMAL_PORT_ACTION_DISABLE: u32 = 2;
const MMAL_PORT_ACTION_FLUSH: u32 = 3;

const MMAL_ES_TYPE_VIDEO: u32 = 3;
const MMAL_FORMAT_EXTRADATA_MAX_SIZE: usize = 128;
const MMAL_TIME_UNKNOWN: i64 = @bitCast(@as(u64, 0x8000_0000_0000_0000));

const MMAL_PARAM_ZERO_COPY: u32 = 0x0000_0004;
const MMAL_PARAM_JPEG_Q_FACTOR: u32 = 0x0001_0019;
const MMAL_PARAM_INTRAPERIOD: u32 = 0x0002_0003;
const MMAL_PARAM_VIDEO_REQUEST_I_FRAME: u32 = 0x0002_000B;
const MMAL_PARAM_VIDEO_BIT_RATE: u32 = 0x0002_000E;
const MMAL_PARAM_H264_LOW_LATENCY: u32 = 0x0002_001D;
const MMAL_PARAM_INLINE_HEADER: u32 = 0x0002_002A;

pub const ENC_H264: u32 = mmalFourcc('H', '2', '6', '4');
pub const ENC_JPEG: u32 = mmalFourcc('J', 'P', 'E', 'G');
pub const ENC_MJPEG: u32 = mmalFourcc('M', 'J', 'P', 'G');
pub const ENC_BGRA: u32 = mmalFourcc('B', 'G', 'R', 'A');
pub const ENC_RGBA: u32 = mmalFourcc('R', 'G', 'B', 'A');
pub const ENC_I420: u32 = mmalFourcc('I', '4', '2', '0');

pub const BUF_FLAG_EOS: u32 = 1 << 0;
pub const BUF_FLAG_FRAME_START: u32 = 1 << 1;
pub const BUF_FLAG_FRAME_END: u32 = 1 << 2;
pub const BUF_FLAG_KEYFRAME: u32 = 1 << 3;
pub const BUF_FLAG_CONFIG: u32 = 1 << 5;

const MmalMsgHeader = extern struct {
    magic: u32,
    mtype: u32,
    control_service: u32,
    context: u32,
    status: u32,
    padding: u32,
};

const MmalMsgVersion = extern struct {
    h: MmalMsgHeader,
    flags: u32,
    major: u32,
    minor: u32,
    minimum: u32,
};

const MmalMsgComponentCreate = extern struct {
    h: MmalMsgHeader,
    client_component: u32,
    name: [128]u8,
    pid: u32,
};

const MmalMsgComponentCreateReply = extern struct {
    h: MmalMsgHeader,
    status: u32,
    component_handle: u32,
    input_num: u32,
    output_num: u32,
    clock_num: u32,
};

const MmalMsgComponentHandle = extern struct {
    h: MmalMsgHeader,
    component_handle: u32,
};

const MmalMsgStatusReply = extern struct {
    h: MmalMsgHeader,
    status: u32,
};

const MmalPort = extern struct {
    priv: u32,
    name: u32,
    ptype: u32,
    index: u16,
    index_all: u16,
    is_enabled: u32,
    format: u32,
    buffer_num_min: u32,
    buffer_size_min: u32,
    buffer_alignment_min: u32,
    buffer_num_recommended: u32,
    buffer_size_recommended: u32,
    buffer_num: u32,
    buffer_size: u32,
    component: u32,
    userdata: u32,
    capabilities: u32,
};

const MmalEsFormat = extern struct {
    es_type: u32,
    encoding: u32,
    encoding_variant: u32,
    es_ptr: u32,
    bitrate: u32,
    flags: u32,
    extradata_size: u32,
    extradata_ptr: u32,
};

const MmalVideoFormat = extern struct {
    width: u32,
    height: u32,
    crop_x: i32,
    crop_y: i32,
    crop_w: i32,
    crop_h: i32,
    fps_num: i32,
    fps_den: i32,
    par_num: i32,
    par_den: i32,
    color_space: u32,
};

const MmalMsgPortInfoGet = extern struct {
    h: MmalMsgHeader,
    component_handle: u32,
    port_type: u32,
    index: u32,
};

const MmalMsgPortInfoGetReply = extern struct {
    h: MmalMsgHeader,
    status: u32,
    component_handle: u32,
    port_type: u32,
    port_index: u32,
    found: i32,
    port_handle: u32,
    port: MmalPort,
    format: MmalEsFormat,
    es: MmalVideoFormat,
    extradata: [MMAL_FORMAT_EXTRADATA_MAX_SIZE]u8,
};

const MmalMsgPortInfoSet = extern struct {
    h: MmalMsgHeader,
    component_handle: u32,
    port_type: u32,
    port_index: u32,
    port: MmalPort,
    format: MmalEsFormat,
    es: MmalVideoFormat,
    extradata: [MMAL_FORMAT_EXTRADATA_MAX_SIZE]u8,
};

const MmalMsgPortActionPort = extern struct {
    h: MmalMsgHeader,
    component_handle: u32,
    port_handle: u32,
    action: u32,
    port: MmalPort,
};

const MmalMsgPortParamSetU32 = extern struct {
    h: MmalMsgHeader,
    component_handle: u32,
    port_handle: u32,
    id: u32,
    size: u32,
    value: u32,
};

const MmalDriverBuffer = extern struct {
    magic: u32,
    component_handle: u32,
    port_handle: u32,
    client_context: u32,
};

const MmalBufferHeader = extern struct {
    next: u32,
    priv: u32,
    cmd: u32,
    data: u32,
    alloc_size: u32,
    length: u32,
    offset: u32,
    flags: u32,
    pts: i64,
    dts: i64,
    btype: u32,
    user_data: u32,
};

const MmalBufferTypeSpecific = extern struct {
    planes: u32,
    offset: [4]u32,
    pitch: [4]u32,
    flags: u32,
};

const MmalMsgBufferFromHost = extern struct {
    h: MmalMsgHeader,
    drvbuf: MmalDriverBuffer,
    drvbuf_ref: MmalDriverBuffer,
    buffer_header: MmalBufferHeader,
    type_specific: MmalBufferTypeSpecific,
    is_zero_copy: i32,
    has_reference: i32,
    payload_in_message: u32,
    short_data: [128]u8,
};

comptime {
    if (@sizeOf(VchiqHeader) != 8) @compileError("VchiqHeader must be 8 bytes");
    if (@sizeOf(VchiqOpenPayload) != 12) @compileError("VchiqOpenPayload must be 12 bytes");
    if (@sizeOf(VchiqSharedState) != 372) @compileError("VchiqSharedState ABI mismatch");
    if (@sizeOf(VchiqSlotZero) != 1288) @compileError("VchiqSlotZero ABI mismatch");
    if (@sizeOf(MmalMsgHeader) != 24) @compileError("MmalMsgHeader must be 24 bytes");
    if (@sizeOf(MmalPort) != 64) @compileError("MmalPort must be 64 bytes");
    if (@sizeOf(MmalEsFormat) != 32) @compileError("MmalEsFormat must be 32 bytes");
    if (@sizeOf(MmalVideoFormat) != 44) @compileError("MmalVideoFormat must be 44 bytes");
    if (@sizeOf(MmalMsgPortInfoGetReply) != 316) @compileError("MmalMsgPortInfoGetReply must be 316 bytes");
    if (@sizeOf(MmalMsgPortInfoSet) != 304) @compileError("MmalMsgPortInfoSet must be 304 bytes");
    if (@sizeOf(MmalBufferHeader) != 56) @compileError("MmalBufferHeader must be 56 bytes");
    if (@offsetOf(MmalMsgBufferFromHost, "is_zero_copy") != 152) @compileError("is_zero_copy offset mismatch");
    if (@offsetOf(MmalMsgBufferFromHost, "short_data") != 164) @compileError("short_data offset mismatch");
    if (@sizeOf(MmalMsgBufferFromHost) != 296) @compileError("MmalMsgBufferFromHost must be 296 bytes (8B aligned)");
}

pub const VchiqInfo = struct {
    inited: bool = false,
    connected: bool = false,
    mmal_open: bool = false,
    arena_handle: u32 = 0,
    arena_bus: u32 = 0,
    arena_arm: usize = 0,
    mbox_ret: u32 = 0xFFFF_FFFF,
    master_inited: i32 = 0,
    local_tx_pos: i32 = 0,
    rx_pos: i32 = 0,
    mmal_local_port: u16 = 1,
    mmal_remote_port: u16 = 0,
    mmal_peer_ver: i16 = 0,
    smem_open: bool = false,
    smem_local_port: u16 = 2,
    smem_remote_port: u16 = 0,
    mmal_major: u32 = 0,
    mmal_minor: u32 = 0,
    mmal_min: u32 = 0,
    h264_status: u32 = 0xFFFF_FFFF,
    h264_handle: u32 = 0,
    h264_inputs: u32 = 0,
    h264_outputs: u32 = 0,
    h264_clocks: u32 = 0,
    jpeg_status: u32 = 0xFFFF_FFFF,
    jpeg_handle: u32 = 0,
    jpeg_inputs: u32 = 0,
    jpeg_outputs: u32 = 0,
    rx_msgs: u32 = 0,
    last_rx_msgid: u32 = 0,
    last_err: []const u8 = "not started",
};

pub var info: VchiqInfo = .{};

fn slotZero() *volatile VchiqSlotZero {
    return @ptrFromInt(info.arena_arm);
}

fn slotPtr(slot_idx: i32) [*]volatile u8 {
    return @ptrFromInt(info.arena_arm + @as(usize, @intCast(slot_idx)) * SLOT_SIZE);
}

fn signalRemoteEvent(ev: *volatile RemoteEvent) void {
    hw.dsb();
    ev.fired = 1;
    hw.dsb();
    if (ev.armed != 0) {
        hw.write32(BELL2, 0);
        hw.dsb();
    }
}

fn ringDoorbellAlways(ev: *volatile RemoteEvent) void {
    hw.dsb();
    ev.fired = 1;
    hw.dsb();
    hw.write32(BELL2, 0);
    hw.dsb();
}

/// Queue one VCHIQ message into our `slave` ring and notify VideoCore IV via BELL2!
fn sendMsg(msgid: i32, payload: []const u8) bool {
    const sz = slotZero();
    const local = &sz.slave;
    const remote = &sz.master;

    const space: i32 = @intCast((8 + payload.len + 7) & ~@as(usize, 7));
    var tx_pos = info.local_tx_pos;
    const slot_space: i32 = @as(i32, SLOT_SIZE) - (tx_pos & @as(i32, SLOT_MASK));

    if (space > slot_space) {
        // Emit padding message to finish current slot and advance to next slot
        const cur_q = (@as(usize, @intCast(tx_pos)) / SLOT_SIZE) & SLOT_QUEUE_MASK;
        const cur_slot = local.slot_queue[cur_q];
        const pad_hdr: *volatile VchiqHeader = @ptrCast(@alignCast(slotPtr(cur_slot) + @as(usize, @intCast(tx_pos & @as(i32, SLOT_MASK)))));
        pad_hdr.msgid = makeMsg(MSG_PADDING, 0, 0);
        pad_hdr.size = @intCast(slot_space - 8);
        tx_pos += slot_space;
    }

    const q_idx = (@as(usize, @intCast(tx_pos)) / SLOT_SIZE) & SLOT_QUEUE_MASK;
    const slot_idx = local.slot_queue[q_idx];
    const off: usize = @intCast(tx_pos & @as(i32, SLOT_MASK));
    const dst = slotPtr(slot_idx) + off;
    const hdr: *volatile VchiqHeader = @ptrCast(@alignCast(dst));

    if (payload.len > 0) {
        for (payload, 0..) |b, i| dst[8 + i] = b;
    }
    hw.dsb();
    hdr.size = @intCast(payload.len);
    hdr.msgid = msgid;
    hw.dsb();

    info.local_tx_pos = tx_pos + space;
    local.tx_pos = info.local_tx_pos;
    hw.dsb();
    saveHandoff();
    ringDoorbellAlways(&remote.trigger);
    return true;
}

const RxMsg = struct {
    msgid: i32,
    size: usize,
    data: [512]u8,
};

/// Poll VideoCore IV's `master` slot ring for the next non-padding message (with timeout in ms).
fn recvMsg(timeout_ms: u32) ?RxMsg {
    const sz = slotZero();
    const remote = &sz.master;
    const local = &sz.slave;
    const t0 = hw.nowUs();
    const limit_us: u64 = @as(u64, timeout_ms) * 1000;

    while ((hw.nowUs() -% t0) < limit_us) {
        // Clear incoming VC->ARM doorbell if set
        _ = hw.read32(BELL0);
        local.trigger.fired = 0;
        local.trigger.armed = 1;
        hw.dsb();

        const rtx = remote.tx_pos;
        if (info.rx_pos < rtx) {
            const q_idx = (@as(usize, @intCast(info.rx_pos)) / SLOT_SIZE) & SLOT_QUEUE_MASK;
            const slot_idx = remote.slot_queue[q_idx];
            const off: usize = @intCast(info.rx_pos & @as(i32, SLOT_MASK));
            const src = slotPtr(slot_idx) + off;
            const hdr: *const volatile VchiqHeader = @ptrCast(@alignCast(src));
            const mid = hdr.msgid;
            const msz: usize = hdr.size;
            const step: i32 = @intCast((8 + msz + 7) & ~@as(usize, 7));

            var out: RxMsg = .{ .msgid = mid, .size = @min(msz, 512), .data = @splat(0) };
            for (0..out.size) |i| out.data[i] = src[8 + i];

            info.rx_pos += step;
            saveHandoff();
            // Recycle completed master slot back to VideoCore IV when we cross a 4 KB boundary
            if ((info.rx_pos & @as(i32, SLOT_MASK)) == 0) {
                const rec_q = @as(usize, @intCast(remote.slot_queue_recycle)) & SLOT_QUEUE_MASK;
                remote.slot_queue[rec_q] = slot_idx;
                hw.dsb();
                remote.slot_queue_recycle += 1;
                signalRemoteEvent(&remote.recycle);
            }

            if (msgType(mid) == MSG_PADDING) continue;
            info.rx_msgs +%= 1;
            info.last_rx_msgid = @bitCast(mid);
            return out;
        }
        hw.delayUs(10);
    }
    return null;
}

// Persistent hot-reload handoff block in untouched high RAM (0x07F0_0000, above staging & sandboxes, below vc_mem!)
// Allows hot-reloaded kernels to seamlessly re-attach to VideoCore IV's already-initialized VCHIQ slot ring!
const VCHIQ_HANDOFF_ADDR: usize = 0x07F0_0000;
const VCHIQ_HANDOFF_MAGIC: u32 = 0x5643_4833; // "VCH3" (adds last_isp_comp_handle!)
const VchiqHandoff = extern struct {
    magic: u32,
    arena_handle: u32,
    arena_bus: u32,
    local_tx_pos: i32,
    rx_pos: i32,
    connected: u32,
    mmal_open: u32,
    mmal_local_port: u16,
    mmal_remote_port: u16,
    mmal_peer_ver: i16,
    smem_open: u16,
    smem_local_port: u16,
    smem_remote_port: u16,
    last_comp_handle: u32,
    last_isp_comp_handle: u32,
};

var prev_comp_to_destroy: u32 = 0;
var prev_isp_to_destroy: u32 = 0;

pub const IspState = struct {
    ready: bool = false,
    comp: u32 = 0,
    in_port: u32 = 0,
    out_port: u32 = 0,
    in_mem_handle: u32 = 0,
    in_w: u32 = 0,
    in_h: u32 = 0,
    out_w: u32 = 0,
    out_h: u32 = 0,
    in_size: u32 = 0,
    out_size: u32 = 0,
    last_us: u32 = 0,
    stage: []const u8 = "uninit",
};
pub var isp: IspState = .{};

fn saveHandoff() void {
    if (!hw.IS_ARMV7 or !info.inited) return;
    const h: *volatile VchiqHandoff = @ptrFromInt(VCHIQ_HANDOFF_ADDR);
    h.arena_handle = info.arena_handle;
    h.arena_bus = info.arena_bus;
    h.local_tx_pos = info.local_tx_pos;
    h.rx_pos = info.rx_pos;
    h.connected = if (info.connected) 1 else 0;
    h.mmal_open = if (info.mmal_open) 1 else 0;
    h.mmal_local_port = info.mmal_local_port;
    h.mmal_remote_port = info.mmal_remote_port;
    h.mmal_peer_ver = info.mmal_peer_ver;
    h.smem_open = if (info.smem_open) 1 else 0;
    h.smem_local_port = info.smem_local_port;
    h.smem_remote_port = info.smem_remote_port;
    h.last_comp_handle = hw_enc.comp;
    h.last_isp_comp_handle = isp.comp;
    hw.dsb();
    h.magic = VCHIQ_HANDOFF_MAGIC;
    hw.dsb();
}

fn tryRestoreHandoff() bool {
    if (!hw.IS_ARMV7) return false;
    const h: *const volatile VchiqHandoff = @ptrFromInt(VCHIQ_HANDOFF_ADDR);
    if ((h.magic != VCHIQ_HANDOFF_MAGIC and h.magic != 0x5643_4832 and h.magic != 0x5643_4831) or h.arena_bus == 0) return false;
    const arm_addr = hw.busToArm(h.arena_bus);
    const sz: *const volatile VchiqSlotZero = @ptrFromInt(arm_addr);
    if (sz.magic != VCHIQ_MAGIC or sz.master.initialised == 0) return false;

    info.inited = true;
    info.mbox_ret = 0;
    info.master_inited = sz.master.initialised;
    info.arena_handle = h.arena_handle;
    info.arena_bus = h.arena_bus;
    info.arena_arm = arm_addr;
    info.local_tx_pos = h.local_tx_pos;
    info.rx_pos = h.rx_pos;
    info.connected = (h.connected != 0);
    info.mmal_open = (h.mmal_open != 0);
    info.mmal_local_port = h.mmal_local_port;
    info.mmal_remote_port = h.mmal_remote_port;
    info.mmal_peer_ver = h.mmal_peer_ver;
    if (h.magic == VCHIQ_HANDOFF_MAGIC or h.magic == 0x5643_4832) {
        info.smem_open = (h.smem_open != 0);
        info.smem_local_port = if (h.smem_local_port != 0) h.smem_local_port else 2;
        info.smem_remote_port = h.smem_remote_port;
        prev_comp_to_destroy = h.last_comp_handle;
    }
    if (h.magic == VCHIQ_HANDOFF_MAGIC) {
        prev_isp_to_destroy = h.last_isp_comp_handle;
    }
    log_mod.logFmt("VCHIQ    : Re-attached live VCHIQ+MMAL across hot-reload! bus=0x{X:0>8} tx={d} rx={d} old_comp=0x{X} old_isp=0x{X}", .{
        info.arena_bus, info.local_tx_pos, info.rx_pos, prev_comp_to_destroy, prev_isp_to_destroy,
    });
    return true;
}

/// Full Bare-Metal Bringup: VCHIQ Slot Init -> Mailbox 0x48010 -> CONNECT -> OPEN("mmal") -> GET_VERSION -> ril.video_encode!
pub fn probeAndOpenMmal() bool {
    if (!hw.IS_ARMV7) {
        info.last_err = "requires Pi 2/3 ARMv7";
        return false;
    }

    if (!info.inited) {
        _ = tryRestoreHandoff();
    }

    if (!info.inited) {
        const slot_mem_size: u32 = TOTAL_SLOTS * SLOT_SIZE; // 266,240 bytes
        const frag_mem_size: u32 = ((MAX_FRAGMENTS * FRAG_SIZE) + 4095) & ~@as(u32, 4095); // 8,192 bytes
        const total_size: u32 = slot_mem_size + frag_mem_size; // 274,432 bytes

        const handle = mailbox.allocGpuMem(total_size, 4096, 0x0C); // MEM_FLAG_DIRECT | MEM_FLAG_COHERENT
        if (handle == 0) {
            info.last_err = "allocGpuMem failed";
            return false;
        }
        const bus = mailbox.lockGpuMem(handle);
        if (bus == 0) {
            info.last_err = "lockGpuMem failed";
            return false;
        }
        info.arena_handle = handle;
        info.arena_bus = bus;
        info.arena_arm = hw.busToArm(bus);

        // Zero entire 268 KB arena
        const zptr: [*]volatile u32 = @ptrFromInt(info.arena_arm);
        for (0..(total_size / 4)) |zi| zptr[zi] = 0;
        hw.dsb();

        // Populate VchiqSlotZero (exact Linux vchiq_init_slots + vchiq_init_state ABI!)
        const sz = slotZero();
        sz.magic = VCHIQ_MAGIC;
        sz.version = 8;
        sz.version_min = 3;
        sz.slot_zero_size = @sizeOf(VchiqSlotZero);
        sz.slot_size = SLOT_SIZE;
        sz.max_slots = MAX_SLOTS;
        sz.max_slots_per_side = MAX_SLOTS_PER_SIDE;
        sz.platform_data[0] = @bitCast(bus + slot_mem_size);
        sz.platform_data[1] = MAX_FRAGMENTS;

        // 64 data slots split 32/32 between master (VC4) and slave (ARM)
        sz.master.slot_sync = 1;
        sz.master.slot_first = 2;
        sz.master.slot_last = 32;
        sz.slave.slot_sync = 33;
        sz.slave.slot_first = 34;
        sz.slave.slot_last = 64;

        // Populate slave's free slot queue (31 slots: 34..64)
        var qi: usize = 0;
        var s: i32 = sz.slave.slot_first;
        while (s <= sz.slave.slot_last) : ({
            s += 1;
            qi += 1;
        }) {
            sz.slave.slot_queue[qi] = s;
        }
        sz.slave.slot_queue_recycle = @intCast(qi);
        sz.slave.tx_pos = 0;
        sz.slave.sync_release.fired = 1;
        sz.slave.debug[0] = DEBUG_MAX;

        // Mark slave sync slot empty (PADDING)
        const sync_hdr: *volatile VchiqHeader = @ptrCast(@alignCast(slotPtr(sz.slave.slot_sync)));
        sync_hdr.msgid = makeMsg(MSG_PADDING, 0, 0);
        sync_hdr.size = 0;

        hw.dsb();
        sz.slave.initialised = 1;
        hw.dsb();

        // Register slot_zero bus address with VideoCore IV firmware via Mailbox Tag 0x0004_8010!
        info.mbox_ret = mailbox.initVchiq(bus);
        if (info.mbox_ret != 0) {
            info.last_err = "RPI_FIRMWARE_VCHIQ_INIT rejected";
            return false;
        }

        // Wait up to 250ms for VideoCore IV to set master.initialised = 1
        const tw = hw.nowUs();
        while (sz.master.initialised == 0 and (hw.nowUs() -% tw) < 250_000) {
            hw.delayUs(100);
        }
        info.master_inited = sz.master.initialised;
        if (info.master_inited == 0) {
            info.last_err = "VideoCore master.initialised timeout";
            return false;
        }
        info.inited = true;
        log_mod.logFmt("VCHIQ    : Mailbox 0x48010 ACCEPTED! bus=0x{X:0>8} master.init={d}", .{ bus, info.master_inited });
    }

    // 2. Send VCHIQ_MSG_CONNECT & await VideoCore's CONNECT reply!
    if (!info.connected) {
        _ = sendMsg(makeMsg(MSG_CONNECT, 0, 0), &.{});
        var tries: u32 = 0;
        while (tries < 8) : (tries += 1) {
            const msg = recvMsg(300) orelse break;
            if (msgType(msg.msgid) == MSG_CONNECT) {
                info.connected = true;
                break;
            }
        }
        if (!info.connected) {
            info.last_err = "CONNECT timeout";
            return false;
        }
        log_mod.logFmt("VCHIQ    : CONNECTED to VideoCore IV VPU! (rx_msgs={d})", .{info.rx_msgs});
    }

    // 3. Open the "mmal" VideoCore service!
    if (!info.mmal_open) {
        const op: VchiqOpenPayload = .{
            .fourcc = FOURCC_MMAL,
            .client_id = 0,
            .version = 15,
            .version_min = 10,
        };
        _ = sendMsg(makeMsg(MSG_OPEN, info.mmal_local_port, 0), std.mem.asBytes(&op));
        var tries: u32 = 0;
        while (tries < 8) : (tries += 1) {
            const msg = recvMsg(400) orelse break;
            const mt = msgType(msg.msgid);
            if (mt == MSG_OPENACK and msgDstPort(msg.msgid) == info.mmal_local_port) {
                info.mmal_remote_port = msgSrcPort(msg.msgid);
                if (msg.size >= 2) {
                    info.mmal_peer_ver = std.mem.readInt(i16, msg.data[0..2], .little);
                }
                info.mmal_open = true;
                break;
            }
        }
        if (!info.mmal_open) {
            info.last_err = "OPEN('mmal') timeout/refused";
            return false;
        }
        log_mod.logFmt("VCHIQ    : MMAL SERVICE OPEN! local={d} -> vc_port={d} peer_ver={d}", .{
            info.mmal_local_port, info.mmal_remote_port, info.mmal_peer_ver,
        });
    }

    // 4. Call MMAL_MSG_TYPE_GET_VERSION!
    {
        var req: MmalMsgVersion = std.mem.zeroes(MmalMsgVersion);
        req.h.magic = MMAL_MAGIC;
        req.h.mtype = MMAL_MSG_TYPE_GET_VERSION;
        req.h.context = 0x1001;
        _ = sendMsg(makeMsg(MSG_DATA, info.mmal_local_port, info.mmal_remote_port), std.mem.asBytes(&req));

        var tries: u32 = 0;
        while (tries < 8) : (tries += 1) {
            const msg = recvMsg(400) orelse break;
            if (msgType(msg.msgid) == MSG_DATA and msg.size >= @sizeOf(MmalMsgVersion)) {
                const rep: *const MmalMsgVersion = @ptrCast(@alignCast(&msg.data[0]));
                if (rep.h.mtype == MMAL_MSG_TYPE_GET_VERSION) {
                    info.mmal_major = rep.major;
                    info.mmal_minor = rep.minor;
                    info.mmal_min = rep.minimum;
                    log_mod.logFmt("MMAL RPC : VideoCore IV MMAL v{d}.{d} (min={d}) ONLINE!", .{
                        info.mmal_major, info.mmal_minor, info.mmal_min,
                    });
                    break;
                }
            }
        }
    }

    // 5. Open SMEM ("vc_sm_cma") service once so zero-copy GPU buffers are ready!
    _ = openSmem();

    saveHandoff();
    info.last_err = "OK";
    return true;
}

// ============================================================================
// VideoCore IV Hardware Video/Image Encoder Engine (Zero-Copy MMAL over VCHIQ!)
// Encodes live 1080p/720p/540p framebuffer directly in Broadcom H.264 / JPEG silicon!
// ============================================================================
var rpc_ctx_seq: u32 = 0x2000;

fn nextCtx() u32 {
    rpc_ctx_seq +%= 1;
    return rpc_ctx_seq;
}

fn mmalRpc(req_bytes: []const u8, expect_mtype: u32, timeout_ms: u32) ?RxMsg {
    _ = sendMsg(makeMsg(MSG_DATA, info.mmal_local_port, info.mmal_remote_port), req_bytes);
    const t0 = hw.nowUs();
    const limit: u64 = @as(u64, timeout_ms) * 1000;
    while ((hw.nowUs() -% t0) < limit) {
        const msg = recvMsg(50) orelse continue;
        if (msgType(msg.msgid) != MSG_DATA or msgDstPort(msg.msgid) != info.mmal_local_port or msg.size < @sizeOf(MmalMsgHeader)) continue;
        const hdr: *const MmalMsgHeader = @ptrCast(@alignCast(&msg.data[0]));
        if (hdr.mtype == expect_mtype) return msg;
    }
    return null;
}

var smem_tid: u32 = 1;

fn openSmem() bool {
    if (info.smem_open) return true;
    const op: VchiqOpenPayload = .{
        .fourcc = FOURCC_SMEM,
        .client_id = 0,
        .version = 1,
        .version_min = 0,
    };
    _ = sendMsg(makeMsg(MSG_OPEN, info.smem_local_port, 0), std.mem.asBytes(&op));
    var tries: u32 = 0;
    while (tries < 12) : (tries += 1) {
        const msg = recvMsg(250) orelse break;
        if (msgType(msg.msgid) == MSG_OPENACK and msgDstPort(msg.msgid) == info.smem_local_port) {
            info.smem_remote_port = msgSrcPort(msg.msgid);
            info.smem_open = true;
            saveHandoff();
            log_mod.logFmt("VCHIQ    : SMEM SERVICE OPEN! local={d} -> vc_port={d}", .{
                info.smem_local_port, info.smem_remote_port,
            });
            return true;
        }
    }
    return false;
}

/// Import any contiguous VideoCore bus address into VideoCore's VCSM table to get a Zero-Copy `vc_handle`!
fn smemImport(bus_addr: u32, size: u32, label: []const u8) ?u32 {
    if (!openSmem()) return null;
    smem_tid +%= 1;
    var req = std.mem.zeroes(VcSmImportReq);
    req.mtype = VC_SM_MSG_TYPE_IMPORT;
    req.trans_id = smem_tid;
    req.alloc_type = VC_SM_ALLOC_NON_CACHED;
    req.addr = bus_addr;
    req.size = size;
    req.kernel_id = smem_tid;
    req.allocator = 0;
    const n = @min(label.len, req.name.len - 1);
    @memcpy(req.name[0..n], label[0..n]);

    _ = sendMsg(makeMsg(MSG_DATA, info.smem_local_port, info.smem_remote_port), std.mem.asBytes(&req));
    const t0 = hw.nowUs();
    while ((hw.nowUs() -% t0) < 500_000) {
        const msg = recvMsg(50) orelse continue;
        if (msgType(msg.msgid) == MSG_DATA and msgDstPort(msg.msgid) == info.smem_local_port and msg.size >= @sizeOf(VcSmImportRes)) {
            const res: *const VcSmImportRes = @ptrCast(@alignCast(&msg.data[0]));
            if (res.trans_id == req.trans_id and res.res_handle != 0) {
                log_mod.logFmt("SMEM     : imported '{s}' bus=0x{X:0>8} sz={d}KB -> vc_handle=0x{X:0>8}!", .{
                    label, bus_addr, size / 1024, res.res_handle,
                });
                return res.res_handle;
            }
        }
    }
    return null;
}

fn mmalCreateComp(name: []const u8, client_id: u32) ?u32 {
    var req = std.mem.zeroes(MmalMsgComponentCreate);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_COMPONENT_CREATE;
    req.h.context = nextCtx();
    req.client_component = client_id;
    const n = @min(name.len, req.name.len - 1);
    @memcpy(req.name[0..n], name[0..n]);
    const msg = mmalRpc(std.mem.asBytes(&req), MMAL_MSG_TYPE_COMPONENT_CREATE, 600) orelse return null;
    if (msg.size < @sizeOf(MmalMsgComponentCreateReply)) return null;
    const rep: *const MmalMsgComponentCreateReply = @ptrCast(@alignCast(&msg.data[0]));
    if (rep.status != 0) return null;
    return rep.component_handle;
}

fn mmalPortInfoGet(comp: u32, ptype: u32, idx: u32) ?MmalMsgPortInfoGetReply {
    var req = std.mem.zeroes(MmalMsgPortInfoGet);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_PORT_INFO_GET;
    req.h.context = nextCtx();
    req.component_handle = comp;
    req.port_type = ptype;
    req.index = idx;
    const msg = mmalRpc(std.mem.asBytes(&req), MMAL_MSG_TYPE_PORT_INFO_GET, 500) orelse return null;
    if (msg.size < @sizeOf(MmalMsgPortInfoGetReply)) return null;
    const rep: *const MmalMsgPortInfoGetReply = @ptrCast(@alignCast(&msg.data[0]));
    if (rep.status != 0) return null;
    return rep.*;
}

fn mmalPortInfoSet(req: *MmalMsgPortInfoSet) ?MmalMsgPortInfoGetReply {
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_PORT_INFO_SET;
    req.h.context = nextCtx();
    const msg = mmalRpc(std.mem.asBytes(req), MMAL_MSG_TYPE_PORT_INFO_SET, 500) orelse return null;
    if (msg.size < @sizeOf(MmalMsgPortInfoGetReply)) return null;
    const rep: *const MmalMsgPortInfoGetReply = @ptrCast(@alignCast(&msg.data[0]));
    if (rep.status != 0) return null;
    return rep.*;
}

fn mmalPortParamSetU32(comp: u32, port_handle: u32, param_id: u32, val: u32) u32 {
    var req = std.mem.zeroes(MmalMsgPortParamSetU32);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_PORT_PARAMETER_SET;
    req.h.context = nextCtx();
    req.component_handle = comp;
    req.port_handle = port_handle;
    req.id = param_id;
    req.size = 12; // 2*u32 header + 4-byte u32 value
    req.value = val;
    const msg = mmalRpc(std.mem.asBytes(&req), MMAL_MSG_TYPE_PORT_PARAMETER_SET, 500) orelse return 0xFF;
    if (msg.size < @sizeOf(MmalMsgStatusReply)) return 0xFE;
    const rep: *const MmalMsgStatusReply = @ptrCast(@alignCast(&msg.data[0]));
    return rep.status;
}

fn mmalCompDestroy(comp: u32) void {
    if (comp == 0) return;
    var req = std.mem.zeroes(MmalMsgComponentHandle);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_COMPONENT_DESTROY;
    req.h.context = nextCtx();
    req.component_handle = comp;
    _ = mmalRpc(std.mem.asBytes(&req), MMAL_MSG_TYPE_COMPONENT_DESTROY, 500);
}

fn mmalCompEnable(comp: u32) u32 {
    var req = std.mem.zeroes(MmalMsgComponentHandle);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_COMPONENT_ENABLE;
    req.h.context = nextCtx();
    req.component_handle = comp;
    const msg = mmalRpc(std.mem.asBytes(&req), MMAL_MSG_TYPE_COMPONENT_ENABLE, 500) orelse return 0xFF;
    if (msg.size < @sizeOf(MmalMsgStatusReply)) return 0xFE;
    const rep: *const MmalMsgStatusReply = @ptrCast(@alignCast(&msg.data[0]));
    return rep.status;
}

fn mmalPortAction(comp: u32, port_handle: u32, action: u32, port_snap: MmalPort) u32 {
    var req = std.mem.zeroes(MmalMsgPortActionPort);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_PORT_ACTION;
    req.h.context = nextCtx();
    req.component_handle = comp;
    req.port_handle = port_handle;
    req.action = action;
    req.port = port_snap;
    const msg = mmalRpc(std.mem.asBytes(&req), MMAL_MSG_TYPE_PORT_ACTION, 500) orelse return 0xFF;
    if (msg.size < @sizeOf(MmalMsgStatusReply)) return 0xFE;
    const rep: *const MmalMsgStatusReply = @ptrCast(@alignCast(&msg.data[0]));
    return rep.status;
}

pub const HwEncoder = struct {
    ready: bool = false,
    is_h264: bool = true,
    width: u32 = 0,
    height: u32 = 0,
    aligned_w: u32 = 0,
    aligned_h: u32 = 0,
    in_is_i420: bool = false,
    comp: u32 = 0,
    in_port: u32 = 0,
    out_port: u32 = 0,
    in_mem_handle: u32 = 0,
    in_bus: u32 = 0,
    in_arm: usize = 0,
    in_size: u32 = 0,
    out_mem_handle: u32 = 0,
    out_bus: u32 = 0,
    out_arm: usize = 0,
    out_size: u32 = 0,
    frames_encoded: u32 = 0,
    isp_frames: u32 = 0,
    cpu_frames: u32 = 0,
    last_bytes: u32 = 0,
    last_us: u32 = 0,
    last_yuv_us: u32 = 0,
    last_vc4_us: u32 = 0,
    last_flags: u32 = 0,
    out_submitted: bool = false,
    pts_us: i64 = 0,
    sps_pps: [64]u8 = @splat(0),
    sps_pps_len: usize = 0,
    stage: []const u8 = "uninit",
    last_status: u32 = 0,
};

pub var hw_enc: HwEncoder = .{};
// Odd during a framebuffer change. Recheck after taking the device lock
// so a pending encoder request cannot capture a released framebuffer.
pub var fb_epoch: u32 align(32) = 0;

pub fn nominalFps(w: u32, h: u32) u32 {
    return if (w == 640 and h == 360) 50 else 30;
}
var vchiq_lock: u32 align(32) = 0;

// Use a firmware-approved capture channel distinct from HDMI audio.
// The cached snapshot and conversion buffers start at 144 MiB.
const DMA_BASE: u32 = hw.PERIPH_BASE + 0x0000_7000;
const DMA_ENABLE: u32 = DMA_BASE + 0xFF0;
const DMA_SNAP_ADDR: usize = 0x0900_0000; // 8.5 MB cached WBWA snapshot buffer (bus 0xC900_0000)
const CACHED_I420_ADDR: usize = 0x0990_0000; // 4.0 MB cached WBWA I420 buffer (1920x1088 = 3.0 MB, bus 0xC990_0000)

const DmaCb = extern struct {
    ti: u32,
    src: u32,
    dst: u32,
    txfr_len: u32,
    stride: u32,
    nextconbk: u32,
    pad0: u32,
    pad1: u32,
};

inline fn dcacheCleanRange(start: usize, len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[v], c7, c10, 1"
            :
            : [v] "r" (@as(u32, @intCast(a))),
            : .{ .memory = true });
    }
    hw.dsb();
}

inline fn dcacheInvRange(start: usize, len: usize) void {
    if (!hw.IS_ARMV7) return;
    var a: usize = start & ~@as(usize, 63);
    const end: usize = start + len;
    while (a < end) : (a += 64) {
        asm volatile ("mcr p15, 0, %[v], c7, c6, 1"
            :
            : [v] "r" (@as(u32, @intCast(a))),
            : .{ .memory = true });
    }
    hw.dsb();
}

// Safe VideoCore-approved BCM2836 DMA channel state (allocated via Mailbox GET_DMA_CHANNELS + uncached GPU Control Block!)
var dma_ready: bool = false;
var dma_ch: u5 = 0;
var dma_cb_arm: usize = 0;
var dma_cb_bus: u32 = 0;
var dma_enabled_for_h264: bool = false;
pub var v3d_running: u32 align(32) = 0; // Set by Core 0 during V3D 12-QPU mode so DMA never contends on VC4 L2!
pub var v3d_snap_req: u32 align(32) = 0; // Core 3 requests an atomic VSync-locked 1080p V3D snapshot!
pub var v3d_snap_ready: u32 align(32) = 0; // Core 0 completed a copy into DMA_SNAP_ADDR.
pub var last_capture_us: u64 align(32) = 0; // Exact hardware timestamp when the current encoded frame was captured!

fn initSafeDma() bool {
    if (dma_ready) return true;
    if (!hw.IS_ARMV7) return false;
    const mask = mailbox.getDmaChannels();
    // Pick a full-width (128-bit burst, 1GB max length) channel from 4, 6, 2, 0 that VideoCore explicitly marked FREE!
    const candidates = [_]u5{ 4, 6, 2, 0 };
    var chosen: ?u5 = null;
    for (candidates) |c| {
        if ((mask & (@as(u32, 1) << c)) != 0) {
            const ch_cs = hw.read32(DMA_BASE + @as(u32, c) * 0x100);
            if ((ch_cs & 1) == 0) { // confirm idle!
                chosen = c;
                break;
            }
        }
    }
    const ch = chosen orelse return false;

    // Allocate 4 KB uncached GPU RAM for the 32B-aligned DMA Control Block (ZERO cache maintenance ambiguity!)
    const h = mailbox.allocGpuMem(4096, 4096, 0x0C);
    if (h == 0) return false;
    const bus = mailbox.lockGpuMem(h);
    if (bus == 0) return false;

    dma_ch = ch;
    dma_cb_bus = bus;
    dma_cb_arm = hw.busToArm(bus);
    dma_ready = true;
    log_mod.logFmt("DMA      : Safe ARM DMA Ch {d} READY (mask=0x{X:0>4}, cb_bus=0x{X:0>8})", .{ ch, mask, bus });
    return true;
}

fn runDmaCopy(src_bus: u32, dst_bus: u32, byte_len: u32, burst128: bool) ?u32 {
    if (!initSafeDma()) return null;
    const ch_base = DMA_BASE + @as(u32, dma_ch) * 0x100;
    hw.write32(DMA_ENABLE, hw.read32(DMA_ENABLE) | (@as(u32, 1) << dma_ch));
    hw.write32(ch_base + 0x00, 1 << 31); // RESET
    hw.delayUs(5);

    const cb: *volatile DmaCb = @ptrFromInt(dma_cb_arm);
    // Pace AXI accesses with WAITS=2 and a BURST length of 4 for wide copies.
    cb.ti = if (burst128)
        ((2 << 21) | (4 << 12) | (1 << 9) | (1 << 8) | (1 << 5) | (1 << 4) | (1 << 3))
    else
        ((2 << 21) | (1 << 8) | (1 << 4) | (1 << 3)); // 32-bit simple copy
    cb.src = src_bus;
    cb.dst = dst_bus;
    cb.txfr_len = byte_len;
    cb.stride = 0;
    cb.nextconbk = 0;
    cb.pad0 = 0;
    cb.pad1 = 0;
    hw.dsb();

    hw.write32(ch_base + 0x00, (1 << 2) | (1 << 1)); // clear INT | END
    hw.write32(ch_base + 0x04, dma_cb_bus);
    hw.dsb();

    const t0 = hw.nowUs();
    hw.write32(ch_base + 0x00, 1); // ACTIVE!
    while ((hw.read32(ch_base + 0x00) & 1) != 0) {
        if ((hw.nowUs() -% t0) > 100_000) {
            hw.write32(ch_base + 0x00, 1 << 31);
            return null;
        }
        hw.delayUs(10);
    }
    const dt: u32 = @intCast(hw.nowUs() -% t0);
    hw.write32(ch_base + 0x00, (1 << 2) | (1 << 1));
    return dt;
}

/// Interactive safe DMA self-test (uses VideoCore's native 0x8000_0000 L2-coherent alias, NEVER auto-enabled!).
pub fn runDmaTest(fb_bus: u32, fb_arm: usize, fb_bytes: u32, out: []u8) []const u8 {
    _ = fb_bus;
    const mask = mailbox.getDmaChannels();
    if (!initSafeDma()) {
        return std.fmt.bufPrint(out, "DMA init failed (mask=0x{X:0>4})\n", .{mask}) catch out[0..0];
    }
    // VideoCore IV GPU RAM on Pi 2B uses 0x8000_0000 alias (matching lockGpuMem 0xBEBB7000!), NEVER 0xFxxxxxxx!
    const src_bus: u32 = 0x8000_0000 | (@as(u32, @intCast(fb_arm)) & 0x3FFF_FFFF);
    const dst_bus: u32 = 0xC000_0000 | @as(u32, @intCast(DMA_SNAP_ADDR));

    const dt4k = runDmaCopy(src_bus, dst_bus, 4096, false) orelse {
        const ch_base = DMA_BASE + @as(u32, dma_ch) * 0x100;
        return std.fmt.bufPrint(out, "DMA 4KB TIMEOUT! ch={d} CS=0x{X:0>8} DBG=0x{X:0>8} src=0x{X:0>8} dst=0x{X:0>8}\n", .{
            dma_ch, hw.read32(ch_base), hw.read32(ch_base + 0x20), src_bus, dst_bus,
        }) catch out[0..0];
    };
    dcacheInvRange(DMA_SNAP_ADDR, 4096);
    const fb_p: [*]const volatile u32 = @ptrFromInt(fb_arm);
    const dm_p: [*]const u32 = @ptrFromInt(DMA_SNAP_ADDR);
    var mismatches: u32 = 0;
    for (0..1024) |i| {
        if (fb_p[i] != dm_p[i]) mismatches += 1;
    }

    const dt_full = runDmaCopy(src_bus, dst_bus, fb_bytes, true) orelse {
        return std.fmt.bufPrint(out, "DMA 4KB OK ({d}us, mm={d}), but FULL {d}B burst TIMEOUT!\n", .{ dt4k, mismatches, fb_bytes }) catch out[0..0];
    };
    const t_inv = hw.nowUs();
    dcacheInvRange(DMA_SNAP_ADDR, fb_bytes);
    const dt_inv: u32 = @intCast(hw.nowUs() -% t_inv);

    if (mismatches == 0) {
        dma_enabled_for_h264 = true;
    }
    const mbps: u32 = if (dt_full > 0) @intCast((@as(u64, fb_bytes) * 1_000_000) / (@as(u64, dt_full) * 1024 * 1024)) else 0;
    return std.fmt.bufPrint(
        out,
        "BCM2836 DMA CH{d} PASS! (mask=0x{X:0>4}, src=0x{X:0>8} -> dst=0x{X:0>8})\n" ++
            "  4 KB verify  : {d} us (mismatches={d}, fb0=0x{X:0>8} dma0=0x{X:0>8})\n" ++
            "  1080p 8.3 MB : {d}.{d} ms ({d} MB/s!) + cache_inv={d}.{d} ms | H264_DMA={s}\n",
        .{
            dma_ch,
            mask,
            src_bus,
            dst_bus,
            dt4k,
            mismatches,
            fb_p[0],
            dm_p[0],
            dt_full / 1000,
            (dt_full % 1000) / 100,
            mbps,
            dt_inv / 1000,
            (dt_inv % 1000) / 100,
            if (dma_enabled_for_h264) "ENABLED!" else "OFF",
        },
    ) catch out[0..0];
}

pub var v3d_snapshot_us: u32 = 0;

/// Capture the completed page on Core 0 before the next submission.
/// Keep the shared DMA wait cycles even here. Unpaced eight-beat
/// bursts stalled the BCM2836 under concurrent scanout and encoding.
pub fn v3dServiceSnapshotIfRequested(fb_arm: usize, byte_len: u32) void {
    if (@atomicLoad(u32, &v3d_snap_req, .acquire) == 0) return;
    if (!hw.IS_ARMV7 or byte_len == 0 or byte_len > 8_800_000) {
        @atomicStore(u32, &v3d_snap_req, 0, .release);
        return;
    }
    const src_bus: u32 = 0x8000_0000 | (@as(u32, @intCast(fb_arm)) & 0x3FFF_FFFF);
    const dst_bus: u32 = 0xC000_0000 | @as(u32, @intCast(DMA_SNAP_ADDR));
    const cap_t = hw.nowUs();
    if (runDmaCopy(src_bus, dst_bus, byte_len, true)) |elapsed| {
        @atomicStore(u32, &v3d_snapshot_us, elapsed, .monotonic);
        last_capture_us = cap_t;
        hw.dsb();
        @atomicStore(u32, &v3d_snap_req, 0, .release);
        @atomicStore(u32, &v3d_snap_ready, 1, .release);
    } else {
        @atomicStore(u32, &v3d_snap_req, 0, .release);
    }
}

/// Safe ARM/DMA framebuffer snapshot:
/// - `inv_cache`: pass `false` when VideoCore IV `ril.isp` consumes `DMA_SNAP_ADDR` directly (skips 15ms ARM D-cache invalidate!).
fn dmaSnapshotFb(fb_arm: usize, byte_len: u32, inv_cache: bool) usize {
    if (@atomicLoad(u32, &v3d_running, .acquire) != 0) {
        if (!hw.IS_ARMV7 or byte_len == 0 or byte_len > 8_800_000) {
            last_capture_us = hw.nowUs();
            return fb_arm;
        }
        // Request a tear-free VSync-locked async DMA snapshot from Core 0 (waits up to 80ms)
        @atomicStore(u32, &v3d_snap_ready, 0, .release);
        @atomicStore(u32, &v3d_snap_req, 1, .release);
        const t0 = hw.nowUs();
        while ((hw.nowUs() -% t0) < 80_000) {
            if (@atomicLoad(u32, &v3d_snap_ready, .acquire) != 0) {
                if (inv_cache) dcacheInvRange(DMA_SNAP_ADDR, byte_len);
                return DMA_SNAP_ADDR;
            }
            if (@atomicLoad(u32, &v3d_running, .acquire) == 0) break;
            hw.delayUs(100);
        }
        @atomicStore(u32, &v3d_snap_req, 0, .release);
        last_capture_us = hw.nowUs();
        return fb_arm;
    }
    last_capture_us = hw.nowUs();
    if (!hw.IS_ARMV7 or byte_len == 0 or byte_len > 8_800_000) return fb_arm;
    if (!dma_enabled_for_h264) {
        if (!initSafeDma()) return fb_arm;
        const sb: u32 = 0x8000_0000 | (@as(u32, @intCast(fb_arm)) & 0x3FFF_FFFF);
        const db: u32 = 0xC000_0000 | @as(u32, @intCast(DMA_SNAP_ADDR));
        if (runDmaCopy(sb, db, 4096, false) == null) return fb_arm;
        dcacheInvRange(DMA_SNAP_ADDR, 4096);
        const fp: [*]const volatile u32 = @ptrFromInt(fb_arm);
        const dp: [*]const u32 = @ptrFromInt(DMA_SNAP_ADDR);
        for (0..1024) |i| {
            if (fp[i] != dp[i]) return fb_arm;
        }
        dma_enabled_for_h264 = true;
    }
    const src_bus: u32 = 0x8000_0000 | (@as(u32, @intCast(fb_arm)) & 0x3FFF_FFFF);
    const dst_bus: u32 = 0xC000_0000 | @as(u32, @intCast(DMA_SNAP_ADDR));
    if (runDmaCopy(src_bus, dst_bus, byte_len, true) != null) {
        if (inv_cache) dcacheInvRange(DMA_SNAP_ADDR, byte_len);
        return DMA_SNAP_ADDR;
    }
    return fb_arm;
}

/// Barrier called by Core 0 right after `publishFb(0,0,0,0)` and BEFORE reallocating the GPU framebuffer:
/// guarantees any in-flight Core 3 DMA / H.264 capture of the old framebuffer has completely finished!
pub fn quiesceEncoder() void {
    acquireVchiqLock();
    releaseVchiqLock();
}

fn acquireVchiqLock() void {
    while (@cmpxchgWeak(u32, &vchiq_lock, 0, 1, .acquire, .monotonic) != null) {
        hw.delayUs(50);
    }
}

fn releaseVchiqLock() void {
    hw.dsb();
    @atomicStore(u32, &vchiq_lock, 0, .release);
}

inline fn rgbToY(px: u32) u32 {
    const r: i32 = @intCast((px >> 16) & 0xFF);
    const g: i32 = @intCast((px >> 8) & 0xFF);
    const b: i32 = @intCast(px & 0xFF);
    const yy: i32 = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
    return @intCast(@min(@max(yy, 0), 255));
}

inline fn rgbToU(px: u32) u32 {
    const r: i32 = @intCast((px >> 16) & 0xFF);
    const g: i32 = @intCast((px >> 8) & 0xFF);
    const b: i32 = @intCast(px & 0xFF);
    const uu: i32 = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
    return @intCast(@min(@max(uu, 0), 255));
}

inline fn rgbToV(px: u32) u32 {
    const r: i32 = @intCast((px >> 16) & 0xFF);
    const g: i32 = @intCast((px >> 8) & 0xFF);
    const b: i32 = @intCast(px & 0xFF);
    const vv: i32 = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
    return @intCast(@min(@max(vv, 0), 255));
}

/// Turbocharged NEON SIMD BT.601 ARGB32 -> I420 planar converter for VideoCore IV H.264 silicon!
/// Uses non-volatile cached WBWA stores, 16-pixel OLED pure-black instant skip, and branchless 8-wide SIMD math!
fn convertFbToI420(fb_arm: usize, fb_w: u32, fb_h: u32, fb_pitch_px: u32, dst_arm: usize, aw: u32, ah: u32, w: u32, h: u32) void {
    const src: [*]const u32 = @ptrFromInt(fb_arm);
    const y_dst32: [*]u32 = @ptrFromInt(dst_arm);
    const plane_y = @as(usize, aw) * @as(usize, ah);
    const u_dst32: [*]u32 = @ptrFromInt(dst_arm + plane_y);
    const v_dst32: [*]u32 = @ptrFromInt(dst_arm + plane_y + plane_y / 4);
    const aw4: usize = aw / 4;
    const half_aw4: usize = aw / 8;
    const rgb_mask8: @Vector(8, u32) = @splat(0x00FF_FFFF);
    const ff8: @Vector(8, u32) = @splat(0xFF);
    const c66: @Vector(8, u32) = @splat(66);
    const c129: @Vector(8, u32) = @splat(129);
    const c25: @Vector(8, u32) = @splat(25);
    const c128: @Vector(8, u32) = @splat(128);
    const c16: @Vector(8, u32) = @splat(16);
    const y_black4: @Vector(4, u32) = @splat(0x1010_1010);
    const uv_black2: @Vector(2, u32) = @splat(0x8080_8080);

    // Ultra-fast exact 1:1 1920x1080 Full HD -> 1920x1088 I420 (16-pixel black skip + branchless NEON SIMD!)
    if (fb_w == 1920 and fb_h == 1080 and w == 1920 and h == 1080 and aw == 1920) {
        var y: u32 = 0;
        while (y < 1080) : (y += 1) {
            const srow = src + @as(usize, y) * @as(usize, fb_pitch_px);
            const yrow = y_dst32 + @as(usize, y) * aw4;
            const do_uv = (y & 1) == 0;
            const urow = u_dst32 + @as(usize, y >> 1) * half_aw4;
            const vrow = v_dst32 + @as(usize, y >> 1) * half_aw4;

            var x: usize = 0;
            while (x < 1920) : (x += 16) {
                const b0: @Vector(8, u32) = srow[x..][0..8].*;
                const b1: @Vector(8, u32) = srow[x + 8 ..][0..8].*;
                if (@reduce(.Or, (b0 | b1) & rgb_mask8) == 0) {
                    const y4: *@Vector(4, u32) = @ptrCast(@alignCast(&yrow[x >> 2]));
                    y4.* = y_black4;
                    if (do_uv) {
                        const up2: *@Vector(2, u32) = @ptrCast(@alignCast(&urow[x >> 3]));
                        const vp2: *@Vector(2, u32) = @ptrCast(@alignCast(&vrow[x >> 3]));
                        up2.* = uv_black2;
                        vp2.* = uv_black2;
                    }
                    continue;
                }
                inline for ([_]struct { v: @Vector(8, u32), ox: usize }{
                    .{ .v = b0, .ox = x },
                    .{ .v = b1, .ox = x + 8 },
                }) |blk| {
                    if (@reduce(.Or, blk.v & rgb_mask8) == 0) {
                        yrow[blk.ox >> 2] = 0x1010_1010;
                        yrow[(blk.ox >> 2) + 1] = 0x1010_1010;
                        if (do_uv) {
                            urow[blk.ox >> 3] = 0x8080_8080;
                            vrow[blk.ox >> 3] = 0x8080_8080;
                        }
                    } else {
                        const r = (blk.v >> @as(@Vector(8, u5), @splat(16))) & ff8;
                        const g = (blk.v >> @as(@Vector(8, u5), @splat(8))) & ff8;
                        const b = blk.v & ff8;
                        const yv: [8]u32 = ((c66 * r + c129 * g + c25 * b + c128) >> @as(@Vector(8, u5), @splat(8))) + c16;
                        yrow[blk.ox >> 2] = yv[0] | (yv[1] << 8) | (yv[2] << 16) | (yv[3] << 24);
                        yrow[(blk.ox >> 2) + 1] = yv[4] | (yv[5] << 8) | (yv[6] << 16) | (yv[7] << 24);
                        if (do_uv) {
                            const a: [8]u32 = blk.v;
                            urow[blk.ox >> 3] = rgbToU(a[0]) | (rgbToU(a[2]) << 8) | (rgbToU(a[4]) << 16) | (rgbToU(a[6]) << 24);
                            vrow[blk.ox >> 3] = rgbToV(a[0]) | (rgbToV(a[2]) << 8) | (rgbToV(a[4]) << 16) | (rgbToV(a[6]) << 24);
                        }
                    }
                }
            }
        }
        // Cleanly pad bottom 8 rows (1080..1087) to OLED black (Y=0x10, UV=0x80)
        var py: u32 = 1080;
        while (py < ah) : (py += 1) {
            const yrow = y_dst32 + @as(usize, py) * aw4;
            @memset(yrow[0..aw4], 0x1010_1010);
            if ((py & 1) == 0) {
                const urow = u_dst32 + @as(usize, py >> 1) * half_aw4;
                const vrow = v_dst32 + @as(usize, py >> 1) * half_aw4;
                @memset(urow[0..half_aw4], 0x8080_8080);
                @memset(vrow[0..half_aw4], 0x8080_8080);
            }
        }
        return;
    }

    // Ultra-fast exact 1920x1080 -> 1280x720 (3:2 exact ratio! 8 dst px = 12 src px, ZERO division!)
    if (fb_w == 1920 and fb_h == 1080 and w == 1280 and h == 720 and aw == 1280) {
        var y: u32 = 0;
        while (y < 720) : (y += 1) {
            const sy: usize = (@as(usize, y) * 3) >> 1;
            const srow = src + sy * @as(usize, fb_pitch_px);
            const yrow = y_dst32 + @as(usize, y) * aw4;
            const do_uv = (y & 1) == 0;
            const urow = u_dst32 + @as(usize, y >> 1) * half_aw4;
            const vrow = v_dst32 + @as(usize, y >> 1) * half_aw4;

            var x: usize = 0;
            var sx: usize = 0;
            while (x < 1280) : ({
                x += 8;
                sx += 12;
            }) {
                const b0: @Vector(8, u32) = srow[sx..][0..8].*;
                const b1: @Vector(4, u32) = srow[sx + 8 ..][0..4].*;
                const mask4: @Vector(4, u32) = @splat(0x00FF_FFFF);
                if ((@reduce(.Or, b0 & rgb_mask8) | @reduce(.Or, b1 & mask4)) == 0) {
                    yrow[x >> 2] = 0x1010_1010;
                    yrow[(x >> 2) + 1] = 0x1010_1010;
                    if (do_uv) {
                        urow[x >> 3] = 0x8080_8080;
                        vrow[x >> 3] = 0x8080_8080;
                    }
                    continue;
                }
                const a0: [8]u32 = b0;
                const a1: [4]u32 = b1;
                const p0 = a0[0];
                const p1 = a0[1];
                const p2 = a0[3];
                const p3 = a0[4];
                const p4 = a0[6];
                const p5 = a0[7];
                const p6 = a1[1];
                const p7 = a1[2];

                const yw0 = rgbToY(p0) | (rgbToY(p1) << 8) | (rgbToY(p2) << 16) | (rgbToY(p3) << 24);
                const yw1 = rgbToY(p4) | (rgbToY(p5) << 8) | (rgbToY(p6) << 16) | (rgbToY(p7) << 24);
                yrow[x >> 2] = yw0;
                yrow[(x >> 2) + 1] = yw1;
                if (do_uv) {
                    urow[x >> 3] = rgbToU(p0) | (rgbToU(p2) << 8) | (rgbToU(p4) << 16) | (rgbToU(p6) << 24);
                    vrow[x >> 3] = rgbToV(p0) | (rgbToV(p2) << 8) | (rgbToV(p4) << 16) | (rgbToV(p6) << 24);
                }
            }
        }
        return;
    }

    // Generic fallback with 32-bit word stores
    const y_dst: [*]volatile u8 = @ptrFromInt(dst_arm);
    const u_dst: [*]volatile u8 = @ptrFromInt(dst_arm + plane_y);
    const v_dst: [*]volatile u8 = @ptrFromInt(dst_arm + plane_y + plane_y / 4);
    const half_aw = aw / 2;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const sy = (y * fb_h) / h;
        const srow = src + @as(usize, sy) * @as(usize, fb_pitch_px);
        const yrow = y_dst + @as(usize, y) * @as(usize, aw);
        const do_uv = (y & 1) == 0;
        const urow = u_dst + @as(usize, y >> 1) * @as(usize, half_aw);
        const vrow = v_dst + @as(usize, y >> 1) * @as(usize, half_aw);
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const px = srow[(x * fb_w) / w];
            yrow[x] = @truncate(rgbToY(px));
            if (do_uv and (x & 1) == 0) {
                urow[x >> 1] = @truncate(rgbToU(px));
                vrow[x >> 1] = @truncate(rgbToV(px));
            }
        }
    }
}

/// Fast direct ARGB32 -> GPU BGRA copy with nearest-neighbor scale (ZERO color math, VC4 ISP converts in silicon!)
fn copyFbToBgra(fb_arm: usize, fb_w: u32, fb_h: u32, fb_pitch_px: u32, dst_arm: usize, aw: u32, w: u32, h: u32) void {
    const src: [*]const u32 = @ptrFromInt(fb_arm);
    const dst: [*]volatile u32 = @ptrFromInt(dst_arm);
    if (fb_w == w and fb_h == h and fb_pitch_px == aw) {
        const total = @as(usize, w) * @as(usize, h);
        var i: usize = 0;
        while (i < total) : (i += 1) dst[i] = src[i];
        return;
    }
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const sy = (y * fb_h) / h;
        const srow = src + @as(usize, sy) * @as(usize, fb_pitch_px);
        const drow = dst + @as(usize, y) * @as(usize, aw);
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const sx = (x * fb_w) / w;
            drow[x] = srow[sx];
        }
    }
}

/// Initialize a VideoCore IV Hardware H.264 (`is_h264=true`) or Hardware JPEG (`is_h264=false`) Zero-Copy Encoder!
pub fn initHwEncoder(is_h264: bool, w: u32, h: u32, bitrate: u32) bool {
    acquireVchiqLock();
    defer releaseVchiqLock();
    if (!info.mmal_open) {
        if (!probeAndOpenMmal()) {
            hw_enc.stage = "mmal_open_fail";
            return false;
        }
    }

    // Reuse existing encoder if already configured with exact same codec & dimensions!
    if (hw_enc.ready and hw_enc.is_h264 == is_h264 and hw_enc.width == w and hw_enc.height == h) {
        return true;
    }

    // Cleanly destroy any previous encoder component (including from across a hot-reload!) so we never leak VC4 codec slots!
    if (prev_comp_to_destroy != 0) {
        mmalCompDestroy(prev_comp_to_destroy);
        prev_comp_to_destroy = 0;
    }
    if (hw_enc.comp != 0) {
        mmalCompDestroy(hw_enc.comp);
        hw_enc.comp = 0;
        hw_enc.ready = false;
    }

    const aw = (w + 31) & ~@as(u32, 31);
    const ah = (h + 15) & ~@as(u32, 15);
    const comp_name = if (is_h264) "ril.video_encode" else "ril.image_encode";

    const comp = mmalCreateComp(comp_name, if (is_h264) 10 else 11) orelse {
        hw_enc.stage = "comp_create_fail";
        return false;
    };

    // 1. Query Input & Output Port Info
    const in_info = mmalPortInfoGet(comp, MMAL_PORT_TYPE_INPUT, 0) orelse {
        hw_enc.stage = "in_get_fail";
        return false;
    };
    const out_info = mmalPortInfoGet(comp, MMAL_PORT_TYPE_OUTPUT, 0) orelse {
        hw_enc.stage = "out_get_fail";
        return false;
    };

    // 2. Enable ZERO-COPY on BOTH ports BEFORE port_info_set (exact bcm2835-v4l2-codec.c order!)
    const zc_in = mmalPortParamSetU32(comp, in_info.port_handle, MMAL_PARAM_ZERO_COPY, 1);
    const zc_out = mmalPortParamSetU32(comp, out_info.port_handle, MMAL_PARAM_ZERO_COPY, 1);
    if (zc_in != 0 or zc_out != 0) {
        hw_enc.stage = "zero_copy_param_fail";
        hw_enc.last_status = if (zc_in != 0) zc_in else zc_out;
        return false;
    }

    // 3. Configure Input Port: native I420 planar YUV420 (H.264/JPEG silicon native, 2.6x less bandwidth!)
    const in_is_i420 = true;
    var in_set_rep: MmalMsgPortInfoGetReply = undefined;
    {
        var req = std.mem.zeroes(MmalMsgPortInfoSet);
        req.component_handle = comp;
        req.port_type = MMAL_PORT_TYPE_INPUT;
        req.port_index = 0;
        req.port = in_info.port;
        req.port.buffer_num = @max(in_info.port.buffer_num_min, 1);
        req.port.buffer_size = @max(in_info.port.buffer_size_min, (aw * ah * 3) / 2);
        req.format = in_info.format;
        req.format.es_type = MMAL_ES_TYPE_VIDEO;
        req.format.encoding = ENC_I420;
        req.format.encoding_variant = 0;
        req.es = std.mem.zeroes(MmalVideoFormat);
        req.es.width = aw;
        req.es.height = ah;
        req.es.crop_w = @intCast(w);
        req.es.crop_h = @intCast(h);
        req.es.fps_num = if (is_h264) @intCast(nominalFps(w, h)) else 0;
        req.es.fps_den = 1;
        req.es.par_num = 1;
        req.es.par_den = 1;

        in_set_rep = mmalPortInfoSet(&req) orelse {
            hw_enc.stage = "in_set_fail";
            return false;
        };
    }

    // 4. Configure Output Port: Hardware H.264 or Hardware JPEG!
    var out_set_rep: MmalMsgPortInfoGetReply = undefined;
    {
        var req = std.mem.zeroes(MmalMsgPortInfoSet);
        req.component_handle = comp;
        req.port_type = MMAL_PORT_TYPE_OUTPUT;
        req.port_index = 0;
        req.port = out_info.port;
        req.port.buffer_num = @max(out_info.port.buffer_num_min, 1);
        req.port.buffer_size = @max(out_info.port.buffer_size_min, 512 * 1024);
        req.format = out_info.format;
        req.format.es_type = MMAL_ES_TYPE_VIDEO;
        req.format.encoding = if (is_h264) ENC_H264 else ENC_JPEG;
        req.format.encoding_variant = 0;
        req.format.bitrate = if (is_h264) bitrate else 0;
        req.es = out_info.es;
        req.es.width = aw;
        req.es.height = ah;
        req.es.crop_w = @intCast(w);
        req.es.crop_h = @intCast(h);
        req.es.fps_num = if (is_h264) @intCast(nominalFps(w, h)) else 0;
        req.es.fps_den = 1;

        out_set_rep = mmalPortInfoSet(&req) orelse {
            hw_enc.stage = "out_set_fail";
            return false;
        };
    }

    log_mod.logFmt("MMAL CFG : in({d}x{d} min_sz={d} min_n={d}) out(min_sz={d} min_n={d})", .{
        in_set_rep.es.width,
        in_set_rep.es.height,
        in_set_rep.port.buffer_size_min,
        in_set_rep.port.buffer_num_min,
        out_set_rep.port.buffer_size_min,
        out_set_rep.port.buffer_num_min,
    });

    if (is_h264) {
        _ = mmalPortParamSetU32(comp, out_set_rep.port_handle, MMAL_PARAM_INLINE_HEADER, 1);
        _ = mmalPortParamSetU32(comp, out_set_rep.port_handle, MMAL_PARAM_INTRAPERIOD, nominalFps(w, h));
        _ = mmalPortParamSetU32(comp, out_set_rep.port_handle, MMAL_PARAM_VIDEO_BIT_RATE, bitrate);
    } else {
        _ = mmalPortParamSetU32(comp, out_set_rep.port_handle, MMAL_PARAM_JPEG_Q_FACTOR, 82);
    }

    // 5. Enable Component + Input Port + Output Port (make sure buffer_size >= buffer_size_min!)
    in_set_rep.port.buffer_num = @max(in_set_rep.port.buffer_num_min, 1);
    in_set_rep.port.buffer_size = @max(in_set_rep.port.buffer_size_min, (aw * ah * 3) / 2);
    out_set_rep.port.buffer_num = @max(out_set_rep.port.buffer_num_min, 1);
    out_set_rep.port.buffer_size = @max(out_set_rep.port.buffer_size_min, 512 * 1024);
    const en_c = mmalCompEnable(comp);
    if (en_c != 0) {
        hw_enc.stage = "comp_enable_fail";
        hw_enc.last_status = en_c;
        return false;
    }
    const en_in = mmalPortAction(comp, in_set_rep.port_handle, MMAL_PORT_ACTION_ENABLE, in_set_rep.port);
    if (en_in != 0) {
        hw_enc.stage = "in_enable_fail";
        hw_enc.last_status = en_in;
        return false;
    }
    const en_out = mmalPortAction(comp, out_set_rep.port_handle, MMAL_PORT_ACTION_ENABLE, out_set_rep.port);
    if (en_out != 0) {
        hw_enc.stage = "out_enable_fail";
        hw_enc.last_status = en_out;
        return false;
    }

    // 6. Reuse persistent 4 MB cached I420 input (`0x0990_0000`) & 1 MB GPU output across 720p <-> 1080p switches (zero GPU leak!)
    const in_sz = @max(in_set_rep.port.buffer_size, if (in_is_i420) (aw * ah * 3) / 2 else aw * ah * 4);
    const out_sz = @max(out_set_rep.port.buffer_size, 1024 * 1024);

    const in_bus: u32 = if (in_is_i420 and in_sz <= 4 * 1024 * 1024)
        (0xC000_0000 | @as(u32, @intCast(CACHED_I420_ADDR)))
    else blk: {
        const in_h = mailbox.allocGpuMem(in_sz, 4096, 0x0C);
        if (in_h == 0) {
            hw_enc.stage = "gpu_alloc_in_fail";
            return false;
        }
        const b = mailbox.lockGpuMem(in_h);
        if (b == 0) {
            hw_enc.stage = "gpu_lock_in_fail";
            return false;
        }
        break :blk b;
    };

    var out_bus = hw_enc.out_bus;
    var out_vc = hw_enc.out_mem_handle;
    if (out_bus == 0 or out_vc == 0 or hw_enc.out_size < out_sz) {
        const out_h = mailbox.allocGpuMem(out_sz, 4096, 0x0C);
        if (out_h == 0) {
            hw_enc.stage = "gpu_alloc_fail";
            return false;
        }
        out_bus = mailbox.lockGpuMem(out_h);
        if (out_bus == 0) {
            hw_enc.stage = "gpu_lock_fail";
            return false;
        }
        out_vc = smemImport(out_bus, out_sz, "remox-out") orelse {
            hw_enc.stage = "smem_out_fail";
            return false;
        };
    }

    var in_vc = hw_enc.in_mem_handle;
    if (hw_enc.in_bus != in_bus or in_vc == 0 or (hw_enc.in_size < in_sz and hw.busToArm(in_bus) != CACHED_I420_ADDR)) {
        const import_sz: u32 = if (in_bus == (0xC000_0000 | @as(u32, @intCast(CACHED_I420_ADDR)))) 4 * 1024 * 1024 else in_sz;
        in_vc = smemImport(in_bus, import_sz, "remox-in") orelse {
            hw_enc.stage = "smem_in_fail";
            return false;
        };
    }

    hw_enc = .{
        .ready = true,
        .is_h264 = is_h264,
        .width = w,
        .height = h,
        .aligned_w = aw,
        .aligned_h = ah,
        .in_is_i420 = in_is_i420,
        .comp = comp,
        .in_port = in_set_rep.port_handle,
        .out_port = out_set_rep.port_handle,
        .in_mem_handle = in_vc,
        .in_bus = in_bus,
        .in_arm = hw.busToArm(in_bus),
        .in_size = in_sz,
        .out_mem_handle = out_vc,
        .out_bus = out_bus,
        .out_arm = hw.busToArm(out_bus),
        .out_size = out_sz,
        .stage = "READY",
    };

    saveHandoff();
    log_mod.logFmt("MMAL ENC : {s} {d}x{d} ({s}) READY! comp=0x{X} in_vc=0x{X} out_vc=0x{X} in={d}KB out={d}KB", .{
        if (is_h264) "H.264" else "JPEG",
        w,
        h,
        if (in_is_i420) "I420" else "BGRA",
        comp,
        in_vc,
        out_vc,
        in_sz / 1024,
        out_sz / 1024,
    });
    return true;
}

fn submitZeroCopyBufComp(comp: u32, port_handle: u32, client_ctx: u32, mem_handle: u32, alloc_sz: u32, length: u32, flags: u32, pts: i64) void {
    var req = std.mem.zeroes(MmalMsgBufferFromHost);
    req.h.magic = MMAL_MAGIC;
    req.h.mtype = MMAL_MSG_TYPE_BUFFER_FROM_HOST;
    req.h.context = client_ctx;
    req.drvbuf = .{
        .magic = MMAL_MAGIC,
        .component_handle = comp,
        .port_handle = port_handle,
        .client_context = client_ctx,
    };
    req.buffer_header.data = mem_handle;
    req.buffer_header.alloc_size = alloc_sz;
    req.buffer_header.length = length;
    req.buffer_header.offset = 0;
    req.buffer_header.flags = flags;
    req.buffer_header.pts = pts;
    req.buffer_header.dts = MMAL_TIME_UNKNOWN;
    req.is_zero_copy = 1;
    req.has_reference = 0;
    req.payload_in_message = 0;
    hw.dsb();
    _ = sendMsg(makeMsg(MSG_DATA, info.mmal_local_port, info.mmal_remote_port), std.mem.asBytes(&req));
}

fn submitZeroCopyBuf(port_handle: u32, client_ctx: u32, mem_handle: u32, alloc_sz: u32, length: u32, flags: u32, pts: i64) void {
    submitZeroCopyBufComp(hw_enc.comp, port_handle, client_ctx, mem_handle, alloc_sz, length, flags, pts);
}

/// Initialize VideoCore IV Hardware ISP (`ril.isp`) for ZERO-CPU BGRA 1920x1080 -> I420 (1080p/720p) conversion in silicon!
/// Converts DMA_SNAP_ADDR (0xC900_0000) directly into hw_enc.in_mem_handle (~5ms in VC4 ISP, 0ms ARM CPU, 0 cache flushes!).
fn initHwIsp(in_w: u32, in_h: u32, out_w: u32, out_h: u32) bool {
    if (isp.ready and isp.in_w == in_w and isp.in_h == in_h and isp.out_w == out_w and isp.out_h == out_h) return true;

    if (prev_isp_to_destroy != 0) {
        mmalCompDestroy(prev_isp_to_destroy);
        prev_isp_to_destroy = 0;
    }
    if (isp.comp != 0) {
        mmalCompDestroy(isp.comp);
        isp.comp = 0;
        isp.ready = false;
    }

    const comp = mmalCreateComp("ril.isp", 12) orelse {
        isp.stage = "isp_create_fail";
        return false;
    };
    const in_info = mmalPortInfoGet(comp, MMAL_PORT_TYPE_INPUT, 0) orelse {
        isp.stage = "isp_in_get_fail";
        mmalCompDestroy(comp);
        return false;
    };
    const out_info = mmalPortInfoGet(comp, MMAL_PORT_TYPE_OUTPUT, 0) orelse {
        isp.stage = "isp_out_get_fail";
        mmalCompDestroy(comp);
        return false;
    };

    // Enable ZERO_COPY on both ISP ports BEFORE port_info_set!
    _ = mmalPortParamSetU32(comp, in_info.port_handle, MMAL_PARAM_ZERO_COPY, 1);
    _ = mmalPortParamSetU32(comp, out_info.port_handle, MMAL_PARAM_ZERO_COPY, 1);

    // Input port: BGRA 1920x1080 (stride aligned to 64B = 1920*4, height aligned to 16 = 1088)
    const in_aw = (in_w + 31) & ~@as(u32, 31);
    const in_ah = (in_h + 15) & ~@as(u32, 15);
    var in_set: MmalMsgPortInfoSet = std.mem.zeroes(MmalMsgPortInfoSet);
    in_set.h.magic = MMAL_MAGIC;
    in_set.h.mtype = MMAL_MSG_TYPE_PORT_INFO_SET;
    in_set.h.context = nextCtx();
    in_set.component_handle = comp;
    in_set.port_type = MMAL_PORT_TYPE_INPUT;
    in_set.port_index = 0;
    in_set.port = in_info.port;
    in_set.format = in_info.format;
    in_set.es = in_info.es;
    in_set.format.es_type = MMAL_ES_TYPE_VIDEO;
    in_set.format.encoding = ENC_RGBA; // VC4 MMAL 'RGBA' matches ARM little-endian 0xAARRGGBB ([B,G,R,A] in memory)!
    in_set.format.encoding_variant = 0;
    in_set.es.width = in_aw;
    in_set.es.height = in_ah;
    in_set.es.crop_x = 0;
    in_set.es.crop_y = 0;
    in_set.es.crop_w = @intCast(in_w);
    in_set.es.crop_h = @intCast(in_h);
    in_set.port.buffer_num = @max(in_info.port.buffer_num_min, 1);
    in_set.port.buffer_size = @max(in_info.port.buffer_size_min, in_aw * in_ah * 4);

    const in_rep = mmalPortInfoSet(&in_set) orelse {
        isp.stage = "isp_in_set_fail";
        mmalCompDestroy(comp);
        return false;
    };

    // Output port: I420 (exact dimensions matching hw_enc!)
    const out_aw = (out_w + 31) & ~@as(u32, 31);
    const out_ah = (out_h + 15) & ~@as(u32, 15);
    var out_set: MmalMsgPortInfoSet = std.mem.zeroes(MmalMsgPortInfoSet);
    out_set.h.magic = MMAL_MAGIC;
    out_set.h.mtype = MMAL_MSG_TYPE_PORT_INFO_SET;
    out_set.h.context = nextCtx();
    out_set.component_handle = comp;
    out_set.port_type = MMAL_PORT_TYPE_OUTPUT;
    out_set.port_index = 0;
    out_set.port = out_info.port;
    out_set.format = out_info.format;
    out_set.es = out_info.es;
    out_set.format.es_type = MMAL_ES_TYPE_VIDEO;
    out_set.format.encoding = ENC_I420;
    out_set.format.encoding_variant = 0;
    out_set.es.width = out_aw;
    out_set.es.height = out_ah;
    out_set.es.crop_x = 0;
    out_set.es.crop_y = 0;
    out_set.es.crop_w = @intCast(out_w);
    out_set.es.crop_h = @intCast(out_h);
    out_set.port.buffer_num = @max(out_info.port.buffer_num_min, 1);
    out_set.port.buffer_size = @max(out_info.port.buffer_size_min, (out_aw * out_ah * 3) / 2);

    const out_rep = mmalPortInfoSet(&out_set) orelse {
        isp.stage = "isp_out_set_fail";
        mmalCompDestroy(comp);
        return false;
    };

    if (mmalCompEnable(comp) != 0) {
        isp.stage = "isp_comp_en_fail";
        mmalCompDestroy(comp);
        return false;
    }
    var in_p = in_rep.port;
    in_p.buffer_num = @max(in_p.buffer_num_min, 1);
    in_p.buffer_size = @max(in_p.buffer_size_min, in_aw * in_ah * 4);
    var out_p = out_rep.port;
    out_p.buffer_num = @max(out_p.buffer_num_min, 1);
    out_p.buffer_size = @max(out_p.buffer_size_min, (out_aw * out_ah * 3) / 2);
    if (mmalPortAction(comp, in_rep.port_handle, MMAL_PORT_ACTION_ENABLE, in_p) != 0 or
        mmalPortAction(comp, out_rep.port_handle, MMAL_PORT_ACTION_ENABLE, out_p) != 0)
    {
        isp.stage = "isp_port_en_fail";
        mmalCompDestroy(comp);
        return false;
    }

    // Import DMA_SNAP_ADDR (8.5 MB at 0xC900_0000) into SMEM once (reuse across mode switches!)
    var in_vc = isp.in_mem_handle;
    if (in_vc == 0) {
        in_vc = smemImport(0xC000_0000 | @as(u32, @intCast(DMA_SNAP_ADDR)), 8_519_680, "remox-isp-in") orelse {
            isp.stage = "isp_smem_fail";
            mmalCompDestroy(comp);
            return false;
        };
    }

    isp = .{
        .ready = true,
        .comp = comp,
        .in_port = in_rep.port_handle,
        .out_port = out_rep.port_handle,
        .in_mem_handle = in_vc,
        .in_w = in_w,
        .in_h = in_h,
        .out_w = out_w,
        .out_h = out_h,
        .in_size = in_p.buffer_size,
        .out_size = out_p.buffer_size,
        .stage = "ISP_READY",
    };
    saveHandoff();
    log_mod.logFmt("MMAL ISP : VideoCore IV HW ISP READY! BGRA {d}x{d} -> I420 {d}x{d} (comp=0x{X} in_vc=0x{X})", .{
        in_w, in_h, out_w, out_h, comp, in_vc,
    });
    return true;
}

/// Run VideoCore IV Hardware ISP (`ril.isp`): BGRA @ DMA_SNAP_ADDR -> I420 @ hw_enc.in_mem_handle in ~5ms silicon!
fn runHwIspConvert() bool {
    if (!isp.ready) return false;
    const t0 = hw.nowUs();
    submitZeroCopyBufComp(isp.comp, isp.out_port, 0x6002, hw_enc.in_mem_handle, hw_enc.in_size, 0, 0, MMAL_TIME_UNKNOWN);
    submitZeroCopyBufComp(isp.comp, isp.in_port, 0x6001, isp.in_mem_handle, isp.in_size, isp.in_size, BUF_FLAG_FRAME_END, 0);

    var in_ret = false;
    var out_ret = false;
    while ((hw.nowUs() -% t0) < 120_000) {
        if (in_ret and out_ret) {
            isp.last_us = @intCast(hw.nowUs() -% t0);
            return true;
        }
        const msg = recvMsg(15) orelse continue;
        if (msgType(msg.msgid) != MSG_DATA or msg.size < @sizeOf(MmalMsgHeader)) continue;
        const hdr: *const MmalMsgHeader = @ptrCast(@alignCast(&msg.data[0]));
        if (hdr.mtype == MMAL_MSG_TYPE_BUFFER_TO_HOST and msg.size >= 160) {
            const bm: *const MmalMsgBufferFromHost = @ptrCast(@alignCast(&msg.data[0]));
            if (bm.drvbuf.port_handle == isp.in_port) {
                in_ret = true;
            } else if (bm.drvbuf.port_handle == isp.out_port) {
                if ((bm.buffer_header.flags & 0x400) != 0) {
                    isp.stage = "isp_tx_err";
                    isp.ready = false;
                    return false;
                }
                out_ret = true;
            }
        }
    }
    isp.stage = "isp_timeout";
    isp.ready = false;
    return false;
}

/// Request an immediate H.264 IDR Keyframe (e.g. when a new Safari or ffplay viewer connects!).
pub fn requestKeyframe() void {
    if (!hw_enc.ready or !hw_enc.is_h264) return;
    _ = mmalPortParamSetU32(hw_enc.comp, hw_enc.out_port, MMAL_PARAM_VIDEO_REQUEST_I_FRAME, 1);
}

/// Encode ONE live framebuffer frame through VideoCore IV silicon!
/// Thread-safe via `vchiq_lock` so Core 3 live streaming and Core 0 SSH tests never race!
/// Copies encoded H.264 NAL units (or JPEG JFIF) into `out_dst` and returns byte count.
pub fn encodeFrame(fb_arm: usize, fb_w: u32, fb_h: u32, fb_pitch_px: u32, out_dst: []u8) ?usize {
    return encodeFrameEx(fb_arm, fb_w, fb_h, fb_pitch_px, out_dst, false, null);
}

pub fn encodeFrameEx(fb_arm: usize, fb_w: u32, fb_h: u32, fb_pitch_px: u32, out_dst: []u8, force_idr: bool, source_epoch: ?u32) ?usize {
    acquireVchiqLock();
    defer releaseVchiqLock();
    if (source_epoch) |epoch| {
        if (@atomicLoad(u32, &fb_epoch, .acquire) != epoch) return null;
    }
    if (!hw_enc.ready) return null;
    if (force_idr and hw_enc.is_h264) {
        _ = mmalPortParamSetU32(hw_enc.comp, hw_enc.out_port, MMAL_PARAM_VIDEO_REQUEST_I_FRAME, 1);
    }
    const t0 = hw.nowUs();

    // 1. Try ZERO-CPU VideoCore IV Hardware ISP (`ril.isp`: BGRA @ DMA_SNAP_ADDR -> I420 @ hw_enc.in_mem_handle)!
    // The ISP takes a 32-pixel-aligned stride and crops to the visible
    // area. The snapshot import fits at most a padded 1920x1088 source.
    var isp_ok = false;
    if (hw.IS_ARMV7 and hw_enc.in_is_i420 and fb_w > 0 and fb_w <= 1920 and fb_h > 0 and fb_h <= 1080 and fb_pitch_px == (fb_w + 31) & ~@as(u32, 31)) {
        if (initHwIsp(fb_w, fb_h, hw_enc.width, hw_enc.height)) {
            const snap_fb = dmaSnapshotFb(fb_arm, fb_pitch_px * 4 * fb_h, false);
            if (snap_fb == DMA_SNAP_ADDR) {
                isp_ok = runHwIspConvert();
            }
        }
    }
    if (!isp_ok) {
        const snap_fb = dmaSnapshotFb(fb_arm, fb_pitch_px * 4 * fb_h, true);
        if (hw_enc.in_is_i420) {
            convertFbToI420(snap_fb, fb_w, fb_h, fb_pitch_px, hw_enc.in_arm, hw_enc.aligned_w, hw_enc.aligned_h, hw_enc.width, hw_enc.height);
            if (hw_enc.in_arm == CACHED_I420_ADDR) {
                dcacheCleanRange(CACHED_I420_ADDR, (hw_enc.aligned_w * hw_enc.aligned_h * 3) / 2);
            }
        } else {
            copyFbToBgra(snap_fb, fb_w, fb_h, fb_pitch_px, hw_enc.in_arm, hw_enc.aligned_w, hw_enc.width, hw_enc.height);
        }
    }
    hw.dsb();
    const t_yuv = hw.nowUs();

    // 2. Submit Output buffer (if not already queued on VPU)
    if (!hw_enc.out_submitted) {
        submitZeroCopyBuf(hw_enc.out_port, 0x5002, hw_enc.out_mem_handle, hw_enc.out_size, 0, 0, MMAL_TIME_UNKNOWN);
        hw_enc.out_submitted = true;
    }

    // 3. Submit Input buffer with frame data!
    const in_len: u32 = if (hw_enc.in_is_i420)
        (hw_enc.aligned_w * hw_enc.aligned_h * 3) / 2
    else
        hw_enc.aligned_w * hw_enc.aligned_h * 4;
    const in_flags: u32 = BUF_FLAG_FRAME_END;
    submitZeroCopyBuf(hw_enc.in_port, 0x5001, hw_enc.in_mem_handle, hw_enc.in_size, in_len, in_flags, hw_enc.pts_us);
    hw_enc.pts_us += 1_000_000 / nominalFps(hw_enc.width, hw_enc.height);

    // 4. Collect BUFFER_TO_HOST replies (accumulate SPS/PPS CONFIG + IDR/P-frame into out_dst!)
    var in_returned = false;
    var total_out: usize = 0;
    var got_frame = false;
    var last_flags: u32 = 0;
    var had_config = false;

    const limit_us: u64 = 400_000;
    while ((hw.nowUs() -% t0) < limit_us) {
        if (in_returned and got_frame) break;
        const msg = recvMsg(20) orelse continue;
        if (msgType(msg.msgid) != MSG_DATA or msg.size < @sizeOf(MmalMsgHeader)) continue;
        const hdr: *const MmalMsgHeader = @ptrCast(@alignCast(&msg.data[0]));
        if (hdr.mtype == MMAL_MSG_TYPE_EVENT_TO_HOST and msg.size >= 40) {
            continue;
        }
        if (hdr.mtype == MMAL_MSG_TYPE_BUFFER_TO_HOST and msg.size >= 160) {
            const bm: *const MmalMsgBufferFromHost = @ptrCast(@alignCast(&msg.data[0]));
            if (bm.drvbuf.port_handle == hw_enc.in_port) {
                in_returned = true;
            } else if (bm.drvbuf.port_handle == hw_enc.out_port) {
                hw_enc.out_submitted = false;
                const len: usize = bm.buffer_header.length;
                const off: usize = bm.buffer_header.offset;
                last_flags = bm.buffer_header.flags;
                hw.dsb();
                const start_pos = total_out;
                if (bm.payload_in_message > 0 and bm.payload_in_message <= 128 and total_out + bm.payload_in_message <= out_dst.len) {
                    const ilen: usize = bm.payload_in_message;
                    @memcpy(out_dst[total_out .. total_out + ilen], bm.short_data[0..ilen]);
                    total_out += ilen;
                } else if (len > 0 and total_out + len <= out_dst.len and off + len <= hw_enc.out_size) {
                    // The MMAL output sits in uncached GPU memory. Read
                    // aligned words instead of paying a bus trip per byte.
                    const src: [*]const volatile u8 = @ptrFromInt(hw_enc.out_arm + off);
                    var copied: usize = 0;
                    if ((hw_enc.out_arm + off) % 4 == 0) {
                        const words: [*]const volatile u32 = @ptrCast(@alignCast(src));
                        while (len - copied >= 4) : (copied += 4) {
                            std.mem.writeInt(u32, out_dst[total_out + copied ..][0..4], words[copied / 4], .little);
                        }
                    }
                    while (copied < len) : (copied += 1) out_dst[total_out + copied] = src[copied];
                    total_out += len;
                }
                if ((last_flags & 0x400) != 0) {
                    hw_enc.stage = "tx_failed_0x400";
                    return null;
                }
                // Cache SPS+PPS CONFIG bytes whenever VC4 emits them, then immediately catch the IDR frame behind it!
                if ((last_flags & BUF_FLAG_CONFIG) != 0) {
                    had_config = true;
                    const clen = @min(total_out - start_pos, hw_enc.sps_pps.len);
                    if (clen > 0) {
                        @memcpy(hw_enc.sps_pps[0..clen], out_dst[start_pos .. start_pos + clen]);
                        hw_enc.sps_pps_len = clen;
                    }
                    submitZeroCopyBuf(hw_enc.out_port, 0x5002, hw_enc.out_mem_handle, hw_enc.out_size, 0, 0, MMAL_TIME_UNKNOWN);
                    hw_enc.out_submitted = true;
                } else if (len > 0 or bm.payload_in_message > 0) {
                    if ((last_flags & BUF_FLAG_FRAME_END) != 0) {
                        got_frame = true;
                    } else {
                        submitZeroCopyBuf(hw_enc.out_port, 0x5002, hw_enc.out_mem_handle, hw_enc.out_size, 0, 0, MMAL_TIME_UNKNOWN);
                        hw_enc.out_submitted = true;
                    }
                } else {
                    submitZeroCopyBuf(hw_enc.out_port, 0x5002, hw_enc.out_mem_handle, hw_enc.out_size, 0, 0, MMAL_TIME_UNKNOWN);
                    hw_enc.out_submitted = true;
                }
            }
        }
    }

    if (!got_frame or total_out == 0) {
        hw_enc.stage = if (!in_returned) "timeout_no_in_ret" else "timeout_no_out";
        return null;
    }

    // If this is a keyframe without inline SPS/PPS prepended, prepend cached SPS/PPS so every new browser joins cleanly!
    if ((last_flags & BUF_FLAG_KEYFRAME) != 0 and !had_config and hw_enc.sps_pps_len > 0 and total_out + hw_enc.sps_pps_len <= out_dst.len) {
        // Check if out_dst doesn't already start with SPS (00 00 00 01 27/67)
        const has_sps = total_out >= 5 and out_dst[0] == 0 and out_dst[1] == 0 and out_dst[2] == 0 and out_dst[3] == 1 and ((out_dst[4] & 0x1F) == 7);
        if (!has_sps) {
            var i: usize = total_out;
            while (i > 0) : (i -= 1) {
                out_dst[i - 1 + hw_enc.sps_pps_len] = out_dst[i - 1];
            }
            @memcpy(out_dst[0..hw_enc.sps_pps_len], hw_enc.sps_pps[0..hw_enc.sps_pps_len]);
            total_out += hw_enc.sps_pps_len;
        }
    }

    if (isp_ok) hw_enc.isp_frames +%= 1 else hw_enc.cpu_frames +%= 1;
    hw_enc.frames_encoded +%= 1;
    hw_enc.last_bytes = @intCast(total_out);
    const t_end = hw.nowUs();
    hw_enc.last_us = @intCast(t_end -% t0);
    hw_enc.last_yuv_us = @intCast(t_yuv -% t0);
    hw_enc.last_vc4_us = @intCast(t_end -% t_yuv);
    hw_enc.last_flags = last_flags;
    hw_enc.stage = "ENCODED_OK";
    return total_out;
}

var test_enc_buf: [512 * 1024]u8 align(32) = undefined;

/// Live SSH test command: encode the current 1920x1080 Full HD framebuffer in VideoCore IV H.264 or JPEG silicon!
pub fn runEncoderTest(is_h264: bool, fb_arm: usize, fb_w: u32, fb_h: u32, fb_pitch_px: u32, out: []u8) []const u8 {
    const dma_mask = mailbox.getDmaChannels();
    const t0 = hw.nowUs();
    const ok = initHwEncoder(is_h264, 1920, 1080, 6_000_000);
    const init_ms = (hw.nowUs() -% t0) / 1000;
    if (!ok) {
        return std.fmt.bufPrint(
            out,
            "VC4 HW {s} 1080p INIT FAILED at stage='{s}' status={d} dma_mask=0x{X:0>4} (in {d}ms)\n",
            .{ if (is_h264) "H.264" else "JPEG", hw_enc.stage, hw_enc.last_status, dma_mask, init_ms },
        ) catch out[0..0];
    }

    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "VC4 SILICON {s} FULL HD BENCHMARK ({d}x{d}, input={s}, isp={s}({d}.{d}ms), init={d}ms, free_dma_mask=0x{X:0>4}):\n",
        .{ if (is_h264) "H.264" else "JPEG", hw_enc.width, hw_enc.height, if (hw_enc.in_is_i420) "I420" else "BGRA", isp.stage, isp.last_us / 1000, (isp.last_us % 1000) / 100, init_ms, dma_mask },
    ) catch return out[0..0];
    pos += hdr.len;

    var f: u32 = 0;
    while (f < 5) : (f += 1) {
        const n = encodeFrame(fb_arm, fb_w, fb_h, fb_pitch_px, &test_enc_buf) orelse {
            const err = std.fmt.bufPrint(out[pos..], "  Frame #{d}: FAILED at stage='{s}'\n", .{ f + 1, hw_enc.stage }) catch break;
            pos += err.len;
            break;
        };
        var hex_buf: [64]u8 = @splat(0);
        var hp: usize = 0;
        const show = @min(n, 12);
        for (0..show) |i| {
            const s = std.fmt.bufPrint(hex_buf[hp..], "{X:0>2} ", .{test_enc_buf[i]}) catch break;
            hp += s.len;
        }
        const line = std.fmt.bufPrint(
            out[pos..],
            "  Frame #{d}: {d:>6} B in {d:>2}.{d} ms (yuv={d}.{d}ms vc4={d}.{d}ms) | fl=0x{X:0>4} | {s}\n",
            .{
                hw_enc.frames_encoded,
                n,
                hw_enc.last_us / 1000,
                (hw_enc.last_us % 1000) / 100,
                hw_enc.last_yuv_us / 1000,
                (hw_enc.last_yuv_us % 1000) / 100,
                hw_enc.last_vc4_us / 1000,
                (hw_enc.last_vc4_us % 1000) / 100,
                hw_enc.last_flags,
                hex_buf[0..hp],
            },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

pub fn formatInfo(out: []u8) []const u8 {
    return std.fmt.bufPrint(
        out,
        "VCHIQ   : init={s} conn={s} mmal={s} mbox=0x{X} master_init={d} rx_msgs={d} last_id=0x{X:0>8} ({s})\n" ++
            "ARENA   : bus=0x{X:0>8} arm=0x{X:0>8} tx_pos={d} rx_pos={d}\n" ++
            "MMAL    : port {d}->{d} peer_ver={d} | MMAL v{d}.{d} (min={d})\n" ++
            "H.264   : ril.video_encode status={d} handle=0x{X:0>8} ports(in={d} out={d} clk={d})\n" ++
            "JPEG    : ril.image_encode status={d} handle=0x{X:0>8} ports(in={d} out={d})\n",
        .{
            if (info.inited) "YES" else "NO",
            if (info.connected) "YES" else "NO",
            if (info.mmal_open) "OPEN" else "NO",
            info.mbox_ret,
            info.master_inited,
            info.rx_msgs,
            info.last_rx_msgid,
            info.last_err,
            info.arena_bus,
            info.arena_arm,
            info.local_tx_pos,
            info.rx_pos,
            info.mmal_local_port,
            info.mmal_remote_port,
            info.mmal_peer_ver,
            info.mmal_major,
            info.mmal_minor,
            info.mmal_min,
            info.h264_status,
            info.h264_handle,
            info.h264_inputs,
            info.h264_outputs,
            info.h264_clocks,
            info.jpeg_status,
            info.jpeg_handle,
            info.jpeg_inputs,
            info.jpeg_outputs,
        },
    ) catch out[0..0];
}
