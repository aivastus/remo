#!/usr/bin/env python3
"""Photorealistic Classic Doom 3 `D3M5` Level Compiler for REMOX Pi 2B (12-QPU VideoCore IV).

Targets near-identical perceptual fidelity (NVIDIA LDR-FLIP -> ~0.10) against native OpenGL Doom 3:
  1. Parses ALL `materials/*.mtr` shaders from user's local `pak00*.pk4` archives to resolve each
     surface's exact `diffusemap`, `bumpmap`, `specularmap`, and additive `blend add` glow stages.
  2. Packs up to 255 real per-level `128x128` RGBA32 VideoCore IV T-Format textures (with hardware
     GL_REPEAT wrapping — zero atlas clamping, zero seams, original `.proc` UVs preserved 1:1!).
  3. Adaptively subdivides large `.proc` triangles (edges > max_edge) so baked shadows stay crisp.
  4. Casts real vectorized NumPy ray-triangle shadow rays from every vertex to every overlapping
     `.map` light (using exact 3-axis `light_radius` ellipsoids, `light_center`, `_color`, and
     `noshadows` flags) against ALL opaque `.proc` + `func_static` + `func_door` geometry.
  5. Outputs a verified `RMXRPG01` XZ archive (`doom3-hq.rpg`) ready for `usr/share/doom3-hq.rpg`.
"""
import argparse
import io
import math
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
import doom3_pack as d3p

TEX_DIM = 128
SCALE = 0.025  # 40 id units = 1.0 meter

SKIP_MAT_PREFIXES = (
    "textures/common/",
    "textures/editor/",
    "textures/decals/",
    "textures/sfx/vp",
    "textures/sfx/black",
    "textures/glass/",
)


def make_t_format_lut(dim: int) -> np.ndarray:
    """Precompute exact VideoCore IV T-Format swizzle LUT for a `dim x dim` RGBA32 texture."""
    tiles_per_row = dim >> 5
    ys, xs = np.mgrid[0:dim, 0:dim]
    tile_x = xs >> 5
    tile_y = ys >> 5
    sub_x = (xs >> 4) & 1
    sub_y = (ys >> 4) & 1
    micro_x = (xs >> 2) & 3
    micro_y = (ys >> 2) & 3
    px = xs & 3
    py = ys & 3
    odd_row = (tile_y & 1) != 0
    tx_ord = np.where(odd_row, (tiles_per_row - 1) - tile_x, tile_x)
    sub_even = np.where(sub_x == 0, sub_y, 3 - sub_y)
    sub_odd = np.where(sub_x == 1, 1 - sub_y, 2 + sub_y)
    sub_idx = np.where(odd_row, sub_odd, sub_even)
    dst_idx = (((tile_y * tiles_per_row + tx_ord) * 4 + sub_idx) << 8) | ((micro_y * 4 + micro_x) << 4) | (py * 4 + px)
    return dst_idx.reshape(-1)


T_LUT_128 = make_t_format_lut(TEX_DIM)


def swizzle_rgba_to_tformat128(img: Image.Image) -> bytes:
    """Convert PIL RGB/RGBA image -> 128x128 VideoCore IV T-Format BGRA32 (65,536 bytes).
    QPU_TEX_Z_MT_SHADER unpacks r4.8a=B, r4.8b=G, r4.8c=R, r4.8d=A -> memory bytes [B, G, R, A]!"""
    im = img.convert("RGBA").resize((TEX_DIM, TEX_DIM), Image.Resampling.LANCZOS)
    arr = np.asarray(im, dtype=np.uint8).reshape(-1, 4)
    u32 = (
        arr[:, 2].astype(np.uint32)
        | (arr[:, 1].astype(np.uint32) << 8)
        | (arr[:, 0].astype(np.uint32) << 16)
        | (arr[:, 3].astype(np.uint32) << 24)
    )
    out = np.empty(TEX_DIM * TEX_DIM, dtype=np.uint32)
    out[T_LUT_128] = u32
    return out.tobytes()


def parse_all_materials(paks):
    """Parse every `materials/*.mtr` from pak00*.pk4 -> dict[mat_name] = {diffuse, bump, spec, add_map, add_rgb, invisible}."""
    mats = {}
    for pname, zf, lut in paks:
        for kl, orig in lut.items():
            if not (kl.startswith("materials/") and kl.endswith(".mtr")):
                continue
            txt = zf.read(orig).decode("latin1", errors="ignore")
            # Strip // line comments & /* block */ comments
            txt = re.sub(r"/\*[\s\S]*?\*/", "", txt)
            txt = re.sub(r"//[^\n]*", "", txt)
            i = 0
            n = len(txt)
            while i < n:
                m = re.search(r"([A-Za-z0-9_/\.\-]+)\s*\{", txt[i:])
                if not m:
                    break
                mname = m.group(1).strip().lower()
                brace_start = i + m.end()
                depth = 1
                j = brace_start
                while j < n and depth > 0:
                    ch = txt[j]
                    if ch == "{":
                        depth += 1
                    elif ch == "}":
                        depth -= 1
                    j += 1
                body = txt[brace_start : j - 1]
                i = j

                body_l = body.lower()
                is_decal_or_trans = (
                    "decal_macro" in body_l
                    or "blend filter" in body_l
                    or "blend gl_dst_color" in body_l
                    or ("translucent" in body_l and "diffusemap" not in body_l)
                    or ("blend blend" in body_l and "diffusemap" not in body_l)
                )
                info = {
                    "diffuse": None,
                    "bump": None,
                    "spec": None,
                    "add_map": None,
                    "add_rgb": (1.0, 1.0, 1.0),
                    "diffuse_rgb": (1.0, 1.0, 1.0),
                    "emissive": False,
                    "noshadows": ("noshadows" in body_l),
                    "nodraw": (
                        ("nodraw" in body_l and "diffusemap" not in body_l and "blend" not in body_l)
                        or is_decal_or_trans
                    ),
                }

                # Shorthand top-level `diffusemap path`, `bumpmap path`, `specularmap path`
                dm = re.search(r"\bdiffusemap\s+([^\s\}]+)", body, re.I)
                if dm:
                    info["diffuse"] = dm.group(1).strip()
                bm = re.search(r"\bbumpmap\s+([^\s\{\}]+)", body, re.I)
                if bm:
                    info["bump"] = bm.group(1).strip()
                sm = re.search(r"\bspecularmap\s+([^\s\}]+)", body, re.I)
                if sm:
                    info["spec"] = sm.group(1).strip()

                # Parse nested stages `{ ... }`
                for sb in re.findall(r"\{([^{}]*)\}", body):
                    sbl = sb.lower()
                    map_m = re.search(r"\bmap\s+([^\s\r\n]+)", sb, re.I)
                    if not map_m:
                        continue
                    mp = map_m.group(1).strip()
                    if mp.startswith("_"):
                        continue
                    if "blend" in sbl and "diffusemap" in sbl:
                        info["diffuse"] = mp
                    elif "blend" in sbl and "specularmap" in sbl:
                        info["spec"] = mp
                    elif "blend" in sbl and "bumpmap" in sbl:
                        info["bump"] = mp
                    elif "blend" in sbl and ("add" in sbl or "gl_one" in sbl):
                        info["add_map"] = mp
                        info["emissive"] = True
                        # Optional red/green/blue or rgb multiplier
                        rm = re.search(r"\bred\s+([-\d.]+)", sbl)
                        gm = re.search(r"\bgreen\s+([-\d.]+)", sbl)
                        bm2 = re.search(r"\bblue\s+([-\d.]+)", sbl)
                        if rm or gm or bm2:
                            info["add_rgb"] = (
                                float(rm.group(1)) if rm else 1.0,
                                float(gm.group(1)) if gm else 1.0,
                                float(bm2.group(1)) if bm2 else 1.0,
                            )
                    elif info["diffuse"] is None and "blend" not in sbl:
                        info["diffuse"] = mp
                mats[mname] = info
    return mats


def load_tex_image(paks, tex_path: str):
    """Resolve a Doom 3 texture path (with/without extension, checking dds/ and raw .tga/.dds)."""
    if not tex_path:
        return None
    tp = tex_path.strip().strip('"').lower().replace("\\", "/")
    if tp.startswith("addnormals(") or tp.startswith("heightmap(") or tp.startswith("makealpha("):
        inner = re.search(r"\(\s*([^,\)\s]+)", tp)
        if inner:
            tp = inner.group(1)
        else:
            return None
    base = re.sub(r"\.(tga|dds|jpg|png)$", "", tp)
    cands = [
        f"dds/{base}.dds",
        f"{base}.tga",
        f"{base}.dds",
        f"{base}_d.tga",
        f"dds/{base}_d.dds",
        tp,
    ]
    _, _, im = d3p.read_image_from_paks(paks, cands)
    return im


def build_material_texture(paks, mat_name: str, mat_db: dict):
    """Build a 128x128 PIL RGBA image + emissive flag for a real Doom 3 material."""
    info = mat_db.get(mat_name.lower())
    diff_im = None
    add_im = None
    spec_im = None
    add_rgb = (1.0, 1.0, 1.0)
    is_emissive = False

    if info:
        if info["diffuse"]:
            diff_im = load_tex_image(paks, info["diffuse"])
        if info["add_map"]:
            add_im = load_tex_image(paks, info["add_map"])
            add_rgb = info["add_rgb"]
            is_emissive = True
        if info["spec"]:
            spec_im = load_tex_image(paks, info["spec"])

    if diff_im is None:
        # Try direct path lookup by material name!
        diff_im = load_tex_image(paks, mat_name)
    if diff_im is None and add_im is not None:
        diff_im = add_im.copy()
        is_emissive = True
    if diff_im is None:
        # Neutral dark UAC metal fallback
        diff_im = Image.new("RGBA", (TEX_DIM, TEX_DIM), (72, 76, 82, 255))

    im = diff_im.convert("RGBA").resize((TEX_DIM, TEX_DIM), Image.Resampling.LANCZOS)
    arr = np.asarray(im, dtype=np.float32)

    # Subtle specular-map contrast lift (helps steel panels catch detail like Doom 3 ARB2!)
    if spec_im is not None:
        s_arr = np.asarray(spec_im.convert("RGB").resize((TEX_DIM, TEX_DIM), Image.Resampling.LANCZOS), dtype=np.float32)
        arr[:, :, :3] = np.clip(arr[:, :, :3] + s_arr * 0.14, 0.0, 255.0)

    # Composite additive emissive glow stage if present
    em_strength = 0
    if add_im is not None and add_im is not diff_im:
        a_arr = np.asarray(add_im.convert("RGB").resize((TEX_DIM, TEX_DIM), Image.Resampling.LANCZOS), dtype=np.float32)
        a_arr[:, :, 0] *= add_rgb[0]
        a_arr[:, :, 1] *= add_rgb[1]
        a_arr[:, :, 2] *= add_rgb[2]
        # Boost glowing UAC LED strips, airlock trims, and overhead floodlights!
        if float(np.mean(a_arr)) > 22.0 or float(np.max(a_arr)) > 175.0:
            em_strength = 220
        arr[:, :, :3] = np.clip(arr[:, :, :3] + a_arr * 1.15, 0.0, 255.0)
    elif is_emissive or "light" in mat_name.lower() or "flare" in mat_name.lower():
        if float(np.mean(arr[:, :, :3])) > 72.0 or float(np.max(arr[:, :, :3])) > 200.0:
            em_strength = 220

    out_im = Image.fromarray(np.clip(arr, 0, 255).astype(np.uint8), "RGBA")
    return out_im, em_strength


def subdivide_by_edge(v0, v1, v2, max_edge: float, depth: int = 0, max_depth: int = 2):
    """Adaptively subdivide triangles whose longest edge exceeds `max_edge` meters for crisp vertex shadows."""
    if depth >= max_depth:
        return [(v0, v1, v2)]
    d01 = (v1[0] - v0[0]) ** 2 + (v1[1] - v0[1]) ** 2 + (v1[2] - v0[2]) ** 2
    d12 = (v2[0] - v1[0]) ** 2 + (v2[1] - v1[1]) ** 2 + (v2[2] - v1[2]) ** 2
    d20 = (v0[0] - v2[0]) ** 2 + (v0[1] - v2[1]) ** 2 + (v0[2] - v2[2]) ** 2
    if max(d01, d12, d20) <= max_edge * max_edge:
        return [(v0, v1, v2)]

    def mid(a, b):
        nx, ny, nz = a[5] + b[5], a[6] + b[6], a[7] + b[7]
        nl = math.sqrt(nx * nx + ny * ny + nz * nz) or 1.0
        return (
            (a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5, (a[2] + b[2]) * 0.5,
            (a[3] + b[3]) * 0.5, (a[4] + b[4]) * 0.5,
            nx / nl, ny / nl, nz / nl,
        )

    if d01 >= d12 and d01 >= d20:
        m = mid(v0, v1)
        return subdivide_by_edge(v0, m, v2, max_edge, depth + 1, max_depth) + subdivide_by_edge(m, v1, v2, max_edge, depth + 1, max_depth)
    elif d12 >= d20:
        m = mid(v1, v2)
        return subdivide_by_edge(v0, v1, m, max_edge, depth + 1, max_depth) + subdivide_by_edge(v0, m, v2, max_edge, depth + 1, max_depth)
    else:
        m = mid(v2, v0)
        return subdivide_by_edge(v0, v1, m, max_edge, depth + 1, max_depth) + subdivide_by_edge(m, v1, v2, max_edge, depth + 1, max_depth)


def _read_vx(buf: bytes, pos: int):
    b0 = buf[pos]
    if b0 == 0xFF:
        val = struct.unpack_from(">I", buf, pos)[0] & 0x00FFFFFF
        return val, pos + 4
    val = struct.unpack_from(">H", buf, pos)[0]
    return val, pos + 2


def parse_lwo2(raw: bytes):
    """Parse a real Doom 3 LightWave LWO2 binary model into [(mat_name, [(x,y,z,u,v,nx,ny,nz),...], [i0,i1,i2,...])].
    Coordinates are converted to id Tech 4 space matching dhewm3 Model.cpp: id=(lwo_x, lwo_z, lwo_y), v=1-t."""
    if len(raw) < 12 or raw[0:4] != b"FORM" or raw[8:12] != b"LWO2":
        return []
    pts = []       # [(ix, iy, iz)]
    polys = []     # [[vi0, vi1, ...]]
    tags = []      # [surf_name]
    poly_surf = {} # poly_idx -> surf_idx
    vmap_uv = {}   # pt_idx -> (u, v)
    vmad_uv = {}   # (poly_idx, pt_idx) -> (u, v)

    pos = 12
    end = len(raw)
    while pos + 8 <= end:
        cid = raw[pos:pos + 4]
        csz = struct.unpack_from(">I", raw, pos + 4)[0]
        body_start = pos + 8
        body_end = min(body_start + csz, end)
        body = raw[body_start:body_end]
        pos = body_start + csz + (csz & 1)

        if cid == b"PNTS":
            for o in range(0, len(body) - 11, 12):
                lx, ly, lz = struct.unpack_from(">fff", body, o)
                pts.append((lx, lz, ly))  # Exact dhewm3 ConvertLWOToModelSurfaces!
        elif cid == b"TAGS":
            p = 0
            while p < len(body):
                z = body.find(b"\x00", p)
                if z < 0:
                    z = len(body)
                tags.append(body[p:z].decode("latin1", errors="ignore"))
                p = z + 1
                if p & 1:
                    p += 1
        elif cid == b"POLS" and len(body) >= 4 and body[0:4] == b"FACE":
            p = 4
            while p + 2 <= len(body):
                nv = struct.unpack_from(">H", body, p)[0] & 0x03FF
                p += 2
                verts = []
                for _ in range(nv):
                    if p >= len(body):
                        break
                    vi, p = _read_vx(body, p)
                    verts.append(vi)
                polys.append(verts)
        elif cid == b"PTAG" and len(body) >= 4 and body[0:4] == b"SURF":
            p = 4
            while p < len(body):
                pi, p = _read_vx(body, p)
                if p + 2 > len(body):
                    break
                si = struct.unpack_from(">H", body, p)[0]
                p += 2
                poly_surf[pi] = si
        elif cid == b"VMAP" and len(body) >= 6 and body[0:4] == b"TXUV":
            dim = struct.unpack_from(">H", body, 4)[0]
            z = body.find(b"\x00", 6)
            if z < 0:
                continue
            p = z + 1 + ((z + 1) & 1)
            while p < len(body) and dim == 2:
                vi, p = _read_vx(body, p)
                if p + 8 > len(body):
                    break
                u, v = struct.unpack_from(">ff", body, p)
                p += 8
                vmap_uv[vi] = (u, 1.0 - v)
        elif cid == b"VMAD" and len(body) >= 6 and body[0:4] == b"TXUV":
            dim = struct.unpack_from(">H", body, 4)[0]
            z = body.find(b"\x00", 6)
            if z < 0:
                continue
            p = z + 1 + ((z + 1) & 1)
            while p < len(body) and dim == 2:
                vi, p = _read_vx(body, p)
                if p >= len(body):
                    break
                pi, p = _read_vx(body, p)
                if p + 8 > len(body):
                    break
                u, v = struct.unpack_from(">ff", body, p)
                p += 8
                vmad_uv[(pi, vi)] = (u, 1.0 - v)

    if not pts or not polys:
        return []

    # Accumulate smooth vertex normals in id Tech 4 space (outward = cross(p1-p0, p2-p0) or check sign)
    nrms = [[0.0, 0.0, 0.0] for _ in range(len(pts))]
    for poly in polys:
        if len(poly) < 3:
            continue
        p0, p1, p2 = pts[poly[0]], pts[poly[1]], pts[poly[2]]
        ax, ay, az = p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2]
        bx, by, bz = p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2]
        # In LightWave LH -> id Tech 4 RH (y<->z swap), outward face normal is cross(p2-p0, p1-p0)!
        nx = by * az - bz * ay
        ny = bz * ax - bx * az
        nz = bx * ay - by * ax
        for vi in poly:
            if vi < len(nrms):
                nrms[vi][0] += nx
                nrms[vi][1] += ny
                nrms[vi][2] += nz
    for i, n in enumerate(nrms):
        l = math.sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2])
        if l > 1e-6:
            nrms[i] = [n[0] / l, n[1] / l, n[2] / l]
        else:
            nrms[i] = [0.0, 0.0, 1.0]

    # Group triangles by surface material name
    surf_tris = {}
    for pi, poly in enumerate(polys):
        if len(poly) < 3:
            continue
        si = poly_surf.get(pi, 0)
        mname = tags[si] if si < len(tags) else "textures/base_wall/metal"
        out = surf_tris.setdefault(mname, [])
        for k in range(1, len(poly) - 1):
            tri_vs = []
            ok = True
            for vi in (poly[0], poly[k], poly[k + 1]):
                if vi >= len(pts):
                    ok = False
                    break
                x, y, z = pts[vi]
                u, v = vmad_uv.get((pi, vi), vmap_uv.get(vi, (0.0, 0.0)))
                nx, ny, nz = nrms[vi]
                tri_vs.append((x, y, z, u, v, nx, ny, nz))
            if ok:
                out.append(tuple(tri_vs))
    return list(surf_tris.items())


def bake_raytraced_doom3_lighting(verts_xyz, verts_nrm, occl_v0, occl_e1, occl_e2, occl_min, occl_max, lights, light_tables=None):
    """Cast real shadow rays from every vertex to every overlapping Doom 3 `.map` light!

    Matches real id Tech 4 `tr_light.cpp` + `interaction.vfp`:
    - `org` = center of the light volume box (`light_radius` + optional `light_rotation`)
    - `emit` = `org + light_center` = 3D point source for N·L and shadow rays!
    - Real Doom 3 2D projection (`lights/biground1.tga` / `lights/squarelight1.tga`) * 1D falloff (`lights/squarelight1a.tga`)!
    """
    t0 = time.time()
    n_verts = len(verts_xyz)
    lr = np.zeros(n_verts, dtype=np.float32)
    lg = np.zeros(n_verts, dtype=np.float32)
    lb = np.zeros(n_verts, dtype=np.float32)

    eps = 1e-5
    shadow_rays_cast = 0
    shadow_hits = 0

    proj_round = light_tables.get("round") if light_tables else None
    proj_square = light_tables.get("square") if light_tables else None
    falloff_1d = light_tables.get("falloff") if light_tables else None

    for lt in lights:
        ox, oy, oz, ex_p, ey_p, ez_p, rx, ry, rz, cr, cg, cb, noshadows, is_ambient, is_square, rot_m = lt
        # Transform vertices into light volume box space centered at `org`!
        vx = verts_xyz[:, 0] - ox
        vy = verts_xyz[:, 1] - oy
        vz = verts_xyz[:, 2] - oz
        if rot_m is not None:
            # rot_m maps local -> world in REMOX space; transpose maps world -> local!
            lx_loc = rot_m[0] * vx + rot_m[3] * vy + rot_m[6] * vz
            ly_loc = rot_m[1] * vx + rot_m[4] * vy + rot_m[7] * vz
            lz_loc = rot_m[2] * vx + rot_m[5] * vy + rot_m[8] * vz
        else:
            lx_loc, ly_loc, lz_loc = vx, vy, vz

        u_box = lx_loc / rx  # id X
        w_box = ly_loc / ry  # id Z (vertical falloff!)
        v_box = lz_loc / rz  # id Y
        in_box = (np.abs(u_box) < 0.998) & (np.abs(v_box) < 0.998) & (np.abs(w_box) < 0.998)
        if not np.any(in_box):
            continue

        cand_idx = np.nonzero(in_box)[0]
        ub = u_box[cand_idx]
        vb = v_box[cand_idx]
        wb = w_box[cand_idx]

        # Exact Doom 3 separable 2D projection * 1D falloff sampled directly from real pak00*.pk4 textures!
        if falloff_1d is not None:
            fw = len(falloff_1d)
            wi = np.clip(((wb * 0.5 + 0.5) * (fw - 1)).astype(np.int32), 0, fw - 1)
            falloff_z = falloff_1d[wi]
        else:
            falloff_z = np.maximum(0.0, 1.0 - np.abs(wb)) ** 1.65

        p_img = proj_square if is_square else proj_round
        if p_img is not None:
            ph, pw = p_img.shape
            ui = np.clip(((ub * 0.5 + 0.5) * (pw - 1)).astype(np.int32), 0, pw - 1)
            vi = np.clip(((vb * 0.5 + 0.5) * (ph - 1)).astype(np.int32), 0, ph - 1)
            proj_xy = p_img[vi, ui]
        elif is_square:
            proj_xy = np.maximum(0.0, (1.0 - ub * ub) * (1.0 - vb * vb))
        else:
            proj_xy = np.maximum(0.0, 1.0 - (ub * ub + vb * vb))
        atten = proj_xy * falloff_z
        nz_a = atten > 0.002
        if not np.any(nz_a):
            continue
        cand_idx = cand_idx[nz_a]
        atten = atten[nz_a]

        if is_ambient:
            amb = atten * 0.65
            lr[cand_idx] += cr * amb
            lg[cand_idx] += cg * amb
            lb[cand_idx] += cb * amb
            continue

        # Vector from vertex to 3D emission point (`origin + light_center`)!
        cdx = ex_p - verts_xyz[cand_idx, 0]
        cdy = ey_p - verts_xyz[cand_idx, 1]
        cdz = ez_p - verts_xyz[cand_idx, 2]
        dist = np.sqrt(np.maximum(cdx * cdx + cdy * cdy + cdz * cdz, 1e-4))
        inv_d = 1.0 / dist
        dir_x = cdx * inv_d
        dir_y = cdy * inv_d
        dir_z = cdz * inv_d

        vn = verts_nrm[cand_idx]
        ndl = vn[:, 0] * dir_x + vn[:, 1] * dir_y + vn[:, 2] * dir_z
        front = ndl > 0.02
        if not np.any(front):
            continue

        cand_idx = cand_idx[front]
        ndl = ndl[front]
        atten = atten[front]
        dist = dist[front]
        dir_x, dir_y, dir_z = dir_x[front], dir_y[front], dir_z[front]

        vis = np.ones(len(cand_idx), dtype=np.float32)

        if not noshadows and len(occl_v0) > 0:
            # Prefilter occluder triangles whose AABB overlaps convex hull of light box + emit point!
            bx0 = min(ox - rx, ex_p) - 0.1
            bx1 = max(ox + rx, ex_p) + 0.1
            by0 = min(oy - ry, ey_p) - 0.1
            by1 = max(oy + ry, ey_p) + 0.1
            bz0 = min(oz - rz, ez_p) - 0.1
            bz1 = max(oz + rz, ez_p) + 0.1
            tmask = (
                (occl_max[:, 0] >= bx0) & (occl_min[:, 0] <= bx1) &
                (occl_max[:, 1] >= by0) & (occl_min[:, 1] <= by1) &
                (occl_max[:, 2] >= bz0) & (occl_min[:, 2] <= bz1)
            )
            t_idx = np.nonzero(tmask)[0]
            if len(t_idx) > 0:
                tv0 = occl_v0[t_idx]
                te1 = occl_e1[t_idx]
                te2 = occl_e2[t_idx]
                tmin = occl_min[t_idx]
                tmax = occl_max[t_idx]

                orig = verts_xyz[cand_idx] + verts_nrm[cand_idx] * 0.045
                ray_d = np.stack([dir_x, dir_y, dir_z], axis=1)
                t_max_d = np.maximum(0.03, dist - 0.16)  # Clearance around light fixture housing!

                shadow_rays_cast += len(cand_idx)
                for r0 in range(0, len(cand_idx), 128):
                    r1 = min(r0 + 128, len(cand_idx))
                    ro = orig[r0:r1]
                    rd = ray_d[r0:r1]
                    rmax = t_max_d[r0:r1]
                    r_lo = np.minimum(ro.min(axis=0), np.array([ex_p, ey_p, ez_p], dtype=np.float32)) - 0.05
                    r_hi = np.maximum(ro.max(axis=0), np.array([ex_p, ey_p, ez_p], dtype=np.float32)) + 0.05
                    cmask = (
                        (tmax[:, 0] >= r_lo[0]) & (tmin[:, 0] <= r_hi[0]) &
                        (tmax[:, 1] >= r_lo[1]) & (tmin[:, 1] <= r_hi[1]) &
                        (tmax[:, 2] >= r_lo[2]) & (tmin[:, 2] <= r_hi[2])
                    )
                    if not np.any(cmask):
                        continue
                    cv0 = tv0[cmask]
                    ce1 = te1[cmask]
                    ce2 = te2[cmask]

                    blocked = np.zeros(r1 - r0, dtype=bool)
                    for c0 in range(0, len(cv0), 512):
                        active = ~blocked
                        if not np.any(active):
                            break
                        a_idx = np.nonzero(active)[0]
                        c1 = min(c0 + 512, len(cv0))
                        ao = ro[a_idx][:, None, :]
                        ad = rd[a_idx][:, None, :]
                        amax = rmax[a_idx][:, None]
                        v0_b = cv0[c0:c1][None, :, :]
                        e1_b = ce1[c0:c1][None, :, :]
                        e2_b = ce2[c0:c1][None, :, :]

                        h = np.cross(ad, e2_b)
                        det = np.sum(e1_b * h, axis=2)
                        ok = np.abs(det) > eps
                        inv_det = np.where(ok, 1.0 / np.where(ok, det, 1.0), 0.0)
                        s = ao - v0_b
                        u = inv_det * np.sum(s * h, axis=2)
                        ok &= (u >= 0.0) & (u <= 1.0)
                        q = np.cross(s, e1_b)
                        v = inv_det * np.sum(ad * q, axis=2)
                        ok &= (v >= 0.0) & (u + v <= 1.0)
                        t = inv_det * np.sum(e2_b * q, axis=2)
                        ok &= (t > 0.02) & (t < amax)
                        hit_any = np.any(ok, axis=1)
                        blocked[a_idx[hit_any]] = True

                    vis[r0:r1] = np.where(blocked, 0.0, 1.0)
                    shadow_hits += int(np.sum(blocked))

        contrib = ndl * atten * vis * 0.96
        lr[cand_idx] += cr * contrib
        lg[cand_idx] += cg * contrib
        lb[cand_idx] += cb * contrib

    dt = time.time() - t0
    print(f"    [Ray-Traced Shadows] {len(lights)} lights, {n_verts} verts, {shadow_rays_cast:,} rays ({shadow_hits:,} occluded = {100.0*shadow_hits/max(shadow_rays_cast,1):.1f}%) in {dt:.2f}s", flush=True)
    return lr, lg, lb


def compile_hq_d3m5(paks, mat_db, map_rel: str, max_edge: float = 0.65, max_subdiv: int = 2, include_doors: bool = True) -> bytes:
    """Compile a Doom 3 level into Photoreal D3M5 (real per-material 128x128 GL_REPEAT textures + ray-traced shadows!)."""
    _, pname, praw = d3p.read_from_paks(paks, [map_rel + ".proc"])
    _, mname, mraw = d3p.read_from_paks(paks, [map_rel + ".map"])
    if praw is None or mraw is None:
        raise SystemExit(f"Missing {map_rel}.proc or .map")

    ptxt = praw.decode("latin1")
    mtxt = mraw.decode("latin1")

    # 1. Inter-area portals
    adj = {}
    iap_m = re.search(r"interAreaPortals\s*\{([\s\S]*?)\n\}", ptxt)
    if iap_m:
        for pm in re.finditer(r"/\* iap \d+ \*/\s*(\d+)\s+(\d+)\s+(\d+)", iap_m.group(1)):
            a, b = int(pm.group(2)), int(pm.group(3))
            adj.setdefault(a, set()).add(b)
            adj.setdefault(b, set()).add(a)

    # 2. Parse func_static, func_door, func_plat, barrels, medkits (both inline .proc & external .lwo!)
    # On mars_city1 (playable arrival campaign), omit closed func_door leaves so airlocks are walkable!
    use_doors = include_doors and ("mars_city1" not in map_rel.lower())
    ent_xforms = {}
    lwo_ents = []  # (model_path, ox, oy, oz, rot)
    DEFAULT_LWO_MODELS = {
        "moveable_explodingbarrel": "models/mapobjects/fuel_barrel/exp_barrel.lwo",
        "item_medkit_mp": "models/items/medkit/medkit_large.lwo",
        "item_medkit": "models/items/medkit/medkit_large.lwo",
    }
    for ent in re.findall(r"// entity \d+\s*\{([\s\S]*?)\n\}", mtxt):
        cm = re.search(r"\"classname\"\s+\"([^\"]+)\"", ent)
        if not cm:
            continue
        cls = cm.group(1)
        is_proc_ent = (cls == "func_static" or (use_doors and cls in ("func_door", "func_plat")))
        def_lwo = DEFAULT_LWO_MODELS.get(cls)
        if not is_proc_ent and def_lwo is None:
            continue
        nm = re.search(r"\"name\"\s+\"([^\"]+)\"", ent)
        om = re.search(r"\"origin\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
        if not om:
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
        if nm:
            ent_xforms[nm.group(1)] = (ox, oy, oz, rot)
        modm = re.search(r"\"model\"\s+\"([^\"]+)\"", ent)
        mod_path = modm.group(1) if modm else def_lwo
        if mod_path and mod_path.lower().endswith(".lwo"):
            lwo_ents.append((mod_path, ox, oy, oz, rot))

    # 3. Parse ALL materials used in this .proc and assign unique 1..255 material IDs!
    vert_re = re.compile(
        r"\(\s*([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s*\)"
    )
    surf_re = re.compile(
        r"/\* surface \d+ \*/ \{\s*\"([^\"]+)\"\s*/\* numVerts = \*/\s*(\d+)\s*/\* numIndexes = \*/\s*(\d+)([\s\S]*?)\n\}"
    )

    def should_skip_mat(mat_name: str):
        ml = mat_name.lower()
        if any(ml.startswith(p) for p in SKIP_MAT_PREFIXES):
            return True
        if ml.startswith("textures/decals/") or ml.startswith("textures/glass/") or ml.startswith("textures/sfx/"):
            return True
        minfo = mat_db.get(ml)
        if minfo and minfo["nodraw"]:
            return True
        return False

    occl_tris = []  # Un-subdivided opaque triangles for fast exact ray-tracing!
    # Pass 1: Collect triangles with raw `mat_name` strings so we can allocate the 254 texture slots
    #         by priority (spawn area + LWO2 props + high triangle count) instead of area-0 order!
    def parse_model_tris(mb, xform=None):
        mb = mb.split("\nshadowModel")[0]
        tris_out = []
        for sm in surf_re.finditer(mb):
            mat = sm.group(1)
            ml = mat.lower()
            if should_skip_mat(mat):
                continue
            minfo = mat_db.get(ml)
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
                # Preserve 100% ORIGINAL .proc (u, v) for hardware GL_REPEAT!
                raw_verts.append((x * SCALE, z * SCALE, y * SCALE, u, v, nx, nz, ny))
                last_end = vm.end()
            if len(raw_verts) < 3:
                continue
            idxs = [int(tok) for tok in body[last_end:].split() if tok.isdigit()]
            no_occl = any(k in ml for k in ("glass", "grate", "grill", "light", "flare", "decal", "trimlight", "glow"))
            is_em_hint = bool(minfo and (minfo["emissive"] or minfo["add_map"]))
            casts_shadow = not (minfo and minfo["noshadows"]) and not is_em_hint and not no_occl
            for ti in range(0, len(idxs) - 2, 3):
                i0, i1, i2 = idxs[ti], idxs[ti + 1], idxs[ti + 2]
                if i0 >= len(raw_verts) or i1 >= len(raw_verts) or i2 >= len(raw_verts):
                    continue
                va, vb, vc = raw_verts[i0], raw_verts[i1], raw_verts[i2]
                if casts_shadow:
                    occl_tris.append((va[:3], vb[:3], vc[:3]))
                for sa, sb, sc in subdivide_by_edge(va, vb, vc, max_edge, 0, max_subdiv):
                    ny_avg = (sa[6] + sb[6] + sc[6]) / 3.0
                    flags = 1 if ny_avg > 0.65 else (2 if abs(ny_avg) <= 0.65 else 0)
                    tris_out.append((sa, sb, sc, mat, 0, 60, flags))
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

    # 3b. Load external LightWave `.lwo` static props, crates, barrels & medkits!
    lwo_cache = {}
    lwo_tris_added = 0
    for mod_path, ox, oy, oz, r in lwo_ents:
        ml_path = mod_path.lower().replace("\\", "/")
        if ml_path not in lwo_cache:
            _, _, lraw = d3p.read_from_paks(paks, [ml_path])
            lwo_cache[ml_path] = parse_lwo2(lraw) if lraw else []
        surfs = lwo_cache[ml_path]
        if not surfs:
            continue
        px, py, pz = ox * SCALE, oz * SCALE, oy * SCALE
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
        if best_aid is None:
            continue
        for mat_name, tris in surfs:
            if should_skip_mat(mat_name):
                continue
            for tri in tris:
                xformed = []
                for (x, y, z, u, v, nx, ny, nz) in tri:
                    wx = r[0] * x + r[1] * y + r[2] * z + ox
                    wy = r[3] * x + r[4] * y + r[5] * z + oy
                    wz = r[6] * x + r[7] * y + r[8] * z + oz
                    wnx = r[0] * nx + r[1] * ny + r[2] * nz
                    wny = r[3] * nx + r[4] * ny + r[5] * nz
                    wnz = r[6] * nx + r[7] * ny + r[8] * nz
                    xformed.append((wx * SCALE, wz * SCALE, wy * SCALE, u, v, wnx, wnz, wny))
                sa, sb, sc = xformed[0], xformed[1], xformed[2]
                ny_avg = (sa[6] + sb[6] + sc[6]) / 3.0
                flags = 1 if ny_avg > 0.65 else (2 if abs(ny_avg) <= 0.65 else 0)
                area_geoms[best_aid].append((sa, sb, sc, mat_name, 1, 60, flags))
                lwo_tris_added += 1
    if lwo_tris_added:
        print(f"    [LWO2 Props] Added {lwo_tris_added:,} real .lwo triangles from {len(lwo_ents)} map props", flush=True)

    # Pass 2: Prioritized 254-slot texture allocation (LWO2 props & Hangar/high-usage surfaces first,
    #         nearest-RGB color match for any tail > 254 — NEVER blindly collapsing to slot 1!)
    def mat_tkey(mat_name: str):
        ml = mat_name.lower()
        minfo = mat_db.get(ml)
        return (
            (minfo["diffuse"].lower() if (minfo and minfo["diffuse"]) else ml),
            (minfo["add_map"].lower() if (minfo and minfo["add_map"]) else ""),
            (minfo["add_rgb"] if minfo else (1.0, 1.0, 1.0)),
        )

    tkey_weight = {}
    tkey_rep_mat = {}
    for aid, tlist in area_geoms.items():
        for t in tlist:
            mname = t[3]
            is_lwo = (t[4] == 1)
            tk = mat_tkey(mname)
            ml = mname.lower()
            w = 1
            if is_lwo:
                w += 15
            if any(k in ml for k in ("hangar", "shipping", "jumbodoor", "mcity", "diamondbox", "rail", "light")):
                w += 30
            tkey_weight[tk] = tkey_weight.get(tk, 0) + w
            if tk not in tkey_rep_mat:
                tkey_rep_mat[tk] = mname

    ranked_tkeys = sorted(tkey_weight.keys(), key=lambda k: tkey_weight[k], reverse=True)
    tex_key_to_id = {}
    mat_textures = []
    slot_means = []  # (r, g, b) mean color for nearest-color fallback beyond 254!
    for tk in ranked_tkeys[:254]:
        rep = tkey_rep_mat[tk]
        im, em_u8 = build_material_texture(paks, rep, mat_db)
        arr = np.asarray(im.convert("RGB"), dtype=np.float32)
        mean_rgb = (float(arr[:, :, 0].mean()), float(arr[:, :, 1].mean()), float(arr[:, :, 2].mean()))
        slot = len(mat_textures) + 1
        mat_textures.append(swizzle_rgba_to_tformat128(im))
        slot_means.append((slot, em_u8, mean_rgb))
        tex_key_to_id[tk] = (slot, em_u8)

    # Map any tail material beyond 254 to its nearest-RGB existing slot (never broken glass!)
    for tk in ranked_tkeys[254:]:
        rep = tkey_rep_mat[tk]
        im, em_u8 = build_material_texture(paks, rep, mat_db)
        arr = np.asarray(im.convert("RGB"), dtype=np.float32)
        mr, mg, mb = float(arr[:, :, 0].mean()), float(arr[:, :, 1].mean()), float(arr[:, :, 2].mean())
        best_slot, best_em, best_d = 1, em_u8, 1e30
        for s, sem, (sr, sg, sb) in slot_means:
            d = (mr - sr) ** 2 + (mg - sg) ** 2 + (mb - sb) ** 2
            if d < best_d:
                best_d = d
                best_slot = s
                best_em = sem
        tex_key_to_id[tk] = (best_slot, best_em)

    print(f"    [Materials] {len(ranked_tkeys)} unique materials -> {len(mat_textures)} real 128x128 GL_REPEAT slots ({max(0, len(ranked_tkeys)-254)} nearest-RGB matched)", flush=True)

    # Resolve mat_name strings -> (mat_id, em_u8) on all collected triangles
    for aid in list(area_geoms.keys()):
        resolved = []
        for sa, sb, sc, mname, _, sp, fl in area_geoms[aid]:
            mid, em_u8 = tex_key_to_id[mat_tkey(mname)]
            resolved.append((sa, sb, sc, mid, em_u8, sp, fl))
        area_geoms[aid] = resolved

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
        for sa, sb, sc, mat_id, em_u8, sp_u8, flags in tlist:
            for p in (sa, sb, sc):
                if p[0] < mn[0]: mn[0] = p[0]
                if p[1] < mn[1]: mn[1] = p[1]
                if p[2] < mn[2]: mn[2] = p[2]
                if p[0] > mx[0]: mx[0] = p[0]
                if p[1] > mx[1]: mx[1] = p[1]
                if p[2] > mx[2]: mx[2] = p[2]
            all_tris.append((add_vert(sa), add_vert(sb), add_vert(sc), mat_id, em_u8, sp_u8, flags))
        if not tlist:
            mn, mx = [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]
        hop1 = set(adj.get(aid, set())) | {aid}
        hop2 = set(hop1)
        for nb in hop1:
            hop2 |= adj.get(nb, set())
        adj_mask = sum(1 << a for a in hop1 if a < 128)
        pvs_mask = sum(1 << a for a in hop2 if a < 128)
        area_recs.append((first_tri, len(all_tris) - first_tri, mn[0], mn[1], mn[2], mx[0], mx[1], mx[2], pvs_mask, adj_mask))

    # 4. Parse ALL `.map` lights with EXACT 3-axis light_radius, light_center, _color, noshadows, ambient!
    hq_lights = []
    out_lights = []
    spawns = []
    entities_out = []
    for ent in re.findall(r"// entity \d+\s*\{([\s\S]*?)\n\}", mtxt):
        cm = re.search(r"\"classname\"\s+\"([^\"]+)\"", ent)
        if not cm:
            continue
        cls = cm.group(1)
        om = re.search(r"\"origin\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
        if not om:
            continue
        ox, oy, oz = float(om.group(1)), float(om.group(2)), float(om.group(3))
        if cls == "light":
            texm = re.search(r"\"texture\"\s+\"([^\"]+)\"", ent)
            tex_l = texm.group(1).lower() if texm else ""
            if tex_l.startswith("fogs/"):
                continue
            # EXACT Doom 3 tr_light.cpp: `origin` = center of light volume box (`light_radius`),
            # while `origin + light_center` = 3D point source for N·L and shadow rays!
            lcx = lcy = lcz = 0.0
            lcm = re.search(r"\"light_center\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            if lcm:
                lcx, lcy, lcz = float(lcm.group(1)), float(lcm.group(2)), float(lcm.group(3))
            # Optional light_rotation (id Tech 4 3x3 -> converted to REMOX Y/Z-swapped space!)
            rot_m = None
            lrm = re.search(r"\"light_rotation\"\s+\"([^\"]+)\"", ent)
            if lrm:
                vals = [float(x) for x in lrm.group(1).split()]
                if len(vals) == 9:
                    # Swap rows 1<->2 and cols 1<->2 for id(x,y,z) -> REMOX(x,z,y)
                    r = vals
                    rot_m = [r[0], r[2], r[1], r[6], r[8], r[7], r[3], r[5], r[4]]
                    # Rotate light_center by id rotation before adding to origin
                    rcx = r[0] * lcx + r[1] * lcy + r[2] * lcz
                    rcy = r[3] * lcx + r[4] * lcy + r[5] * lcz
                    rcz = r[6] * lcx + r[7] * lcy + r[8] * lcz
                    lcx, lcy, lcz = rcx, rcy, rcz
            lox, loy, loz = ox * SCALE, oz * SCALE, oy * SCALE
            ex_p, ey_p, ez_p = (ox + lcx) * SCALE, (oz + lcz) * SCALE, (oy + lcy) * SCALE
            rx, ry, rz = 300.0 * SCALE, 300.0 * SCALE, 300.0 * SCALE
            rm = re.search(r"\"light_radius\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            if rm:
                # Note Y/Z swap in REMOX: id X -> rx, id Z -> ry, id Y -> rz!
                rx = max(0.5, float(rm.group(1)) * SCALE)
                rz = max(0.5, float(rm.group(2)) * SCALE)
                ry = max(0.5, float(rm.group(3)) * SCALE)
            cr, cg, cb = 1.0, 1.0, 1.0
            colm = re.search(r"\"_color\"\s+\"([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)\"", ent)
            if colm:
                cr, cg, cb = float(colm.group(1)), float(colm.group(2)), float(colm.group(3))
            nosh = re.search(r"\"noshadows\"\s+\"1\"", ent) is not None
            is_amb = ("ambient" in tex_l)
            is_sq = ("square" in tex_l)
            hq_lights.append((lox, loy, loz, ex_p, ey_p, ez_p, rx, ry, rz, cr, cg, cb, nosh, is_amb, is_sq, rot_m))
            out_lights.append((ex_p, ey_p, ez_p, cr, cg, cb, max(rx, ry, rz)))
        elif cls in ("info_player_start", "info_player_deathmatch", "info_player_teleport"):
            nm = re.search(r"\"name\"\s+\"([^\"]+)\"", ent)
            ename = nm.group(1) if nm else ""
            am = re.search(r"\"angle\"\s+\"([-\d.eE+]+)\"", ent)
            ang_deg = float(am.group(1)) if am else 0.0
            yaw = (math.pi * 0.5) - math.radians(ang_deg)
            pos_t = (ox * SCALE, oz * SCALE, oy * SCALE, yaw)
            if cls == "info_player_teleport":
                # In mars_city1, info_player_teleport_1 is the EXACT playable Hangar arrival spawn!
                if ename == "info_player_teleport_1":
                    spawns.insert(0, pos_t)
                    entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, yaw, 30, 0, 0.0))
            else:
                spawns.append(pos_t)
                entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, yaw, 30, 0, 0.0))
        elif cls.startswith("monster_"):
            am = re.search(r"\"angle\"\s+\"([-\d.eE+]+)\"", ent)
            yaw = (math.pi * 0.5) - math.radians(float(am.group(1)) if am else 0.0)
            cl = cls.lower()
            if "imp" in cl or "maggot" in cl or "trite" in cl or "tick" in cl:
                ek, hp = 1, 120.0
            elif "pinky" in cl or "revenant" in cl or "archvile" in cl:
                ek, hp = 2, 220.0
            elif "hellknight" in cl or "mancubus" in cl or "cyberdemon" in cl or "guardian" in cl or "sabaoth" in cl or "vagary" in cl:
                ek, hp = 3, 450.0
            else:
                ek, hp = 0, 90.0
            entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, yaw, ek, 0, hp))
        elif cls.startswith("marscity_security") or cls.startswith("char_sentry") or cls.startswith("char_labcoat"):
            am = re.search(r"\"angle\"\s+\"([-\d.eE+]+)\"", ent)
            yaw = (math.pi * 0.5) - math.radians(float(am.group(1)) if am else 0.0)
            # kind = 35 -> Friendly UAC NPC (e.g. Officer R. Cooper in Mars City Hangar!)
            nm = re.search(r"\"name\"\s+\"([^\"]+)\"", ent)
            sub = 1 if (nm and nm.group(1) == "marscity_security_goggles_pda_2") else 0
            entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, yaw, 35, sub, 100.0))
        elif "barrel" in cls.lower():
            entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, 0.0, 10, 0, 25.0))
        elif cls.startswith("item_medkit") or cls.startswith("item_armor"):
            entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, 0.0, 20, 0, 25.0))
        elif cls.startswith("ammo_"):
            entities_out.append((ox * SCALE, oz * SCALE, oy * SCALE, 0.0, 21, 0, 30.0))

    sx, sy, sz, syaw = spawns[0] if spawns else (0.0, 0.0, 0.0, 0.0)

    # 5. Ray-traced shadow-occluded lighting bake!
    verts_xyz = np.array([[v[0], v[1], v[2]] for v in all_verts], dtype=np.float32)
    verts_nrm = np.array([[v[5] / 127.0, v[6] / 127.0, v[7] / 127.0] for v in all_verts], dtype=np.float32)
    if occl_tris:
        ov = np.array(occl_tris, dtype=np.float32)  # (T, 3, 3)
        occl_v0 = ov[:, 0, :]
        occl_e1 = ov[:, 1, :] - ov[:, 0, :]
        occl_e2 = ov[:, 2, :] - ov[:, 0, :]
        occl_min = ov.min(axis=1)
        occl_max = ov.max(axis=1)
    else:
        occl_v0 = occl_e1 = occl_e2 = occl_min = occl_max = np.zeros((0, 3), dtype=np.float32)

    # Load real Doom 3 2D light projection & 1D Z-falloff lookup tables straight from pak00*.pk4!
    light_tables = {}
    _, _, im_r = d3p.read_image_from_paks(paks, ["lights/biground1.tga", "dds/lights/biground1.dds"])
    if im_r is not None:
        light_tables["round"] = np.asarray(im_r.convert("L"), dtype=np.float32) / 255.0
    _, _, im_s = d3p.read_image_from_paks(paks, ["lights/squarelight1.tga", "dds/lights/squarelight1.dds"])
    if im_s is not None:
        light_tables["square"] = np.asarray(im_s.convert("L"), dtype=np.float32) / 255.0
    _, _, im_f = d3p.read_image_from_paks(paks, ["lights/squarelight1a.tga", "dds/lights/squarelight1a.dds"])
    if im_f is not None:
        f_arr = np.asarray(im_f.convert("L"), dtype=np.float32) / 255.0
        light_tables["falloff"] = f_arr[f_arr.shape[0] // 2, :]

    lr, lg, lb = bake_raytraced_doom3_lighting(verts_xyz, verts_nrm, occl_v0, occl_e1, occl_e2, occl_min, occl_max, hq_lights, light_tables)

    # 6. Serialize D3M5 binary (68-byte header + areas + verts + tris + lights + ents + 128x128 T-Format textures!)
    a_buf = bytearray()
    for ar in area_recs:
        # MapArea layout: min_x..max_z (6 f32), first_tri, num_tris (2 u32), pvs_lo, pvs_hi, adj_lo, adj_hi (4 u64) = 64 B!
        pvs_lo = ar[8] & ((1 << 64) - 1)
        pvs_hi = (ar[8] >> 64) & ((1 << 64) - 1)
        adj_lo = ar[9] & ((1 << 64) - 1)
        adj_hi = (ar[9] >> 64) & ((1 << 64) - 1)
        a_buf.extend(struct.pack("<ffffffIIQQQQ", ar[2], ar[3], ar[4], ar[5], ar[6], ar[7], ar[0], ar[1], pvs_lo, pvs_hi, adj_lo, adj_hi))

    v_buf = bytearray()
    for vi, v in enumerate(all_verts):
        # MapVert layout: x,y,z,u,v (5 f32), nx,ny,nz (3 i8), pad, lr, lg, lb, la (5 u8) = 28 B!
        # Stored in u8 Q1.7 (`val * 128.0`) -> matches `inv128` in `doom3_service.zig`!
        cr_u = int(min(255, max(0, round(float(lr[vi]) * 128.0))))
        cg_u = int(min(255, max(0, round(float(lg[vi]) * 128.0))))
        cb_u = int(min(255, max(0, round(float(lb[vi]) * 128.0))))
        v_buf.extend(struct.pack("<fffffbbbBBBBB", v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], 0, cr_u, cg_u, cb_u, 255))

    t_buf = bytearray()
    for tr in all_tris:
        t_buf.extend(struct.pack("<IIIBBBB", tr[0], tr[1], tr[2], tr[3], tr[4], tr[5], tr[6]))

    l_buf = bytearray()
    for lt in out_lights:
        l_buf.extend(struct.pack("<fffffff", *lt))

    e_buf = bytearray()
    for en in entities_out:
        e_buf.extend(struct.pack("<ffffBBHf", en[0], en[1], en[2], en[3], en[4], en[5], 0, en[6]))

    hdr_sz = 68
    a_off = hdr_sz
    v_off = a_off + len(a_buf)
    t_off = v_off + len(v_buf)
    l_off = t_off + len(t_buf)
    e_off = l_off + len(l_buf)
    m_off = (e_off + len(e_buf) + 4095) & ~4095
    pad_len = m_off - (e_off + len(e_buf))

    hdr = struct.pack(
        "<4sIIIIIIIIIIffffII",
        b"D3M5",
        num_areas, len(all_verts), len(all_tris), len(out_lights), len(entities_out),
        a_off, v_off, t_off, l_off, e_off,
        syaw, sx, sy, sz,
        len(mat_textures), m_off,
    )
    m_buf = b"".join(mat_textures)
    blob = hdr + bytes(a_buf) + bytes(v_buf) + bytes(t_buf) + bytes(l_buf) + bytes(e_buf) + (b"\x00" * pad_len) + m_buf
    print(f"  [{map_rel}] D3M5: {num_areas} areas, {len(all_verts)} verts, {len(all_tris)} tris, {len(mat_textures)} real 128x128 GL_REPEAT textures, {len(blob)/1048576:.2f} MiB", flush=True)
    return blob


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--src", required=True, type=Path, help="Doom 3 base/ directory with pak00*.pk4")
    ap.add_argument("--out-rpg", required=True, type=Path, help="Output doom3-hq.rpg path")
    ap.add_argument("--levels", default="27,2", help="Comma-separated campaign level indices (e.g. 27,2)")
    ap.add_argument("--max-edge", type=float, default=0.65)
    ap.add_argument("--max-subdiv", type=int, default=2)
    args = ap.parse_args()

    paks = d3p.open_paks(args.src)
    print(f"Loaded {len(paks)} pk4 archives; parsing all materials/*.mtr ...", flush=True)
    mat_db = parse_all_materials(paks)
    print(f"Parsed {len(mat_db):,} real Doom 3 material shaders!", flush=True)

    lvl_ids = [int(x.strip()) for x in args.levels.split(",") if x.strip()]
    with tempfile.TemporaryDirectory(prefix="remox_d3hq_") as td:
        stage = Path(td)
        (stage / "maps").mkdir()
        for idx in lvl_ids:
            mrel = d3p.CAMPAIGN_MAPS[idx]
            # Keep huge >64-area maps like mars_city2 under the 20 MiB D3L_MAX_BYTES buffer!
            sub = args.max_subdiv if idx == 27 else min(args.max_subdiv, 1)
            edge = args.max_edge if idx == 27 else max(args.max_edge, 1.05)
            blob = compile_hq_d3m5(paks, mat_db, mrel, max_edge=edge, max_subdiv=sub)
            (stage / "maps" / f"{idx:02d}.d3m").write_bytes(blob)
        rpg_tool = Path(__file__).resolve().parent / "rpg.py"
        subprocess.run([sys.executable, str(rpg_tool), "pack", "--root", str(stage), str(args.out_rpg)], check=True)
        subprocess.run([sys.executable, str(rpg_tool), "verify", str(args.out_rpg)], check=True)


if __name__ == "__main__":
    main()
