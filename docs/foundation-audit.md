# The Foundation on Raspberry Pi 2

The hardware target is the BCM2836 Pi 2 with four Cortex-A7 CPUs. The Foundation owns liveness policy, ballots and watchdog renewal at PL2 (Hyp). A Matrix runs ordinary services at PL1 and schedules applications at PL0. Each physical CPU has a representative in Hyp, including the CPU whose Matrix is under review.

## Authority and failure handling

On power-up, firmware supplies the entry privilege level. REMOX sets up the Hyp vectors and per-core Hyp stacks before entering SVC, calibrates the generic counter against the BCM system timer, builds Stage 2 and starts the workers. Only after initialization can CPU 0 request normal watchdog operation. DHCP success has no bearing on the watchdog. A firmware handoff in SVC can only run the compatibility path. Check live mode and the Stage 2 mask before assuming hardware isolation.

| Path | Authority | Audit result |
| --- | --- | --- |
| Worker progress | Each PL1 worker reports through HVC. MPIDR selects its one slot. | An IRQ alone cannot refresh liveness. An odd/even generation and CRC32C cover a coherent observation. A rejected HVC cannot trigger a direct store into the sealed page. |
| Arbitration | CNTHP at 50 Hz on each CPU. CPU 3 sequences decisions in Hyp. | Every representative inspects the target independently. A recovery decision requires three matching, distinct ballots for the same target and incident within 250 ms. A tie expires. The subject can vote with the minority or the majority. |
| Watchdog | The Hyp coordinator feeds PM_WDOG. PL1 cannot write its register page or call a feed service. | Four or three healthy workers permit renewal. Two suffice only after one voted isolation. Initial formation and quorum loss withhold renewal. Loss of the coordinator itself ends renewal. |
| Matrix 0 | A reported fault or 4.5 s without progress opens a restart case. | A PL1 recovery worker requests reentry on a new stack. Recovery requires desktop initialization and a fresh report within 1.5 s. A missed deadline latches renewal off. Core 3 never assumes ownership of unfenced Ethernet or display devices. |
| Matrices 1 and 2 | Three strikes after 3 s of stale progress trigger a ballot. | Isolation prevents dispatch of user work on that core. The local worker can resume reporting and a new vote can allow dispatch again. This is scheduler isolation, with no DMA fencing. |
| Matrix 3 | A stalled recovery worker can still be observed by its Hyp representative. | An accepted restart ends renewal so the 12 s hardware watchdog can recover the system. |
| Image replacement | A separate 15 s watchdog covers handoff. | A secondary acknowledges parking only after relocation outside the image. A missing acknowledgement aborts copying. An image reload still reinitializes the kernel and its services. |

Timing constants and policy tests live in [foundation_policy.zig](../src/foundation_policy.zig). The physical timer rate is measured because a prescaled counter can advance at a different rate from the advertised frequency. The telemetry separates elapsed time, FIQ counts, worker reports, completed rounds and hardware renewals.

## Scheduler and device ownership

* Both yield and timer preemption charge processor time and check the cumulative execution budget. This is a sampled budget. A long nonpreemptible section can still exceed it.
* Priority zero stays above normal work in both scheduler policies. Core 2 services audio and storage. Core 1 shares normal rotation when V3D is idle and prioritizes geometry when active. The scheduler itself and its locks remain in PL1.
* Sleep and exit become visible to other CPUs after saving the outgoing context. Relaunch and installation reject a busy app sandbox. The geometry producer owns a pending buffer until it completes.
* QuickJS checks an elapsed-time deadline at interpreter interrupt points. A failed frame returns to the desktop. Native calls that block outside the interpreter still depend on the watchdog.
* Reentry is best effort. A stuck driver, a lock abandoned inside a faulting service, a stalled bus or a broken interrupt controller can force full reset. Transparent process migration and automatic resumption of partially completed device operations remain open work.

## Gollum and hardware inspection

Use a trusted, isolated development network. From the REMOX directory, set `PI` to the intended board's IP address and `ELF` to the exact unstripped running kernel.

```sh
python3 tools/fs3.py --ip "$PI" health
python3 tools/fs3.py --ip "$PI" hardware
python3 tools/fs3.py --ip "$PI" gollum
python3 tools/fs3.py --ip "$PI" gollum --core 0 --elf "$ELF"
```

Look for supervisor mode `0x1A`, Stage 2 mask `0xF`, advancing counts on all four cores and watchdog renewals. Gollum records the latest 16 interrupted PCs, CPSRs and low 32 bits of the microsecond clock per CPU. It also retains Stage 2 fault information and the last accepted decision. The linker reserves 16–18 MiB for the Foundation vault. Its final 4 KiB page holds Gollum. One previous PC per CPU can survive a warm reload at the same vault address. A sampled PC identifies where execution was observed, which may differ from the cause of a stall. Only symbolize current samples with the matching ELF. Reading over the network still needs a functioning network service. There is no guarantee of retention after a reset, power failure, RAM damage or incompatible layout change.

The `hardware` command reads state without changing the configured clock or starting an encoder. The V3D clock is the rate returned by firmware during configuration. Check actual frame counts, timeouts and phase timings. A configured encoder can be idle. ISP and CPU counters distinguish the conversion paths of completed frames. The ISP path converts framebuffer pixels for encoding. Camera capture, a general video decoder, OpenVG and a complete OpenGL ES implementation are outside this driver set.

## Protection boundary

* **The Four Seasons (`VMID 1..4`) and strict W^X everywhere:** Each physical core runs in its own Stage-2 world (**Spring** = Core 0 / `VMID 1`, **Summer** = Core 1 / `VMID 2`, **Autumn** = Core 2 / `VMID 3`, **Winter** = Core 3 / `VMID 4`). Stage 2 makes Matrix `.text` `RX`, `.foundation_text` (`HVBAR` + PL2 handlers) **`S2AP=0, XN=1`** (invisible to EL1/EL0), constants read-only, and regular data, stacks, framebuffer and MMIO execute-never. REX switches its 64 KiB arena between writable and executable with a broadcast translation invalidation. The eight 1 MiB `.rapp` slots now use per-page Stage-2 split W^X via `HVC #0xF007` (starting `RW+XN`, sealing installed code + exit trampoline page 255 as `RO+RX` while keeping `.data`/`.bss`/stack `RW+XN`, and disarming execute before Sin City wipes). Domain-based access control remains in force for PL0.
* **Four Seasons MMIO ownership fences:** `PM_WDOG` (`0x3F10_0000`) is read-only to all four seasons; `RNG` (`0x3F10_4000`), `HVS` (`0x3F40_0000..0x3F40_5FFF`), `PV2` (`0x3F80_7000`), and `V3D` (`0x3FC0_0000`) are owned by Spring (`Core 0`) and fenced read-only to Summer, Autumn, and Winter; `USB` (`0x3F98_0000..0x3F99_FFFF`) is shared by Spring and Summer and fenced read-only to Autumn and Winter.
* **Zero-cooperation PL2 Core 0 resurrection:** Core 0 latches `remox_core0_reincarnate` once at boot (`HVC #0xF009`). When 3-of-4 PL2 ballots accept a Matrix 0 restart, Core 0's next un-maskable 50 Hz `CNTHP` FIQ rewrites `ELR_hyp`/`SPSR_hyp` directly in PL2, rescuing Core 0 even from `cpsid aif`.
* **Sealed Key Vault & TOCTOU-free measured service `RX` gate:** PL2 seeds a 256-bit attestation root key inside `S2AP=0` vault memory using BCM HW RNG (with `CNTPCT`/MIDR fallback on QEMU), serves challenge-response HMAC-SHA256 attestations via `HVC #0xF008` without exposing the key, and hashes `.rms` service `.text`+`.rodata` while sealed `RO+XN` before granting `RO+RX` (recorded in the Stage-2 RO `VaultManifest`).
* Stage 2 seals Hyp stacks and translation tables, and makes votes, `VaultManifest`, Gollum, and the power-manager page read-only to the Matrix. An unexpected Stage 2 abort records the fault and stops that worker. Only the explicit diagnostic probe can skip an expected faulting instruction.
* These are CPU protections. DMA, trusted firmware, privileged image replacement, physical SD access and the shared kernel image are outside this isolation boundary. There is no authenticated boot chain or general IOMMU device isolation on BCM2836. Checksums detect accidental corruption.
* The BCM hardware RNG supplies SSH cookies, ephemeral keys and the initial Ed25519 host seed. A failed RNG check disables SSH or rejects the handshake. The seed occupies a private metadata sector on v3, outside ordinary files and snapshots. Its checksum protects against corruption. The card still holds it in plaintext. Without v3, a temporary identity lasts for one boot. Verify the SHA256 fingerprint locally when transitioning from a legacy kernel.
* [Provision access before boot](../README.md#remote-access-setup). The default SSH server requires an Ed25519 signature for `remox`. The authorized keys file is ordinary REMOXFS v3 data. A rollback restores the old access list. Recheck the list after rollback.
* REMO-NET v1 uses a separate per-board 32-byte shared key on FAT32. Possession grants administrative control including kernel replacement. Physical card access and privileged firmware are trusted. Rotation requires replacing both copies offline and restarting the board. The ordinary FAT file commands reserve the key name.
* The `RN01` hello carries a 16-byte client challenge. The reply authenticates the challenge, a fresh per-boot nonce and a server-issued socket ID. HMAC-SHA256 covers the direction, boot nonce, header and payload for each command and reply. A 64-packet window per socket permits reordered transfers and rejects repeats. Eight active sockets share a bounded table. Evicted sockets need a new handshake. Retry packets use fresh sequence numbers, so application retries can repeat operations. The 48-byte envelope leaves 1424 bytes of application payload within the IPv4 Ethernet MTU.
* Discovery and HTTP video remain public. Authenticated UDP provides no confidentiality. The explicit `-Ddev-lan=true` build removes the UDP authentication requirement. Keep all versions on an isolated development network.

## Pi 2 observations

On the BCM2836 test board the architectural frequency register reported 19.2 MHz while the counter advanced at approximately 1 MHz. Calibration produced a reload of about 20,000 ticks for the 50 Hz supervisor. Both sides of a warm image replacement reported Hyp mode on every core and a Stage 2 mask of `0xF`. Gollum advanced to epoch 2 with a retained PC on each core. The SSH fingerprint matched before and after the reload and a host-key-pinned OpenSSH connection succeeded.

The P2D3 fixed view reported 59.9 fps at 1920 × 1080 with 4,765 triangles. Static geometry was reused after the first frame and rebuilt for moving light. Firmware reported 300 MHz for V3D. A separate four-second desktop stream was identified as 1920 × 1080 H.264 by ffprobe. The first 57 encoded frames used the ISP with zero CPU color conversions. These observations cover normal operation. They establish neither a worst-case latency bound nor recovery from every hardware failure.

| P2D3 Pi 2 kernel | Image bytes | LZ4 transfer |
| --- | ---: | ---: |
| With embedded Nexus 7 assets | 4,493,956 | 2,670.2 KiB |
| With the shared disk pack | 2,224,772 | 1,450.6 KiB |
| After extracting QuickJS and the native player | 1,110,596 | 682.0 KiB |
| Compact build with V3D player support | 524,964 | 366.1 KiB |

The last two rows include the Foundation, Matrix, drivers and optional P2D3 renderer. The size of the PL2 code alone is smaller. QuickJS and the native player are [signed disk services](matrix-services.md). An ordinary launch needs no kernel upload. One changed kernel took 290.9 KiB as a delta. The savings depend on the exact pair of builds. A kernel replacement still stops work and restarts the system.

A trial with unpaced eight-beat DMA bursts during a V3D frame capture stalled the test board. The watchdog returned it to the legacy SD image. After a RAM reload with the paced copy restored, the board mounted v3, used the same SSH identity and completed the scene. The tested board needs the paced transfer even while V3D is idle.

## Reproduce the checks

```sh
zig test src/foundation_abi.zig
zig test src/foundation_crypto.zig
zig test src/foundation_policy.zig
zig test src/service_image.zig
zig build -Dpi2-only=true
python3 tools/check_hyp.py zig-out/bin/kernel7.elf
python3 tools/test-hyp.py zig-out/bin/kernel7.elf
```

The disassembly check follows direct calls from both Hyp handlers and rejects vector instructions because the entry stubs save integer registers. The [QEMU handoff](../tools/qemu-hyp.S) starts four simulated CPUs in Hyp. The test checks a desktop launch, REX execution, supervisor mode, progress, renewals and the page-table permissions through the monitor. It uses no SD image. Running the ELF directly with `-kernel` exercises the SVC fallback. [QEMU's Raspberry Pi device list](https://www.qemu.org/docs/master/system/arm/raspi.html) describes its emulated hardware. On QEMU 11.2.0 the V3D device is a placeholder. Use the physical Pi for display, GPU, LAN9514, HDMI audio, media, storage latency, timer cadence and watchdog-reset validation.
