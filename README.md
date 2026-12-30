# REMO / REMOX — Bare-Metal Zig Demoscene RTOS for Raspberry Pi

> *"Remote T-Rex. Eats Raspberries."* 🦖🍓

REMOX is a freestanding **Zig 0.17** experimental real-time operating system (~42,000 lines of Zig under `src/`) for the **Raspberry Pi 1, Zero, 2 and 3**. On the **BCM2836 Raspberry Pi 2 Model B**, it runs directly on bare metal — zero Linux, zero Mesa, zero OpenGL, zero OpenSSH, zero libc — driving an **ARMv7 EL2 hypervisor (`The Foundation`)**, all **4 Cortex-A7 CPU cores**, all **12 VideoCore IV GPU QPUs (192 SIMD lanes @ 300 MHz)**, **HVS 4K30 / 1080p60 scanout**, **direct HDMI MAI DMA audio**, and a **64-bit transactional CoW filesystem (`REMOXFS v3`)**.

---

## Documentation

* [Ideology, mission and Demoscene RTOS architecture](docs/ideology-and-mission.md) — The Foundation (Four Seasons), The Matrix, The Judge Thread, The Sin City (rehabilitation vs. banishment), and our INTEGRITY-178B + QNX + POSIX design.
* [The Foundation, Gollum and the RTOS audit](docs/foundation-audit.md) — PL2 EL2 hypervisor, LPAE Stage-2 W^X + peripheral fences, 4-core quorum voting, and QEMU verification.
* [Matrix services, native rendering and stream checks](docs/matrix-services.md) — Ed25519-signed, Stage-2 W^X sealed, 0.2 s hot-swappable `.rms` services (`desktop`, `doom3`, `quake`, `nexus7`, `quickjs`, `scenes`, `tvcal`).
* [REMOXFS v3 and REMOX Packages (`RMXRPG01`)](docs/remoxfs3.md) — 64-bit transactional CoW storage, snapshots, background scrub, CoW space reclamation, and XZ-chunked `.rpg` packages.
* [Bare-Metal Doom 3 on Raspberry Pi 2 (`doom3.rms`)](docs/doom3.md) — Photoreal `D3M5` multi-material 12-QPU engine (**0.0672** mean NVIDIA LDR-FLIP vs. native OpenGL `dhewm3 1.5.5`), zero-tear `.RoQ` cinematics, `1080p60` live switching, PS5 DualSense controls, and full real-silicon benchmarks.
* [4K Desktop and display calibration](docs/torus4k.md) — 3840×2160 @ 30 Hz vector desktop, live HDMI timing control, and per-resolution TV overscan profiles.

> **Before booting a new kernel**, [provision the board control key](#remote-access-setup). Default images require authenticated UDP commands and SSH public keys. Keep REMOX on an isolated development LAN. UDP payloads, discovery beacons and the HTTP stream remain visible to the LAN.

---

## Key Capabilities (Verified in Source, QEMU & Real Pi 2B Silicon)

### 1. The Foundation — Ultra-Compact ARMv7 EL2 Hypervisor (`9,940 B <= 16 KiB`)
- Real **ARMv7-A Hyp mode (`PL2`, `CPSR=0x1A`)** with per-core **LPAE Stage-2 MMU VMIDs (`VMID 1..4`)**, hardware-enforced **Stage-2 W^X** across kernel/services/JIT, and **MMIO peripheral fences** (`RNG`, `HVS`, `PV2`, `USB`, `V3D`).
- Verified on every build by [`tools/check_hyp.py`](tools/check_hyp.py) (**23 reachable Hyp functions, 9,940 B <= 16,384 B, 0 VFP/NEON instructions, 0 indirect calls**) and 4-core QEMU [`tools/test-hyp.py`](tools/test-hyp.py) (100+ quorum rounds, 4/4 agreement, all Stage-2 access-permission checks).
- **4-Layer Remote Recoverability**: Core 1 priority discipline, independent Core 3 `OS-3 NET-GUARD` (auto-reaps starved Core 1 compute tasks), Core 0 network polling deadman, un-maskable EL2 `CNTHP` FIQ, and 15 s BCM2836 hardware watchdog with 3-of-4 Gollum quorum voting.

### 2. Quad-Core Multikernel & Real-Time Execution
- **Core 0 (`OS-0: UI/GFX/NET`)**: Simulation, V3D control-list submission, HVS VSync flips, IPv4/IPv6/TCP/SSH-2/mDNS/REMO-NET.
- **Core 1 (`OS-1: 3D-COMPUTE & USB`)**: Dedicated USB HID (500 Hz mouse/keyboard + Sony PS5 DualSense) and LAN9514 RX workers, async 3D geometry T&L into double-buffered coherent GPU vertex buffers, and isolated `USR`-mode `.rapp` sandbox execution.
- **Core 2 (`OS-2: AUDIO-DSP & IDLE HARVEST`)**: Dedicated 250 Hz real-time **44.1 kHz stereo HDMI MAI DMA audio** mixer (`Priority 1`, `underruns=0`) plus idle-time geometry worker (`Priority 3`, preempted in ~2 µs by audio deadlines) and async SD CoW flashing.
- **Core 3 (`OS-3: RECOVERY & LIVE STREAM`)**: Live H.264/AAC HLS & ~120–400 ms RLE16 remote framebuffer snapshot server (`tools/remo.py stream`) plus `OS-3 NET-GUARD`.
- **Scheduler & Languages**: Full GPR+NEON (`d0..d31`) preemption, ARM EABI `SVC #0` POSIX syscalls, Ada 2012 lockstep tandem voting (`apps/ada_nav.adb`, `tools/adac.py`), on-device **RPL/REX-EBT ARMv7-A JIT compiler** (`fib(20)=6765`, 42 insns in 74 µs), and freestanding **QuickJS ES2023** (`sys/services/quickjs.rms`).

### 3. Bare-Metal Broadcom VideoCore IV 12-QPU Graphics & Live `4K30 ↔ 1080p60` Switching
- Direct register-level **VideoCore IV 12-QPU** driver ([`src/v3d.zig`](src/v3d.zig)) with hand-assembled **64-bit QPU shaders** (`24`-thread `THRSW` interleaved TMU0 hardware bilinear **T-Format** texturing + 24-bit hardware Z-buffer + Early-Z + multi-material batched rendering).
- **4K30 Vector Desktop** (`3840×2160 @ 30 Hz`) with automatic zero-reboot **HDMI0 live switching to `1920×1080 @ 60.00 Hz` (`CEA VIC 16`, `148.5 MHz` audio resynced)** for 60 FPS gaming, returning cleanly to 4K30 on Desktop exit.
- **Zero-Tear Bare-Metal `.RoQ` Cinematic Player** ([`src/roq.zig`](src/roq.zig)): **196.3 FPS** uncapped / locked **30.0 Hz** VSync (`512×512` VQ decode + 22.05→44.1 kHz stereo DPCM audio + zero-copy `DCCMVAC` direct HVS scanout).

### 4. Signed Matrix Disk Services (`.rms`) — Including Photoreal Doom 3 & Quake
All 7 major subsystems live in **Ed25519-signed, Stage-2 W^X sealed** `.rms` services hot-swappable over Ethernet in **~0.2 s with zero reboot**:
- **`sys/services/doom3.rms`** ([`docs/doom3.md`](docs/doom3.md)): Full bare-metal Classic Doom 3 engine supporting user-supplied purchased Doom 3 1.3.1 assets packed locally into checksummed `.rpg` archives (commercial game data is **never** stored in this repository):
  - **Photoreal `D3M5` pipeline** (`tools/doom3_hq_pack.py`): Up to 254 unique `128×128` `GL_REPEAT` T-Format textures per level, real LightWave `.lwo` static props, and offline ray-traced id Tech 4 shadow volumes — verified at **`0.0672` mean NVIDIA LDR-FLIP** across 3 scenes vs. native OpenGL `dhewm3 1.5.5` (**`0.0585`** on `d3dm1` Spawn Hall).
  - **Authentic Progression**: Zero-tear `idlogo.roq` + `introid.RoQ` → 12-QPU **Red Planet Mars** Main Menu (official `DOOM³` logo, Bank Gothic 24/48pt fonts, `d3theme.ogg`, full Keyboard/Mouse/PS5 DualSense controls) → **UAC Opening Arrival Briefing** (`introloop.RoQ` + Traffic Monitoring Station) → **Playable Mars City Hangar (`mars_city1`)** with interactive **Officer R. Cooper** (real `security.md5mesh` posed in `pda_idle.md5anim`, `R. COOPER / TALK` reticle, `TIP` dialog, voice briefing) → all **27 SP campaign levels + `d3dm1`**, **8 real posed `.md5mesh` models**, per-core `.proc` vertex T&L cache, and two-act `doom3 demo`.
- **`sys/services/quake.rms`**: Native bare-metal Quake engine with 12-QPU rendering and PS5 DualSense controls.
- **`sys/services/desktop.rms`**, **`nexus7.rms`**, **`quickjs.rms`**, **`scenes.rms`**, **`tvcal.rms`**: 4K vector desktop, Andromeda *Nexus 7* (1994) demo, ES2023 runtime, native 4K 3D torus/RGB scenes, and per-resolution TV calibration.

### 5. REMOXFS v3 — 64-Bit Transactional CoW Storage (`src/remoxfs3.zig`)
- Pure **REMOXFS v3** (legacy v2 retired): alternating CRC32-verified 512-byte roots, 256 KiB self-verifying CRC32 records, immutable zero-copy snapshots (`snap`, `rollback`, `fs-rmsnap`), online background scrubbing (`scrub`), resumable multi-GB uploads (`tools/fs3.py`), `(size, CRC32, txg)` cache metadata, and **crash-safe two-phase CoW space reclamation (`fs-gc`)** that compacts superseded/deleted extents back to sector 2 while preserving host identity.

---

## Verified Real-Silicon Raspberry Pi 2 Model B Benchmarks

Measured on a physical **Raspberry Pi 2 Model B** (Quad-Core Cortex-A7 @ 1.0 GHz, VideoCore IV 12-QPU @ 300 MHz, LG CX OLED):

| Workload | Render → HDMI | Mode | Verified FPS | 1%-Low FPS | Core 1+2 T&L | 12-QPU GPU | Audio |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| VideoCore IV 3D Torus Gyro (`v3d`) | `1920×1080 → 1080p60` | 60 Hz VSync | **60.0 FPS** | **60.0 FPS** | `3.30 ms` | `3.15 ms` | **CLEAN** |
| Bare-Metal `.RoQ` Player (`idlogo.roq`) | `512×512 → HVS` | Uncapped / 30 Hz VSync | **196.3 / 30.0 FPS** | **30.0 FPS** | `4.70 ms` dec | `0.38 ms` flush | **CLEAN** |
| **Doom 3 Live: Mars City Hangar (`D3M5`, `lvl=0`)** | `1280×720 → 1080p60` | 360f 60 Hz VSync | **51.5 FPS** | **29.6 FPS** | `6.62 ms` | `4.23 ms` | **CLEAN** |
| **Doom 3 Live: Mars City 2 (`D3M5`, `lvl=2`, 16 `.md5mesh`)** | `1280×720 → 1080p60` | 360f 60 Hz VSync (full interval) | **39.5 FPS** | **29.3 FPS** | `12.13 ms` | `7.36 ms` | **CLEAN** |
| Doom 3 Timedemo: Mars City 2 (`D3M4` atlas) | `1280×720 → 4K HVS` | 360f uncapped gameplay | **82.0 FPS** | **31.5 FPS** | `8.35 ms` | `3.72 ms` | Live mixed |
| Doom 3 Timedemo: Mars City 2 (`D3M4` atlas) | `1920×1080 → 4K HVS` | 360f uncapped gameplay | **69.6 FPS** | **31.4 FPS** | `8.69 ms` | `7.60 ms` | Live mixed |
| Doom 3 Flythrough: Mars City 2 (`D3M4`) | `1280×720 → 4K HVS` | 600f uncapped flythrough | **113.1 FPS** | — | `8.75 ms` | `3.86 ms` | — |
| Doom 3 Timedemo: Native 4K UHD (`lvl=2`) | `3840×2160` 1:1 4K | 120f gameplay | **11.3 FPS** | **7.4 FPS** | `10.98 ms` | `61.00 ms` | Live mixed |

---

## Architecture Map

| File | Role |
| :--- | :--- |
| [build.zig](build.zig) & [linker.ld](linker.ld) | ARMv6 (`kernel.img`), ARMv7 (`kernel7.img`), 7 signed `.rms` services, PIC `.rapp` apps, and unified `zig build test` |
| [src/hyp_el2.zig](src/hyp_el2.zig), [src/stage2.zig](src/stage2.zig) & [src/gollum.zig](src/gollum.zig) | PL2 Foundation hypervisor (`<= 16 KiB`), LPAE Stage-2 W^X + peripheral fences, and 4-core quorum watchdog |
| [src/v3d.zig](src/v3d.zig) & [src/roq.zig](src/roq.zig) | Bare-metal VideoCore IV 12-QPU driver (T-Format TMU0 + multi-material batches) & zero-tear `.RoQ` video player |
| [src/doom3.zig](src/doom3.zig) & [src/doom3_service.zig](src/doom3_service.zig) | Doom 3 nano-host client & signed Matrix service (`D3M5`/`D3M4`, `.md5mesh`, vertex-cached T&L, menu, briefing, HUD, audio) |
| [src/multikernel.zig](src/multikernel.zig), [src/smp.zig](src/smp.zig) & [src/sched.zig](src/sched.zig) | 4-core coordinator, OS-3 live streamer & `NET-GUARD`, GPR+NEON preemptive scheduler, POSIX `SVC #0` |
| [src/remoxfs3.zig](src/remoxfs3.zig), [src/remoxfs.zig](src/remoxfs.zig) & [src/rpg.zig](src/rpg.zig) | 64-bit transactional CoW filesystem with snapshots, scrub, `reclaim()` GC, and `RMXRPG01` XZ package loader |
| [src/ssh.zig](src/ssh.zig), [src/tcp.zig](src/tcp.zig), [src/ipv6.zig](src/ipv6.zig), [src/mdns.zig](src/mdns.zig) | Bare-metal SSH-2 (Curve25519 + Ed25519 host/client auth + ChaCha20-Poly1305), TCP, IPv6, mDNS (`remox.local`) |
| [src/hdmi_audio.zig](src/hdmi_audio.zig) & [src/mailbox.zig](src/mailbox.zig) | Direct BCM283x HDMI MAI DMA audio, HVS raster-beam VSync, and live `4K30 ↔ 1080p60` timing control |
| [src/usb_eth.zig](src/usb_eth.zig) & [src/net.zig](src/net.zig) | DWC2 USB 2.0 Host, LAN9514 Ethernet, 500 Hz HID Mouse/Keyboard, Sony PS5 DualSense (`054C:0CE6`), REMO-NET UDP |
| [tools/remo.py](tools/remo.py) & [tools/fs3.py](tools/fs3.py) | Mars Rover CLI (`push`, `sd-put`, `fs-*`, `stream`, `screen`, `status`, `ps`, `app`, `hdmi-regs`, `reboot`) & bulk v3 transfer |

---

## Build, Test & Verify

Requires **Zig 0.17.1**, **Python 3** (`cryptography` / OpenSSL Ed25519), and **QEMU (`qemu-system-arm`)** for hypervisor verification. The first Pi 2 build creates a local private service signing key under `.remox/` (keep it private and backed up).

```bash
# 1. Run the Zig and Python suites, including transport, timing and storage checks
zig build test

# 2. Build Pi 2 kernel (kernel7.img), all 7 signed Matrix .rms services, and .rapp apps
zig build -Dpi2-only

# 3. Audit PL2 Foundation (<= 16,384 B, 0 VFP/NEON, 0 indirect calls)
python3 tools/check_hyp.py zig-out/bin/kernel7.elf

# 4. Boot 4-core SMP in QEMU and verify EL2 HYP, Stage-2 W^X fences, and quorum voting
python3 tools/test-hyp.py
```

Copy onto a FAT32 SD boot partition: Raspberry Pi firmware (`bootcode.bin`, `start.elf`, `fixup.dat`), `firmware/config.txt`, `zig-out/bin/kernel7.img` (also as `rmx4k.img`), and optionally `zig-out/bin/kernel.img` (Pi 1/Zero). Follow the setup below before copying the kernel or switching a running board to this version.

### Remote access setup

The default firmware reads **32 random binary bytes** from `REMONET.KEY` on the FAT32 boot volume. Missing, invalid or unreadable keys and hardware RNG failures leave REMO-NET control disabled. This also applies after a RAM kernel replacement. Keep physical access to the boot card during upgrades.

For a new board, set `BOOT` to the mounted FAT32 volume and `PI` to the board address. In the repository root, create a dedicated key once. Reuse the existing key when updating a board.

```sh
mkdir -p .remox
(umask 077; set -C; openssl rand 32 > .remox/remonet.key)
cp -i .remox/remonet.key "$BOOT/REMONET.KEY"
```

Safely eject the card and boot the Pi. Keep the host copy private. For multiple boards, set `REMONET_KEY_FILE` to the corresponding local key path. The Python tools use that file or the default `.remox/remonet.key`. A configured key requires an authenticated handshake. With neither file nor override, the tools retain legacy plaintext operation for old boards. Never use the service signing key or an SSH private key here.

On a board with REMOXFS v3, verify the control channel, install the signed services and provision SSH. The final upload replaces the entire authorized keys file. For multiple users prepare one file containing all intended public keys.

```sh
python3 tools/remo.py --ip "$PI" status
python3 tools/services.py install --ip "$PI"
python3 tools/remo.py --ip "$PI" fs-put "$HOME/.ssh/id_ed25519.pub" etc/authorized_keys
ssh remox@"$PI"
```

Check the SSH host fingerprint against the board serial log on first connection. The shell accepts the `remox` account with a matching Ed25519 signature. Use plain OpenSSH `ssh-ed25519` lines, at most 2048 bytes total. An absent, empty, unreadable or unusable key list blocks SSH login on default builds. Recovery via authenticated UDP is independent of SSH. The RTOS scripts require an already verified SSH host key and batch login.

For legacy testing on an isolated bench, `zig build -Dpi2-only -Ddev-lan=true` explicitly enables unauthenticated UDP and allows SSH without keys when the volume or file is absent. This build ignores the FAT control key. Keep it off shared networks. See [the protection boundary](docs/foundation-audit.md#protection-boundary).

### Timing checks

After provisioning, run `python3 tools/rtos-gauntlet.py --ip "$PI"` on the physical test board. Repeat under graphics load with `--load v3d`. The 500 Hz test requires 1000 valid samples and a maximum delay below the 2000 µs period. Set a tighter budget with `--max-wakeup-us`. The report checks both IRQ sample sets, measured frame deadlines and worker activity. These are observed maxima for a particular workload. They cannot establish a formal worst-case guarantee.

### Remote CLI & Live SSH

```bash
ssh remox@remox.local                     # Bare-metal SSH-2 shell (doom3, doom3 demo, fs-gc, ps, hyp, tandem, reboot...)
./tools/remo.py stream                    # Core 3 Live Video Streamer -> http://127.0.0.1:8080/
./tools/remo.py stream --once shot.png    # Fast Core 3 RLE16 frame capture
./tools/remo.py push zig-out/bin/kernel7.img   # Live LZ4/delta kernel hot-reload over Ethernet (<1s, 15s watchdog)
./tools/remo.py sd-put zig-out/bin/kernel7.img rmx4k.img  # Core 2 async CoW-safe SD flash (CRC32 verified)
./tools/remo.py fs-put zig-out/bin/doom3.rms sys/services/doom3.rms  # Live 0.2s signed service hot-swap
./tools/remo.py status                    # Live FPS, GPU/render us, HDMI, IP, TV calibration
```

## License

Released under the [Unlicense](LICENSE) (clean-room OS code only; *Nexus 7* and *Doom 3* commercial game assets remain copyright of their respective owners and are never stored in this repository).
