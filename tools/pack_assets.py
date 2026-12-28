#!/usr/bin/env python3
"""Pack all 56 Nexus 7 binary assets into a single zero-copy RMXPAK01 archive for REMOXFS v2 (/usr/share/nexus7/assets.pak)."""

import os
import struct
import sys
import zlib

ASSETS = [
    "nexus7.mod",
    "sin_lut.bin",
    "part01_init.bin", "part01_dlta.bin", "part01_font.bin", "part01_fade_curve.bin", "part01_palettes.bin",
    "part02_voxel_map.bin", "part02_logo.bin", "part02_sin4k.bin", "part02_palette.bin",
    "part03_title_pixels.bin", "part03_palette.bin",
    "part04_bg.bin", "part04_sphere_shade.bin", "part04_palette.bin",
    "part05_mesh1_verts.bin", "part05_mesh1_faces.bin", "part05_mesh2_verts.bin", "part05_mesh2_faces.bin",
    "part05_palette.bin", "part05_sprites.bin",
    "part06_palette.bin",
    "part07_palette.bin",
    "part08_palettes.bin", "part08_bg.bin", "part08_caption.bin", "part08_phaseb_font.bin", "part08_phaseb_widths.bin",
    "part09_texture.bin", "part09_sprites.bin",
    "part10_center.bin", "part10_top.bin", "part10_bot.bin", "part10_palettes.bin",
    "part11a_palette.bin", "part11a_data.bin",
    "part11b_texture.bin", "part11b_bg.bin", "part11b_palettes.bin", "part11b_sphere.bin", "part11b_uv.bin", "part11b_env.bin",
    "part12_ramps.bin", "part12_sprites.bin",
    "part13_palette.bin", "part13_frames.bin", "part13_vfont.bin", "part13_widths.bin", "part13_scrolltext.bin",
    "part14_font.bin", "part14_widths.bin", "part14_palette.bin", "part14_triangle.bin", "part14_fly_ramp.bin", "part14_fly_verts.bin",
]


def main() -> None:
    src_dir = sys.argv[1] if len(sys.argv) > 1 else "../nexus7/assets"
    out_path = sys.argv[2] if len(sys.argv) > 2 else "zig-out/share/assets.pak"
    os.makedirs(os.path.dirname(out_path), exist_ok=True)

    blobs = []
    for name in ASSETS:
        p = os.path.join(src_dir, name)
        blobs.append((name, open(p, "rb").read()))

    hdr_sz = 16
    idx_sz = len(blobs) * 40
    cur_off = (hdr_sz + idx_sz + 15) & ~15

    entries = bytearray()
    payload = bytearray()
    for name, data in blobs:
        nb = name.encode("ascii")
        assert len(nb) <= 32, f"Asset name too long: {name}"
        entries.extend(struct.pack("<32sII", nb.ljust(32, b"\x00"), cur_off, len(data)))
        payload.extend(data)
        pad = (4 - (len(data) & 3)) & 3
        if pad:
            payload.extend(b"\x00" * pad)
        cur_off += len(data) + pad

    pad_after_idx = ((hdr_sz + idx_sz + 15) & ~15) - (hdr_sz + idx_sz)
    out = bytearray()
    out.extend(struct.pack("<8sII", b"RMXPAK01", len(blobs), cur_off))
    out.extend(entries)
    out.extend(b"\x00" * pad_after_idx)
    out.extend(payload)

    with open(out_path, "wb") as f:
        f.write(out)
    crc = zlib.crc32(out) & 0xFFFF_FFFF
    print(f"Packed {len(blobs)} assets -> {out_path} ({len(out) / 1024:.1f} KB, CRC32=0x{crc:08X})")


if __name__ == "__main__":
    main()
