# REMO — Bare-Metal Zig Operating System for Raspberry Pi

A zero-Linux, zero-libc, freestanding **Zig** operating system / unikernel for **Raspberry Pi 1 / Zero / 2 / 3** (BCM2835 / BCM2836 / BCM2837), built in one wild Sunday night hack to boot straight from silicon into:

- **REMO Desktop GUI** (`960×540` — exact 2×2 integer scale to 1080p, 4×4 to 4K): an original Xerox PARC / HCI-inspired windowing system with Fitts's Law infinite-edge top bar, draggable paper-white windows, offset drop shadows, 48×48 procedural pixel-art application icons, and a live **Mars Rover System Inspector**.
- **Andromeda's *Nexus 7* (1994 Amiga AGA Demo)** powered by the sibling clean-room Zig engine (`../nexus7`), running at **locked 50.0 FPS** (`1080p50` PAL 1:1 refresh) with pure OLED-black 4:3 pillars and a **5-tap accidental-exit guard** (`5× ESC` or `5× L+R mouse click` returns cleanly to REMO Desktop).
- **Direct Bare-Metal HDMI Audio** — no Linux, no ALSA, no VCHIQ! Drives BCM283x `HDMI` + `HD` MAI hardware registers, CEA-861 Audio InfoFrame, CRP `N/CTS` clock regeneration (`165,000` @ `148.5 MHz` pixel clock), IEC958 stereo framing, and 4-chunk cyclic BCM DMA (`DREQ 17`) at 44.1 kHz stereo.
- **Native `1920×1080` Broadcast TV Calibration Test Card** — Philips PM5544 / SMPTE-inspired calibration screen with a **1-pixel GREEN inner border** and **1-pixel RED outer border** resizable with the USB mouse or 1 px keyboard steps, broadcasting exact calibrated visible dimensions over the LAN.
- **Full Bare-Metal USB 2.0 + Ethernet + DHCP + HID Stack** — Synopsys DWC2 Host Controller, LAN9514 5-port USB 2.0 Hub, SMSC9514 Ethernet (async non-blocking Channel 1 RX), DWC2 Split Transactions (`SSPLIT`/`CSPLIT`) for Low/Full-Speed USB HID Boot Keyboard & Mouse, ARP responder, DHCP client, and UDP control.
- **REMO-NET "Mars Rover" Live OS Hot-Reload & Remote Debugging** — Push a freshly compiled `kernel.img` / `kernel7.img` over Ethernet in ~1 second (CRC32-verified, L1+L2 `DCCMVAC` cache flush, high-RAM trampoline chainload at `0x8000`) protected by a **15-second BCM Hardware Watchdog** that auto-reboots back to the golden SD card ROM if an experimental build ever crashes.

## Architecture

| File | Role |
| :--- | :--- |
| [build.zig](build.zig) & [linker.ld](linker.ld) | Universal freestanding ARMv6 (`kernel.img` — Pi 1/Zero) + ARMv7 (`kernel7.img` — Pi 2/3) build embedding `../nexus7` assets (~2.4 MB total) |
| [src/start_v6.S](src/start_v6.S) & [src/start_v7.S](src/start_v7.S) | ARM boot stubs (HYP→SVC drop, secondary core park, VFP/NEON enable, position-independent hot-reload trampoline) |
| [src/mmu.zig](src/mmu.zig) | 16 KB 1:1 flat L1 Section MMU enabling L1/L2 caches + write buffer while keeping `.dma_uncached` and the 64 MB VideoCore aperture coherent |
| [src/mailbox.zig](src/mailbox.zig) | VideoCore Property Mailbox (board/CPU/MAC/memory probes, bare-metal 1.0 GHz Turbo clock governor, dynamic framebuffer allocation) |
| [src/hdmi_audio.zig](src/hdmi_audio.zig) | Direct-register BCM283x HDMI MAI + CEA-861 Audio InfoFrame + IEC958 + cyclic DMA Channel 5 (`DREQ 17`) |
| [src/usb_eth.zig](src/usb_eth.zig) | Bare-metal DWC2 USB 2.0 Host + LAN9514 Hub + SMSC9514 Ethernet + Split-Transaction HID Keyboard & Mouse |
| [src/net.zig](src/net.zig) & [src/hotload.zig](src/hotload.zig) | Ethernet / ARP / IPv4 / UDP / DHCP + REMO-NET live control, remote screenshot, log streaming, L1+L2 chainloader & BCM hardware watchdog |
| [src/desktop.zig](src/desktop.zig) | Xerox PARC / HCI-inspired bare-metal windowing desktop (`960×540`) |
| [src/testcard.zig](src/testcard.zig) | Native `1920×1080` Broadcast TV Calibration Test Card (1 px green/red border, mouse edge-drag) |
| [tools/remo.py](tools/remo.py) | Mac/Linux Mars Rover CLI (`discover`, `status`, `screen`, `log`, `bench`, `app`, `stage`, `testcard`, `cal`, `push`, `reboot`) |

## Build & Boot

Requirements: **Zig 0.17.x** and the extracted sibling [`../nexus7`](../nexus7) engine repository.

```bash
# Compile both kernel.img (Pi 1 / Zero) and kernel7.img (Pi 2 / Pi 3) in ReleaseFast (-O3)
zig build
```

Copy these 6 files onto a FAT32-formatted SD card:
1. Official Raspberry Pi GPU firmware (`bootcode.bin`, `start.elf`, `fixup.dat` from `raspberrypi/firmware/boot/`)
2. `firmware/config.txt`
3. `zig-out/bin/kernel.img` and `zig-out/bin/kernel7.img`

### Test in QEMU

```bash
qemu-system-arm -M raspi2b -kernel zig-out/bin/kernel7.elf -serial stdio
qemu-system-arm -M raspi1ap -kernel zig-out/bin/kernel.elf -serial stdio
```

### Mars Rover Live Control & Hot-Reload (`tools/remo.py`)

```bash
./tools/remo.py discover                           # Auto-find REMO on local LAN
./tools/remo.py status                             # Live FPS, render/blit ms, HDMI, IP, TV calibration
./tools/remo.py screen shot.png                    # Capture live framebuffer screenshot over Ethernet
./tools/remo.py log                                # Stream 16 KB circular boot/runtime log
./tools/remo.py bench                              # Benchmark all 18 Nexus 7 stages live on hardware
./tools/remo.py app desktop|nexus7|testcard        # Switch active OS mode remotely
./tools/remo.py stage 1..18                        # Jump live to any Nexus 7 stage
./tools/remo.py push zig-out/bin/kernel7.img       # Hot-reload new OS in ~1s (15s watchdog protected)
./tools/remo.py reboot                             # Hardware watchdog reboot to golden SD ROM
```

## Verified Real Hardware
- **Raspberry Pi 1 Model B+ (512 MB, BCM2835, ARM1176JZF-S @ 1.0 GHz)** — `kernel.img`, locked 50.0 FPS, direct HDMI audio on LG CX OLED
- **Raspberry Pi 2 Model B (1 GB, BCM2836, Quad-Core Cortex-A7 @ 1.0 GHz)** — `kernel7.img`, locked 50.0 FPS (`3.6 ms` render + `1.0 ms` blit), direct HDMI audio, LAN9514 Ethernet + DHCP, Logitech USB HID Keyboard & Mouse

## License

Released under the [Unlicense](LICENSE) (clean-room OS code only; *Nexus 7* original artwork, 3D geometry, animations, and music remain copyright of Andromeda and their respective authors).
