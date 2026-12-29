#!/usr/bin/env python3
"""Compile authentic Classic Doom 3 1.3.1 base/pak00*.pk4 textures & sounds into REMOX `doom3.d3p`.

Reads ONLY the user's local purchased Doom 3 `base/pak00*.pk4` archives (never commits any game data).
Outputs a compact ~2 MB binary pack containing:
  - 512x512 VideoCore IV native T-Format BGRA8888 texture atlas (18 authentic Doom 3 surfaces)
  - 10 authentic Doom 3 22.05 kHz 16-bit PCM sound effects (Shotgun, Plasma, BFG, Explosion, Imps, etc.)
"""
import argparse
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
            if aid >= 64:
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
    print(f"  {map_rel}: merged {fs_added} func_static tris into {len(area_geoms)} areas")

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
        n1 = {aid} | {x for x in adj.get(aid, set()) if x < 64}
        n2 = set(n1)
        for b in list(n1):
            n2 |= {x for x in adj.get(b, set()) if x < 64}
        adj_mask = 0
        for x in n1: adj_mask |= (1 << x)
        pvs_mask = 0
        for x in n2: pvs_mask |= (1 << x)
        area_recs.append((mn[0], mn[1], mn[2], mx[0], mx[1], mx[2], first_tri, len(tlist), pvs_mask, adj_mask))

    # 3. Parse authentic Doom 3 lights & spawn points from .map BEFORE packing vertices so we can pre-bake all lights!
    lights = []
    spawns = []
    player_start = None
    hangar_start = None
    recep_start = None
    for ent in re.findall(r"// entity \d+\s*\{([\s\S]*?)\n\}", mtxt):
        cm = re.search(r"\"classname\"\s+\"([^\"]+)\"", ent)
        if not cm:
            continue
        cn = cm.group(1)
        om = re.search(r"\"origin\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
        if not om:
            continue
        ox, oy, oz = float(om.group(1)) * SCALE, float(om.group(3)) * SCALE, float(om.group(2)) * SCALE
        if cn == "light":
            rm = re.search(r"\"light_radius\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            rad = (max(float(rm.group(1)), float(rm.group(2)), float(rm.group(3))) * SCALE) if rm else 8.0
            rad = max(7.0, min(rad * 1.75, 24.0))
            colm = re.search(r"\"_color\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            if colm:
                cr, cg, cb = float(colm.group(1)), float(colm.group(2)), float(colm.group(3))
            else:
                cr, cg, cb = 0.85, 0.90, 1.0
            lights.append((ox, oy, oz, cr * 1.35, cg * 1.35, cb * 1.35, rad))
        elif cn in ("info_player_start", "info_player_deathmatch", "info_player_teleport"):
            am = re.search(r"\"angle\"\s+\"([-\d.eE+]+)\"", ent)
            nm = re.search(r"\"name\"\s+\"([^\"]+)\"", ent)
            ename = nm.group(1) if nm else ""
            ang_deg = float(am.group(1)) if am else 0.0
            yaw = math.pi * 0.5 - math.radians(ang_deg)
            if ename == "info_player_teleport_1":
                hangar_start = (ox, oy, oz, yaw)
            elif ename == "info_player_teleport_recep":
                recep_start = (ox, oy, oz, yaw)
            elif cn == "info_player_start" and player_start is None:
                player_start = (ox, oy, oz, yaw)
            elif cn == "info_player_deathmatch":
                spawns.append((ox, oy, oz, yaw))

    # For mars_city1, start at the EXACT Dropship Hangar landing spot (`info_player_teleport_1`) and put Reception as spawn[0]!
    if "mars_city1" in map_rel and hangar_start is not None:
        if recep_start is not None:
            spawns.insert(0, recep_start)
        if player_start is not None:
            spawns.append(player_start)
        player_start = hangar_start
    elif player_start is None:
        player_start = spawns[0] if spawns else (0.0, 0.0, 0.0, 0.0)

    # Pre-bake all authentic Doom 3 .map lights into per-vertex HDR RGB (0..2.0 encoded as u8 / 128)!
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

    # Pack D3M3 binary blob (48-byte MapArea with u64 PVS/adj masks, 28-byte baked MapVert)
    hdr_sz = 64
    areas_off = hdr_sz
    verts_off = areas_off + len(area_recs) * 48
    tris_off = verts_off + len(baked_verts) * 28
    lights_off = tris_off + len(all_tris) * 16
    spawns_off = lights_off + len(lights) * 28

    blob = bytearray()
    hdr = struct.pack(
        "<4s10I4fI",
        b"D3M3",
        len(area_recs),
        len(baked_verts),
        len(all_tris),
        len(lights),
        len(spawns),
        areas_off,
        verts_off,
        tris_off,
        lights_off,
        spawns_off,
        player_start[3],
        player_start[0],
        player_start[1],
        player_start[2],
        0,
    )
    assert len(hdr) == hdr_sz
    blob.extend(hdr)
    for ar in area_recs:
        blob.extend(struct.pack("<6f2I2Q", *ar))
    for vt in baked_verts:
        blob.extend(struct.pack("<5f3bB4B", vt[0], vt[1], vt[2], vt[3], vt[4], vt[5], vt[6], vt[7], 0, vt[8], vt[9], vt[10], 255))
    for tr in all_tris:
        blob.extend(struct.pack("<3I4B", *tr))
    for lt in lights:
        blob.extend(struct.pack("<7f", *lt))
    for sp in spawns:
        blob.extend(struct.pack("<4f", *sp))

    print(
        f"  map {map_rel}: {len(area_recs)} areas, {len(baked_verts)} verts ({len(lights)}-light baked!), {len(all_tris)} tris, "
        f"{len(spawns)} spawns ({len(blob)/1024:.1f} KiB)"
    )
    return bytes(blob)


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
        is_large = ("mars_city" in mr)
        map_blobs.append(compile_proc_map(paks, mr, max_subdiv=0 if is_large else 1, merge_func_static=True))
    ui_blob = compile_ui_pack(paks)

    # Assemble RMXD3P03 pack (256-byte header, up to 16 SFX + 2 real .proc maps + authentic D3UI logo/fonts!):
    #   [0..8)     magic "RMXD3P03"
    #   [8..12)    version = 3
    #   [12..16)   atlas_bytes = 1048576
    #   [16..20)   num_sfx (up to 16)
    #   [20..84)   sfx_offsets[16] (u32)
    #   [84..148)  sfx_frames[16] (u32)
    #   [148..152) num_maps (up to 2)
    #   [152..160) map_offsets[2] (u32)
    #   [160..168) map_bytes[2] (u32)
    #   [168..172) ui_offset (u32, 0 if none)
    #   [172..176) ui_bytes (u32)
    #   [176..256) reserved padding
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

    hdr = bytearray(hdr_size)
    struct.pack_into("<8sIII", hdr, 0, b"RMXD3P03", 3, len(tbuf), len(sfx_blobs))
    struct.pack_into("<16I", hdr, 20, *offsets)
    struct.pack_into("<16I", hdr, 84, *frames)
    struct.pack_into("<I2I2III", hdr, 148, len(map_blobs), map_offs[0], map_offs[1], map_lens[0], map_lens[1], ui_off, ui_len)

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

    out_path.write_bytes(out_bytes)
    print(f"Wrote {out_path} ({len(out_bytes):,} bytes = {len(out_bytes)/1024/1024:.2f} MiB)")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--src", type=Path, required=True, help="Path to Doom 3 base/ folder containing pak00*.pk4")
    ap.add_argument("--out", type=Path, required=True, help="Output doom3.d3p path")
    ap.add_argument("--rpg", type=Path, default=None, help="Also pack & verify native REMOX Package (e.g. doom3-data.rpg)")
    ap.add_argument("--preview", type=Path, default=None, help="Optional PNG preview of the 512x512 atlas")
    ap.add_argument("--maps", default="maps/game/mars_city1,maps/game/mp/d3dm1", help="Comma-separated .proc/.map paths inside pak000.pk4")
    ap.add_argument("--install-ip", default=None, help="Upload doom3-data.rpg (or doom3.d3p) directly to REMOX Pi over REMO-NET v3")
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
                f"maps={','.join(map_rels)}\n"
                f"atlas=512x512_vc4_tformat_bgra8888\n"
                f"sfx={len(SFX_SPECS)}x_22050hz_s16le\n"
            )
            items = rmod.sources(stage, [], [])
            rmod.pack(items, args.rpg, min(8, os.cpu_count() or 1))
            with args.rpg.open("rb") as f:
                rmod.verify(f, rmod.index(f), items)
            print(f"Packed & verified REMOX Package -> {args.rpg} ({args.rpg.stat().st_size:,} bytes)")
    if args.install_ip:
        from fs3 import Board
        if args.rpg:
            Board(args.install_ip).upload(args.rpg, b"usr/share/doom3-data.rpg", 8_000_000)
        else:
            Board(args.install_ip).upload(args.out, b"assets/doom3.d3p", 8_000_000)


if __name__ == "__main__":
    main()
