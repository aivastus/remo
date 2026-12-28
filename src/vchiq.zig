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
const MMAL_MAGIC: u32 = mmalFourcc('m', 'm', 'a', 'l');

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

// MMAL Binary RPC Structures (mmal-msg.h)
const MMAL_MSG_TYPE_GET_VERSION: u32 = 3;
const MMAL_MSG_TYPE_COMPONENT_CREATE: u32 = 4;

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

comptime {
    if (@sizeOf(VchiqHeader) != 8) @compileError("VchiqHeader must be 8 bytes");
    if (@sizeOf(VchiqOpenPayload) != 12) @compileError("VchiqOpenPayload must be 12 bytes");
    if (@sizeOf(VchiqSharedState) != 372) @compileError("VchiqSharedState ABI mismatch");
    if (@sizeOf(VchiqSlotZero) != 1288) @compileError("VchiqSlotZero ABI mismatch");
    if (@sizeOf(MmalMsgHeader) != 24) @compileError("MmalMsgHeader must be 24 bytes");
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
        hw.delayUs(100);
    }
    return null;
}

// Persistent hot-reload handoff block in untouched high RAM (0x07F0_0000, above staging & sandboxes, below vc_mem!)
// Allows hot-reloaded kernels to seamlessly re-attach to VideoCore IV's already-initialized VCHIQ slot ring!
const VCHIQ_HANDOFF_ADDR: usize = 0x07F0_0000;
const VCHIQ_HANDOFF_MAGIC: u32 = 0x5643_4831; // "VCH1"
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
    pad: i16,
};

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
    hw.dsb();
    h.magic = VCHIQ_HANDOFF_MAGIC;
    hw.dsb();
}

fn tryRestoreHandoff() bool {
    if (!hw.IS_ARMV7) return false;
    const h: *const volatile VchiqHandoff = @ptrFromInt(VCHIQ_HANDOFF_ADDR);
    if (h.magic != VCHIQ_HANDOFF_MAGIC or h.arena_bus == 0) return false;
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
    log_mod.logFmt("VCHIQ    : Re-attached live VCHIQ+MMAL across hot-reload! bus=0x{X:0>8} tx={d} rx={d} port={d}->{d}", .{
        info.arena_bus, info.local_tx_pos, info.rx_pos, info.mmal_local_port, info.mmal_remote_port,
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

    // 5. Instantiate VideoCore IV Hardware H.264 Encoder (`ril.video_encode`) & Hardware JPEG Encoder (`ril.image_encode`)!
    {
        var req: MmalMsgComponentCreate = std.mem.zeroes(MmalMsgComponentCreate);
        req.h.magic = MMAL_MAGIC;
        req.h.mtype = MMAL_MSG_TYPE_COMPONENT_CREATE;
        req.h.context = 0x1002;
        req.client_component = 1;
        const cname = "ril.video_encode";
        @memcpy(req.name[0..cname.len], cname);
        req.pid = 0;
        _ = sendMsg(makeMsg(MSG_DATA, info.mmal_local_port, info.mmal_remote_port), std.mem.asBytes(&req));

        var tries: u32 = 0;
        while (tries < 8) : (tries += 1) {
            const msg = recvMsg(500) orelse break;
            if (msgType(msg.msgid) == MSG_DATA and msg.size >= @sizeOf(MmalMsgComponentCreateReply)) {
                const rep: *const MmalMsgComponentCreateReply = @ptrCast(@alignCast(&msg.data[0]));
                if (rep.h.mtype == MMAL_MSG_TYPE_COMPONENT_CREATE) {
                    info.h264_status = rep.status;
                    info.h264_handle = rep.component_handle;
                    info.h264_inputs = rep.input_num;
                    info.h264_outputs = rep.output_num;
                    info.h264_clocks = rep.clock_num;
                    log_mod.logFmt("MMAL H264: ril.video_encode CREATED! status={d} handle=0x{X:0>8} in={d} out={d} clk={d}!", .{
                        info.h264_status, info.h264_handle, info.h264_inputs, info.h264_outputs, info.h264_clocks,
                    });
                    break;
                }
            }
        }
    }

    {
        var req: MmalMsgComponentCreate = std.mem.zeroes(MmalMsgComponentCreate);
        req.h.magic = MMAL_MAGIC;
        req.h.mtype = MMAL_MSG_TYPE_COMPONENT_CREATE;
        req.h.context = 0x1003;
        req.client_component = 2;
        const cname = "ril.image_encode";
        @memcpy(req.name[0..cname.len], cname);
        req.pid = 0;
        _ = sendMsg(makeMsg(MSG_DATA, info.mmal_local_port, info.mmal_remote_port), std.mem.asBytes(&req));

        var tries: u32 = 0;
        while (tries < 8) : (tries += 1) {
            const msg = recvMsg(500) orelse break;
            if (msgType(msg.msgid) == MSG_DATA and msg.size >= @sizeOf(MmalMsgComponentCreateReply)) {
                const rep: *const MmalMsgComponentCreateReply = @ptrCast(@alignCast(&msg.data[0]));
                if (rep.h.mtype == MMAL_MSG_TYPE_COMPONENT_CREATE) {
                    info.jpeg_status = rep.status;
                    info.jpeg_handle = rep.component_handle;
                    info.jpeg_inputs = rep.input_num;
                    info.jpeg_outputs = rep.output_num;
                    log_mod.logFmt("MMAL JPEG: ril.image_encode CREATED! status={d} handle=0x{X:0>8} in={d} out={d}!", .{
                        info.jpeg_status, info.jpeg_handle, info.jpeg_inputs, info.jpeg_outputs,
                    });
                    break;
                }
            }
        }
    }

    saveHandoff();
    info.last_err = "OK";
    return true;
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
