//! Portable Foundation Hypervisor ABI v2 (architecture-independent: ARMv7 PL2 & ARMv8 EL2).
//! Defines the immutable contract between The Foundation (root hypervisor) and The Matrix (guest OS).
const std = @import("std");

pub const ABI_VERSION: u32 = 2;
pub const MAGIC: [8]u8 = "RMXFN002".*;

// Hardware capability bits advertised in VaultManifest.features (Stage-2 RO to Matrix).
pub const FEAT_STAGE2_WX: u32 = 1 << 0;
pub const FEAT_PER_CORE_VMID: u32 = 1 << 1;
pub const FEAT_MMIO_FENCE: u32 = 1 << 2;
pub const FEAT_APP_SPLIT_WX: u32 = 1 << 3;
pub const FEAT_PL2_RESURRECT: u32 = 1 << 4;
pub const FEAT_SEALED_VAULT: u32 = 1 << 5;
pub const FEAT_MEASURED_EXEC: u32 = 1 << 6;
pub const FEAT_FOUNDATION_CODE_SEAL: u32 = 1 << 7;

pub const ALL_FEATURES: u32 =
    FEAT_STAGE2_WX |
    FEAT_PER_CORE_VMID |
    FEAT_MMIO_FENCE |
    FEAT_APP_SPLIT_WX |
    FEAT_PL2_RESURRECT |
    FEAT_SEALED_VAULT |
    FEAT_MEASURED_EXEC |
    FEAT_FOUNDATION_CODE_SEAL;

// Versioned HVC #imm16 call numbers.
pub const HVC_ATTEST: u32 = 0xF001;
pub const HVC_TRANSLATE: u32 = 0xF002;
pub const HVC_ARM_CNTHP: u32 = 0xF003;
pub const HVC_ARM_STAGE2: u32 = 0xF004;
pub const HVC_PROBE_MODE: u32 = 0xF005;
pub const HVC_CONTROL: u32 = 0xF006;
pub const HVC_APP_WX: u32 = 0xF007;
pub const HVC_VAULT_ATTEST: u32 = 0xF008;
pub const HVC_RESURRECT_LATCH: u32 = 0xF009;
pub const HVC_VOTE: u32 = 0xF00D;
pub const HVC_HOTLOAD_CORE0: u32 = 0xB007;
pub const HVC_HOTLOAD_PARK: u32 = 0xB008;

pub const SERVICE_ROLE_COUNT: usize = 7;
pub const APP_SLOT_COUNT: usize = 8;

/// Challenge-response hardware attestation packet for `HVC #0xF008`.
/// Caller writes 32-byte `nonce`; The Foundation computes HMAC-SHA256 inside its
/// Stage-2 NO-ACCESS key vault and writes the 32-byte `mac` back after ATS1CPR validation.
pub const AttestReq = extern struct {
    nonce: [8]u32 = @splat(0),
    mac: [8]u32 = @splat(0),
};

/// Read-only Foundation Manifest exposed in `.foundation_vault.ro` (Stage-2 S2AP=RO).
/// Strictly 32-bit word layout for Strongly-Ordered PL2 access without VFP/NEON.
pub const VaultManifest = extern struct {
    magic_lo: u32 = 0,
    magic_hi: u32 = 0,
    abi_version: u32 = 0,
    features: u32 = 0,
    foundation_code_start: u32 = 0,
    foundation_code_end: u32 = 0,
    core_vmid: [4]u32 = @splat(0),
    resurrect_entry: u32 = 0,
    resurrect_latched: u32 = 0,
    pl2_resurrections: u32 = 0,
    pl2_resurrect_pending: u32 = 0,
    vault_key_sealed: u32 = 0,
    vault_rng_source: u32 = 0, // 1 = BCM HW RNG, 2 = CNTPCT+MIDR fallback (e.g., QEMU)
    vault_attest_count: u32 = 0,
    service_measured_mask: u32 = 0,
    service_sha256: [SERVICE_ROLE_COUNT][8]u32 = @splat(@splat(0)),
    app_wx_pages: [APP_SLOT_COUNT]u32 = @splat(0),
    _reserved: [4]u32 = @splat(0),
};

pub fn magicLo() u32 {
    return std.mem.readInt(u32, MAGIC[0..4], .little);
}

pub fn magicHi() u32 {
    return std.mem.readInt(u32, MAGIC[4..8], .little);
}

test "Foundation ABI structures are strictly 32-bit aligned and bounded" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(AttestReq));
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(VaultManifest) % 4);
    try std.testing.expect(@sizeOf(VaultManifest) <= 512);
    try std.testing.expectEqual(@as(u32, 0x46584D52), magicLo()); // "RMXF"
    try std.testing.expectEqual(@as(u32, 0x3230304E), magicHi()); // "N002"
}
