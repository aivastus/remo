#!/usr/bin/env python3
"""Compile authentic Classic Doom 3 1.3.1 base/pak00*.pk4 textures & sounds into REMOX `doom3.d3p`.

Reads ONLY the user's local purchased Doom 3 `base/pak00*.pk4` archives (never commits any game data).
Outputs a compact ~2 MB binary pack containing:
  - 512x512 VideoCore IV native T-Format BGRA8888 texture atlas (18 authentic Doom 3 surfaces)
  - 10 authentic Doom 3 22.05 kHz 16-bit PCM sound effects (Shotgun, Plasma, BFG, Explosion, Imps, etc.)
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
import glob
import io
import math
import os
import re
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from PIL import Image, ImageEnhance

CAMPAIGN_MAPS = [
    "maps/game/mars_city1",      # 00: Mars City (Arrival)
    "maps/game/mc_underground",  # 01: Mars City Underground
    "maps/game/mars_city2",      # 02: Mars City 2 (Invasion)
    "maps/game/admin",           # 03: Administration
    "maps/game/alphalabs1",      # 04: Alpha Labs - Sector 1
    "maps/game/alphalabs2",      # 05: Alpha Labs - Sector 2
    "maps/game/alphalabs3",      # 06: Alpha Labs - Sector 3
    "maps/game/alphalabs4",      # 07: Alpha Labs - Sector 4
    "maps/game/enpro",           # 08: EnPro Plant
    "maps/game/commoutside",     # 09: Communications Transfer
    "maps/game/comm1",           # 10: Communications
    "maps/game/recycling1",      # 11: Monorail Skybridge
    "maps/game/recycling2",      # 12: Recycling - Sector 2
    "maps/game/monorail",        # 13: Monorail
    "maps/game/delta1",          # 14: Delta Labs - Level 1
    "maps/game/delta2a",         # 15: Delta Labs - Level 2a
    "maps/game/delta2b",         # 16: Delta Labs - Level 2b
    "maps/game/delta3",          # 17: Delta Labs - Level 3
    "maps/game/delta4",          # 18: Delta Labs - Level 4
    "maps/game/hell1",           # 19: Hell
    "maps/game/delta5",          # 20: Delta Complex
    "maps/game/cpu",             # 21: Central Processing
    "maps/game/cpuboss",         # 22: Central Server Banks
    "maps/game/site3",           # 23: Site 3
    "maps/game/caverns1",        # 24: Caverns - Area 1
    "maps/game/caverns2",        # 25: Caverns - Area 2
    "maps/game/hellhole",        # 26: Primary Excavation (Cyberdemon)
    "maps/game/mp/d3dm1",        # 27: Tomiko Reactor Arena
]

ATLAS_W = 512
ATLAS_H = 512
TILE_SZ = 128

# Authentic Classic Doom 3 1.3.1 textures (searched across pak001..pak004.pk4, with fallbacks)
TILE_CANDIDATES = [
    # 0: uac_wall — Riveted UAC Mars City steel wall panel
    ["dds/textures/base_wall/boxpanel_d.dds", "dds/textures/base_wall/a_r2panel_d.dds"],
    # 1: floor_grate — Industrial steel diamond-plate / floor grating
    ["dds/textures/base_floor/diamond05rust_d.dds", "dds/textures/base_floor/a_sflgrate2diag_d.dds"],
    # 2: tech_ceil — Ribbed overhead vent ceiling panel
    ["dds/textures/base_wall/a_pipevent_2_d.dds", "dds/textures/base_wall/gotbwall1vent_d.dds"],
    # 3: hazard_rib — UAC bulkhead steel with yellow/black hazard caution stripe
    ["dds/textures/base_trim/dangertrim_d.dds", "dds/textures/base_trim/bluetex4r_danger_d.dds"],
    # 4: terminal_cyan — UAC Mars City glowing telemetry monitor
    ["dds/guis/assets/cpuserver/uac.dds", "dds/models/mapobjects/monitors/controlmonitor.dds"],
    # 5: terminal_red — UAC Alert / Mars status screen
    ["dds/guis/assets/cpuserver/mars2.dds", "dds/guis/assets/cpuserver/uacb1alt.dds"],
    # 6: hell_stone — Charred Hell basalt / bricks
    ["dds/textures/hell/bricks1a_d.dds", "dds/textures/hell/warprockc_d.dds"],
    # 7: lava_flow — Bright molten Hell lava fissures
    ["textures/hell/lava1.tga", "textures/hell/cracked2lava.tga", "dds/textures/hell/cracked2lava.dds", "dds/textures/hell/lavascroll.dds", "dds/textures/hell/lfwall27alava_d.dds"],
    # 8: demon_flesh — Authentic Doom 3 Hell Imp skin
    ["models/monsters/imp/a_imp_d08a.tga", "dds/models/monsters/imp/a_imp_d08a.dds"],
    # 9: trooper_armor — Authentic Doom 3 UAC Marine / Z-Sec body armor
    ["dds/models/characters/male_npc/marine/marine.dds", "models/characters/male_npc/marine/marine.tga"],
    # 10: crate_uac — Authentic UAC shipping crate
    ["models/mapobjects/shipping_crates/shipping_crates.tga", "models/mapobjects/shipping_crates/shipping_crates3.tga"],
    # 11: light_grille — UAC glowing reactor ceiling light fixture
    ["dds/textures/base_light/a_reactorlight1_d1c.dds", "dds/textures/base_light/a_trimlight_01_fin.dds"],
    # 12: pipe_rust — Authentic Doom 3 industrial metal pipes
    ["dds/textures/recyc_wall/dirtypipe01_d03_fin.dds", "dds/textures/recyc_wall/corrugated01_d4_fin.dds"],
    # 13: weapon_steel — Authentic Doom 3 Plasma Rifle receiver metal
    ["dds/models/weapons/plasmagun/plasmagun_d.dds", "dds/models/weapons/plasmagun/plasmagun_world_d.dds"],
    # 14: reactor_core — Electric cyan plasma canister / containment core
    ["dds/models/weapons/plasmagun/pl_can_blue.dds", "dds/textures/base_light/tlight01blue_d.dds"],
]

BARREL_CANDIDATES = [
    "models/mapobjects/fuel_barrel/exp_barrel2_red.tga",
    "models/mapobjects/fuel_barrel/exp_barrel.tga",
]
MARS_CANDIDATES = [
    "dds/textures/skies/hellsky2.dds",
    "textures/skies/hellsky2.tga",
    "dds/guis/assets/cpuserver/mars2.dds",
]

# 13 Authentic Doom 3 Sound Effects + Music from pak003.pk4
SFX_SPECS = [
    ("shotgun",   ["sound/weapons/shotgun/fire/sgfire_01.wav"], 0.85),
    ("plasma",    ["sound/ed/plasma/2plasma_fire1.wav", "sound/weapons/plasmagun/plasma_use_01.wav"], 0.45),
    ("bfg",       ["sound/ed/bfg/bfg_fire.wav", "sound/ed/bfg/bfg_explode1.wav"], 1.35),
    ("hit",       ["sound/monsters/imp/1shot_thud_03.ogg", "sound/monsters/imp/1shot_attack_01.ogg"], 0.35),
    ("pain",      ["sound/player/pain/medpain_01.ogg", "sound/player/pain/largepain_01.ogg"], 0.55),
    ("boom",      ["sound/weapons/explosions/barexp_01a.wav", "sound/weapons/explosions/explode_01.wav"], 1.45),
    ("imp_death", ["sound/monsters/imp/imp_death_01.ogg", "sound/monsters/imp/imp_death_02.ogg"], 1.15),
    ("pickup",    ["sound/items/air_cannister/pickup_01.ogg", "sound/items/backpack_pickup.ogg"], 0.55),
    ("step",      ["sound/ed/pinky/metalstep_test21.ogg"], 0.25),
    ("ambient",   ["sound/ambient/burning/loop_flames_01.ogg", "sound/ambient/1shot_eerie_01.wav"], 2.80),
    ("d3theme",   ["sound/musical/d3theme.ogg"], 16.0),
    ("menuclick", ["sound/ed/gui/menuclickup.ogg"], 0.35),
    ("hangar_vo", ["sound/vo/marscity/sec_hangar_primary.ogg", "sound/vo/marscity/comp_announce2.ogg"], 5.5),
]


def t_format_index(x: int, y: int) -> int:
    tile_x = x >> 5
    tile_y = y >> 5
    sub_x = (x >> 4) & 1
    sub_y = (y >> 4) & 1
    micro_x = (x >> 2) & 3
    micro_y = (y >> 2) & 3
    px = x & 3
    py = y & 3
    odd_row = (tile_y & 1) != 0
    tx_ord = (15 - tile_x) if odd_row else tile_x
    if not odd_row:
        sub_idx = sub_y if sub_x == 0 else (3 - sub_y)
    else:
        sub_idx = (1 - sub_y) if sub_x == 1 else (2 + sub_y)
    return (((tile_y * 16 + tx_ord) * 4 + sub_idx) << 8) | ((micro_y * 4 + micro_x) << 4) | (py * 4 + px)


def open_paks(base_dir: Path):
    paks = []
    for p in sorted(glob.glob(str(base_dir / "pak*.pk4"))):
        zf = zipfile.ZipFile(p, "r")
        lut = {n.lower(): n for n in zf.namelist()}
        paks.append((os.path.basename(p), zf, lut))
    if not paks:
        raise SystemExit(f"No pak*.pk4 archives found in {base_dir}")
    return paks


def read_from_paks(paks, candidates):
    for cand in candidates:
        cl = cand.lower()
        for pname, zf, lut in paks:
            if cl in lut:
                return pname, lut[cl], zf.read(lut[cl])
    return None, None, None


def read_image_from_paks(paks, candidates):
    for cand in candidates:
        cl = cand.lower()
        for pname, zf, lut in paks:
            if cl in lut:
                raw = zf.read(lut[cl])
                try:
                    img = Image.open(io.BytesIO(raw)).convert("RGBA")
                    return pname, lut[cl], img
                except Exception:
                    continue
    return None, None, None


def enhance_image(img: Image.Image, size, boost_bright=1.18, boost_contrast=1.15) -> Image.Image:
    img = img.resize(size, Image.Resampling.LANCZOS)
    rgb = img.convert("RGB")
    rgb = ImageEnhance.Brightness(rgb).enhance(boost_bright)
    rgb = ImageEnhance.Contrast(rgb).enhance(boost_contrast)
    return rgb.convert("RGBA")


def decode_sfx_pcm(raw: bytes, ext: str, max_sec: float) -> bytes:
    with tempfile.NamedTemporaryFile(suffix=ext, delete=False) as tf:
        tf.write(raw)
        tmp_path = tf.name
    try:
        cmd = [
            "ffmpeg", "-v", "error", "-y", "-i", tmp_path,
            "-t", f"{max_sec:.2f}",
            "-ac", "1", "-ar", "22050", "-f", "s16le", "pipe:1",
        ]
        pcm = subprocess.check_output(cmd)
        # Ensure even number of bytes (16-bit samples)
        if len(pcm) & 1:
            pcm = pcm[:-1]
        return pcm
    finally:
        os.unlink(tmp_path)


SKIP_MAT_PREFIXES = (
    "textures/sfx/",
    "textures/decals/",
    "textures/common/",
    "textures/editor/",
    "textures/particles/",
    "textures/glass/",
    "textures/fog/",
    "models/mapobjects/fog",
)


def classify_material(mat: str):
    """Map real id Software Doom 3 material name -> (tex_id, emissive_u8, spec_u8)."""
    m = mat.lower()
    if any(k in m for k in ("base_light", "light", "lamp", "glow", "strip")):
        return (11, 225, 140)
    if any(k in m for k in ("plasma", "reactor", "core", "blue", "energy")):
        return (14, 150, 185)
    if any(k in m for k in ("monitor", "screen", "gui", "comp")):
        return (4, 190, 160)
    if any(k in m for k in ("lava", "magma")):
        return (7, 210, 60)
    if any(k in m for k in ("hell", "rock", "brick", "flesh")):
        return (6, 15, 70)
    if any(k in m for k in ("danger", "hazard", "caution", "base_trim", "trim")):
        return (3, 0, 155)
    if any(k in m for k in ("pipe", "conduit", "girder", "support", "recyc")):
        return (12, 0, 145)
    if any(k in m for k in ("crate", "shipping")):
        return (10, 0, 100)
    if any(k in m for k in ("base_floor", "floor", "grate", "diamond", "step", "stair", "catwalk")):
        return (1, 0, 130)
    if any(k in m for k in ("ceil", "vent", "duct")):
        return (2, 0, 115)
    return (0, 0, 115)


def tile_uv_bounds(tex_id: int):
    tx = tex_id & 3
    ty = (tex_id >> 2) & 3
    u0 = tx * 0.25 + 0.005
    v0 = ty * 0.25 + 0.005
    span = 0.25 - 0.010
    return u0, v0, span


def subdivide_tri_uv(v0, v1, v2, depth=0, max_depth=2):
    """Subdivide large tiled wall triangles so UV tiling fits cleanly inside an atlas tile."""
    us = (v0[3], v1[3], v2[3])
    vs = (v0[4], v1[4], v2[4])
    du = max(us) - min(us)
    dv = max(vs) - min(vs)
    if depth >= max_depth or (du <= 1.35 and dv <= 1.35):
        return [(v0, v1, v2)]
    # Split longest edge in UV space
    e01 = abs(v0[3] - v1[3]) + abs(v0[4] - v1[4])
    e12 = abs(v1[3] - v2[3]) + abs(v1[4] - v2[4])
    e20 = abs(v2[3] - v0[3]) + abs(v2[4] - v0[4])

    def mid(a, b):
        nx = a[5] + b[5]
        ny = a[6] + b[6]
        nz = a[7] + b[7]
        nl = math.sqrt(nx * nx + ny * ny + nz * nz) or 1.0
        return (
            (a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5, (a[2] + b[2]) * 0.5,
            (a[3] + b[3]) * 0.5, (a[4] + b[4]) * 0.5,
            nx / nl, ny / nl, nz / nl,
        )

    if e01 >= e12 and e01 >= e20:
        m = mid(v0, v1)
        return subdivide_tri_uv(v0, m, v2, depth + 1, max_depth) + subdivide_tri_uv(m, v1, v2, depth + 1, max_depth)
    elif e12 >= e20:
        m = mid(v1, v2)
        return subdivide_tri_uv(v0, v1, m, depth + 1, max_depth) + subdivide_tri_uv(v0, m, v2, depth + 1, max_depth)
    else:
        m = mid(v2, v0)
        return subdivide_tri_uv(v0, v1, m, depth + 1, max_depth) + subdivide_tri_uv(m, v1, v2, depth + 1, max_depth)


def compile_proc_map(paks, map_rel: str, max_subdiv: int = 1, merge_func_static: bool = True) -> bytes:
    """Compile authentic id Tech 4 .proc + .map into zero-copy D3M3 binary blob (up to 64 areas) for REMOX Pi 2B."""
    _, pname, praw = read_from_paks(paks, [map_rel + ".proc"])
    _, mname, mraw = read_from_paks(paks, [map_rel + ".map"])
    if praw is None or mraw is None:
        raise SystemExit(f"Missing {map_rel}.proc or .map in pak00*.pk4")

    ptxt = praw.decode("latin1")
    mtxt = mraw.decode("latin1")
    SCALE = 0.025  # 40 id units = 1.0 meter

    # 1. Parse interAreaPortals for exact 1-hop & 2-hop 64-bit PVS bitmasks!
    adj = {}
    iap_m = re.search(r"interAreaPortals\s*\{([\s\S]*?)\n\}", ptxt)
    if iap_m:
        for pm in re.finditer(r"/\* iap \d+ \*/\s*(\d+)\s+(\d+)\s+(\d+)", iap_m.group(1)):
            a, b = int(pm.group(2)), int(pm.group(3))
            adj.setdefault(a, set()).add(b)
            adj.setdefault(b, set()).add(a)

    # 2a. Parse func_static entity transforms from .map (skip func_door so doors stay open & walkable!)
    ent_xforms = {}
    for ent in re.findall(r"// entity \d+\s*\{([\s\S]*?)\n\}", mtxt):
        cm = re.search(r"\"classname\"\s+\"([^\"]+)\"", ent)
        if not cm or cm.group(1) != "func_static":
            continue
        nm = re.search(r"\"name\"\s+\"([^\"]+)\"", ent)
        om = re.search(r"\"origin\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
        if not nm or not om:
            continue
        ox, oy, oz = float(om.group(1)), float(om.group(2)), float(om.group(3))
        rotm = re.search(r"\"rotation\"\s+\"([^\"]+)\"", ent)
        if rotm:
            vals = [float(x) for x in rotm.group(1).split()]
            rot = vals if len(vals) == 9 else [1, 0, 0, 0, 1, 0, 0, 0, 1]
        else:
            am = re.search(r"\"angle\"\s+\"([-\d.eE+]+)\"", ent)
            if am:
                ang = math.radians(float(am.group(1)))
                ca, sa = math.cos(ang), math.sin(ang)
                rot = [ca, -sa, 0, sa, ca, 0, 0, 0, 1]
            else:
                rot = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        ent_xforms[nm.group(1)] = (ox, oy, oz, rot)

    # 2b. Parse _area0 .. _area63 models (strip shadowModel sections!) + optional func_static_* detail!
    vert_re = re.compile(
        r"\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)"
    )
    surf_re = re.compile(
        r"/\* surface \d+ \*/ \{\s*\"([^\"]+)\"\s*/\* numVerts = \*/\s*(\d+)\s*/\* numIndexes = \*/\s*(\d+)([\s\S]*?)\n\}"
    )

    def parse_model_tris(mb, xform=None):
        mb = mb.split("\nshadowModel")[0]
        tris_out = []
        for sm in surf_re.finditer(mb):
            mat = sm.group(1)
            if any(mat.lower().startswith(p) for p in SKIP_MAT_PREFIXES):
                continue
            body = sm.group(4)
            raw_verts = []
            last_end = 0
            for vm in vert_re.finditer(body):
                x, y, z, u, v, nx, ny, nz = (float(vm.group(i)) for i in range(1, 9))
                if xform is not None:
                    ox, oy, oz, r = xform
                    wx = r[0] * x + r[1] * y + r[2] * z + ox
                    wy = r[3] * x + r[4] * y + r[5] * z + oy
                    wz = r[6] * x + r[7] * y + r[8] * z + oz
                    wnx = r[0] * nx + r[1] * ny + r[2] * nz
                    wny = r[3] * nx + r[4] * ny + r[5] * nz
                    wnz = r[6] * nx + r[7] * ny + r[8] * nz
                    x, y, z, nx, ny, nz = wx, wy, wz, wnx, wny, wnz
                raw_verts.append((x * SCALE, z * SCALE, y * SCALE, u, v, nx, nz, ny))
                last_end = vm.end()
            if len(raw_verts) < 3:
                continue
            idxs = [int(tok) for tok in body[last_end:].split() if tok.isdigit()]
            tex_id, em_u8, sp_u8 = classify_material(mat)
            u0, v0_tile, span = tile_uv_bounds(tex_id)
            for ti in range(0, len(idxs) - 2, 3):
                i0, i1, i2 = idxs[ti], idxs[ti + 1], idxs[ti + 2]
                if i0 >= len(raw_verts) or i1 >= len(raw_verts) or i2 >= len(raw_verts):
                    continue
                va, vb, vc = raw_verts[i0], raw_verts[i1], raw_verts[i2]
                for sa, sb, sc in subdivide_tri_uv(va, vb, vc, 0, max_subdiv):
                    u_min = math.floor(min(sa[3], sb[3], sc[3]))
                    v_min = math.floor(min(sa[4], sb[4], sc[4]))
                    u_span = max(1.0, max(sa[3] - u_min, sb[3] - u_min, sc[3] - u_min))
                    v_span = max(1.0, max(sa[4] - v_min, sb[4] - v_min, sc[4] - v_min))
                    inv_u = 1.0 / u_span
                    inv_v = 1.0 / v_span

                    def map_v(vt):
                        lu = min(max((vt[3] - u_min) * inv_u, 0.0), 1.0)
                        lv = min(max((vt[4] - v_min) * inv_v, 0.0), 1.0)
                        return (vt[0], vt[1], vt[2], u0 + lu * span, v0_tile + lv * span, vt[5], vt[6], vt[7])

                    ma, mb2, mc = map_v(sa), map_v(sb), map_v(sc)
                    ny_avg = (ma[6] + mb2[6] + mc[6]) / 3.0
                    flags = 1 if ny_avg > 0.65 else (2 if abs(ny_avg) <= 0.65 else 0)
                    tris_out.append((ma, mb2, mc, tex_id, em_u8, sp_u8, flags))
        return tris_out

    area_geoms = {}
    area_boxes = {}
    models = ptxt.split("\nmodel {")
    non_area_models = []
    for mb in models[1:]:
        mm = re.match(r"\s*/\* name = \*/\s*\"([^\"]+)\"", mb)
        if not mm:
            continue
        mname = mm.group(1)
        if mname.startswith("_area"):
            aid = int(mname[5:])
            if aid >= 128:
                continue
            tlist = parse_model_tris(mb, None)
            area_geoms[aid] = tlist
            if tlist:
                xs = [p[0] for t in tlist for p in t[:3]]
                ys = [p[1] for t in tlist for p in t[:3]]
                zs = [p[2] for t in tlist for p in t[:3]]
                area_boxes[aid] = (min(xs), min(ys), min(zs), max(xs), max(ys), max(zs))
        else:
            non_area_models.append((mname, mb))

    fs_added = 0
    if merge_func_static:
        for mname, mb in non_area_models:
            xf = ent_xforms.get(mname)
            if xf is None:
                continue
            px, py, pz = xf[0] * SCALE, xf[2] * SCALE, xf[1] * SCALE
            best_aid = None
            best_d2 = 1e30
            for aid, b in area_boxes.items():
                cx = min(max(px, b[0]), b[3])
                cy = min(max(py, b[1]), b[4])
                cz = min(max(pz, b[2]), b[5])
                d2 = (px - cx) ** 2 + (py - cy) ** 2 + (pz - cz) ** 2
                if d2 < best_d2:
                    best_d2 = d2
                    best_aid = aid
            if best_aid is not None:
                ft = parse_model_tris(mb, xf)
                if ft:
                    area_geoms[best_aid].extend(ft)
                    fs_added += len(ft)

    num_areas = (max(area_geoms.keys()) + 1) if area_geoms else 0
    all_verts = []
    vert_dedup = {}
    all_tris = []
    area_recs = []

    def add_vert(vt):
        key = (
            round(vt[0], 3), round(vt[1], 3), round(vt[2], 3),
            round(vt[3], 4), round(vt[4], 4),
            int(max(-127, min(127, round(vt[5] * 127.0)))),
            int(max(-127, min(127, round(vt[6] * 127.0)))),
            int(max(-127, min(127, round(vt[7] * 127.0)))),
        )
        idx = vert_dedup.get(key)
        if idx is not None:
            return idx
        idx = len(all_verts)
        vert_dedup[key] = idx
        all_verts.append((vt[0], vt[1], vt[2], vt[3], vt[4], key[5], key[6], key[7]))
        return idx

    for aid in range(num_areas):
        tlist = area_geoms.get(aid, [])
        first_tri = len(all_tris)
        mn = [1e9, 1e9, 1e9]
        mx = [-1e9, -1e9, -1e9]
        for ma, mb2, mc, tex_id, em_u8, sp_u8, flags in tlist:
            for p in (ma, mb2, mc):
                if p[0] < mn[0]: mn[0] = p[0]
                if p[1] < mn[1]: mn[1] = p[1]
                if p[2] < mn[2]: mn[2] = p[2]
                if p[0] > mx[0]: mx[0] = p[0]
                if p[1] > mx[1]: mx[1] = p[1]
                if p[2] > mx[2]: mx[2] = p[2]
            vi0 = add_vert(ma)
            vi1 = add_vert(mb2)
            vi2 = add_vert(mc)
            all_tris.append((vi0, vi1, vi2, tex_id, em_u8, sp_u8, flags))
        if not tlist:
            mn = [0.0, 0.0, 0.0]
            mx = [0.0, 0.0, 0.0]
        n1 = {aid} | {x for x in adj.get(aid, set()) if x < 128}
        n2 = set(n1)
        for b in list(n1):
            n2 |= {x for x in adj.get(b, set()) if x < 128}
        adj_mask = 0
        for x in n1: adj_mask |= (1 << x)
        pvs_mask = 0
        for x in n2: pvs_mask |= (1 << x)
        area_recs.append((
            mn[0], mn[1], mn[2], mx[0], mx[1], mx[2],
            first_tri, len(tlist),
            pvs_mask & 0xFFFFFFFFFFFFFFFF, (pvs_mask >> 64) & 0xFFFFFFFFFFFFFFFF,
            adj_mask & 0xFFFFFFFFFFFFFFFF, (adj_mask >> 64) & 0xFFFFFFFFFFFFFFFF,
        ))

    # 3. Parse authentic Doom 3 lights, real monsters, barrels, pickups & spawns from .map!
    lights = []
    entities = []  # (x, y, z, yaw, kind, subtype, hp)
    player_start = None
    hangar_start = None
    recep_start = None
    for ent in re.findall(r"// entity \d+\s*\{([\s\S]*?)\n\}", mtxt):
        cm = re.search(r"\"classname\"\s+\"([^\"]+)\"", ent)
        if not cm:
            continue
        cn = cm.group(1)
        cl = cn.lower()
        om = re.search(r"\"origin\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
        if not om:
            continue
        ox, oy, oz = float(om.group(1)) * SCALE, float(om.group(3)) * SCALE, float(om.group(2)) * SCALE
        am = re.search(r"\"angle\"\s+\"([-\d.eE+]+)\"", ent)
        ang_deg = float(am.group(1)) if am else 0.0
        yaw = math.pi * 0.5 - math.radians(ang_deg)

        if cl == "light":
            rm = re.search(r"\"light_radius\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            rad = (max(float(rm.group(1)), float(rm.group(2)), float(rm.group(3))) * SCALE) if rm else 8.0
            rad = max(7.0, min(rad * 1.75, 24.0))
            colm = re.search(r"\"_color\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            if colm:
                cr, cg, cb = float(colm.group(1)), float(colm.group(2)), float(colm.group(3))
            else:
                cr, cg, cb = 0.85, 0.90, 1.0
            lights.append((ox, oy, oz, cr * 1.35, cg * 1.35, cb * 1.35, rad))
        elif cl in ("info_player_start", "info_player_deathmatch", "info_player_teleport"):
            nm = re.search(r"\"name\"\s+\"([^\"]+)\"", ent)
            ename = nm.group(1) if nm else ""
            if ename == "info_player_teleport_1":
                hangar_start = (ox, oy, oz, yaw)
            elif ename == "info_player_teleport_recep":
                recep_start = (ox, oy, oz, yaw)
            elif cl == "info_player_start" and player_start is None:
                player_start = (ox, oy, oz, yaw)
            elif cl == "info_player_deathmatch":
                entities.append((ox, oy, oz, yaw, 30, 0, 0.0))  # DM spawn / waypoint
        elif cl.startswith("monster_"):
            if any(k in cl for k in ("boss", "cyberdemon", "hellknight", "sabaoth", "guardian", "vagary", "mancubus")):
                entities.append((ox, oy, oz, yaw, 3, 1 if "cyberdemon" in cl else 0, 480.0 if "cyberdemon" in cl else 360.0))
            elif any(k in cl for k in ("pinky", "maggot", "trite", "tick")):
                entities.append((ox, oy, oz, yaw, 2, 0, 130.0))
            elif any(k in cl for k in ("imp", "cacodemon", "revenant", "archvile", "wraith", "lostsoul")):
                entities.append((ox, oy, oz, yaw, 1, 0, 95.0))
            else:
                entities.append((ox, oy, oz, yaw, 0, 0, 65.0))  # Z-Sec / Zombie
        elif "explodingbarrel" in cl or "fuel_barrel" in cl:
            entities.append((ox, oy, oz, yaw, 10, 0, 20.0))
        elif cl.startswith("item_medkit"):
            entities.append((ox, oy, oz, yaw, 20, 0, 40.0))
        elif cl.startswith("ammo_"):
            entities.append((ox, oy, oz, yaw, 21, 0, 60.0))
        elif cl.startswith("weapon_bfg"):
            entities.append((ox, oy, oz, yaw, 22, 0, 100.0))

    if "mars_city1" in map_rel and hangar_start is not None:
        if recep_start is not None:
            entities.insert(0, (recep_start[0], recep_start[1], recep_start[2], recep_start[3], 30, 1, 0.0))
        player_start = hangar_start
    elif player_start is None:
        wps = [e for e in entities if e[4] == 30]
        player_start = (wps[0][0], wps[0][1], wps[0][2], wps[0][3]) if wps else (0.0, 0.0, 0.0, 0.0)

    # Pre-bake all authentic Doom 3 .map lights into per-vertex HDR RGB!
    CELL = 8.0
    lgrid = {}
    for lx, ly, lz, lr, lg, lb, rad in lights:
        r2 = rad * rad
        inv_r2 = 1.0 / max(r2, 1.0)
        ix0, ix1 = int(math.floor((lx - rad) / CELL)), int(math.floor((lx + rad) / CELL))
        iy0, iy1 = int(math.floor((ly - rad) / CELL)), int(math.floor((ly + rad) / CELL))
        iz0, iz1 = int(math.floor((lz - rad) / CELL)), int(math.floor((lz + rad) / CELL))
        lrec = (lx, ly, lz, lr, lg, lb, r2, inv_r2)
        for ix in range(ix0, ix1 + 1):
            for iy in range(iy0, iy1 + 1):
                for iz in range(iz0, iz1 + 1):
                    lgrid.setdefault((ix, iy, iz), []).append(lrec)

    baked_verts = []
    for vx, vy, vz, vu, vv, nxb, nyb, nzb in all_verts:
        nx, ny, nz = nxb / 127.0, nyb / 127.0, nzb / 127.0
        hemi = 0.5 + 0.5 * ny
        ar = 0.14 + 0.10 * hemi
        ag = 0.16 + 0.12 * hemi
        ab = 0.21 + 0.14 * hemi
        cell = lgrid.get((int(math.floor(vx / CELL)), int(math.floor(vy / CELL)), int(math.floor(vz / CELL))))
        if cell:
            for lx, ly, lz, lr, lg, lb, r2, inv_r2 in cell:
                dx = lx - vx
                dy = ly - vy
                dz = lz - vz
                d2 = dx * dx + dy * dy + dz * dz
                if d2 >= r2:
                    continue
                inv_d = 1.0 / math.sqrt(max(d2, 0.08))
                ndl = (dx * nx + dy * ny + dz * nz) * inv_d
                wrap = max(0.0, ndl * 0.78 + 0.22)
                atten = 1.0 - d2 * inv_r2
                w = wrap * atten * atten * 0.62
                ar += lr * w
                ag += lg * w
                ab += lb * w
        br = min(255, int(ar * 128.0))
        bg = min(255, int(ag * 128.0))
        bb = min(255, int(ab * 128.0))
        baked_verts.append((vx, vy, vz, vu, vv, nxb, nyb, nzb, br, bg, bb))

    # Pack D3M4 binary blob (64-byte MapArea w/ u128 PVS/adj, 28-byte baked MapVert, 24-byte MapEntity!)
    hdr_sz = 64
    areas_off = hdr_sz
    verts_off = areas_off + len(area_recs) * 64
    tris_off = verts_off + len(baked_verts) * 28
    lights_off = tris_off + len(all_tris) * 16
    ents_off = lights_off + len(lights) * 28

    blob = bytearray()
    hdr = struct.pack(
        "<4s10I4fI",
        b"D3M4",
        len(area_recs),
        len(baked_verts),
        len(all_tris),
        len(lights),
        len(entities),
        areas_off,
        verts_off,
        tris_off,
        lights_off,
        ents_off,
        player_start[3],
        player_start[0],
        player_start[1],
        player_start[2],
        0,
    )
    assert len(hdr) == hdr_sz
    blob.extend(hdr)
    for ar in area_recs:
        blob.extend(struct.pack("<6f2I4Q", *ar))
    for vt in baked_verts:
        blob.extend(struct.pack("<5f3bB4B", vt[0], vt[1], vt[2], vt[3], vt[4], vt[5], vt[6], vt[7], 0, vt[8], vt[9], vt[10], 255))
    for tr in all_tris:
        blob.extend(struct.pack("<3I4B", *tr))
    for lt in lights:
        blob.extend(struct.pack("<7f", *lt))
    for e in entities:
        blob.extend(struct.pack("<4fBBHf", e[0], e[1], e[2], e[3], e[4], e[5], 0, e[6]))

    m_cnt = sum(1 for e in entities if e[4] < 10)
    print(
        f"  {map_rel:28s}: {len(area_recs):3d} areas, {len(all_tris):5d} tris, {len(lights):3d} lights, "
        f"{m_cnt:2d} monsters ({len(blob)/1024:6.1f} KiB)",
        flush=True,
    )
    return bytes(blob)


# ============================================================================
# Real Doom 3 .md5mesh + .md5anim Skeletal Pose Compiler (`D3MD`)
# ============================================================================
def _q_norm(q):
    qx, qy, qz = q
    t = 1.0 - qx * qx - qy * qy - qz * qz
    return (qx, qy, qz, -math.sqrt(t) if t > 0.0 else 0.0)


def _q_mul(a, b):
    ax, ay, az, aw = a
    bx, by, bz, bw = b
    return (
        aw * bx + ax * bw + ay * bz - az * by,
        aw * by - ax * bz + ay * bw + az * bx,
        aw * bz + ax * by - ay * bx + az * bw,
        aw * bw - ax * bx - ay * by - az * bz,
    )


def _q_rot(q, v):
    qx, qy, qz, qw = q
    vx, vy, vz = v
    tx = 2.0 * (qy * vz - qz * vy)
    ty = 2.0 * (qz * vx - qx * vz)
    tz = 2.0 * (qx * vy - qy * vx)
    return (
        vx + qw * tx + (qy * tz - qz * ty),
        vy + qw * ty + (qz * tx - qx * tz),
        vz + qw * tz + (qx * ty - qy * tx),
    )


def _eval_md5anim_frame0(anim_txt: str):
    """Evaluate frame 0 world-space joint skeleton from an authentic Doom 3 .md5anim file."""
    hier = []
    hm = re.search(r"hierarchy\s*\{([\s\S]*?)\}", anim_txt)
    for line in hm.group(1).splitlines():
        m = re.search(r"\"[^\"]+\"\s+(-?\d+)\s+(\d+)\s+(\d+)", line)
        if m:
            hier.append((int(m.group(1)), int(m.group(2)), int(m.group(3))))
    base = []
    bm = re.search(r"baseframe\s*\{([\s\S]*?)\}", anim_txt)
    for line in bm.group(1).splitlines():
        m = re.search(
            r"\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)\s+\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)",
            line,
        )
        if m:
            base.append([float(m.group(i)) for i in range(1, 7)])
    fm = re.search(r"frame\s+0\s*\{([\s\S]*?)\}", anim_txt)
    fdata = [float(x) for x in fm.group(1).split()] if fm else []

    world = []
    for i, (parent, flags, start) in enumerate(hier):
        v = list(base[i])
        k = 0
        for bit in range(6):
            if flags & (1 << bit):
                if start + k < len(fdata):
                    v[bit] = fdata[start + k]
                k += 1
        lp = (v[0], v[1], v[2])
        lq = _q_norm((v[3], v[4], v[5]))
        if parent < 0:
            world.append((lp, lq))
        else:
            pp, pq = world[parent]
            rp = _q_rot(pq, lp)
            world.append(((pp[0] + rp[0], pp[1] + rp[1], pp[2] + rp[2]), _q_mul(pq, lq)))
    return world


def _compile_single_md5(paks, mesh_path: str, anim_path: str, tex_id: int, grid_res: float, is_viewmodel: bool, target_h: float):
    _, _, mraw = read_from_paks(paks, [mesh_path])
    if mraw is None:
        return [], []
    mtxt = mraw.decode("latin1")
    _, _, araw = read_from_paks(paks, [anim_path]) if anim_path else (None, None, None)

    joints = []
    if araw is not None:
        joints = _eval_md5anim_frame0(araw.decode("latin1"))
    if not joints:
        jm = re.search(r"joints\s*\{([\s\S]*?)\}", mtxt)
        for line in jm.group(1).splitlines():
            m = re.search(
                r"\"[^\"]+\"\s+(-?\d+)\s+\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)\s+\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)",
                line,
            )
            if m:
                px, py, pz, qx, qy, qz = (float(m.group(i)) for i in range(2, 8))
                joints.append(((px, py, pz), _q_norm((qx, qy, qz))))

    SCALE = 0.025
    raw_verts = []
    raw_tris = []
    for mm in re.finditer(r"mesh\s*\{([\s\S]*?)\n\}", mtxt):
        body = mm.group(1)
        sh = re.search(r"shader\s+\"([^\"]+)\"", body)
        sh_l = sh.group(1).lower() if sh else ""
        if any(k in sh_l for k in ("shadow", "invis", "nodraw", "flare", "muzzle")):
            continue
        # Sub-mesh texture classification (gives glowing plasma coils / red eyes / armor!)
        sub_tid = tex_id
        if is_viewmodel and any(k in sh_l for k in ("can", "glow", "gui", "core", "plasma", "bfg")):
            sub_tid = 14 if "arm" not in sh_l else 9
        elif is_viewmodel and any(k in sh_l for k in ("arm", "hand", "sleeve", "marine")):
            sub_tid = 9

        verts = []
        for vm in re.finditer(r"vert\s+\d+\s+\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)\s+(\d+)\s+(\d+)", body):
            verts.append((float(vm.group(1)), float(vm.group(2)), int(vm.group(3)), int(vm.group(4))))
        weights = []
        for wm in re.finditer(r"weight\s+\d+\s+(\d+)\s+([-\d.eE+]+)\s+\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)", body):
            weights.append((int(wm.group(1)), float(wm.group(2)), (float(wm.group(3)), float(wm.group(4)), float(wm.group(5)))))
        base = len(raw_verts)
        for u, v, sw, cw in verts:
            x = y = z = 0.0
            for wi in range(sw, sw + cw):
                ji, bias, wp = weights[wi]
                jp, jq = joints[ji]
                rp = _q_rot(jq, wp)
                x += (jp[0] + rp[0]) * bias
                y += (jp[1] + rp[1]) * bias
                z += (jp[2] + rp[2]) * bias
            # id Tech 4 (+X forward, +Y left, +Z up) -> REMOX (+Z forward, +X right, +Y up)!
            raw_verts.append((-y * SCALE, z * SCALE, x * SCALE, u % 1.0, v % 1.0, sub_tid))
        for tm in re.finditer(r"tri\s+\d+\s+(\d+)\s+(\d+)\s+(\d+)", body):
            raw_tris.append((base + int(tm.group(1)), base + int(tm.group(2)), base + int(tm.group(3))))

    if not raw_verts:
        return [], []

    # Normalize pose: monsters stand on y=0 centered in XZ; viewmodels sit cleanly in lower-right FPS grip!
    xs = [v[0] for v in raw_verts]
    ys = [v[1] for v in raw_verts]
    zs = [v[2] for v in raw_verts]
    min_y, max_y = min(ys), max(ys)
    h_cur = max(max_y - min_y, 0.01)
    if is_viewmodel:
        cx, cy, cz = (min(xs) + max(xs)) * 0.5, (min_y + max_y) * 0.5, min(zs)
        sc = target_h / max(max(zs) - min(zs), 0.1)
        norm_v = [((v[0] - cx) * sc, (v[1] - cy) * sc, (v[2] - cz) * sc, v[3], v[4], v[5]) for v in raw_verts]
    else:
        cx, cz = (min(xs) + max(xs)) * 0.5, (min(zs) + max(zs)) * 0.5
        sc = target_h / h_cur
        norm_v = [((v[0] - cx) * sc, (v[1] - min_y) * sc, (v[2] - cz) * sc, v[3], v[4], v[5]) for v in raw_verts]

    # Vertex-cluster spatial decimation (preserves silhouette & drops micro-tris cleanly for 12-QPU!)
    buckets = {}
    remap = []
    acc = []
    for x, y, z, u, v, tid in norm_v:
        key = (int(round(x / grid_res)), int(round(y / grid_res)), int(round(z / grid_res)), tid)
        idx = buckets.get(key)
        if idx is None:
            idx = len(acc)
            buckets[key] = idx
            acc.append([x, y, z, u, v, tid, 1])
        else:
            a = acc[idx]
            a[0] += x; a[1] += y; a[2] += z; a[3] += u; a[4] += v; a[6] += 1
        remap.append(idx)

    c_verts = []
    for a in acc:
        inv = 1.0 / a[6]
        tid = a[5]
        u0, v0_tile, span = tile_uv_bounds(tid)
        c_verts.append([a[0] * inv, a[1] * inv, a[2] * inv, u0 + min(max(a[3] * inv, 0.0), 1.0) * span, v0_tile + min(max(a[4] * inv, 0.0), 1.0) * span, tid, 0.0, 0.0, 0.0])

    c_tris = []
    seen_t = set()
    for i0, i1, i2 in raw_tris:
        a, b, c = remap[i0], remap[i1], remap[i2]
        if a == b or b == c or c == a:
            continue
        tk = tuple(sorted((a, b, c)))
        if tk in seen_t:
            continue
        seen_t.add(tk)
        va, vb, vc = c_verts[a], c_verts[b], c_verts[c]
        e1 = (vb[0] - va[0], vb[1] - va[1], vb[2] - va[2])
        e2 = (vc[0] - va[0], vc[1] - va[1], vc[2] - va[2])
        nx = e1[1] * e2[2] - e1[2] * e2[1]
        ny = e1[2] * e2[0] - e1[0] * e2[2]
        nz = e1[0] * e2[1] - e1[1] * e2[0]
        for vi in (a, b, c):
            c_verts[vi][6] += nx; c_verts[vi][7] += ny; c_verts[vi][8] += nz
        c_tris.append((a, b, c))

    out_v = []
    for v in c_verts:
        nl = math.sqrt(v[6] * v[6] + v[7] * v[7] + v[8] * v[8]) or 1.0
        nxb = int(max(-127, min(127, round((v[6] / nl) * 127.0))))
        nyb = int(max(-127, min(127, round((v[7] / nl) * 127.0))))
        nzb = int(max(-127, min(127, round((v[8] / nl) * 127.0))))
        out_v.append((v[0], v[1], v[2], v[3], v[4], nxb, nyb, nzb, v[5]))
    return out_v, c_tris


def compile_md5_models(paks) -> bytes:
    """Compile 7 iconic posed Doom 3 .md5mesh models into zero-copy D3MD binary blob."""
    SPECS = [
        ("zsec",       "models/md5/monsters/zombies/zsec_shotgun/zsecshotgun.md5mesh", "models/md5/monsters/zombies/zsec_shotgun/stand_aim.md5anim", 9,  0.075, False, 1.92),
        ("imp",        "models/md5/monsters/imp/imp.md5mesh",                          "models/md5/monsters/imp/idle1.md5anim",                      8,  0.085, False, 1.95),
        ("pinky",      "models/md5/monsters/pinky/pinky.md5mesh",                      "models/md5/monsters/pinky/stand.md5anim",                    8,  0.095, False, 1.55),
        ("hellknight", "models/md5/monsters/hellknight/hellknight.md5mesh",            "models/md5/monsters/hellknight/stand.md5anim",               8,  0.145, False, 2.85),
        ("shotgun",    "models/md5/weapons/shotgun_view/viewshotgun.md5mesh",          "models/md5/weapons/shotgun_view/idle.md5anim",              13,  0.026, True,  0.72),
        ("plasmagun",  "models/md5/weapons/plasmagun_view/viewplasmagun.md5mesh",      "models/md5/weapons/plasmagun_view/idle.md5anim",            13,  0.028, True,  0.66),
        ("bfg",        "models/md5/weapons/bfg_view/viewbfg.md5mesh",                  "models/md5/weapons/bfg_view/idle.md5anim",                  13,  0.032, True,  0.74),
        ("security",   "models/md5/chars/security.md5mesh",                            "models/md5/chars/pda_idle.md5anim",                          9,  0.068, False, 1.88),
    ]
    all_v = []
    all_t = []
    recs = []
    for label, mp, ap, tid, gres, is_vm, th in SPECS:
        vs, ts = _compile_single_md5(paks, mp, ap, tid, gres, is_vm, th)
        fv, ft = len(all_v), len(all_t)
        all_v.extend(vs)
        all_t.extend(ts)
        recs.append((fv, len(vs), ft, len(ts)))
        print(f"  md5 {label:10s}: {len(vs):4d} verts, {len(ts):4d} tris (posed from {os.path.basename(ap)})")

    hdr_sz = 16 + len(recs) * 16
    verts_off = hdr_sz
    tris_off = verts_off + len(all_v) * 24
    out = bytearray()
    out.extend(struct.pack("<4s3I", b"D3MD", len(recs), verts_off, tris_off))
    for r in recs:
        out.extend(struct.pack("<4I", *r))
    for v in all_v:
        out.extend(struct.pack("<5f3bB", *v))
    for t in all_t:
        out.extend(struct.pack("<4H", t[0], t[1], t[2], 0))
    print(f"  D3MD pack: {len(recs)} real Doom 3 .md5mesh models ({len(all_t)} total tris, {len(out)/1024:.1f} KiB)")
    return bytes(out)


def compile_ui_pack(paks) -> bytes:
    """Extract authentic Doom 3 Main Menu Logo + Bank Gothic 24pt & 48pt anti-aliased fonts into D3UI blob."""
    _, _, logo_img = read_image_from_paks(paks, ["guis/assets/mainmenu/doom3.tga", "dds/guis/assets/mainmenu/doom3.dds"])
    if logo_img is None:
        return b""
    logo_img = logo_img.resize((256, 128), Image.Resampling.LANCZOS).convert("RGBA")
    lpx = logo_img.load()
    logo_bgra = bytearray(256 * 128 * 4)
    for y in range(128):
        for x in range(256):
            r, g, b, a = lpx[x, y]
            di = (y * 256 + x) * 4
            logo_bgra[di + 0] = b
            logo_bgra[di + 1] = g
            logo_bgra[di + 2] = r
            logo_bgra[di + 3] = a

    def extract_bank_font(pt_size: int):
        _, _, dat = read_from_paks(paks, [f"fonts/english/bank/fontImage_{pt_size}.dat"])
        if dat is None or len(dat) < 128 * 80:
            raise SystemExit(f"Missing fonts/english/bank/fontImage_{pt_size}.dat")
        sheets = {}
        glyphs = []
        alpha_blob = bytearray()
        for ch in range(32, 127):
            h, top, bot, pitch, xskip, iw, ih, s, t, s2, t2, _, sname = struct.unpack_from("<7i4fi32s", dat, ch * 80)
            sn = sname.split(b"\x00")[0].decode("latin1").lower()
            # Map "fonts/fontimage_0_24.tga" -> "fonts/english/bank/fontimage_0_24.tga"
            base = os.path.basename(sn)
            if base not in sheets:
                _, _, img = read_image_from_paks(paks, [f"fonts/english/bank/{base}"])
                if img is None:
                    raise SystemExit(f"Missing font sheet fonts/english/bank/{base}")
                sheets[base] = img.convert("RGBA")
            sh = sheets[base]
            sw, sh_h = sh.size
            x0 = max(0, min(sw - 1, int(round(s * sw))))
            y0 = max(0, min(sh_h - 1, int(round(t * sh_h))))
            gw = max(0, min(iw, sw - x0))
            gh = max(0, min(ih, sh_h - y0))
            off = len(alpha_blob)
            spx = sh.load()
            for yy in range(gh):
                for xx in range(gw):
                    alpha_blob.append(spx[x0 + xx, y0 + yy][3])
            glyphs.append((gw, gh, top, xskip, off))
        return glyphs, bytes(alpha_blob)

    g24, a24 = extract_bank_font(24)
    g48, a48 = extract_bank_font(48)

    # D3UI binary layout (all offsets relative to D3UI start):
    #   [0..4)   magic "D3UI"
    #   [4..8)   logo_w = 256
    #   [8..12)  logo_h = 128
    #   [12..16) logo_off
    #   [16..20) f24_glyphs_off (95 * 12 bytes: u16 w, u16 h, i16 top, i16 xskip, u32 alpha_off)
    #   [20..24) f24_alpha_off
    #   [24..28) f24_alpha_len
    #   [28..32) f48_glyphs_off (95 * 12 bytes)
    #   [32..36) f48_alpha_off
    #   [36..40) f48_alpha_len
    #   [40..48) reserved
    hdr_sz = 48
    logo_off = hdr_sz
    f24_g_off = logo_off + len(logo_bgra)
    f24_a_off = f24_g_off + 95 * 12
    f48_g_off = (f24_a_off + len(a24) + 3) & ~3
    f48_a_off = f48_g_off + 95 * 12

    out = bytearray()
    out.extend(struct.pack("<4s9I8x", b"D3UI", 256, 128, logo_off, f24_g_off, f24_a_off, len(a24), f48_g_off, f48_a_off, len(a48)))
    assert len(out) == hdr_sz
    out.extend(logo_bgra)
    for gw, gh, top, xskip, off in g24:
        out.extend(struct.pack("<HHhhI", gw, gh, top, xskip, off))
    out.extend(a24)
    while len(out) < f48_g_off:
        out.append(0)
    for gw, gh, top, xskip, off in g48:
        out.extend(struct.pack("<HHhhI", gw, gh, top, xskip, off))
    out.extend(a48)
    print(f"  ui pack: real DOOM 3 logo (256x128 RGBA) + Bank Gothic 24pt ({len(a24)//1024} KiB) + 48pt ({len(a48)//1024} KiB) = {len(out)/1024:.1f} KiB")
    return bytes(out)


def build_pack(base_dir: Path, out_path: Path, preview_png: Path | None, map_rels: list[str]):
    paks = open_paks(base_dir)
    atlas_img = Image.new("RGBA", (ATLAS_W, ATLAS_H), (255, 255, 255, 255))

    for idx, cands in enumerate(TILE_CANDIDATES):
        pname, name, img = read_image_from_paks(paks, cands)
        if img is None:
            raise SystemExit(f"Missing decodable Doom 3 texture for tile {idx}: {cands}")
        # Boost dark industrial textures slightly so OLED flashlight + dynamic lighting looks crisp
        bright = 1.32 if idx in (0, 1, 2, 6, 8, 9, 12, 13) else 1.15
        tile = enhance_image(img, (TILE_SZ, TILE_SZ), boost_bright=bright, boost_contrast=1.18)
        ox = (idx & 3) * TILE_SZ
        oy = (idx >> 2) * TILE_SZ
        atlas_img.paste(tile, (ox, oy))
        print(f"  tile {idx:2d}: {pname} -> {name}")

    # Tile 15 multi-subtile: (0..31, 0..63)=pure white emissive, (32..127, 0..63)=explosive red barrel body, (0..127, 64..127)=Mars Hell sky!
    t15_x, t15_y = 3 * TILE_SZ, 3 * TILE_SZ
    _, bname, raw_b = read_image_from_paks(paks, BARREL_CANDIDATES)
    if raw_b is not None:
        bw, bh = raw_b.size
        # Crop lower barrel cylinder side (skip the circular top lid in upper half!)
        raw_b = raw_b.crop((0, int(bh * 0.49), bw, int(bh * 0.96)))
        bimg = enhance_image(raw_b, (96, 64), boost_bright=1.30, boost_contrast=1.22)
        atlas_img.paste(bimg, (t15_x + 32, t15_y))
        print(f"  tile 15b (barrel): {bname} (cropped cylinder side)")
    _, mname, raw_m = read_image_from_paks(paks, MARS_CANDIDATES)
    if raw_m is not None:
        mimg = enhance_image(raw_m, (128, 64), boost_bright=1.22, boost_contrast=1.18)
        atlas_img.paste(mimg, (t15_x, t15_y + 64))
        print(f"  tile 15c (mars)  : {mname}")

    if preview_png:
        atlas_img.save(preview_png)
        print(f"Saved preview atlas -> {preview_png}")

    # Swizzle 512x512 RGBA -> VideoCore IV Native T-Format BGRA8888 (exact 1,048,576 bytes!)
    px = atlas_img.load()
    tbuf = bytearray(ATLAS_W * ATLAS_H * 4)
    for y in range(ATLAS_H):
        for x in range(ATLAS_W):
            r, g, b, a = px[x, y]
            di = t_format_index(x, y) * 4
            tbuf[di + 0] = b
            tbuf[di + 1] = g
            tbuf[di + 2] = r
            tbuf[di + 3] = 255

    # Extract & convert 10 authentic Doom 3 sound effects (22.05 kHz mono s16le)!
    sfx_blobs = []
    for label, cands, max_s in SFX_SPECS:
        pname, name, raw = read_from_paks(paks, cands)
        if raw is None:
            print(f"  WARN: missing sfx '{label}', inserting silence")
            sfx_blobs.append(b"")
            continue
        ext = os.path.splitext(name)[1] or ".wav"
        pcm = decode_sfx_pcm(raw, ext, max_s)
        sfx_blobs.append(pcm)
        print(f"  sfx {label:<10}: {pname} -> {name} ({len(pcm)//2} samples, {len(pcm)/1024:.1f} KiB)")

    map_blobs = []
    for mr in map_rels[:2]:
        map_blobs.append(compile_proc_map(paks, mr, max_subdiv=0, merge_func_static=True))
    ui_blob = compile_ui_pack(paks)
    md5_blob = compile_md5_models(paks)

    # Assemble RMXD3P03 pack (256-byte header, up to 16 SFX + optional embedded maps + D3UI + D3MD real .md5mesh models!):
    #   [168..176) ui_offset, ui_bytes
    #   [176..184) md5_offset, md5_bytes
    hdr_size = 256
    cur_off = hdr_size + len(tbuf)
    offsets = [0] * 16
    frames = [0] * 16
    for i, blob in enumerate(sfx_blobs[:16]):
        pad = (-cur_off) & 3
        cur_off += pad
        offsets[i] = cur_off
        frames[i] = len(blob) // 2
        cur_off += len(blob)

    map_offs = [0, 0]
    map_lens = [0, 0]
    for i, mb in enumerate(map_blobs[:2]):
        pad = (-cur_off) & 3
        cur_off += pad
        map_offs[i] = cur_off
        map_lens[i] = len(mb)
        cur_off += len(mb)

    pad = (-cur_off) & 3
    cur_off += pad
    ui_off = cur_off if ui_blob else 0
    ui_len = len(ui_blob)
    cur_off += ui_len

    pad = (-cur_off) & 3
    cur_off += pad
    md5_off = cur_off if md5_blob else 0
    md5_len = len(md5_blob)

    hdr = bytearray(hdr_size)
    struct.pack_into("<8sIII", hdr, 0, b"RMXD3P03", 3, len(tbuf), len(sfx_blobs))
    struct.pack_into("<16I", hdr, 20, *offsets)
    struct.pack_into("<16I", hdr, 84, *frames)
    struct.pack_into(
        "<I2I2IIIII",
        hdr,
        148,
        len(map_blobs),
        map_offs[0],
        map_offs[1],
        map_lens[0],
        map_lens[1],
        ui_off,
        ui_len,
        md5_off,
        md5_len,
    )

    out_bytes = bytearray()
    out_bytes.extend(hdr)
    out_bytes.extend(tbuf)
    for blob in sfx_blobs[:16]:
        while len(out_bytes) & 3:
            out_bytes.append(0)
        out_bytes.extend(blob)
    for i, mb in enumerate(map_blobs[:2]):
        while len(out_bytes) & 3:
            out_bytes.append(0)
        assert len(out_bytes) == map_offs[i]
        out_bytes.extend(mb)
    if ui_blob:
        while len(out_bytes) & 3:
            out_bytes.append(0)
        assert len(out_bytes) == ui_off
        out_bytes.extend(ui_blob)
    if md5_blob:
        while len(out_bytes) & 3:
            out_bytes.append(0)
        assert len(out_bytes) == md5_off
        out_bytes.extend(md5_blob)

    out_path.write_bytes(out_bytes)
    print(f"Wrote {out_path} ({len(out_bytes):,} bytes = {len(out_bytes)/1024/1024:.2f} MiB)")


def _worker_compile_level(args_tuple):
    base_dir_str, idx, map_rel = args_tuple
    paks = open_paks(Path(base_dir_str))
    blob = compile_proc_map(paks, map_rel, max_subdiv=0, merge_func_static=True)
    return idx, blob


def build_campaign_rpg(base_dir: Path, out_rpg: Path):
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import rpg as rmod
    print(f"Compiling ALL {len(CAMPAIGN_MAPS)} real Doom 3 campaign levels in parallel...")
    work = [(str(base_dir), i, m) for i, m in enumerate(CAMPAIGN_MAPS)]
    with tempfile.TemporaryDirectory() as td:
        stage = Path(td)
        (stage / "maps").mkdir(parents=True, exist_ok=True)
        with ProcessPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as ex:
            for idx, blob in ex.map(_worker_compile_level, work):
                (stage / "maps" / f"{idx:02d}.d3m").write_bytes(blob)
        items = rmod.sources(stage, [], [])
        rmod.pack(items, out_rpg, min(8, os.cpu_count() or 4))
        with out_rpg.open("rb") as f:
            rmod.verify(f, rmod.index(f), items)
        print(f"Packed & verified FULL 28-LEVEL CAMPAIGN -> {out_rpg} ({out_rpg.stat().st_size:,} bytes = {out_rpg.stat().st_size/1024/1024:.2f} MiB)")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--src", type=Path, required=True, help="Path to Doom 3 base/ folder containing pak00*.pk4")
    ap.add_argument("--out", type=Path, required=True, help="Output doom3.d3p path")
    ap.add_argument("--rpg", type=Path, default=None, help="Also pack & verify core REMOX Package (doom3-data.rpg)")
    ap.add_argument("--campaign-rpg", type=Path, default=None, help="Compile ALL 28 Doom 3 campaign levels into doom3-campaign.rpg")
    ap.add_argument("--preview", type=Path, default=None, help="Optional PNG preview of the 512x512 atlas")
    ap.add_argument("--maps", default="", help="Optional embedded .proc/.map paths inside doom3.d3p (empty when using --campaign-rpg)")
    ap.add_argument("--install-ip", default=None, help="Upload packages directly to REMOX Pi over REMO-NET v3")
    args = ap.parse_args()
    map_rels = [m.strip() for m in args.maps.split(",") if m.strip()]
    build_pack(args.src, args.out, args.preview, map_rels)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    if args.rpg:
        import rpg as rmod
        with tempfile.TemporaryDirectory() as td:
            stage = Path(td)
            (stage / "doom3.d3p").write_bytes(args.out.read_bytes())
            (stage / "manifest.txt").write_text(
                f"package=doom3-data.rpg\n"
                f"format=RMXRPG01\n"
                f"payload=doom3.d3p\n"
                f"models=7x_posed_md5mesh\n"
                f"ui=official_doom3_logo+bank_gothic_24_48\n"
                f"atlas=512x512_vc4_tformat_bgra8888\n"
                f"sfx={len(SFX_SPECS)}x_22050hz_s16le\n"
            )
            items = rmod.sources(stage, [], [])
            rmod.pack(items, args.rpg, min(8, os.cpu_count() or 1))
            with args.rpg.open("rb") as f:
                rmod.verify(f, rmod.index(f), items)
            print(f"Packed & verified REMOX Package -> {args.rpg} ({args.rpg.stat().st_size:,} bytes)")
    if args.campaign_rpg:
        build_campaign_rpg(args.src, args.campaign_rpg)
    if args.install_ip:
        from fs3 import Board
        b = Board(args.install_ip)
        if args.rpg:
            b.upload(args.rpg, b"usr/share/doom3-data.rpg", 8_000_000)
        if args.campaign_rpg:
            b.upload(args.campaign_rpg, b"usr/share/doom3-campaign.rpg", 64_000_000)


if __name__ == "__main__":
    main()
