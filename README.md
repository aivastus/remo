# REMO / REMOX — Bare-Metal Zig Operating System for Raspberry Pi

> *"Remote T-Rex. Eats Raspberries."* 🦖🍓

REMOX is a freestanding **Zig 0.17** operating system for the **Raspberry Pi 1, Zero, 2 and 3**. On the BCM2836 Pi 2 it drives four Cortex-A7 CPU cores, 12 VideoCore IV GPU QPUs, the Hardware Video Scaler (HVS) and BCM DMA directly.

## Pi 2 operating notes

* [Ideology, mission and Demoscene RTOS architecture](docs/ideology-and-mission.md) defines The Foundation, The Matrix, The Judge Thread, The Sin City (rehabilitation vs. banishment), and our INTEGRITY-178B + QNX + clean POSIX roadmap.
* [Matrix services, native rendering and stream checks](docs/matrix-services.md) covers signed updates from disk, service compatibility and Mac playback tests.
* [The Foundation, Gollum and the RTOS audit](docs/foundation-audit.md) covers PL2 voting, hardware protection, failure behavior and the QEMU checks.
* [REMOXFS v3 migration and REMOX Packages](docs/remoxfs3.md) covers v2 import, streaming uploads, scrub, XZ packaging and PRG launches.
* [Bare-Metal Doom 3 on Raspberry Pi 2 (`doom3.rms` + `doom3-campaign.rpg`)](docs/doom3.md) covers the signed 12-QPU TMU0 T-Format engine, all 28 real `.proc` campaign levels streamed on-demand via `RMXRPG01`, 7 real `.md5mesh` 3D models, official logo/Bank Gothic fonts, Sony PS5 DualSense support, and verified **102.9–113.1 FPS** real-silicon benchmarks.

Use an isolated development LAN. The SSH server has a hardware-generated host identity, but the development shell accepts unauthenticated clients. REMO-NET also trusts the LAN.

### Highlights
- **Bare-Metal Doom 3 Matrix Service (`doom3.rms` + `doom3-data.rpg` + `doom3-campaign.rpg`, 102.9–113.1 FPS on real Mars City 2 Invasion)** ([docs/doom3.md](docs/doom3.md), [doom3_service.zig](src/doom3_service.zig), [doom3_pack.py](tools/doom3_pack.py)) — Ed25519-signed, Stage-2 W^X sealed, 0.2 s live-reloadable Doom 3 engine with 24-thread `THRSW` VideoCore IV TMU0 bilinear T-Format texturing, 24-bit hardware Z-buffer + Early-Z, all **27 real single-player campaign `.proc` levels + `d3dm1`** (`u128` 128-area PVS, pre-baked `.map` lights, real `.map` monsters/barrels/pickups streamed on-demand), **7 real posed `.md5mesh` 3D models** (Z-Sec, Imp, Pinky, Hellknight, Shotgun, Plasma Rifle, BFG-9000) with vertex-cached T&L, official metallic `DOOM 3` logo + Bank Gothic fonts, hardware HVS VSync zero-blink lock, 8-voice polyphonic real PCM audio (`CLEAN`, 0 underruns), and Sony PS5 DualSense (`054C:0CE6` sticks + 6-axis gyro + adaptive triggers + rumble + RGB lightbar).
- **4-Layer Unbreakable Remote Recoverability** ([multikernel.zig](src/multikernel.zig), [sched.zig](src/sched.zig), [net.zig](src/net.zig), [hyp_el2.zig](src/hyp_el2.zig)) — Independent Core 3 `OS-3 NET-GUARD` (auto-reaps starved Core 1 compute tasks), Core 0 network polling deadman, PL2 un-maskable EL2 `CNTHP` FIQ, and 15 s BCM2836 hardware watchdog.
- **Bare-Metal Broadcom VideoCore IV 12-QPU Hardware 3D GPU Driver (`1920×1080 @ 60.0 FPS`)** ([v3d.zig](src/v3d.zig)) — Zero Linux, zero Mesa, zero OpenGL, zero DRM! Powers up all **3 slices × 4 QPUs = 12 QPUs (192 SIMD lanes) @ 300 MHz**, builds raw Tile Binning (`CT0`) & Tile Rendering (`CT1`) Control Lists in coherent GPU RAM, runs hand-encoded **64-bit QPU Gouraud fragment shader machine code** directly on the GPU, and renders a specular-lit triple-interlocking 3D torus gyro at **`1920×1080 @ 60.0 FPS`** (`bin=146 µs`, `ren=3.00 ms`), double-buffered and **locked to the BCM2836 HVS hardware VSync beam** (zero tearing!) with an automatic 30 ms GPU stall watchdog.
- **Pi 2 parallelism** uses four ARM cores and a VideoCore IV GPU with 12 QPUs.
  - **Core 0 (`OS-0: UI/GFX/NET`)**: V3D control-list submission, desktop display leases, HVS VSync, TCP/IPv6/SSH-2/mDNS.
  - **Core 1 (`OS-1: 3D-COMPUTE`)**: Separate USB HID and LAN9514 receive workers, asynchronous 3D geometry transforms, diffuse/specular/rim lighting & painter sort into double-buffered coherent GPU vertex ping-pong buffers (`frames == c1_frames`) in parallel with V3D rasterization — plus isolated ARMv7 USR-mode `.rapp` sandbox execution.
  - **Core 2 (`OS-2: AUDIO-DSP`)**: Dedicated 250 Hz real-time **44.1 kHz HDMI MAI Audio** DMA mixer, independent of the display loop.
  - **Core 3** runs the PL1 recovery and streaming worker. Its PL2 representative coordinates watchdog decisions independently of that loop.
  - **VideoCore IV (`12 QPUs`)**: Hardware tile-binning & pixel-shading directly into `1920×1080` HDMI scanout RAM.
- **Recovery ballots** require agreement from three representatives, including a possible vote from the target. An accepted Matrix 0 restart returns to a fresh stack and requires a desktop acknowledgement.
- **[4K desktop and display calibration](docs/torus4k.md)**. The Pi 2 uses 3840 × 2160 at 30 Hz on the tested LG CX, with an HD recovery path. The signed desktop service caches vector glyphs, moves an outline during drags and uses a separate USB cursor worker.
- **Full Bare-Metal Network Stack: IPv4 + IPv6 + mDNS (`remox.local`) + TCP + SSH-2** ([net.zig](src/net.zig), [ipv6.zig](src/ipv6.zig), [mdns.zig](src/mdns.zig), [tcp.zig](src/tcp.zig), [ssh.zig](src/ssh.zig), [shell.zig](src/shell.zig)) — Connect directly via `ssh remox@remox.local` using bare-metal Curve25519 + Ed25519 + ChaCha20-Poly1305 (`chacha20-poly1305@openssh.com`) with zero OpenSSL/OpenSSH!
- **SD storage** supports FAT32, the legacy v2 format and the original [REMOXFS v3](src/remoxfs3.zig) with 64-bit addressing, snapshot roots, record checksums and resumable writes.
- **On-Device RPL / REX-EBT Native ARMv7-A JIT Compiler + Bare-Metal QuickJS ES2023** ([rex_lang.zig](src/rex_lang.zig), [js_runtime.zig](src/js_runtime.zig)) — Compiles `.rex` / RPL directly on the Raspberry Pi into native 32-bit ARMv7-A machine code in microseconds (`DCCMVAU`/`ICIALLU` cache coherent), alongside freestanding QuickJS ES2023 running the live 16:9 widescreen JavaScript *Nexus 7* demo using the [disk-backed Nexus 7 pack](docs/remoxfs3.md#nexus-7-on-the-pi-2).
- **Hardware Raster-Beam VSync (`HVS_DISPSTAT1`) & experimental HDMI timing controls** ([mailbox.zig](src/mailbox.zig)) — Direct BCM283x HVS + PixelValve2 + HDMI Packet RAM SPD InfoFrame control.
- **4-Core SMP Preemptive Scheduler, Hardware MMU Domain Isolation & OSDI '26 Research Trio** ([smp.zig](src/smp.zig), [sched.zig](src/sched.zig), [mmu.zig](src/mmu.zig)) — Full GPR+NEON (`d0..d31`) preemption, ARM EABI `SVC #0` POSIX syscalls, 1 MB per-app MMU Domain isolation (`USR` mode), live ~17 ms `.rapp` hot-installs, plus **Blink** (exact microsecond accounting), **Xkernel** (live scheduler knob tuning), and **kSTEP** (deterministic 4-core trace ring).
- **Direct Bare-Metal HDMI Audio** ([hdmi_audio.zig](src/hdmi_audio.zig)) — Drives BCM283x `HDMI` + `HD` MAI hardware registers, CEA-861 Audio InfoFrame, CRP `N/CTS` regeneration (`165,000` @ `148.5 MHz`), IEC958 framing, and cyclic BCM DMA Ch 5 (`DREQ 17`) at 44.1 kHz stereo.
- **TV Calib** runs from `sys/services/tvcal.rms`. It shows a two-pixel green frame on black, adjusts one or all edges in single-pixel steps and saves a separate REMOXFS profile for each resolution. The 4K desktop uses the saved margins. Press F8 to toggle the green frame.
- **REMO-NET Live Kernel Hot-Reload (15s Hardware Watchdog)** ([hotload.zig](src/hotload.zig)) — Push a freshly built `kernel7.img` over Ethernet with safe SMP secondary-core parking, full `CLIDR` L1+L2 cache clean/invalidate, and automatic hardware watchdog fallback to the golden SD ROM.

## Architecture

| File | Role |
| :--- | :--- |
| [build.zig](build.zig) & [linker.ld](linker.ld) | Universal freestanding ARMv6 (`kernel.img`) + ARMv7 (`kernel7.img`) + standalone PIC `.rapp` apps |
| [src/v3d.zig](src/v3d.zig) | Bare-metal Broadcom VideoCore IV 12-QPU 3D GPU driver, 64-bit QPU shaders, Core 1 ↔ V3D ping-pong vertex pipeline |
| [src/multikernel.zig](src/multikernel.zig) | 4-Core Barrelfish-style coordinator, OS-3 → OS-0 Live Self-Healing Reincarnation Server & Core 3 Live Video Streamer |
| [src/vector.zig](src/vector.zig) & [src/desktop.zig](src/desktop.zig) | Native `1920×1080` SVG path SDF rasterizer, custom geometric Sans-Serif vector font, OLED Bento Desktop & Notepad // Crashdump |
| [src/rex_lang.zig](src/rex_lang.zig) & [src/js_runtime.zig](src/js_runtime.zig) | On-device RPL/REX-EBT ARMv7-A JIT compiler + freestanding QuickJS ES2023 runtime |
| [src/smp.zig](src/smp.zig), [src/sched.zig](src/sched.zig) & [src/mmu.zig](src/mmu.zig) | 4-core BCM2836 bringup, GPR+NEON preemptive scheduler, POSIX `SVC #0`, ARMv7 MMU Domain sandboxing & L1/L2 cache maintenance |
| [src/ssh.zig](src/ssh.zig), [src/tcp.zig](src/tcp.zig), [src/ipv6.zig](src/ipv6.zig), [src/mdns.zig](src/mdns.zig) | Clean-room bare-metal SSH-2 (Curve25519/Ed25519/ChaCha20-Poly1305), TCP, IPv6 SLAAC/NDP, mDNS (`remox.local`) |
| [src/emmc.zig](src/emmc.zig), [src/fat32.zig](src/fat32.zig), [src/remoxfs.zig](src/remoxfs.zig) | Bare-metal SDHC/SDSC EMMC driver, CoW-safe FAT32 boot flasher, custom transactional `REMOXFS` CoW filesystem |
| [src/hdmi_audio.zig](src/hdmi_audio.zig) & [src/mailbox.zig](src/mailbox.zig) | Direct BCM283x HDMI MAI DMA audio, VideoCore Mailbox, HVS raster-beam VSync & experimental HDMI timing controls |
| [src/usb_eth.zig](src/usb_eth.zig) & [src/net.zig](src/net.zig) | DWC2 USB 2.0 Host, LAN9514 Hub, SMSC9514 Ethernet, 500 Hz Split-Transaction HID Mouse/Keyboard & REMO-NET UDP protocol |
| [tools/remo.py](tools/remo.py) | Mars Rover CLI (`stream`, `push`, `status`, `ps`, `apps`, `install`, `run`, `sd-put`, `fs-*`, `screen`, `app`, `js`, `tune`, `trace`, `reboot`) |

## Optional P2D3 renderer

The [P2D3 project](https://github.com/aivastus/p2d3) contains the DOOM 3 BFG scene renderer, Mac capture tools and engineering plan. Run `tools/build-pi.sh` from the P2D3 checkout to compile it together with this working tree. The optional renderer reads its PRG descriptor and RPG assets from REMOXFS v3. A standard `zig build` has no P2D3 dependency.

## Build & Boot

Use Zig 0.17.x and the sibling [`../nexus7`](../nexus7) engine source. The Pi 2 build needs Python 3 and OpenSSL with Ed25519 signing support. The first build creates a private service key under `.remox/`. Back up this key and keep it private. The legacy ARMv6 build also needs the locally extracted Nexus 7 assets.

```bash
zig build -Dpi2-only=true
```

The Pi 2 resident image uses ReleaseSmall by default. Pass `-Dcompact=false` for ReleaseFast. Install the [signed services](docs/matrix-services.md) on REMOXFS v3. A missing desktop service leaves a recovery console with network provisioning available. To run Nexus 7, follow the [installation and verification steps](docs/remoxfs3.md#nexus-7-on-the-pi-2). Once a compatible kernel is running, launching a registered service from disk requires no image upload.

```bash
# Compile kernel.img (Pi 1/Zero), kernel7.img (Pi 2/3), and standalone .rapp apps
zig build
```

Copy these 6 files onto a FAT32-formatted SD card:
1. Official Raspberry Pi GPU firmware (`bootcode.bin`, `start.elf`, `fixup.dat` from `raspberrypi/firmware/boot/`)
2. `firmware/config.txt`
3. `zig-out/bin/kernel.img` and `zig-out/bin/kernel7.img`

### Test in QEMU (4-Core SMP)

```bash
qemu-system-arm -M raspi2b -kernel zig-out/bin/kernel7.elf -serial stdio
qemu-system-arm -M raspi1ap -kernel zig-out/bin/kernel.elf -serial stdio
```

### Mars Rover CLI & Live SSH (`tools/remo.py`)

```bash
ssh remox@remox.local                              # Bare-metal SSH-2 shell (v3d-info, ps, rex, js, crash0, reboot...)
./tools/remo.py stream                             # Core 3 Live Video Streamer -> open http://127.0.0.1:8080/
./tools/remo.py stream --once shot.png             # Instant ~120 ms Core 3 frame capture
./tools/remo.py app v3d                            # Launch 1920x1080 @ 60 FPS VideoCore IV 3D donuts!
./tools/remo.py app torus4k-live                   # Native 4K gyro with a separate frame-rate readout
./tools/remo.py app rgb4k                          # Page through RGB at 4K30 with arrows or clicks
./tools/remo.py app rgb4k-scroll                   # Scroll through all 24-bit RGB values
./tools/remo.py app desktop|nexus7|js|rex|testcard # Switch live OS modes over Ethernet
./tools/remo.py status                             # Live FPS, GPU/render us, HDMI, IP, TV calibration
./tools/remo.py ps                                 # Live 4-core SMP utilization & process table
./tools/remo.py push zig-out/bin/kernel7.img       # Reload the kernel in RAM using a delta when smaller
./tools/remo.py sd-put zig-out/bin/kernel7.img     # Remotely CoW-flash SD card over Ethernet (CRC32 verified!)
./tools/remo.py fs-ls                              # List transactional CoW files in REMOXFS
./tools/remo.py install zig-out/bin/smp_stress.rapp && ./tools/remo.py run smp_stress
```

## Verified Real Hardware
- **Raspberry Pi 2 Model B (1 GB, BCM2836, Quad-Core Cortex-A7 @ 1.0 GHz + VideoCore IV 12-QPU @ 300 MHz)** — `kernel7.img`, **4/4 ARM cores + 12/12 GPU QPUs ONLINE**, `1920×1080 @ 60.0 FPS` tear-free VSync hardware 3D (`3.0 ms` GPU, `3.3 ms` Core 1 geometry), 44.1 kHz Core 2 HDMI audio, Core 3 live video streaming + zero-reboot OS-0 self-healing, `remox.local` SSH-2 + IPv6, 500 Hz Logitech USB HID mouse/keyboard on an **LG CX 65" OLED**.
- **Raspberry Pi 1 Model B+ (512 MB, BCM2835, ARM1176JZF-S @ 1.0 GHz)** — `kernel.img`, locked 50.0 FPS, direct HDMI audio.

## License

Released under the [Unlicense](LICENSE) (clean-room OS code only; *Nexus 7* original artwork, 3D geometry, animations, and music remain copyright of Andromeda and their respective authors).
