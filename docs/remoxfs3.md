# REMOXFS v3 and REMOX Packages

REMOXFS v3 is an original Zig filesystem for a sector range. It borrows ideas from copy-on-write storage systems, including immutable snapshots and checksummed parent references. It has its own format. It cannot import a ZFS pool.

## Upgrade a native v2 partition

Use a backup and a trusted LAN. Run these commands from the REMOX checkout, with `PI` set to the board's address. Boot or hotload a kernel containing the v3 driver and return to the desktop.

```sh
python3 tools/remo.py --ip "$PI" sd-info
python3 tools/remo.py --ip "$PI" fs-ls
```

If the listing already says v3, skip migration. For a v2 partition, set `TXG` to the current transaction number from that listing. Preserve the listing and the names of any snapshots for comparison.

```sh
python3 tools/fs3.py --ip "$PI" migrate --txg "$TXG"
python3 tools/remo.py --ip "$PI" fs-ls
python3 tools/fs3.py --ip "$PI" snapshots
```

Migration requires the ARMv7 native partition, both v2 root generations, an unused v2 catalog slot and a contiguous free tail. It checks active, backup and snapshot extents, copies logical file contents with version and author metadata, and reads back the data. A failed primary file checksum can fall back to the legacy redundant extent. It imports the snapshot directories before the live directory and publishes the v2 reservation last. The v3 driver mounts the result by following `sys/remoxfs.v3`. Reformatting, editing that reservation or rolling back from an old v2 kernel can lose access to v3. Treat the legacy view as read-only. No FAT boot files change during migration.

The Pi 2 migration from transaction 15 retained 12 files and the genesis snapshot. The v3 range is 29,897,480 KiB, about 28.5 GiB. Most of the remaining partition is reserved for the legacy copy and its widely separated redundant extents. A RAM-only kernel update still needs a v3-capable image after a cold reset.

After installation of the BFG package and descriptor, the Pi completed a scrub at transaction 541 over 16 file versions and 4,091,417,840 bytes. The later Matrix service files went through separate upload and signature checks.

## Storage semantics

* Two 512-byte roots alternate by transaction number. The newest valid root names immutable directory and snapshot chains. Sector addresses, logical sizes, counts, versions and transaction numbers use 64-bit fields. The Pi SD adapter still has a 32-bit LBA limit.
* Each file occupies consecutive 256 KiB logical records with a final partial record as needed. Each record has a trailer sector containing its CRC32 and location. Reads verify the affected records. The file entry covers the complete logical CRC. A write advances only after SD readback matches. Files and snapshots have names of up to 234 bytes.
* One pending upload can be resumed. Every 8 MiB a root records the committed offset and running CRC. Readers keep seeing the prior file until the final publish. Stopping an upload leaves it pending. Repeat the same command to resume. To discard that unpublished transfer, use `python3 tools/fs3.py --ip "$PI" cancel NAME HEX_CRC32` with the exact path and source CRC.
* The allocation strategy is append-only. Replacements, deletions and snapshot changes consume space. Use `fs-gc` over SSH for manual reclamation after a backup. Finish or cancel pending transfers first. Pinned snapshots block reclamation. Review them before using `fs-rmsnap NAME`, which permanently removes that rollback point. Normally the unused tail must fit a second copy of all live records, directory nodes and the host identity. Run maintenance before the card fills. If an interruption left the committed tree entirely beyond the compacted range, rerunning `fs-gc` reuses it without another tail allocation. The operation is synchronous. Run a scrub afterwards. There is no parity, deduplication or automatic data repair. Directory lookup is linear. Large listings may exceed one control response. The bounded RAM adapter supports random reads across multi-gigabyte files.
* `python3 tools/fs3.py --ip "$PI" scrub` checks current files and all saved versions, one record per desktop iteration. It stops on corruption or a generation change. The SSH shell also supports `fs-scrub start` and `fs-scrub` for progress. A scrub can take several minutes.
* A v3 host identity allocation uses a separate metadata sector outside directory rollback. The seed stays on the SD card in plaintext. Never share an image containing the host key or licensed content.

## Nexus 7 on the Pi 2

Install the [signed Matrix services](matrix-services.md) once on a v3-capable Pi 2. The v2 migration preserves `/usr/share/nexus7/assets.pak` and `/usr/share/nexus7/engine.js` if present. Both the native Zig player and the JavaScript player use the same pack. The desktop and the P2D3 corridor can run with neither file installed.

The native engine reads the pack into a reserved 4 MiB region at 176 MiB on the first request after loading a kernel. The loader checks the size, format and SHA-256 against the [generated layout](../src/nexus7_layout.zig) before using any offset. A missing or incompatible file leaves the player unavailable and records the error in the system log. Further launches reuse the verified RAM copy until the next kernel reload. JavaScript gets private writable copies of requested resources. The JS source uses a separate 1 MiB region.

To check the migrated installation, run these commands from the REMOX checkout on a trusted LAN.

```sh
python3 tools/fs3.py --ip "$PI" stat usr/share/nexus7/assets.pak
python3 tools/fs3.py --ip "$PI" stat usr/share/nexus7/engine.js
python3 tools/remo.py --ip "$PI" app nexus7
python3 tools/remo.py --ip "$PI" log
python3 tools/remo.py --ip "$PI" app desktop
```

On a fresh v3 installation, use your own extracted files in `../nexus7/assets`. The check below reconstructs the local pack, verifies its layout and fails if any of the 56 payloads or the JS bundle appear in the Pi 2 image. It also works with the P2D3 image path.

```sh
zig build -Dpi2-only=true
python3 tools/pack_assets.py --check-image zig-out/bin/kernel7.img
python3 tools/services.py install --ip "$PI" --bin zig-out/bin
python3 tools/fs3.py --ip "$PI" put zig-out/share/assets.pak usr/share/nexus7/assets.pak
python3 tools/fs3.py --ip "$PI" put assets/nexus7_engine.js usr/share/nexus7/engine.js
```

The existing RMXPAK01 format permits direct indexing by the native player. Keep the pack private. A deliberate change to the native asset set requires checking its compatibility with the renderer, running `python3 tools/pack_assets.py --layout src/nexus7_layout.zig` and rebuilding the kernel. Normal launches only need the installed pack. The legacy ARMv6 player still embeds its resources.

After packing, run the player comparison on a little-endian host. It checks the pack digest and frame CRCs at three points in each of 18 selections against the earlier embedded player.

```sh
zig run -lc -O ReleaseFast --dep engine --dep layout \
  -Mroot=tools/check_nexus7.zig -Mlayout=src/nexus7_layout.zig \
  -Mengine=../nexus7/src/engine/root.zig <zig-out/share/assets.pak
```

## Package and distribution format

Use `tools/rpg.py` with a local input tree. Output must lie outside that tree. For a complete service example see [P2D3](https://github.com/aivastus/p2d3).

```sh
python3 tools/rpg.py pack example.rpg --root ./assets
python3 tools/rpg.py list example.rpg
python3 tools/rpg.py verify example.rpg --root ./assets
python3 tools/fs3.py --ip "$PI" put example.rpg usr/share/example.rpg
python3 tools/fs3.py --ip "$PI" stat usr/share/example.rpg
```

The Python builder and Zig reader use little-endian integers. All checksums in this format are CRC32. They detect corruption and supply no publisher authentication.

| Object | Layout |
| --- | --- |
| RPG header, 64 bytes | `RMXRPG01`, record size, file count, chunk count, index CRC, total logical bytes, archive length, header CRC over the first 40 bytes, zero padding |
| File record, 128 bytes | NUL-padded 112-byte relative UTF-8 name, 64-bit size, first chunk and chunk count |
| Chunk record, 24 bytes | 64-bit absolute archive offset, stored size, raw size, stored CRC and raw CRC |
| Payloads | Each chunk holds up to 256 KiB of input. An independent XZ stream uses LZMA2 with a 256 KiB dictionary and CRC32. Equal stored and raw lengths indicate uncompressed bytes. |
| PRG descriptor, 272 bytes | `RMXPRG01`, 16-byte registered service, 64-bit package size, index CRC, 120-byte package path, 112-byte member path, CRC over the preceding 268 bytes |

The current loader permits 4,096 files and 65,536 chunks per archive. These are package index budgets, separate from the filesystem's directory size. In addition to `rpg.loadProgram` (used by `p2d3.corridor.v1` PRG descriptors), `rpg.loadMember` allows Matrix services to unpack a verified member directly from an installed `.rpg` archive into a bounded RAM cache.

### Doom 3 asset package (`usr/share/doom3-data.rpg`)

Users with a purchased copy of Classic Doom 3 (1.3.1 `pak000.pk4`..`pak004.pk4`) can pack authentic T-Format textures, 22.05 kHz PCM SFX, and pre-baked `.proc` map geometry into a private `doom3-data.rpg` archive and install it on REMOXFS v3 (see [docs/doom3.md](doom3.md)):

```sh
python3 tools/doom3_pack.py --src /path/to/doom3/base --out /tmp/doom3.d3p --rpg /tmp/doom3-data.rpg
python3 tools/fs3.py --ip "$PI" put /tmp/doom3-data.rpg usr/share/doom3-data.rpg
python3 tools/fs3.py --ip "$PI" stat usr/share/doom3-data.rpg
```

The UDP client paces 1,400-byte fragments, resends missing fragments, checks prefix and final CRCs, then compares the first, middle and last reads. The client skips an existing file only when size, CRC and sample bytes agree. For files up to 1,024 bytes this compares every byte, including the complete PRG descriptor. Use a full scrub if you need to recheck the SD data independently.

## Tests

```sh
zig test src/remoxfs.zig
zig test src/rpg.zig
python3 tools/test_rpg.py
```
