# REMOX Ideology, Mission & Demoscene RTOS Architecture

> *"Our mission is to outlast the short term, remain dedicated to service, and step in only when truly needed."*

REMOX is a clean-room, bare-metal **Demoscene Real-Time Operating System** written in freestanding Zig. Its central conviction is simple:

**Glitch-free demoscene playback and safety-critical OS design are the same engineering problem.**

A demo running at locked 50/60 Hz on 1080p or native 4K HDMI with continuous 44.1/48 kHz audio cannot tolerate a background filesystem scrub stealing the CPU, a network burst stalling VSync, a buggy shader taking down the machine, or a legacy memory allocator triggering page-fault jitter mid-frame. Only an **ultra-secure, hardware-enforced RTOS**—where silicon enforces time, memory, and privilege rules absolutely—can deliver a machine that plays demos rock-solid forever and lets developers hot-swap live code over Ethernet without fear.

---

## 1. The Four Pillars of REMOX

REMOX is organized into four distinct jurisdictions, ordered from the most immutable hardware truth at the bottom to the most dynamic creative workloads at the top:

```text
┌─────────────────────────────────────────────────────────────────────────┐
│  APPS & DEMOS (.rapp at PL0 / USR, .rms signed services)                │
│  4K/1080p V3D demos, QuickJS, REX JIT, POSIX tools — live hot-swappable │
├─────────────────────────────────────────────────────────────────────────┤
│  THE JUDGE THREAD (Priority 0 in The Matrix)    ┌─────────────────────┐ │
│  Audits budgets, traps, caps & deadlines ──────▶│    THE SIN CITY     │ │
│  every frame; never lets faults glitch A/V.     │  Quarantine:        │ │
├─────────────────────────────────────────────────│  • Rehab/Probation  │ │
│  THE MATRIX (PL1 RTOS Microkernel)              │  • Or Banish Forever│ │
│  Where the action happens: OS processes,        └─────────────────────┘ │
│  periodic time partitions, /dev/* resource managers,                    │
│  lock-free Pulses, capability handles, clean POSIX (svc #0).            │
├═════════════════════════════════════════════════════════════════════════┤
│  THE FOUNDATION (PL2 Hypervisor — Root of All)                          │
│  Stage-2 W^X walls • PM_WDOG ownership • 4-core PL2 quorum ballots •    │
│  calibrated monotonic time • Gollum flight recorder • warm resurrection │
└─────────────────────────────────────────────────────────────────────────┘
```

### Pillar I — The Foundation (PL2 Hypervisor, Root of All)

> *"Our mission is to outlast the short term, remain dedicated to service, and step in only when truly needed."*

The Foundation is the permanent bedrock running in ARMv7 Hyp mode (PL2) across all four Cortex-A7 cores ([hyp_el2.zig](../src/hyp_el2.zig), [foundation.zig](../src/foundation.zig), [foundation_policy.zig](../src/foundation_policy.zig)). Its sole purpose is **survival and invariant enforcement**:

- **Outlast the short term:** Demos, desktop shells, drivers, and even The Matrix itself are transient—they can be hot-reloaded, upgraded, or restarted. The Foundation endures across live reloads, retaining its vault, Stage-2 walls, and [Gollum](../src/gollum.zig) flight-recorder epoch.
- **Remain dedicated to service:** Every physical core has an independent PL2 representative that monitors progress, verifies hardware-backed liveness reports (`HVC`), and maintains a calibrated monotonic clock and hardware watchdog (`PM_WDOG`) sealed read-only to PL1.
- **Step in only when truly needed:** When The Matrix and its processes behave, The Foundation is completely invisible—zero interference, zero policy noise. It intervenes *only* when a hard silicon boundary is breached (Stage-2 W^X or vault abort), a core stalls past its deadline, or a 3-of-4 PL2 quorum ballot commands isolation or resurrection.
- **Strict law of minimalism:** POSIX, filesystems, graphics, networking, and demos **never** enter PL2. The smaller and simpler The Foundation stays, the longer it outlives everything built above it.

### Pillar II — The Matrix (PL1 Real-Time Microkernel)

Above The Foundation sits **The Matrix**, where the action happens through OS processes.

- The Matrix is kept compact (~525 KB resident Pi 2 core) while heavy subsystems (`desktop.rms`, `tvcal.rms`, `scenes.rms`, `quickjs.rms`, `nexus7.rms`) live on [REMOXFS v3](remoxfs3.md) as **Ed25519-signed disk services** ([matrix-services.md](matrix-services.md)).
- It provides deterministic scheduling, MMU domain isolation, capability-checked IPC, hardware device arbitration, and clean modern POSIX `svc #0` syscalls.
- Because it sits *above* The Foundation, The Matrix can be patched or delta-updated live over Ethernet without surrendering hardware survival guarantees.

### Pillar III — The Judge Thread (Priority 0 Enforcer)

Watching over all processes inside The Matrix is **The Judge Thread**:

- Runs at **Priority 0**—permanently above normal applications, scripts, and background I/O under every scheduler policy.
- Audits every process continuously against objective rules enforced by hardware counters and MMU traps:
  - **Execution budgets** (periodic time slices and WCET fuses)
  - **Memory boundaries** (ARMv7 USR MMU domains, Stage-2 W^X, confused-deputy syscall pointer checks)
  - **Capability discipline** (a process may only use device handles, memory regions, and syscalls explicitly granted to it)
  - **Deadline & output integrity** (ensuring hung renderers or wild values never corrupt HDMI timing or stall audio DMA)
- When a process breaks the law, The Judge Thread immediately removes it from live scheduling and sends it to **The Sin City**—before a single audio sample drops or a display frame tears.

### Pillar IV — The Sin City (Rehabilitation or Permanent Banishment)

The Sin City is **not** merely a dead-end crash screen. It is a quarantined jurisdiction with two distinct outcomes:

1. **Immediate Containment (Always First)**
   - Live hardware outputs (display leases, V3D command queues, audio streams) are detached cleanly and replaced with safe deterministic defaults so the rest of the system never glitches.
   - Real-time priority is revoked; the exact crime, fault address, PC/LR/CPSR, and Gollum telemetry are logged for inspection over SSH or on-screen diagnostics.

2. **Willing to Be Fixed — Rehabilitation & Probation**
   - A misbehaving process or service is given a path back into The Matrix if it cooperates with recovery:
     - **Clean checkpoint / restart contract:** Cooperative services that honor a clean reset or state handoff (such as the `N7STATE1` live-update contract for `nexus7.rms`) can be restarted cleanly from a known-good state.
     - **Live repair over Ethernet:** A developer can fix the bug and hot-upload a new `.rapp` (~30 ms) or signed `.rms` service; the repaired build replaces the quarantined image and clears its record.
     - **Probation:** A rehabilitated process re-enters The Matrix with an incremented strike count and tightened monitoring until it proves stable across consecutive frames.

3. **Refuses to Be Fixed — Permanent Banishment**
   - If a process repeats its offense (`strikes >= max`), ignores containment, lacks a valid recovery path, or commits an unforgivable security violation (such as probing outside its MMU domain, forging kernel pointers in `svc #0`, or attacking Stage-2 permissions—like [rogue_exploit.zig](../apps/rogue_exploit.zig)):
     - Its CPU context and stack are zeroed.
     - All capability handles and its sandbox slot are permanently revoked.
     - Its image hash is blacklisted from respawning until replaced by a fixed, trusted build.

---

## 2. Architectural Lineage: Best Ideas, Not Copies

REMOX deliberately synthesizes the strongest ideas from **INTEGRITY-178B**, **QNX Neutrino**, and **POSIX**—adapting them for a bare-metal Raspberry Pi demoscene machine while refusing to repeat historical mistakes.

### From INTEGRITY-178B (Avionics Separation Kernel & Determinism)

| Principle | How REMOX Applies It |
| :--- | :--- |
| **Strict Space Partitioning** | Hardware-enforced memory isolation: PL2 Stage-2 W^X walls protect The Foundation vault, kernel `.text`/`.rodata`, and `PM_WDOG`; PL1 MMU domains isolate PL0 `.rapp` sandboxes (moving toward split RX/RW user mappings). |
| **Periodic Time Partitioning (ARINC 653)** | Real-time workloads need *repeating per-frame budgets* (`period_us`, `budget_us`), not only cumulative lifetime limits. An overrunning task is throttled until the next frame so audio, HVS scanout, and USB HID never starve; chronic overrunners face The Judge. |
| **Static Provisioning & Zero Kernel Heap** | Core kernel tables, stacks, mailboxes, Gollum rings, and DMA buffers are statically sized and aligned upfront. Zero `malloc` in critical paths means zero fragmentation and bounded worst-case execution time (WCET). |
| **Capability Objects ("Connections")** | Processes receive explicit typed capabilities (`CAP_STDOUT`, `CAP_CLOCK`, `CAP_DISPLAY`, `CAP_V3D`, `CAP_AUDIO`, `CAP_FS_RO`, `CAP_RT_PRIO`) rather than ambient privilege. |
| **Lock-Free Sampling & Queuing Ports** | Core 0 (Display/HVS), Core 1 (Compute/HID/Net-RX), and Core 2 (Audio DSP) exchange frames, audio blocks, and input events over cache-aligned lock-free SPSC rings—eliminating global lock stalls on the A/V path. |

### From QNX Neutrino (Microkernel Modularity & Microsecond Reactivity)

| Principle | How REMOX Applies It |
| :--- | :--- |
| **Tiny Resident Core + Out-of-Kernel Services** | Keep the resident Pi 2 kernel lean (~525 KB) and push desktop, TV calibration, 3D scenes, QuickJS, and demo players into signed disk services (`.rms`) and isolated PL0 apps (`.rapp`). |
| **Path-Addressed Resource Managers (`/dev/*`)** | Unify hardware services and REMOXFS v3 behind one clean file-descriptor namespace (`/dev/vsync`, `/dev/display0`, `/dev/v3d0`, `/dev/audio0`, `/dev/input0`, `/dev/console`, `/dev/null`, `/usr/...`) instead of proliferating ad-hoc syscalls. |
| **Non-Blocking Pulses** | Deliver hardware events (HVS VSync flip, audio ring low-water, USB key/mouse packets) as tiny non-blocking pulses that wake blocked processes in microseconds—eliminating wasteful `usleep` polling loops. |
| **Priority Inheritance** | When a high-priority audio or render thread waits on a shared resource manager (e.g., loading an asset from REMOXFS v3), the server temporarily inherits its priority so low-priority background work (`fs-scrub`, SSH) cannot cause priority inversion. |
| **High-Availability Manager (HAM)** | Combined with The Judge Thread & Sin City, faulted services are cleaned up and restarted cleanly without tearing down HDMI scanout, audio DMA, or Ethernet recovery. |

---

## 3. Clean Modern POSIX Support (Without 1970s Mistakes)

REMOX supports **real POSIX interfaces** over ARMv7 EABI `svc #0` so Zig, C, Rust, and portable demoscene engines run naturally—without turning REMOX into a clone of legacy Unix.

### POSIX Subset We Embrace

- **Unified File Descriptors & VFS:** `open`, `openat`, `close`, `read`, `write`, `pread`, `lseek`, `fstat`, `stat`, `getdents`, `ioctl` — backed uniformly by REMOXFS v3 and QNX-style `/dev/*` resource managers, with per-FD capability rights.
- **Drift-Free Real-Time Clocks:** `clock_gettime(CLOCK_MONOTONIC / CLOCK_REALTIME)` and `clock_nanosleep(TIMER_ABSTIME)` so 50/60 Hz demo loops lock to exact absolute timestamps instead of drifting with relative `usleep`.
- **Event-Driven Multiplexing:** `poll()` across device FDs (`/dev/vsync`, `/dev/audio0`, `/dev/input0`), pipes, and sockets—driven by QNX-style pulses under the hood.
- **Deterministic Process & Shared Memory Control:** `posix_spawn`, `waitpid`, `getpid`, `exit`, `sched_yield`, `sched_getcpu`, `sched_setscheduler` (capped by process capabilities), bounded W^X `mmap` inside pre-provisioned regions, capability-gated `shm_open` for zero-copy frame/audio buffers, and priority-inheritance `futex` synchronization.

### Legacy POSIX Mistakes We Deliberately Reject

| Legacy POSIX Feature | Why REMOX Rejects It | REMOX Alternative |
| :--- | :--- | :--- |
| **`fork()` + Copy-on-Write** | CoW page faults introduce unpredictable multi-millisecond latency spikes mid-demo and break static memory accounting. | `posix_spawn` into a statically provisioned, clean sandbox domain. |
| **`sbrk()`, Overcommit & Swap** | Memory overcommit causes silent OOM failures and non-deterministic latency. | Explicit static partition memory bounds verified at load time. |
| **Async Signal Stack Hijacking** (`SIGALRM`, `SIGUSR1`) | Async signal handlers corrupt reentrancy, complicate locking, and create subtle race conditions. | Synchronous `poll()` + QNX Pulses on event FDs; hardware faults go directly to The Judge Thread & Sin City. |
| **Ambient `root` Privilege** | A single root bug bypasses every boundary in the OS. | Explicit capability handles + hardware-sealed PL2 Foundation that *no* PL1/PL0 code can pierce. |

---

## 4. The Four Seasons — Demoscene Real-Time Contract

Every design decision in REMOX is measured against real Raspberry Pi silicon (BCM2836 Quad-Core Cortex-A7 + 12-QPU VideoCore IV + HVS + BCM DMA). Each physical Cortex-A7 core runs inside its own hardware Stage-2 world (**The Four Seasons**, `VMID 1..4`):

| Season / Unit | VMID | Dedicated Role in the Show | Hard Guarantee |
| :--- | :---: | :--- | :--- |
| **Spring — Core 0 (`OS-0`)** | `1` | Display leases, HVS scanout & VSync, V3D control lists, desktop compositor, TCP/IPv6/SSH/mDNS | Tear-free HVS flip confirmation; sole owner of HVS/PV2/V3D/RNG MMIO |
| **Summer — Core 1 (`OS-1`)** | `2` | High-priority USB HID cursor & Ethernet RX workers, V3D geometry prep, PL0 `.rapp` sandboxes | Sub-millisecond cursor/input feel; user sandboxes split W^X & fenced |
| **Autumn — Core 2 (`OS-2`)** | `3` | Dedicated 250 Hz HDMI MAI DMA audio mixer (44.1/48 kHz) & REMOXFS v3 storage I/O | Audio never starves even across live demo service swaps; USB/Display fenced RO |
| **Winter — Core 3 (`OS-3`)** | `4` | PL1 recovery worker & live H.264/AAC HLS streamer; PL2 representative coordinates quorum ballots | Independent observation & recovery even if Spring (Core 0) hangs |
| **VideoCore IV (12 QPUs)** | — | Hardware tile binning & pixel shading (1080p60 / native 4K30) | Bounded GPU watchdog; clean fault recovery on stall |

### Non-Negotiable Engineering Rules

1. **Hardware enforces what code promises:** Never rely on polite apps; rely on Stage-2 W^X, MMU domains, hardware timers, and CRC32C/Ed25519 verification.
2. **Real silicon is the source of truth:** QEMU (`tools/test-hyp.py`) catches PL2/Stage-2 regressions quickly, but display timing, HVS scanout, V3D, audio DMA, LAN9514, and watchdog resets are always validated on physical Raspberry Pi hardware.
3. **Live iteration without fear:** Apps hot-install in ~30 ms, signed services update cleanly from REMOXFS v3, and kernel updates use LZ4 XOR deltas with a 15-second hardware watchdog safety net.
4. **Honest telemetry over guesswork:** Record exact microsecond runtime (Blink), context-switch traces (kSTEP), HVS flip counts, and Gollum PC samples—never claim a guarantee that has not been measured.

---

## 5. Architecture Ledger: Today vs. Roadmap

### Already Built & Verified on Silicon & 4-Core QEMU Hyp

- **The Foundation (PL2 Hyp — ABI v2, 9.8 KiB total PL2 footprint):**
  - **Sealed Foundation Code (`.foundation_text`):** EL2 vectors and hypervisor handlers sit in dedicated 4 KiB-aligned pages (`~6.0 KiB`) sealed **`S2AP=0, XN=1`** in Stage-2—physically unreadable and unexecutable from PL1/PL0.
  - **The Four Seasons (`VMID 1..4`) & Hardware MMIO Fences:** Each Cortex-A7 core runs inside its own hardware Stage-2 `VTTBR` world (**Spring** `VMID 1`, **Summer** `VMID 2`, **Autumn** `VMID 3`, **Winter** `VMID 4`) with dedicated peripheral ownership (`PM_WDOG` RO on all four; `RNG`, `HVS`, `PV2`, `V3D` RO outside Spring; `USB` RO in Autumn & Winter).
  - **Zero RWX Anywhere (Strict Split W^X for `.rapp` PL0 Sandboxes):** All 8 × 1 MiB app slots start `RW+XN`; `HVC #0xF007` seals installed code + exit trampoline page 255 as `RO+RX` while keeping `.data`/`.bss`/stack strictly `RW+XN`, and disarms execute before Sin City wipes.
  - **Zero-Cooperation PL2 Core 0 Resurrection (`HVC #0xF009`):** Write-once latched recovery trampoline; when 3-of-4 PL2 ballots accept a Matrix 0 restart, Core 0's next un-maskable 50 Hz `CNTHP` FIQ redirects `ELR_hyp`/`SPSR_hyp` directly into recovery—even if Core 0 hung with `cpsid aif`.
  - **Sealed Key Vault & TOCTOU-Free Measured `RX` Gate (`HVC #0xF008` / `HVC #0xF006`):** Pure-u32 GPR-only SHA-256 & HMAC-SHA256 ([foundation_crypto.zig](../src/foundation_crypto.zig)), 256-bit key sealed in `S2AP=0` vault memory (seeded from BCM HW RNG in EL2), challenge-response hardware attestation, and Stage-2 RO SHA-256 measurement of `.rms` services before flipping `.text` to `RX`.
  - **Versioned Portable Core:** [foundation_abi.zig](../src/foundation_abi.zig), [foundation_policy.zig](../src/foundation_policy.zig), [foundation_crypto.zig](../src/foundation_crypto.zig), [gollum.zig](../src/gollum.zig), and automated 4-core QEMU + VFP/size budget checks ([foundation-audit.md](foundation-audit.md)).
- **The Matrix & Signed Services:** 525 KB compact Pi 2 kernel, Ed25519-signed `.rms` disk services (`desktop`, `tvcal`, `scenes`, `quickjs`, `nexus7`), `N7STATE1` live frame-preserving service swaps, and LZ4 XOR kernel deltas ([matrix-services.md](matrix-services.md)).
- **Transactional Storage (Pure REMOXFS v3):** Legacy REMOXFS v1/v2 has been retired. Native 64-bit [REMOXFS v3](remoxfs3.md) ([remoxfs.zig](../src/remoxfs.zig)) provides alternating roots, 256 KiB CRC32 records, resumable uploads, zero-copy snapshots, background `fs-scrub`, and `.rpg`/`.prg` packages (with a minimal read-only `RMXBRG03` locator for previously migrated SD cards).
- **Native 4K & 1080p60 Hardware Graphics:** Direct 12-QPU VideoCore IV driver, tear-free HVS scanout confirmation, native `3840×2160 @ 30 Hz` desktop, `torus4k-live`, and `rgb4k` ([torus4k.md](torus4k.md)).
- **Phase A, B & C of The Matrix (Complete Demoscene POSIX Runtime, Periodic Partitions, Pulses, PI Mutexes, Hardware-Isolated SHM & Sin City Tribunal):**
  - **Unified POSIX VFS & `/dev/*` Resource Managers** ([posix_vfs.zig](../src/posix_vfs.zig)): Per-process static capability-bearing FD tables (`open`, `close`, `read`, `write`, `lseek`, `fstat`, `poll`, `clock_gettime`, drift-free `clock_nanosleep(TIMER_ABSTIME)`) over ARMv7 `svc #0` with confused-deputy sandbox + W^X validation and traversal rejection (`EACCES`). Devices: `/dev/null`, `/dev/zero`, `/dev/console`, `/dev/vsync`, `/dev/clock`, `/dev/urandom`, `/dev/input0`, `/dev/display0`, `/dev/pulse`, `/dev/audio0` (44.1 kHz stereo PCM ring into Core 2 HDMI MAI DMA), and `/dev/v3d0` (12-QPU telemetry), plus read-only REMOXFS v3 files.
  - **INTEGRITY-178B & QNX Real-Time Primitives** ([rt_partition.zig](../src/rt_partition.zig)): Repeating periodic time partitions (`SYS_SET_PARTITION`), non-blocking 16-byte QNX Pulses (`SYS_PULSE_SEND` + `/dev/pulse` + VSync broadcast into `poll()`), and Priority Inheritance mutexes (`SYS_PI_MUTEX` with automatic exit/Sin City lock release).
  - **Deterministic Process Lifecycle & Zero-Copy Hardware SHM** ([posix_shm.zig](../src/posix_shm.zig), [mmu.zig](../src/mmu.zig)): `posix_spawn` + `waitpid` (no `fork()` CoW) and `shm_open` + bounded W^X `mmap`/`munmap` backed by 4 × 1 MiB hardware MMU Domains `9..12` (`DESC_XN` + Stage-2 `S2_XN`, `PROT_EXEC` rejected `-13`). Verified live on Pi 2B across two isolated USR domains by [posix_rtos.zig](../apps/posix_rtos.zig) + [posix_child.zig](../apps/posix_child.zig) (`12/12 ALL PASSED`).
  - **The Judge Thread's Sin City Jurisdiction** ([sin_city.zig](../src/sin_city.zig)): Recoverable faults (`WCET_OVERRUN`) enter **Probation** with tightened budgets up to 3 strikes (`rehab <name>`), while security attackers (`MMU_DOMAIN_FAULT`, etc.) and 3-strike repeat offenders are **Banished Forever** by `(name, CRC32)` until redeemed by uploading a repaired build.

### Next Horizons

- Migrate PL0 display apps (`torus4k`, `rgb4k`) onto `/dev/display0` + `/dev/pulse` VSync wakeups.
- Add authenticated SSH client public-key verification and authenticated REMO-NET control so REMOX can safely operate beyond isolated development LANs.
- Port The Foundation's thin hardware adapter to BCM2711/BCM2712 (Pi 4 / Pi 5, AArch64 EL2 + hardware `CRC32C` + IOMMU/DMA fencing).

---

## 6. References & Prior Art

REMOX is a clean-room implementation, not a derivative of any proprietary OS or Unix distribution. The following specifications, architectures, and papers directly inform its design:

### Real-Time & Separation-Kernel Operating Systems

- **QNX Neutrino RTOS Architecture** — Microkernel IPC (`MsgSend`/`MsgReceive`/`MsgReply`), non-blocking Pulses, path-addressed Resource Managers, Priority Inheritance, Adaptive Partitioning, and High-Availability Manager (HAM).
  - BlackBerry QNX, *QNX Neutrino RTOS System Architecture*: https://www.qnx.com/developers/docs/
- **Green Hills INTEGRITY-178B & INTEGRITY-178 tuMP** — DO-178B/C Level A and Common Criteria EAL6+ High Robustness separation kernel, static memory/object provisioning, capability connections, and deterministic multicore time/space partitioning.
  - Green Hills Software, *INTEGRITY-178 tuMP RTOS*: https://www.ghs.com/products/safety_critical/integrity-do-178b.html
- **ARINC 653 (Avionics Application Standard Software Interface)** — Time and space partitioning, major/minor frame schedules, sampling & queuing ports, and health monitoring (HM) tables.
  - SAE ITC / ARINC 653 Series (*Part 1: Required Services*; *Part 2: Extended Services*).
- **RTCA DO-178C / EUROCAE ED-12C** — Software considerations in airborne systems and equipment certification (traceability, deterministic WCET, freedom from unintended behavior).
- **John Rushby, "Design and Verification of Secure Systems" (SOSP 1981)** — Foundational paper defining the *separation kernel* model behind modern hypervisor/partition isolation.
- **seL4 Microkernel** — Capability-based access control, static memory retyping, and formally verified isolation boundaries.
  - The seL4 Foundation: https://sel4.systems/

### POSIX & Capability-Oriented Systems

- **POSIX.1-2024 (IEEE Std 1003.1-2024 / The Open Group Base Specifications Issue 8)** — Standard interfaces for file descriptors, `openat`, `clock_gettime`, `clock_nanosleep`, `poll`, `posix_spawn`, `mmap`, `shm_open`, and real-time scheduling (`SCHED_FIFO`/`SCHED_RR`).
  - The Open Group: https://pubs.opengroup.org/onlinepubs/9799919799/
- **POSIX.1b / IEEE Std 1003.1b (Real-Time Extensions)** — High-resolution monotonic clocks, timers, priority scheduling, and shared memory objects.
- **Capsicum (Watson et al., USENIX Security 2010)** — Practical capability-mode sandboxing and per-file-descriptor capability rights layered cleanly onto POSIX.
  - FreeBSD Capsicum: https://www.cl.cam.ac.uk/research/security/capsicum/
- **Plan 9 from Bell Labs (Pike et al., 1995)** — Uniform file-namespace abstraction for devices, graphics, and services.
- **Baumann et al., "The Multikernel: A New OS Architecture for Scalable Multicore Systems" (SOSP 2009 / Barrelfish)** — Inspiration for REMOX's per-core OS instances (`OS-0..OS-3`) communicating via explicit messages rather than global shared mutable kernel state.
- **ZFS (Bonwick & Moore, Sun Microsystems)** — End-to-end checksummed copy-on-write storage, alternating uberblocks, and online scrubbing that inspired [REMOXFS v3](remoxfs3.md).

### Hardware Architecture & Silicon References

- **ARM Architecture Reference Manual, ARMv7-A and ARMv7-R Edition (ARM DDI 0406C)** — ARMv7 Virtualization Extensions (`HYP` mode / PL2), Large Physical Address Extension (LPAE) Stage-2 translation tables, Generic Timer (`CNTHP`/`CNTP`), and Memory Management Domains (`DACR`).
- **Broadcom BCM2835 / BCM2836 ARM Peripherals & VideoCore IV 3D Architecture Reference Guide** — Hardware Video Scaler (HVS), PixelValve, HDMI MAI audio DMA, `PM_WDOG`, BCM Hardware RNG, and 12-QPU Tile Binning/Rendering Control Lists.

