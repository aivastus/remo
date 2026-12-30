# Matrix services and live video on Pi 2

The Pi 2 resident image contains the PL2 Foundation, the PL1 Matrix, provisioning, drivers and application launch and display loops. Application implementations load from REMOXFS v3. The signed services run as trusted PL1 code in a shared address space. The PL0 application loader is a separate interface. The legacy ARMv6 build retains its embedded desktop and player.

| Disk service | Responsibility |
| --- | --- |
| `desktop.rms` | Window management, launcher, monitor, notepad and glyph cache |
| `tvcal.rms` | [Physical display calibration](torus4k.md) and input handling |
| `scenes.rms` | Gyroscope geometry and the optional P2D3 geometry module |
| `quickjs.rms` | JavaScript interpreter |
| `nexus7.rms` | Native player, mixer and scene submission |
| `quake.rms` | Quake 1 Shareware engine (ARMv7 NEON + 3-Core SMP + 4K HVS) |
| `doom3.rms` | [Bare-metal Doom 3 engine](doom3.md) (12-QPU TMU0 T-Format, `.proc` PVS, 8-voice PCM, DualSense) |

The desktop, TV Calib and scenes use separate 6 MiB banks beginning at 336, 342 and 348 MiB. Quake (`quake.rms`, Role 5) occupies 512–520 MiB and Doom 3 (`doom3.rms`, Role 6) occupies 552–558 MiB (with its unpacked `doom3-data.rpg` RAM cache at 560–576 MiB). Each bank has separate code, constants and writable storage regions sealed W^X by PL2 Hyp. Keep the signed interface and host definitions in sync. The system checks all entry pointers before invoking them. A desktop refresh occurs at re-entry via `app desktop`. Save open work before replacing the desktop because a new service starts with fresh state. TV Calib and Doom 3 pick up changes on their next launch.

## Build and install

Use Zig 0.17.x, Python 3 and an OpenSSL executable with Ed25519 and `pkeyutl -rawin` support. Keep the sibling Nexus 7 engine checkout alongside REMOX. Run on a trusted LAN with `PI` set to the board address. The example below uses the standard image. A kernel upload interrupts work and replaces the running image in RAM. Skip that command when updating services on a compatible system.

```sh
zig build -Dpi2-only=true
python3 tools/remo.py --ip "$PI" push zig-out/bin/kernel7.img
```

Wait for the desktop or the Matrix recovery prompt. Check `fs-ls` and follow the [v3 migration guide](remoxfs3.md) if the partition still uses v2. Install the services, then verify QuickJS. The player also needs its [asset pack](remoxfs3.md#nexus-7-on-the-pi-2).

```sh
python3 tools/services.py install --ip "$PI" --bin zig-out/bin
python3 tools/remo.py --ip "$PI" app desktop
python3 tools/fs3.py --ip "$PI" put zig-out/bin/torus4k.rapp bin/torus4k.rapp
python3 tools/fs3.py --ip "$PI" put zig-out/bin/rgb4k.rapp bin/rgb4k.rapp
python3 tools/fs3.py --ip "$PI" put zig-out/bin/rogue_exploit.rapp bin/rogue_exploit.rapp
python3 tools/fs3.py --ip "$PI" put zig-out/bin/wcet_hog.rapp bin/wcet_hog.rapp
# Skip this file if the volume already has a customized shader.
python3 tools/fs3.py --ip "$PI" put zig-out/bin/nexus_wide.rex nexus_wide.rex
python3 tools/remo.py --ip "$PI" js '2**10'
python3 tools/remo.py --ip "$PI" app nexus7
python3 tools/remo.py --ip "$PI" stage 6
python3 tools/remo.py --ip "$PI" log
```

For a player-only update, use the commands below. From P2D3 use `tools/build-pi.sh services`, `../remo/tools/services.py` and `--bin zig-out/bfg/bin`. Both projects must use the same REMOX signing key.

```sh
zig build services -Dpi2-only=true
python3 tools/services.py install --ip "$PI" --bin zig-out/bin --only nexus7
python3 tools/remo.py --ip "$PI" log
```

## What can keep running

* The first build creates a local Ed25519 private key at `.remox/service-key.pem` with owner-only permissions. Back it up privately. The kernel embeds its public key. Using another key requires a matching kernel and new service signatures. This key is independent of the board's SSH host identity.
* [The linker scripts](../services) place code, constants and writable state at addresses defined by the [ARM hard-float ABI](../src/service_abi.zig). An RMS image consists of a 32-byte `RMXSVC01` header, code, constants, initial data and a 64-byte signature. Six little-endian 32-bit header fields carry version, role, the three section lengths and workspace size. The signature covers the header and all three sections.
* [Matrix 0](../src/matrix_services.zig) verifies the staged image before publishing an upload and again on activation. [The verifier](../src/service_image.zig) checks section bounds, workspace limits, role and entry points. Hyp switches the executable area to writable and execute-never for replacement. Matrix synchronizes the code caches before Hyp seals it again.
* An active native player can accept a new version between frames. The signed `N7STATE1` contract must match the schema, workspace size, base address and pack digest. There can be no initial data to restore. Bump the schema for any change to layout, pointer lifetime or ownership. A matching size alone cannot prove compatibility.
* Core 2 runs the old mixer during SD reads and verification. It pauses briefly for code replacement. The handoff retains the workspace and timeline. Look for `state retained` in the log. During two consecutive updates on the Pi, Gollum stayed at epoch 12 and the HDMI and HLS audio counters advanced without extra padding. This check gives no worst-case scheduling guarantee.
* Incompatible player changes wait for relaunch. QuickJS is refreshed at a safe initialization outside an active JS player. Changes to the Foundation, Matrix, drivers or ABI still require coordinated restart. The upload tool can send an LZ4-compressed XOR delta when the board verifies the cached base and the patch saves space. The board checks the reconstructed digest. Use `push --full` to skip deltas.
* Service signatures apply only to RMS files. The default kernel authenticates REMO-NET uploads with the [board control key](../README.md#remote-access-setup). Authenticated boot and rollback protection remain open work. See [the audit](foundation-audit.md#protection-boundary).

## Renderer and stream

The native demo advances at 50 ticks per second. Selection 6 exports an optional `N7TRI001` scene callback. The player supplies projected triangles to the Matrix-owned VC4 buffer. A 1440 × 1080 viewport preserves the 4:3 image on a 1920 × 1080 surface. Geometry, sorting and sprite timing are shared with the software version. GPU interpolation can differ from the original palette steps. Other selections, the HUD and the exit prompt use software rendering. The end screen retains its original behavior.

Core 2 services HDMI audio every 4 ms and feeds a PCM tap. Core 3 captures video, drives the ISP and H.264 encoder, and multiplexes AAC-LC into HLS. Core 0 serves HTTP. The transport is best effort. A missed video deadline can delay audio delivery. The AAC writer requantizes to fit a 1,280-byte packet budget. It keeps a sample clock across segment boundaries and waits for a complete audio block when the tap is briefly short.

Open `http://<board-ip>/live.m3u8` in QuickTime Player. On the Mac, use FFmpeg and ffprobe on PATH. The check reads fresh segments into memory, checks timestamps and AAC size, decodes both tracks and optionally inspects QuickTime's system log. For a useful log sample, play only that stream in QuickTime. An empty log fails the QuickTime check. Log entries are process-wide. The checks cannot rule out every audible artifact.

```sh
python3 tools/fs3.py --ip "$PI" hardware
python3 tools/check_stream.py --ip "$PI" --quicktime --segments 12
python3 tools/fs3.py --ip "$PI" hardware
```

Compare changes in `padded`, `tap overruns`, `timeouts` and the ISP counters. `flip DMA us` is the last completed V3D snapshot. The following endpoints change the single encoder for all viewers. Allow the new mode to settle before starting a check.

| HTTP path | Encoded size | Target fps | Sample fps from a 640 × 360 source |
| --- | --- | ---: | ---: |
| `/h264res/2` | 640 × 360 | 50 | 50.0 |
| `/h264res/0` | 1280 × 720 | 30 | 29.96 |
| `/h264res/1` | 1920 × 1080 | 30 | 21.22 |

A larger stream does not restore detail from a small source. During the native 1080p GPU scene, copying the full display page took about 25–30 ms per captured frame. The Pi reported about 46–50 local frames per second with 720p streaming active. The Mac received 16.4 fps in a six-segment sample. Display refresh, completed renders and encoded frame rates are separate measurements.
