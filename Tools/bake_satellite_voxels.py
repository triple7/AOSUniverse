#!/usr/bin/env python3
"""
bake_satellite_voxels.py
Offline 64x64x64 3D Voxel Baker for AOSUniverse & AI_Regulus.

Voxelizes all 32 unique scraped NASA .dae / .scn spacecraft models from
a local NASA satellite models directory (--models-dir) plus 17 high-precision
64^3 aerospace CSG templates for modern Earth constellations, stations, capsules,
rocket upper stages, and orbital debris (49 templates total, indices 0..48).

Outputs:
1. Sources/AOSUniverse/EarthSat/VoxelSatelliteBlueprints.swift (Base64 RLE 64^3 volumes + tight AABBs)
2. Diagnostic 64x64 Top (X-Z) and Front (X-Y) ASCII material maps for visual audit.
"""

import argparse
import base64
import json
import math
import os
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

N = 64

# 14 Physical Aerospace Surface Materials (0..13), stored in raw form 0..13 in blueprints
# and encoded as (mat * 16) in the .r8Unorm Metal texture.
MAT_EMPTY          = 0
MAT_PV_SOLAR_BLUE  = 1   # Cobalt silicon PV wings (Hubble, GOES, Jason, OneWeb, GNSS, EOS)
MAT_GOLD_FOIL      = 2   # Multi-layer Kapton gold thermal blanket
MAT_ALUMINUM_HULL  = 3   # Brushed aerospace alloy / truss / rocket tank
MAT_MIRROR_DISH    = 4   # Metallic parabolic mesh dish / reflector / optical mirror
MAT_MATTE_CARBON   = 5   # CFRP struts, optical cavities, interstage rings, RTGs, engine bells
MAT_WEATHER_DEBRIS = 6   # Scorched alloy debris fragment
MAT_WHITE_THERMAL  = 7   # Crisp aerospace white beta-cloth / thermal paint / white HGA dishes
MAT_SILVER_MLI     = 8   # Bright silverized Teflon foil (Hubble barrel, Chandra, Starlink deck)
MAT_AMBER_SOLAR    = 9   # Warm golden-amber Kapton PV blankets (ISS 8 wings, Tiangong CSS)
MAT_GAAS_DARK      = 10  # Charcoal-indigo low-albedo GaAs PV cells (Starlink v2, Kuiper, Juno, CubeSats)
MAT_RADIATOR_WHITE = 11  # Cool silver-white heat-rejection radiator panels (ISS S1/P1, Parker, EO-1)
MAT_TRUE_GOLD_MIR  = 12  # Specular beryllium-gold mirror segments (JWST primary mirror)
MAT_COPPER_TRIM    = 13  # Anodized bronze/copper helical L-band elements & thruster rings

ASCII_CHAR = {
    MAT_EMPTY: ".",
    MAT_PV_SOLAR_BLUE: "S",
    MAT_GOLD_FOIL: "G",
    MAT_ALUMINUM_HULL: "A",
    MAT_MIRROR_DISH: "D",
    MAT_MATTE_CARBON: "C",
    MAT_WEATHER_DEBRIS: "X",
    MAT_WHITE_THERMAL: "W",
    MAT_SILVER_MLI: "M",
    MAT_AMBER_SOLAR: "B",
    MAT_GAAS_DARK: "K",
    MAT_RADIATOR_WHITE: "R",
    MAT_TRUE_GOLD_MIR: "J",
    MAT_COPPER_TRIM: "T",
}


class Grid64:
    __slots__ = ("cells",)

    def __init__(self):
        self.cells = bytearray(N * N * N)

    def set(self, x: int, y: int, z: int, mat: int):
        if 0 <= x < N and 0 <= y < N and 0 <= z < N:
            self.cells[(z << 12) | (y << 6) | x] = mat

    def set_if_empty(self, x: int, y: int, z: int, mat: int):
        if 0 <= x < N and 0 <= y < N and 0 <= z < N:
            idx = (z << 12) | (y << 6) | x
            if self.cells[idx] == 0:
                self.cells[idx] = mat

    def get(self, x: int, y: int, z: int) -> int:
        if 0 <= x < N and 0 <= y < N and 0 <= z < N:
            return self.cells[(z << 12) | (y << 6) | x]
        return 0

    def box(self, x0: int, x1: int, y0: int, y1: int, z0: int, z1: int, mat: int):
        xa, xb = max(0, min(x0, x1)), min(N - 1, max(x0, x1))
        ya, yb = max(0, min(y0, y1)), min(N - 1, max(y0, y1))
        za, zb = max(0, min(z0, z1)), min(N - 1, max(z0, z1))
        for z in range(za, zb + 1):
            zoff = z << 12
            for y in range(ya, yb + 1):
                yoff = zoff | (y << 6)
                for x in range(xa, xb + 1):
                    self.cells[yoff | x] = mat

    def cylinder(self, axis: str, c1: float, c2: float, r: float, s0: int, s1: int, mat: int, hollow_r: float = 0.0):
        sa, sb = max(0, min(s0, s1)), min(N - 1, max(s0, s1))
        r2 = r * r
        hr2 = hollow_r * hollow_r
        u_min, u_max = max(0, int(math.floor(c1 - r - 1))), min(N - 1, int(math.ceil(c1 + r + 1)))
        v_min, v_max = max(0, int(math.floor(c2 - r - 1))), min(N - 1, int(math.ceil(c2 + r + 1)))
        for s in range(sa, sb + 1):
            for u in range(u_min, u_max + 1):
                du = (u + 0.5) - c1
                for v in range(v_min, v_max + 1):
                    dv = (v + 0.5) - c2
                    d2 = du * du + dv * dv
                    if hr2 <= d2 <= r2:
                        if axis == "z":
                            self.set(u, v, s, mat)
                        elif axis == "y":
                            self.set(u, s, v, mat)
                        else:
                            self.set(s, u, v, mat)

    def frustum(self, axis: str, c1: float, c2: float, r0: float, r1: float, s0: int, s1: int, mat: int, shell_only: bool = False, wall: float = 1.35):
        steps = max(1, abs(s1 - s0))
        for i in range(steps + 1):
            t = i / steps
            s = int(round(s0 + t * (s1 - s0)))
            r = r0 + t * (r1 - r0)
            hr = max(0.0, r - wall) if shell_only else 0.0
            self.cylinder(axis, c1, c2, r, s, s, mat, hollow_r=hr)

    def sphere(self, cx: float, cy: float, cz: float, r: float, mat: int, hollow_r: float = 0.0):
        r2 = r * r
        hr2 = hollow_r * hollow_r
        x0, x1 = max(0, int(cx - r - 1)), min(N - 1, int(cx + r + 1))
        y0, y1 = max(0, int(cy - r - 1)), min(N - 1, int(cy + r + 1))
        z0, z1 = max(0, int(cz - r - 1)), min(N - 1, int(cz + r + 1))
        for z in range(z0, z1 + 1):
            dz = (z + 0.5) - cz
            for y in range(y0, y1 + 1):
                dy = (y + 0.5) - cy
                for x in range(x0, x1 + 1):
                    dx = (x + 0.5) - cx
                    d2 = dx * dx + dy * dy + dz * dz
                    if hr2 <= d2 <= r2:
                        self.set(x, y, z, mat)

    def parabolic_dish(self, cx: float, cy: float, cz: float, radius: float, depth: float, normal_axis: str, sign: int, mat: int, feed_mat: int = MAT_GOLD_FOIL):
        """Voxelizes a crisp concave parabolic reflector bowl + central tripod feed horn."""
        steps_r = int(math.ceil(radius * 2.5))
        steps_a = max(36, int(math.ceil(radius * 9.0)))
        for ir in range(steps_r + 1):
            frac = ir / max(1, steps_r)
            rr = frac * radius
            sag = (frac * frac) * depth
            for ia in range(steps_a):
                ang = (2.0 * math.pi * ia) / steps_a
                u = rr * math.cos(ang)
                v = rr * math.sin(ang)
                for thick in (-0.35, 0.25):
                    w = sign * sag + thick
                    if normal_axis == "y":
                        self.set(int(cx + u), int(cy + w), int(cz + v), mat)
                    elif normal_axis == "z":
                        self.set(int(cx + u), int(cy + v), int(cz + w), mat)
                    else:
                        self.set(int(cx + w), int(cy + u), int(cz + v), mat)
        # Central feed mast
        mast_len = max(2, int(round(depth * 1.25)))
        for k in range(1, mast_len + 1):
            m = feed_mat if k == mast_len else MAT_MATTE_CARBON
            if normal_axis == "y":
                self.set(int(cx), int(cy + sign * k), int(cz), m)
            elif normal_axis == "z":
                self.set(int(cx), int(cy), int(cz + sign * k), m)
            else:
                self.set(int(cx + sign * k), int(cy), int(cz), m)

    def line3d(self, p0, p1, mat: int, radius: float = 0.0):
        x0, y0, z0 = p0
        x1, y1, z1 = p1
        dist = math.sqrt((x1 - x0) ** 2 + (y1 - y0) ** 2 + (z1 - z0) ** 2)
        steps = max(1, int(math.ceil(dist * 2.5)))
        irad = int(math.ceil(radius))
        r2 = radius * radius
        for i in range(steps + 1):
            t = i / steps
            px = x0 + t * (x1 - x0)
            py = y0 + t * (y1 - y0)
            pz = z0 + t * (z1 - z0)
            ix, iy, iz = int(round(px)), int(round(py)), int(round(pz))
            if radius <= 0.45:
                self.set(ix, iy, iz, mat)
            else:
                for dz in range(-irad, irad + 1):
                    for dy in range(-irad, irad + 1):
                        for dx in range(-irad, irad + 1):
                            if dx * dx + dy * dy + dz * dz <= r2:
                                self.set(ix + dx, iy + dy, iz + dz, mat)

    def quad3d(self, p00, p10, p01, p11, mat: int, thickness: float = 0.55):
        """Rasterizes a 3D bilinear panel/plate of arbitrary angle with zero holes."""
        u_len = max(math.dist(p00, p10), math.dist(p01, p11))
        v_len = max(math.dist(p00, p01), math.dist(p10, p11))
        nu = max(2, int(math.ceil(u_len * 2.4)))
        nv = max(2, int(math.ceil(v_len * 2.4)))
        # Compute normal for thickness
        ux, uy, uz = p10[0] - p00[0], p10[1] - p00[1], p10[2] - p00[2]
        vx, vy, vz = p01[0] - p00[0], p01[1] - p00[1], p01[2] - p00[2]
        nx = uy * vz - uz * vy
        ny = uz * vx - ux * vz
        nz = ux * vy - uy * vx
        nlen = math.sqrt(nx * nx + ny * ny + nz * nz)
        if nlen > 1e-6:
            nx, ny, nz = nx / nlen, ny / nlen, nz / nlen
        offsets = [0.0] if thickness <= 0.4 else [-0.5 * thickness, 0.0, 0.5 * thickness]
        for iu in range(nu + 1):
            u = iu / nu
            ax = p00[0] + u * (p10[0] - p00[0])
            ay = p00[1] + u * (p10[1] - p00[1])
            az = p00[2] + u * (p10[2] - p00[2])
            bx = p01[0] + u * (p11[0] - p01[0])
            by = p01[1] + u * (p11[1] - p01[1])
            bz = p01[2] + u * (p11[2] - p01[2])
            for iv in range(nv + 1):
                v = iv / nv
                px = ax + v * (bx - ax)
                py = ay + v * (by - ay)
                pz = az + v * (bz - az)
                for off in offsets:
                    self.set(int(round(px + nx * off)), int(round(py + ny * off)), int(round(pz + nz * off)), mat)

    def non_empty_count(self) -> int:
        return sum(1 for b in self.cells if b != 0)

    def tight_half_extents(self):
        """Returns normalized half-extents (hx, hy, hz) in [0.18, 1.0] around grid center 32.0."""
        hx, hy, hz = 0.18, 0.18, 0.18
        for z in range(N):
            zoff = z << 12
            az = abs((z + 0.5) - 32.0) / 32.0 + (1.5 / 32.0)
            for y in range(N):
                yoff = zoff | (y << 6)
                ay = abs((y + 0.5) - 32.0) / 32.0 + (1.5 / 32.0)
                row = self.cells[yoff : yoff + N]
                if any(row):
                    if az > hz:
                        hz = az
                    if ay > hy:
                        hy = ay
                    for x, val in enumerate(row):
                        if val:
                            ax = abs((x + 0.5) - 32.0) / 32.0 + (1.5 / 32.0)
                            if ax > hx:
                                hx = ax
        return (min(1.0, round(hx, 4)), min(1.0, round(hy, 4)), min(1.0, round(hz, 4)))

    def ascii_projections(self):
        """Returns 32x32 downsampled ASCII Top (X-Z) and Front (X-Y) projections for visual inspection."""
        top = []
        for zr in range(31, -1, -1):
            row_chars = []
            for xc in range(32):
                best = 0
                for dz in (0, 1):
                    for dx in (0, 1):
                        for y in range(N - 1, -1, -1):
                            m = self.get(xc * 2 + dx, y, zr * 2 + dz)
                            if m != 0:
                                best = m
                                break
                        if best:
                            break
                    if best:
                        break
                row_chars.append(ASCII_CHAR.get(best, "?"))
            if any(c != "." for c in row_chars):
                top.append("".join(row_chars))

        front = []
        for yr in range(31, -1, -1):
            row_chars = []
            for xc in range(32):
                best = 0
                for dy in (0, 1):
                    for dx in (0, 1):
                        for z in range(N - 1, -1, -1):
                            m = self.get(xc * 2 + dx, yr * 2 + dy, z)
                            if m != 0:
                                best = m
                                break
                        if best:
                            break
                    if best:
                        break
                row_chars.append(ASCII_CHAR.get(best, "?"))
            if any(c != "." for c in row_chars):
                front.append("".join(row_chars))
        return top, front


# =============================================================================
# COLLADA (.dae) & SceneKit (.scn) Triangle & Material Extractor
# =============================================================================

def mat_mul4(A, B):
    return [[sum(A[i][k] * B[k][j] for k in range(4)) for j in range(4)] for i in range(4)]


def apply_mat4(M, v):
    x, y, z = v
    return (
        M[0][0] * x + M[0][1] * y + M[0][2] * z + M[0][3],
        M[1][0] * x + M[1][1] * y + M[1][2] * z + M[1][3],
        M[2][0] * x + M[2][1] * y + M[2][2] * z + M[2][3],
    )


def identity4():
    return [[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0], [0.0, 0.0, 0.0, 1.0]]


def parse_node_transform(node):
    M = identity4()
    for child in node:
        tag = child.tag.split("}")[-1]
        if tag == "matrix" and child.text:
            vals = [float(x) for x in child.text.split()]
            if len(vals) == 16:
                M = mat_mul4(M, [vals[0:4], vals[4:8], vals[8:12], vals[12:16]])
        elif tag == "translate" and child.text:
            vals = [float(x) for x in child.text.split()]
            if len(vals) == 3:
                T = identity4()
                T[0][3], T[1][3], T[2][3] = vals
                M = mat_mul4(M, T)
        elif tag == "scale" and child.text:
            vals = [float(x) for x in child.text.split()]
            if len(vals) == 3:
                T = identity4()
                T[0][0], T[1][1], T[2][2] = vals
                M = mat_mul4(M, T)
        elif tag == "rotate" and child.text:
            vals = [float(x) for x in child.text.split()]
            if len(vals) == 4:
                ax, ay, az, deg = vals
                ln = math.sqrt(ax * ax + ay * ay + az * az)
                if ln > 1e-8:
                    ax, ay, az = ax / ln, ay / ln, az / ln
                    rad = math.radians(deg)
                    c, s = math.cos(rad), math.sin(rad)
                    t = 1.0 - c
                    R = [
                        [t * ax * ax + c, t * ax * ay - s * az, t * ax * az + s * ay, 0.0],
                        [t * ax * ay + s * az, t * ay * ay + c, t * ay * az - s * ax, 0.0],
                        [t * ax * az - s * ay, t * ay * az + s * ax, t * az * az + c, 0.0],
                        [0.0, 0.0, 0.0, 1.0],
                    ]
                    M = mat_mul4(M, R)
    return M


def load_dae_world_triangles(filepath: str, exclude_node_substrings=()):
    """Returns list of (p0, p1, p2, node_path_lower, mat_name_lower)."""
    tree = ET.parse(filepath)
    root = tree.getroot()
    ns = root.tag.split("}")[0] + "}" if "}" in root.tag else ""

    mat_id_to_name = {}
    for mat in root.findall(f".//{ns}library_materials/{ns}material"):
        mid = mat.attrib.get("id", "")
        mname = mat.attrib.get("name") or mid
        mat_id_to_name[mid] = mname

    geoms = {}
    for geom in root.findall(f".//{ns}library_geometries/{ns}geometry"):
        gid = geom.attrib.get("id", "")
        gname = geom.attrib.get("name", gid)
        mesh = geom.find(f"{ns}mesh")
        if mesh is None:
            continue

        sources = {}
        for src in mesh.findall(f"{ns}source"):
            sid = src.attrib.get("id", "")
            fa = src.find(f"{ns}float_array")
            tech = src.find(f"{ns}technique_common/{ns}accessor")
            stride = int(tech.attrib.get("stride", "3")) if tech is not None else 3
            if fa is not None and fa.text and stride >= 3:
                fl = [float(x) for x in fa.text.split()]
                sources[sid] = [(fl[i], fl[i + 1], fl[i + 2]) for i in range(0, len(fl) - 2, stride)]

        vert_map = {}
        for vel in mesh.findall(f"{ns}vertices"):
            vid = vel.attrib.get("id", "")
            for inp in vel.findall(f"{ns}input"):
                if inp.attrib.get("semantic") == "POSITION":
                    sref = inp.attrib.get("source", "").lstrip("#")
                    if sref in sources:
                        vert_map[vid] = sources[sref]

        fallback_pts = next(iter(sources.values()), [])
        prim_tris = []

        for ptag in ("triangles", "polylist", "polygons"):
            for prim in mesh.findall(f"{ns}{ptag}"):
                cnt = int(prim.attrib.get("count", "0"))
                if cnt <= 0:
                    continue
                msym = prim.attrib.get("material", "")
                inputs = prim.findall(f"{ns}input")
                if not inputs:
                    continue
                max_off = max(int(inp.attrib.get("offset", "0")) for inp in inputs) + 1
                v_off = 0
                pts = fallback_pts
                for inp in inputs:
                    sem = inp.attrib.get("semantic", "")
                    sref = inp.attrib.get("source", "").lstrip("#")
                    if sem == "VERTEX" and sref in vert_map:
                        v_off = int(inp.attrib.get("offset", "0"))
                        pts = vert_map[sref]
                        break
                    elif sem == "POSITION" and sref in sources:
                        v_off = int(inp.attrib.get("offset", "0"))
                        pts = sources[sref]
                        break
                n_pts = len(pts)
                if n_pts == 0:
                    continue

                if ptag == "triangles":
                    pel = prim.find(f"{ns}p")
                    if pel is not None and pel.text:
                        idxs = [int(x) for x in pel.text.split()]
                        step = max(1, cnt // 12000)
                        for ti in range(0, cnt, step):
                            b = ti * 3 * max_off
                            if b + 2 * max_off + v_off < len(idxs):
                                i0, i1, i2 = idxs[b + v_off], idxs[b + max_off + v_off], idxs[b + 2 * max_off + v_off]
                                if 0 <= i0 < n_pts and 0 <= i1 < n_pts and 0 <= i2 < n_pts:
                                    prim_tris.append((pts[i0], pts[i1], pts[i2], msym))
                elif ptag == "polylist":
                    pel = prim.find(f"{ns}p")
                    vcel = prim.find(f"{ns}vcount")
                    if pel is not None and pel.text and vcel is not None and vcel.text:
                        idxs = [int(x) for x in pel.text.split()]
                        vcounts = [int(x) for x in vcel.text.split()]
                        cur = 0
                        step = max(1, len(vcounts) // 12000)
                        for pi, vc in enumerate(vcounts):
                            if pi % step == 0 and vc >= 3 and cur + (vc - 1) * max_off + v_off < len(idxs):
                                i0 = idxs[cur + v_off]
                                for k in range(1, vc - 1):
                                    i1 = idxs[cur + k * max_off + v_off]
                                    i2 = idxs[cur + (k + 1) * max_off + v_off]
                                    if 0 <= i0 < n_pts and 0 <= i1 < n_pts and 0 <= i2 < n_pts:
                                        prim_tris.append((pts[i0], pts[i1], pts[i2], msym))
                            cur += vc * max_off
                elif ptag == "polygons":
                    pels = prim.findall(f"{ns}p")
                    step = max(1, len(pels) // 12000)
                    for pel in pels[::step]:
                        if pel.text:
                            idxs = [int(x) for x in pel.text.split()]
                            vc = len(idxs) // max_off
                            if vc >= 3:
                                i0 = idxs[v_off]
                                for k in range(1, vc - 1):
                                    i1 = idxs[k * max_off + v_off]
                                    i2 = idxs[(k + 1) * max_off + v_off]
                                    if 0 <= i0 < n_pts and 0 <= i1 < n_pts and 0 <= i2 < n_pts:
                                        prim_tris.append((pts[i0], pts[i1], pts[i2], msym))

        geoms[gid] = (prim_tris, gname)

    world_tris = []

    def walk(node, parent_M, path_prefix):
        raw_name = node.attrib.get("name") or node.attrib.get("id") or ""
        cur_path = f"{path_prefix}/{raw_name}".lower()
        for ex in exclude_node_substrings:
            if ex.lower() in cur_path:
                return
        M = mat_mul4(parent_M, parse_node_transform(node))
        for ig in node.findall(f"{ns}instance_geometry"):
            gid = ig.attrib.get("url", "").lstrip("#")
            if gid not in geoms:
                continue
            sym_map = {}
            for im in ig.findall(f".//{ns}instance_material"):
                sym = im.attrib.get("symbol", "")
                targ = im.attrib.get("target", "").lstrip("#")
                sym_map[sym] = mat_id_to_name.get(targ, targ)
            ptris, gname = geoms[gid]
            full_node = f"{cur_path}/{gname}".lower()
            for p0, p1, p2, msym in ptris:
                resolved_mat = (sym_map.get(msym) or mat_id_to_name.get(msym) or msym).lower()
                world_tris.append((apply_mat4(M, p0), apply_mat4(M, p1), apply_mat4(M, p2), full_node, resolved_mat))
        for ch in node.findall(f"{ns}node"):
            walk(ch, M, cur_path)

    for vs in root.findall(f".//{ns}library_visual_scenes/{ns}visual_scene"):
        for top_n in vs.findall(f"{ns}node"):
            walk(top_n, identity4(), "")

    if not world_tris:
        for gid, (ptris, gname) in geoms.items():
            for p0, p1, p2, msym in ptris:
                world_tris.append((p0, p1, p2, gname.lower(), msym.lower()))

    return world_tris


def classify_nasa_triangle_material(model_key: str, node_path: str, mat_name: str) -> int:
    tag = f"{node_path} {mat_name}"

    if model_key == "iss":
        if "solar_array" in tag or "saw" in tag:
            return MAT_AMBER_SOLAR
        if "radiator" in tag or "eatcs" in tag:
            return MAT_RADIATOR_WHITE
        if "truss" in tag or "its_" in tag:
            return MAT_ALUMINUM_HULL
        if "zvezda" in tag or "zarya" in tag:
            return MAT_GOLD_FOIL if "gold" in tag else MAT_WHITE_THERMAL
        return MAT_WHITE_THERMAL

    if model_key == "hubble":
        if "solar" in tag:
            return MAT_PV_SOLAR_BLUE
        if "dish" in tag:
            return MAT_MIRROR_DISH
        if "base" in tag or "coupler" in tag:
            return MAT_SILVER_MLI
        return MAT_SILVER_MLI

    # Solar panels (exclude brackets/hinges/radiators/shields)
    if any(k in tag for k in ("solar", "parasol", "afta-solar")) and not any(
        ex in tag for ex in ("bracket", "hinge", "radiator", "protection", "stand")
    ):
        if model_key in ("juno", "cubesat_1u", "parker"):
            return MAT_GAAS_DARK
        return MAT_PV_SOLAR_BLUE

    # Radiators & Sunshields / White TPS
    if "radiator" in tag:
        return MAT_RADIATOR_WHITE
    if "protection_system" in tag or "sunshade" in tag:
        return MAT_WHITE_THERMAL

    # Dishes & High-Gain Antennas
    if any(k in tag for k in ("high_gain", "big_dish", "dish", "single_access_antenna", "radar_antenna", "altimeter")):
        if model_key in ("voyager", "cassini", "pioneer", "new_horizons", "juno", "maven", "osiris_rex"):
            return MAT_WHITE_THERMAL
        return MAT_MIRROR_DISH

    # Explicit Gold / White / Silver material names take precedence over generic node names
    if any(k in mat_name for k in ("gold", "kapton", "foil_color", "yellow-tape", "bronze")):
        return MAT_GOLD_FOIL
    if "white" in mat_name:
        return MAT_WHITE_THERMAL
    if "silver" in mat_name or "shiny_panel" in mat_name:
        return MAT_SILVER_MLI

    # RTGs, Thrusters, Apertures, Black Carbon/Krinkle
    if any(k in tag for k in ("thermoelectric", "rtg", "thruster", "lens", "black", "krinkle", "dark")):
        return MAT_MATTE_CARBON

    # Gold / Kapton / Bronze thermal blankets by node/tag
    if any(k in tag for k in ("gold", "kapton", "foil_color", "yellow-tape", "bronze")):
        return MAT_GOLD_FOIL

    # White thermal surfaces by node/tag
    if "white" in tag:
        return MAT_WHITE_THERMAL

    # Silver MLI by node/tag
    if "silver" in tag or "shiny_panel" in tag:
        return MAT_SILVER_MLI

    # Model-specific primary body default when texture name is generic (e.g. tex_01 / Default)
    model_defaults = {
        "chandra": MAT_SILVER_MLI,
        "tdrs": MAT_GOLD_FOIL,
        "voyager": MAT_MATTE_CARBON,
        "cassini": MAT_GOLD_FOIL,
        "pioneer": MAT_GOLD_FOIL,
        "new_horizons": MAT_GOLD_FOIL,
        "mro": MAT_GOLD_FOIL,
        "maven": MAT_GOLD_FOIL,
        "lro": MAT_GOLD_FOIL,
        "dawn": MAT_GOLD_FOIL,
        "rosetta": MAT_MATTE_CARBON,
        "osiris_rex": MAT_GOLD_FOIL,
        "deep_impact": MAT_GOLD_FOIL,
        "europa_clipper": MAT_SILVER_MLI,
        "terra": MAT_GOLD_FOIL,
        "aqua": MAT_WHITE_THERMAL,
        "aura": MAT_GOLD_FOIL,
        "goes": MAT_WHITE_THERMAL,
        "jason": MAT_WHITE_THERMAL,
        "quikscat": MAT_GOLD_FOIL,
        "cloudsat": MAT_SILVER_MLI,
        "eo1": MAT_GOLD_FOIL,
        "tess": MAT_GOLD_FOIL,
        "swift": MAT_SILVER_MLI,
        "kepler": MAT_GOLD_FOIL,
        "soho": MAT_GOLD_FOIL,
        "parker": MAT_GOLD_FOIL,
        "stereo": MAT_GOLD_FOIL,
        "juno": MAT_GOLD_FOIL,
        "cubesat_1u": MAT_ALUMINUM_HULL,
    }
    return model_defaults.get(model_key, MAT_ALUMINUM_HULL)


def auto_orient_and_voxelize(tris, model_key: str, axis_map=None, margin: int = 2) -> Grid64:
    """
    Transforms world triangles using axis_map (permutation/sign tuple like ('x','y','z') or auto-PCA/wingspan),
    normalizes into [margin .. 63-margin], and rasterizes watertight 6-connected triangles into Grid64.
    """
    if not tris:
        return Grid64()

    def remap_pt(p, amap):
        coords = {"x": p[0], "y": p[1], "z": p[2]}
        out = []
        for spec in amap:
            sgn = -1.0 if spec.startswith("-") else 1.0
            k = spec.lstrip("+-")
            out.append(sgn * coords[k])
        return (out[0], out[1], out[2])

    if axis_map is None:
        # Auto-align: put solar panel / overall longest span along X, shortest thickness along Y (or Z)
        xs = [p[0] for t in tris for p in t[:3]]
        ys = [p[1] for t in tris for p in t[:3]]
        zs = [p[2] for t in tris for p in t[:3]]
        spans = [("x", max(xs) - min(xs)), ("y", max(ys) - min(ys)), ("z", max(zs) - min(zs))]
        spans.sort(key=lambda item: item[1], reverse=True)
        # Longest -> X (wingspan), second -> Z (length), shortest -> Y (height/thickness)
        axis_map = (spans[0][0], spans[2][0], spans[1][0])

    mapped = []
    minx = miny = minz = 1e30
    maxx = maxy = maxz = -1e30
    for p0, p1, p2, npath, mname in tris:
        q0 = remap_pt(p0, axis_map)
        q1 = remap_pt(p1, axis_map)
        q2 = remap_pt(p2, axis_map)
        for q in (q0, q1, q2):
            if q[0] < minx: minx = q[0]
            if q[0] > maxx: maxx = q[0]
            if q[1] < miny: miny = q[1]
            if q[1] > maxy: maxy = q[1]
            if q[2] < minz: minz = q[2]
            if q[2] > maxz: maxz = q[2]
        mat = classify_nasa_triangle_material(model_key, npath, mname)
        is_thin = any(k in npath for k in ("antenna", "boom", "solar", "whip", "fields", "sharad", "wave"))
        mapped.append((q0, q1, q2, mat, is_thin))

    dx, dy, dz = maxx - minx, maxy - miny, maxz - minz
    max_span = max(dx, dy, dz, 1e-6)
    cx, cy, cz = 0.5 * (minx + maxx), 0.5 * (miny + maxy), 0.5 * (minz + maxz)
    usable = float(N - 2 * margin - 1)
    scale = usable / max_span
    center_vox = (N - 1) * 0.5

    g = Grid64()

    # Priority order so exterior white/silver/gold thermal skins, dishes, radiators, and solar cells
    # win over interior dark backing/frame geometry
    mat_priority = {
        MAT_EMPTY: 0,
        MAT_ALUMINUM_HULL: 1,
        MAT_MATTE_CARBON: 2,
        MAT_SILVER_MLI: 4,
        MAT_WHITE_THERMAL: 5,
        MAT_GOLD_FOIL: 6,
        MAT_RADIATOR_WHITE: 7,
        MAT_MIRROR_DISH: 8,
        MAT_COPPER_TRIM: 8,
        MAT_TRUE_GOLD_MIR: 9,
        MAT_PV_SOLAR_BLUE: 10,
        MAT_AMBER_SOLAR: 10,
        MAT_GAAS_DARK: 10,
    }

    for q0, q1, q2, mat, is_thin in mapped:
        v0 = ((q0[0] - cx) * scale + center_vox, (q0[1] - cy) * scale + center_vox, (q0[2] - cz) * scale + center_vox)
        v1 = ((q1[0] - cx) * scale + center_vox, (q1[1] - cy) * scale + center_vox, (q1[2] - cz) * scale + center_vox)
        v2 = ((q2[0] - cx) * scale + center_vox, (q2[1] - cy) * scale + center_vox, (q2[2] - cz) * scale + center_vox)

        e01 = math.dist(v0, v1)
        e12 = math.dist(v1, v2)
        e20 = math.dist(v2, v0)
        longest = max(e01, e12, e20)
        # Subdivide at <= 0.42 voxel step so zero gaps or diagonal leaks occur
        sub = min(96, max(1, int(math.ceil(longest * 2.4))))
        prio = mat_priority.get(mat, 1)

        # Triangle normal for watertight 6-connected shell thickness on structural bodies
        ux, uy, uz = v1[0] - v0[0], v1[1] - v0[1], v1[2] - v0[2]
        vx, vy, vz = v2[0] - v0[0], v2[1] - v0[1], v2[2] - v0[2]
        nx = uy * vz - uz * vy
        ny = uz * vx - ux * vz
        nz = ux * vy - uy * vx
        nl = math.sqrt(nx * nx + ny * ny + nz * nz)
        if nl > 1e-6:
            nx, ny, nz = (nx / nl) * 0.35, (ny / nl) * 0.35, (nz / nl) * 0.35
        else:
            nx = ny = nz = 0.0

        offsets = ((0.0, 0.0, 0.0),) if is_thin else ((0.0, 0.0, 0.0), (-nx, -ny, -nz), (nx, ny, nz))

        for iu in range(sub + 1):
            u = iu / sub
            rem = sub - iu
            for iv in range(rem + 1):
                v = iv / sub if sub > 0 else 0.0
                w = 1.0 - u - v
                px = u * v0[0] + v * v1[0] + w * v2[0]
                py = u * v0[1] + v * v1[1] + w * v2[1]
                pz = u * v0[2] + v * v1[2] + w * v2[2]
                for ox, oy, oz in offsets:
                    ix = int(round(px + ox))
                    iy = int(round(py + oy))
                    iz = int(round(pz + oz))
                    if 0 <= ix < N and 0 <= iy < N and 0 <= iz < N:
                        idx = (iz << 12) | (iy << 6) | ix
                        cur = g.cells[idx]
                        if cur == 0 or prio > mat_priority.get(cur, 1):
                            g.cells[idx] = mat

    return g


# =============================================================================
# 17 High-Precision 64x64x64 Aerospace CSG Templates for Modern Constellations
# =============================================================================

def build_tiangong_css() -> Grid64:
    """CSS Tiangong T-shaped 3-module space station + giant tip-mounted flexible amber twin wings."""
    g = Grid64()
    # Tianhe core spine along Z (aft 10 .. forward 52)
    g.cylinder("z", 32.0, 32.0, 3.1, 12, 26, MAT_WHITE_THERMAL)
    g.cylinder("z", 32.0, 32.0, 2.4, 27, 45, MAT_WHITE_THERMAL)
    g.box(30, 33, 30, 33, 25, 28, MAT_GOLD_FOIL)
    # Forward docking hub sphere + Shenzhou nadir/forward capsule
    g.sphere(32.0, 32.0, 47.0, 3.0, MAT_SILVER_MLI)
    g.cylinder("z", 32.0, 32.0, 2.2, 49, 56, MAT_WHITE_THERMAL)
    g.box(24, 39, 32, 32, 51, 53, MAT_PV_SOLAR_BLUE)
    # Aft Tianzhou cargo vessel
    g.cylinder("z", 32.0, 32.0, 2.7, 5, 11, MAT_GOLD_FOIL)
    # Wentian & Mengtian T-arms extending along X from z=41..46
    g.cylinder("x", 32.0, 43.0, 2.7, 10, 29, MAT_WHITE_THERMAL)
    g.cylinder("x", 32.0, 43.0, 2.7, 35, 53, MAT_WHITE_THERMAL)
    g.box(16, 20, 30, 34, 41, 45, MAT_GOLD_FOIL)
    g.box(43, 47, 30, 34, 41, 45, MAT_GOLD_FOIL)
    # Giant tip-mounted flexible amber solar wings at x=5..9 and x=54..58 spanning Z=8..58!
    for x_rng in ((4, 9), (54, 59)):
        # Central mast along Z
        g.box((x_rng[0] + x_rng[1]) // 2, (x_rng[0] + x_rng[1]) // 2, 32, 32, 6, 59, MAT_ALUMINUM_HULL)
        # Split aft and forward flexible amber blankets
        g.box(x_rng[0], x_rng[1], 32, 32, 7, 38, MAT_AMBER_SOLAR)
        g.box(x_rng[0], x_rng[1], 32, 32, 46, 59, MAT_AMBER_SOLAR)
    # Core Tianhe mid solar wings
    g.box(17, 28, 33, 33, 19, 22, MAT_AMBER_SOLAR)
    g.box(35, 46, 33, 33, 19, 22, MAT_AMBER_SOLAR)
    # Radiators on lab modules
    g.box(18, 25, 27, 29, 43, 43, MAT_RADIATOR_WHITE)
    g.box(38, 45, 27, 29, 43, 43, MAT_RADIATOR_WHITE)
    return g


def build_crew_cargo_capsule() -> Grid64:
    """Visiting Crew Dragon / Soyuz / Shenzhou spacecraft (conical white capsule + cylindrical trunk + wings)."""
    g = Grid64()
    # Cylindrical trunk / service module (z = 12..31)
    g.cylinder("z", 32.0, 32.0, 8.5, 12, 31, MAT_WHITE_THERMAL, hollow_r=6.8)
    # Half-wrap dark GaAs solar array on dorsal trunk + white radiator ventral
    for z in range(13, 31):
        for x in range(23, 41):
            for y in range(33, 42):
                if g.get(x, y, z) != 0:
                    g.set(x, y, z, MAT_GAAS_DARK)
    # 4 aerodynamic trunk fins
    g.box(31, 32, 40, 46, 12, 24, MAT_WHITE_THERMAL)
    g.box(31, 32, 17, 23, 12, 24, MAT_WHITE_THERMAL)
    g.box(40, 46, 31, 32, 12, 24, MAT_WHITE_THERMAL)
    g.box(17, 23, 31, 32, 12, 24, MAT_WHITE_THERMAL)
    # Black heat shield interface at z=32..33
    g.cylinder("z", 32.0, 32.0, 8.6, 32, 33, MAT_MATTE_CARBON)
    # Conical pressurized crew capsule (z = 34..51)
    g.frustum("z", 32.0, 32.0, 8.5, 3.6, 34, 50, MAT_WHITE_THERMAL)
    # Capsule windows & Draco thruster pods
    g.box(30, 33, 37, 39, 41, 43, MAT_MATTE_CARBON)
    # Open forward nosecone & gold/silver docking ring (z = 51..54)
    g.cylinder("z", 32.0, 32.0, 3.3, 51, 53, MAT_SILVER_MLI, hollow_r=2.0)
    g.cylinder("z", 32.0, 32.0, 2.0, 51, 51, MAT_GOLD_FOIL)
    # Hinged nosecone cap tilted up
    g.quad3d((29, 36, 52), (35, 36, 52), (29, 43, 56), (35, 43, 56), MAT_WHITE_THERMAL)
    # Deployable solar wings (Soyuz/Shenzhou/Progress hybrid visual silhouette cue)
    g.box(4, 22, 31, 32, 18, 25, MAT_GAAS_DARK)
    g.box(41, 59, 31, 32, 18, 25, MAT_GAAS_DARK)
    return g


def build_sunshield_jwst() -> Grid64:
    """JWST 5-layer diamond kite sunshield + 18-segment golden hexagonal mirror + 3-strut secondary tripod."""
    g = Grid64()
    # 5 separated diamond/kite sunshield layers stacked along Y (y = 14, 17, 20, 23, 26)
    layer_mats = [MAT_SILVER_MLI, MAT_GOLD_FOIL, MAT_SILVER_MLI, MAT_GOLD_FOIL, MAT_SILVER_MLI]
    for li, y in enumerate((14, 17, 20, 23, 26)):
        shrink = li * 1.1
        half_x = 22.0 - shrink
        z_aft = 7.0 + shrink
        z_mid = 27.0
        z_fwd = 59.0 - shrink * 1.2
        for z in range(int(z_aft), int(z_fwd) + 1):
            if z <= z_mid:
                t = (z - z_aft) / max(1.0, z_mid - z_aft)
            else:
                t = (z_fwd - z) / max(1.0, z_fwd - z_mid)
            w = int(round(half_x * max(0.08, t)))
            g.box(32 - w, 32 + w, y, y, z, z, layer_mats[li])
    # Underside spacecraft bus & trailing solar wing (y = 8..13)
    g.box(27, 36, 9, 13, 22, 32, MAT_GOLD_FOIL)
    g.box(29, 34, 9, 10, 4, 21, MAT_PV_SOLAR_BLUE)
    # Dark ISIM optical instrument housing behind primary mirror
    g.box(27, 36, 28, 44, 18, 25, MAT_MATTE_CARBON)
    # Vertical golden hexagonal segmented primary mirror at z = 26..27, centered at (32, 41)
    R_mir = 13.5
    for y in range(27, 56):
        dy = abs((y + 0.5) - 41.0)
        for x in range(17, 47):
            dx = abs((x + 0.5) - 32.0)
            # Hexagonal metric: max(dx, 0.5*dx + 0.866*dy) <= R
            hex_d = max(dx, 0.5 * dx + 0.866025 * dy)
            if hex_d <= R_mir:
                if hex_d <= 2.6:
                    # Central fine-steering secondary baffle cone
                    g.box(x, x, y, y, 26, 30, MAT_MATTE_CARBON)
                else:
                    g.set(x, y, 26, MAT_MATTE_CARBON)
                    g.set(x, y, 27, MAT_TRUE_GOLD_MIR)
    # 3-strut secondary mirror tripod converging at (32, 41, 47)
    sec_pt = (32.0, 41.0, 47.0)
    g.line3d((32.0, 54.0, 27.0), sec_pt, MAT_MATTE_CARBON, radius=0.75)
    g.line3d((21.0, 31.0, 27.0), sec_pt, MAT_MATTE_CARBON, radius=0.75)
    g.line3d((43.0, 31.0, 27.0), sec_pt, MAT_MATTE_CARBON, radius=0.75)
    g.sphere(32.0, 41.0, 47.5, 2.1, MAT_TRUE_GOLD_MIR)
    return g


def build_spin_drum_weather() -> Grid64:
    """Spin-stabilized cylindrical GEO weather satellite (Meteosat MSG / GOES spin drum)."""
    g = Grid64()
    # Cobalt-blue solar-wrapped outer spin cylinder along Y (y = 12..44, radius = 15.5)
    g.cylinder("y", 32.0, 32.0, 15.5, 12, 44, MAT_PV_SOLAR_BLUE, hollow_r=13.5)
    # Gold/silver top and bottom thermal bulkheads
    g.cylinder("y", 32.0, 32.0, 14.5, 43, 44, MAT_GOLD_FOIL)
    g.cylinder("y", 32.0, 32.0, 14.5, 12, 13, MAT_GOLD_FOIL)
    # Silver belt frames
    g.cylinder("y", 32.0, 32.0, 15.7, 12, 13, MAT_ALUMINUM_HULL, hollow_r=14.5)
    g.cylinder("y", 32.0, 32.0, 15.7, 27, 28, MAT_ALUMINUM_HULL, hollow_r=14.5)
    g.cylinder("y", 32.0, 32.0, 15.7, 43, 44, MAT_ALUMINUM_HULL, hollow_r=14.5)
    # Recessed dark SEVIRI radiometer optical viewing aperture on +Z side (y = 22..33)
    g.box(26, 37, 22, 33, 36, 49, MAT_EMPTY)
    g.box(26, 37, 22, 33, 33, 36, MAT_MATTE_CARBON)
    g.sphere(32.0, 27.5, 35.0, 3.5, MAT_MIRROR_DISH)
    # Despun top electronically-steered white/silver antenna tower (y = 45..58)
    g.cylinder("y", 32.0, 32.0, 6.2, 45, 51, MAT_WHITE_THERMAL)
    g.cylinder("y", 32.0, 32.0, 2.8, 52, 58, MAT_SILVER_MLI)
    # Bottom apogee kick motor nozzle
    g.frustum("y", 32.0, 32.0, 2.2, 4.5, 11, 6, MAT_MATTE_CARBON, shell_only=True)
    return g


def build_sar_radar_bar() -> Grid64:
    """Sentinel-1 / ICEYE / Capella / TerraSAR-X SAR Radar satellite with long velocity-aligned nadir radar beam."""
    g = Grid64()
    # Long flat nadir SAR phased-array antenna bar running along Z (z = 4..59, y = 22..24, x = 28..35)
    g.box(28, 35, 22, 23, 4, 59, MAT_SILVER_MLI)
    g.box(29, 34, 21, 21, 5, 58, MAT_MATTE_CARBON)  # Nadir active radar tile face
    # Support truss struts connecting SAR bar up to spacecraft bus
    for z in (14, 24, 39, 49):
        g.line3d((29, 24, z), (29, 29, 32), MAT_ALUMINUM_HULL, radius=0.6)
        g.line3d((34, 24, z), (34, 29, 32), MAT_ALUMINUM_HULL, radius=0.6)
    # Central hexagonal gold/white spacecraft bus (z = 22..42, y = 28..38)
    g.box(27, 36, 28, 38, 22, 42, MAT_GOLD_FOIL)
    g.box(28, 35, 39, 40, 25, 39, MAT_WHITE_THERMAL)
    # Cross-track twin solar array wings spanning X = 3..24 and 39..60
    g.line3d((20, 34, 32), (27, 34, 32), MAT_ALUMINUM_HULL, radius=0.6)
    g.line3d((36, 34, 32), (43, 34, 32), MAT_ALUMINUM_HULL, radius=0.6)
    g.box(3, 23, 34, 34, 26, 37, MAT_PV_SOLAR_BLUE)
    g.box(40, 60, 34, 34, 26, 37, MAT_PV_SOLAR_BLUE)
    return g


def build_geo_comm_dual_dish() -> Grid64:
    """Commercial GEO Broadcast Satellite (7:1 multi-panel wings + dual E/W concave dishes + nadir feed tower)."""
    g = Grid64()
    # Tall rectangular gold/white bus (x = 28..35, y = 24..39, z = 27..36)
    g.box(28, 35, 25, 38, 27, 36, MAT_GOLD_FOIL)
    g.box(28, 35, 26, 37, 27, 27, MAT_RADIATOR_WHITE)
    g.box(28, 35, 26, 37, 36, 36, MAT_RADIATOR_WHITE)
    # Nadir feed horn array (-Y)
    g.box(29, 34, 21, 24, 29, 34, MAT_COPPER_TRIM)
    # Aft liquid apogee engine nozzle (-Z)
    g.frustum("z", 32.0, 31.5, 1.4, 2.8, 26, 23, MAT_MATTE_CARBON, shell_only=True)
    # Dual East/West deployable concave parabolic dishes (facing -Y/+Z slant toward Earth!)
    g.line3d((28, 30, 32), (20, 27, 32), MAT_MATTE_CARBON, radius=0.6)
    g.line3d((35, 30, 32), (43, 27, 32), MAT_MATTE_CARBON, radius=0.6)
    g.parabolic_dish(19.0, 25.0, 32.0, radius=6.8, depth=2.8, normal_axis="y", sign=-1, mat=MAT_MIRROR_DISH)
    g.parabolic_dish(45.0, 25.0, 32.0, radius=6.8, depth=2.8, normal_axis="y", sign=-1, mat=MAT_MIRROR_DISH)
    # Long 4-panel North/South solar wings along X = 2..25 and 38..61 with open Y-yokes
    g.line3d((28, 33, 32), (24, 33, 29), MAT_ALUMINUM_HULL)
    g.line3d((28, 33, 32), (24, 33, 35), MAT_ALUMINUM_HULL)
    g.line3d((35, 33, 32), (39, 33, 29), MAT_ALUMINUM_HULL)
    g.line3d((35, 33, 32), (39, 33, 35), MAT_ALUMINUM_HULL)
    for seg in ((2, 7), (8, 13), (14, 19), (20, 24)):
        g.box(seg[0], seg[1], 33, 33, 28, 35, MAT_PV_SOLAR_BLUE)
    for seg in ((39, 43), (44, 49), (50, 55), (56, 61)):
        g.box(seg[0], seg[1], 33, 33, 28, 35, MAT_PV_SOLAR_BLUE)
    return g


def build_starlink_v1_fin() -> Grid64:
    """Starlink v1.0 / v1.5: ultra-flat tabletop chassis + single tall offset vertical shark-fin solar array."""
    g = Grid64()
    # Razor-thin 2-voxel flat chassis at bottom (y = 10..11, x = 22..41, z = 25..38)
    g.box(22, 41, 11, 12, 25, 38, MAT_SILVER_MLI)
    # Nadir white/mirror phased-array antennas + dark visceral sun-visor frame
    g.box(24, 39, 10, 10, 27, 36, MAT_WHITE_THERMAL)
    g.box(22, 23, 10, 12, 25, 38, MAT_MATTE_CARBON)
    g.box(40, 41, 10, 12, 25, 38, MAT_MATTE_CARBON)
    # Star tracker & krypton thruster pack on aft edge
    g.box(29, 34, 13, 14, 25, 27, MAT_GOLD_FOIL)
    # Offset boom + tall vertical accordion solar array rising from aft edge (z = 26, y = 15..58, x = 23..40)
    g.box(31, 32, 13, 58, 25, 25, MAT_ALUMINUM_HULL)
    for panel_y in ((15, 21), (23, 29), (31, 37), (39, 45), (47, 53), (55, 59)):
        g.box(23, 40, panel_y[0], panel_y[1], 26, 26, MAT_PV_SOLAR_BLUE)
    return g


def build_starlink_v2_wing() -> Grid64:
    """Starlink v2 Mini / Starshield: elongated flat phased-array deck + two slender dark-GaAs twin wings."""
    g = Grid64()
    # Flat elongated central chassis (x = 27..36, y = 29..31, z = 20..43)
    g.box(27, 36, 30, 31, 20, 43, MAT_SILVER_MLI)
    g.box(28, 35, 29, 29, 22, 41, MAT_WHITE_THERMAL)  # Dual nadir Ku/Ka/E-band phased arrays
    g.box(30, 33, 32, 33, 29, 34, MAT_MATTE_CARBON)   # Argon Hall thruster & laser interlink turret
    # Two long slender dark-GaAs solar wings spanning X = 2..25 and 38..61
    g.box(25, 27, 31, 31, 30, 33, MAT_ALUMINUM_HULL)
    g.box(36, 38, 31, 31, 30, 33, MAT_ALUMINUM_HULL)
    g.box(2, 25, 31, 31, 28, 35, MAT_GAAS_DARK)
    g.box(38, 61, 31, 31, 28, 35, MAT_GAAS_DARK)
    return g


def build_flat_broadband_leo() -> Grid64:
    """Project Kuiper / Qianfan / Guowang flat-panel LEO broadband bus with V-canted dark-GaAs wings."""
    g = Grid64()
    # Trapezoidal low-profile phased-array bus
    g.box(26, 37, 29, 32, 25, 38, MAT_SILVER_MLI)
    g.box(27, 36, 28, 28, 26, 37, MAT_MATTE_CARBON)
    # Dual nadir circular Ka-band steerable radomes
    g.cylinder("y", 29.5, 31.5, 2.2, 26, 27, MAT_WHITE_THERMAL)
    g.cylinder("y", 34.5, 31.5, 2.2, 26, 27, MAT_WHITE_THERMAL)
    # V-canted upwards twin solar arrays (dihedral angle ~15 deg)
    g.quad3d((25, 32, 27), (3, 38, 27), (25, 32, 36), (3, 38, 36), MAT_GAAS_DARK, thickness=0.5)
    g.quad3d((38, 32, 27), (60, 38, 27), (38, 32, 36), (60, 38, 36), MAT_GAAS_DARK, thickness=0.5)
    return g


def build_oneweb_bus() -> Grid64:
    """OneWeb Gen-1 Arrow bus: compact hexagonal white/gold bus + 5.5:1 slender blue wings + twin Ku horns."""
    g = Grid64()
    g.box(28, 35, 29, 35, 27, 36, MAT_WHITE_THERMAL)
    g.box(29, 34, 30, 34, 26, 26, MAT_GOLD_FOIL)
    # Twin nadir Ku-band antennas + xenon plasma thruster
    g.cylinder("y", 30.0, 31.5, 1.8, 26, 28, MAT_MIRROR_DISH)
    g.cylinder("y", 34.0, 31.5, 1.8, 26, 28, MAT_MIRROR_DISH)
    # Slender 5.5:1 cobalt-blue solar wings
    g.line3d((24, 32, 31), (28, 32, 31), MAT_ALUMINUM_HULL)
    g.line3d((35, 32, 31), (39, 32, 31), MAT_ALUMINUM_HULL)
    g.box(3, 24, 32, 32, 28, 35, MAT_PV_SOLAR_BLUE)
    g.box(39, 60, 32, 32, 28, 35, MAT_PV_SOLAR_BLUE)
    return g


def build_iridium_next_wedge() -> Grid64:
    """Iridium NEXT / Globalstar / SDA: low-profile ELiTeBus trapezoidal wedge + nadir L-band array + canted wings."""
    g = Grid64()
    # Trapezoidal wedge bus (wider nadir L-band phased-array base, tapered gold upper roof)
    for dy in range(0, 8):
        shrink = dy // 2
        mat = MAT_GOLD_FOIL if dy >= 2 else MAT_WHITE_THERMAL
        g.box(26 + shrink, 37 - shrink, 28 + dy, 28 + dy, 23, 40, mat)
    # Flat nadir L-band 120-element phased array
    g.box(27, 36, 27, 27, 25, 38, MAT_MIRROR_DISH)
    # Articulated canted twin solar arrays
    g.quad3d((25, 33, 27), (3, 35, 25), (25, 33, 36), (3, 35, 38), MAT_GAAS_DARK, thickness=0.5)
    g.quad3d((38, 33, 27), (60, 35, 25), (38, 33, 36), (60, 35, 38), MAT_GAAS_DARK, thickness=0.5)
    return g


def build_iridium_classic_prism() -> Grid64:
    """Classic 1st-Gen Iridium: 120-deg vertical triangular gold prism + three 40-deg flare MMA mirror panels."""
    g = Grid64()
    # Tall triangular prism bus along Y (y = 18..48)
    for y in range(18, 49):
        for z in range(25, 40):
            for x in range(25, 40):
                dx = (x + 0.5) - 32.0
                dz = (z + 0.5) - 32.0
                # Equilateral triangle half-planes
                if dz >= -3.8 and (0.866 * dx - 0.5 * dz) <= 3.8 and (-0.866 * dx - 0.5 * dz) <= 3.8:
                    g.set(x, y, z, MAT_GOLD_FOIL)
    # Nadir Ka feeder mast
    g.cylinder("y", 32.0, 32.0, 1.8, 13, 17, MAT_SILVER_MLI)
    # Three famous 40-deg angled silver Main Mission Antenna (MMA) flare doors at 120-deg intervals!
    for deg in (90.0, 210.0, 330.0):
        rad = math.radians(deg)
        ca, sa = math.cos(rad), math.sin(rad)
        tx, tz = -sa, ca
        # Top hinge near radius 4.2, y=30; bottom flares out to radius 10.5, y=19
        p_top_l = (32 + ca * 4.2 - tx * 2.5, 30, 32 + sa * 4.2 - tz * 2.5)
        p_top_r = (32 + ca * 4.2 + tx * 2.5, 30, 32 + sa * 4.2 + tz * 2.5)
        p_bot_l = (32 + ca * 10.5 - tx * 2.8, 19, 32 + sa * 10.5 - tz * 2.8)
        p_bot_r = (32 + ca * 10.5 + tx * 2.8, 19, 32 + sa * 10.5 + tz * 2.8)
        g.quad3d(p_top_l, p_top_r, p_bot_l, p_bot_r, MAT_MIRROR_DISH, thickness=0.6)
    # Two upper solar wings at y=46
    g.box(4, 26, 46, 46, 28, 35, MAT_PV_SOLAR_BLUE)
    g.box(37, 59, 46, 46, 28, 35, MAT_PV_SOLAR_BLUE)
    return g


def build_gnss_helical() -> Grid64:
    """GPS III / Galileo / BeiDou MEO Navigation Bus: 12-element nadir helical L-band array + 6:1 wings."""
    g = Grid64()
    # Boxy gold/white MEO bus (x = 27..36, y = 27..37, z = 26..37)
    g.box(27, 36, 27, 37, 26, 37, MAT_GOLD_FOIL)
    g.box(27, 36, 28, 36, 26, 26, MAT_WHITE_THERMAL)
    g.box(27, 36, 28, 36, 37, 37, MAT_WHITE_THERMAL)
    # Iconic 12-element helical L-band antenna array pointing nadir (-Y, y = 20..26)!
    for ring_r, count in ((4.2, 8), (1.8, 4)):
        for k in range(count):
            ang = (2.0 * math.pi * k) / count
            hx = int(round(32.0 + ring_r * math.cos(ang)))
            hz = int(round(31.5 + ring_r * math.sin(ang)))
            g.box(hx, hx, 20, 26, hz, hz, MAT_COPPER_TRIM)
            g.set(hx, 20, hz, MAT_MIRROR_DISH)
    # UHF / laser retroreflector panel
    g.box(29, 34, 25, 26, 29, 34, MAT_SILVER_MLI)
    # Long 6:1 multi-panel articulated twin solar wings (X = 2..24 and 39..61)
    g.line3d((23, 33, 32), (27, 33, 32), MAT_ALUMINUM_HULL)
    g.line3d((36, 33, 32), (40, 33, 32), MAT_ALUMINUM_HULL)
    for seg in ((2, 8), (9, 15), (16, 23)):
        g.box(seg[0], seg[1], 33, 33, 27, 36, MAT_PV_SOLAR_BLUE)
    for seg in ((40, 47), (48, 54), (55, 61)):
        g.box(seg[0], seg[1], 33, 33, 27, 36, MAT_PV_SOLAR_BLUE)
    return g


def build_cubesat_3u_peacock() -> Grid64:
    """Planet Flock / SuperDove & Spire Lemur 3U Nanosat: 1:1:3 body + nadir camera + peacock butterfly wings."""
    g = Grid64()
    # 1:1:3 rectangular 3U body aligned along Y/Z slant (x = 27..36, y = 20..30, z = 17..46)
    g.box(27, 36, 21, 30, 17, 46, MAT_ALUMINUM_HULL)
    # Gold Kapton thermal end-cap & dark body-mounted solar cells
    g.box(27, 36, 21, 30, 17, 21, MAT_GOLD_FOIL)
    g.box(27, 27, 22, 29, 23, 44, MAT_GAAS_DARK)
    g.box(36, 36, 22, 29, 23, 44, MAT_GAAS_DARK)
    # Circular nadir Earth-imaging telescope aperture at forward -Y/+Z end
    g.cylinder("y", 32.0, 40.0, 3.6, 18, 21, MAT_WHITE_THERMAL)
    g.cylinder("y", 32.0, 40.0, 2.5, 18, 19, MAT_MATTE_CARBON)
    # Iconic 3U "peacock / butterfly" flat deployed solar array fanning across X = 6..57 along dorsal top
    g.box(27, 36, 31, 31, 16, 46, MAT_GAAS_DARK)
    g.quad3d((26, 31, 17), (7, 34, 15), (26, 31, 45), (7, 34, 42), MAT_GAAS_DARK, thickness=0.5)
    g.quad3d((37, 31, 17), (56, 34, 15), (37, 31, 45), (56, 34, 42), MAT_GAAS_DARK, thickness=0.5)
    # Thin UHF turnstile whip antennas aft
    g.line3d((28, 25, 17), (18, 16, 7), MAT_COPPER_TRIM)
    g.line3d((35, 25, 17), (45, 16, 7), MAT_COPPER_TRIM)
    return g


def build_classic_payload_64() -> Grid64:
    """Upgraded 64^3 Multi-Role Twin-Wing Spacecraft (octagonal gold/alloy bus + concave dish + 3-panel wings)."""
    g = Grid64()
    # Chamfered octagonal bus (z = 24..39, radius 6.2)
    g.cylinder("z", 32.0, 32.0, 6.0, 25, 39, MAT_GOLD_FOIL)
    g.cylinder("z", 32.0, 32.0, 5.2, 37, 41, MAT_WHITE_THERMAL)
    # Aft thruster bell
    g.frustum("z", 32.0, 32.0, 1.5, 3.0, 24, 20, MAT_MATTE_CARBON, shell_only=True)
    # Nadir S/X-band parabolic dish (-Y)
    g.parabolic_dish(32.0, 23.0, 33.0, radius=4.8, depth=2.0, normal_axis="y", sign=-1, mat=MAT_MIRROR_DISH)
    # Zenith star trackers (+Y)
    g.frustum("y", 30.5, 30.0, 1.0, 1.8, 38, 41, MAT_SILVER_MLI)
    g.frustum("y", 33.5, 30.0, 1.0, 1.8, 38, 41, MAT_SILVER_MLI)
    # Open Y-yoke + 3-panel twin solar arrays (X = 3..24 and 39..60)
    g.line3d((26, 32, 32), (22, 32, 29), MAT_ALUMINUM_HULL)
    g.line3d((26, 32, 32), (22, 32, 35), MAT_ALUMINUM_HULL)
    g.line3d((37, 32, 32), (41, 32, 29), MAT_ALUMINUM_HULL)
    g.line3d((37, 32, 32), (41, 32, 35), MAT_ALUMINUM_HULL)
    for seg in ((3, 9), (10, 16), (17, 23)):
        g.box(seg[0], seg[1], 32, 32, 28, 36, MAT_PV_SOLAR_BLUE)
    for seg in ((40, 46), (47, 53), (54, 60)):
        g.box(seg[0], seg[1], 32, 32, 28, 36, MAT_PV_SOLAR_BLUE)
    return g


def build_rocket_upper_stage() -> Grid64:
    """3.6:1 Cylindrical Upper Stage R/B (Falcon 9 2nd Stage / Centaur): tank, dome, interstage, hollow bell."""
    g = Grid64()
    # Main LOX/RP-1 or LH2 cylindrical propellant tank along Z (z = 17..49, radius = 7.2)
    g.cylinder("z", 32.0, 32.0, 7.2, 18, 48, MAT_WHITE_THERMAL, hollow_r=5.5)
    # Brushed aluminum pressurant tank ribs & gold MLI aft bulkhead
    g.cylinder("z", 32.0, 32.0, 7.3, 28, 30, MAT_ALUMINUM_HULL, hollow_r=6.0)
    g.cylinder("z", 32.0, 32.0, 6.8, 17, 18, MAT_GOLD_FOIL)
    # Matte-carbon forward payload adapter cone & PAF ring (z = 49..57)
    g.cylinder("z", 32.0, 32.0, 7.3, 47, 49, MAT_MATTE_CARBON, hollow_r=5.8)
    g.frustum("z", 32.0, 32.0, 7.0, 3.8, 50, 56, MAT_MATTE_CARBON, shell_only=True, wall=1.5)
    g.cylinder("z", 32.0, 32.0, 3.9, 56, 57, MAT_ALUMINUM_HULL, hollow_r=2.5)
    # Aft thrust structure + large hollowed parabolic vacuum engine bell nozzle (z = 5..16)!
    g.cylinder("z", 32.0, 32.0, 2.6, 15, 17, MAT_COPPER_TRIM)
    for z in range(5, 16):
        t = (15 - z) / 10.0  # 0 at throat (z=15), 1 at nozzle exit (z=5)
        r = 1.9 + 3.9 * (t ** 0.72)
        g.cylinder("z", 32.0, 32.0, r, z, z, MAT_MATTE_CARBON, hollow_r=max(0.0, r - 1.35))
    return g


def build_debris_fragment() -> Grid64:
    """Tumbling curved torn tank/fairing shell fragment + scorched carbon ribs + snapped PV shard."""
    g = Grid64()
    # Curved torn cylindrical shell arc
    for z in range(18, 46):
        ang_min = 0.35 + 0.025 * ((z * 7) % 9)
        ang_max = 2.35 - 0.03 * ((z * 5) % 8)
        for ia in range(40):
            ang = ang_min + (ang_max - ang_min) * (ia / 39.0)
            r = 12.5 + 0.8 * math.sin(z * 0.3 + ang * 2.0)
            x = int(round(32.0 + r * math.cos(ang) - 4.0))
            y = int(round(32.0 + r * math.sin(ang) - 5.0))
            mat = MAT_MATTE_CARBON if (z % 9 == 0) else MAT_WEATHER_DEBRIS
            g.set(x, y, z, mat)
            g.set(x, y + 1, z, MAT_ALUMINUM_HULL if (ia % 5 == 0) else mat)
    # Jagged snapped solar panel shard jutting at an angle
    g.quad3d((29, 33, 25), (47, 42, 22), (28, 34, 38), (42, 40, 35), MAT_GAAS_DARK, thickness=0.5)
    g.line3d((25, 31, 20), (49, 43, 21), MAT_ALUMINUM_HULL)
    return g


# =============================================================================
# Full 49-Template Registry (Indices 0..48)
# =============================================================================

TEMPLATE_SPECS = [
    # (index, swiftCase, displayName, tumbles, sourceType, sourceFileOrBuilder, axisMap, extraPostFn)
    (0,  "issZarya",            "ISS Truss & 8-Wing",         False, "dae", "ISS.dae",                         ("z", "y", "x"),   None),
    (1,  "tiangongCSS",         "CSS Tiangong T-Core",        False, "csg", build_tiangong_css,                None,              None),
    (2,  "crewCargoCapsule",    "Crew & Cargo Capsule",       False, "csg", build_crew_cargo_capsule,          None,              None),
    (3,  "hubbleScope",         "Hubble Observatory",         False, "scn", "Hubble Space Telescope.scn",      ("-y", "x", "z"),  "hubble_cavity"),
    (4,  "chandraScope",        "Chandra X-Ray Scope",        False, "dae", "Chandra Observatory.dae",         ("y", "z", "x"),   None),
    (5,  "sunshieldJWST",       "JWST Sunshield Scope",       False, "csg", build_sunshield_jwst,              None,              None),
    (6,  "tessObserver",        "TESS Exoplanet Scope",       False, "dae", "TESS.dae",                        ("x", "z", "y"),   None),
    (7,  "swiftObserver",       "Swift Gamma-Ray Obs",        False, "dae", "Swift Observatory.dae",           ("x", "z", "y"),   None),
    (8,  "keplerScope",         "Kepler Photometer",          False, "dae", "Kepler.dae",                      ("x", "y", "z"),   None),
    (9,  "terraEOS",            "Terra Single-Wing EOS",      False, "dae", "TERRA.dae",                       ("y", "z", "x"),   None),
    (10, "aquaEOS",             "Aqua Microwave EOS",         False, "dae", "Aqua.dae",                        ("z", "y", "x"),   None),
    (11, "auraEOS",             "Aura Atmospheric EOS",       False, "dae", "Aura.dae",                        ("z", "y", "x"),   None),
    (12, "goesWeather",         "GOES Imager + Boom",         False, "dae", "GOES-8.dae",                      ("x", "y", "z"),   None),
    (13, "spinDrumWeather",     "Spin-Drum Radiometer",       False, "csg", build_spin_drum_weather,           None,              None),
    (14, "jasonAltimeter",      "Jason Ocean Altimeter",      False, "dae", "Jason-3.dae",                     ("y", "x", "z"),   None),
    (15, "cloudsatRadar",       "CloudSat 94GHz Radar",       False, "dae", "Cloudsat.dae",                    ("y", "x", "z"),   None),
    (16, "quikscatRadar",       "QuikSCAT Scatterometer",     False, "dae", "QuickSCAT.dae",                   ("x", "y", "z"),   None),
    (17, "eo1LandObs",          "EO-1 Hyperspectral",         False, "dae", "EO-1.dae",                        ("x", "z", "y"),   None),
    (18, "sarRadarBar",         "SAR Phased-Array Bar",       False, "csg", build_sar_radar_bar,               None,              None),
    (19, "tdrsUmbrella",        "TDRS Dual-Umbrella",         False, "dae", "TDRS-3.dae",                      ("x", "z", "y"),   None),
    (20, "geoCommDualDish",     "GEO Dual-Dish Bus",          False, "csg", build_geo_comm_dual_dish,          None,              None),
    (21, "starlinkV1Fin",       "Starlink Shark-Fin",         False, "csg", build_starlink_v1_fin,             None,              None),
    (22, "starlinkV2Wing",      "Starlink V2 Twin-Wing",      False, "csg", build_starlink_v2_wing,            None,              None),
    (23, "flatBroadbandLeo",    "Flat-Panel Broadband",       False, "csg", build_flat_broadband_leo,          None,              None),
    (24, "onewebBus",           "OneWeb Twin-Array",          False, "csg", build_oneweb_bus,                  None,              None),
    (25, "iridiumNextWedge",    "Iridium NEXT Wedge",         False, "csg", build_iridium_next_wedge,          None,              None),
    (26, "iridiumClassicPrism", "3-Panel Flare Prism",        False, "csg", build_iridium_classic_prism,       None,              None),
    (27, "gnssHelical",         "GNSS Helical L-Band",        False, "csg", build_gnss_helical,                None,              None),
    (28, "cubeSat1UWhip",       "1U CubeSat + Dipoles",       False, "dae", "1RU-Generic Cubesat.dae",          None,              None),
    (29, "cubeSat3UPeacock",    "3U Peacock Nanosat",         False, "csg", build_cubesat_3u_peacock,          None,              None),
    (30, "classicPayload",      "Twin-Wing Spacecraft",       False, "csg", build_classic_payload_64,          None,              None),
    (31, "rocketUpperStage",    "Upper Stage R/B",            True,  "csg", build_rocket_upper_stage,          None,              None),
    (32, "debrisFragment",      "Tumbling Fragment",          True,  "csg", build_debris_fragment,             None,              None),
    (33, "sohoSolar",           "SOHO L1 Solar Obs",          False, "dae", "SOHO.dae",                        ("x", "z", "y"),   None),
    (34, "parkerSolarProbe",    "Parker Solar Probe",         False, "dae", "Parker Solar Probe.dae",          ("x", "z", "y"),   None),
    (35, "stereoSolar",         "STEREO Heliophysics",        False, "dae", "STEREO-A.dae",                    None,              None),
    (36, "lroLunar",            "LRO Lunar Orbiter",          False, "dae", "LRO.dae",                         None,              None),
    (37, "voyagerProbe",        "Voyager Dish & RTG",         False, "dae", "Voyager 1.dae",                   ("y", "x", "z"),   None),
    (38, "cassiniHuygens",      "Cassini-Huygens",            False, "dae", "Cassini Huygens.dae",             ("x", "z", "y"),   None),
    (39, "pioneerProbe",        "Pioneer Dish & RTGs",        False, "dae", "Pioneer 10.dae",                  None,              None),
    (40, "newHorizons",         "New Horizons RTG",           False, "dae", "new-horizons.dae",                None,              None),
    (41, "junoPinwheel",        "Juno 3-Wing Pinwheel",       False, "dae", "Juno.dae",                        ("x", "z", "y"),   None),
    (42, "mroMars",             "Mars Recon Orbiter",         False, "dae", "Mars Reconnaissance Orbiter.dae", ("x", "z", "y"),   None),
    (43, "mavenMars",           "MAVEN Gull-Wing",            False, "dae", "Maven.dae",                       None,              None),
    (44, "europaClipper",       "Europa Clipper",             False, "dae", "Europa Clipper.dae",              ("x", "y", "z"),   "europa_wings"),
    (45, "dawnIon",             "Dawn Long-Wing Ion",         False, "dae", "Dawn.dae",                        None,              None),
    (46, "rosettaComet",        "Rosetta 5-Panel Wing",       False, "dae", "Rosetta.dae",                     None,              None),
    (47, "osirisRex",           "OSIRIS-REx TAGSAM",          False, "dae", "OSIRIS-REX.dae",                  None,              None),
    (48, "deepImpactEPOXI",     "Deep Impact / EPOXI",        False, "dae", "Deep Impact Flyby - EPOXI.dae",   None,              None),
]


def load_hubble_triangles(scn_path: str, cached_json_path: str = ""):
    if cached_json_path and os.path.isfile(cached_json_path):
        with open(cached_json_path, "r") as f:
            parts = json.load(f)
    else:
        swift_code = f"""
import Foundation
import SceneKit
let scene = try SCNScene(url: URL(fileURLWithPath: "{scn_path}"), options: nil)
struct P: Codable {{ let name: String; let triangles: [[Float]] }}
var out: [P] = []
func rv(_ s: SCNGeometrySource, _ i: Int) -> SIMD3<Float> {{
    let o = s.dataOffset + i * s.dataStride
    return s.data.withUnsafeBytes {{ r in
        s.bytesPerComponent == 4
            ? SIMD3<Float>(r.loadUnaligned(fromByteOffset: o, as: Float.self), r.loadUnaligned(fromByteOffset: o+4, as: Float.self), r.loadUnaligned(fromByteOffset: o+8, as: Float.self))
            : SIMD3<Float>(Float(r.loadUnaligned(fromByteOffset: o, as: Double.self)), Float(r.loadUnaligned(fromByteOffset: o+8, as: Double.self)), Float(r.loadUnaligned(fromByteOffset: o+16, as: Double.self)))
    }}
}}
func walk(_ n: SCNNode) {{
    if let g = n.geometry, let vs = g.sources(for: .vertex).first {{
        let wt = n.simdWorldTransform; let nv = vs.vectorCount
        let wv = (0..<nv).map {{ i -> SIMD3<Float> in let p = rv(vs, i); let w = wt * SIMD4<Float>(p.x, p.y, p.z, 1); return SIMD3<Float>(w.x, w.y, w.z) }}
        var tris: [[Float]] = []
        for e in g.elements where e.primitiveType == .triangles {{
            let b = e.bytesPerIndex
            e.data.withUnsafeBytes {{ r in
                func idx(_ k: Int) -> Int {{
                    let o = k * b
                    return b == 1 ? Int(r.loadUnaligned(fromByteOffset: o, as: UInt8.self)) : (b == 2 ? Int(r.loadUnaligned(fromByteOffset: o, as: UInt16.self)) : Int(r.loadUnaligned(fromByteOffset: o, as: UInt32.self)))
                }}
                for t in 0..<e.primitiveCount {{
                    let a = wv[idx(t*3)], c = wv[idx(t*3+1)], d = wv[idx(t*3+2)]
                    tris.append([a.x,a.y,a.z,c.x,c.y,c.z,d.x,d.y,d.z])
                }}
            }}
        }}
        if !tris.isEmpty {{ out.append(P(name: n.name ?? "Part", triangles: tris)) }}
    }}
    for ch in n.childNodes {{ walk(ch) }}
}}
walk(scene.rootNode)
FileHandle.standardOutput.write(try JSONEncoder().encode(out))
"""
        with tempfile.NamedTemporaryFile("w", suffix=".swift", delete=False) as tf:
            tf.write(swift_code)
            tf_path = tf.name
        try:
            res = subprocess.run(["swift", tf_path], capture_output=True, check=True)
            parts = json.loads(res.stdout.decode("utf-8"))
        finally:
            if os.path.exists(tf_path):
                os.remove(tf_path)

    tris = []
    for p in parts:
        pname = p["name"].lower()
        for t in p["triangles"]:
            tris.append(((t[0], t[1], t[2]), (t[3], t[4], t[5]), (t[6], t[7], t[8]), pname, pname))
    return tris


def apply_post_refinement(grid: Grid64, tag: str):
    if tag == "hubble_cavity":
        # Darken the recessed inner optical baffle inside Hubble's open forward tube
        for z in range(36, 48):
            for y in range(28, 36):
                for x in range(28, 36):
                    dx = (x + 0.5) - 32.0
                    dy = (y + 0.5) - 32.0
                    if dx * dx + dy * dy <= 3.6 * 3.6:
                        if z == 36:
                            grid.set(x, y, z, MAT_MIRROR_DISH)  # 2.4m primary mirror deep inside!
                        elif z < 47:
                            grid.set(x, y, z, MAT_EMPTY)
    elif tag == "europa_wings":
        # Europa Clipper .dae in archive is stowed bus on stand; shrink core bus into center and attach deployed 5-panel wings + REASON VHF/HF radar crossbars!
        stowed = Grid64()
        stowed.cells[:] = grid.cells
        grid.cells[:] = bytearray(N * N * N)
        for z in range(N):
            for y in range(N):
                for x in range(N):
                    m = stowed.get(x, y, z)
                    if m != 0:
                        nx = int(round(32.0 + (x - 32.0) * 0.28))
                        ny = int(round(32.0 + (y - 32.0) * 0.28))
                        nz = int(round(32.0 + (z - 32.0) * 0.28))
                        grid.set(nx, ny, nz, MAT_GOLD_FOIL if ny < 31 else m)
        # Deployed 5-panel Europa Clipper solar wings along X = 2..25 and 38..61
        for seg in ((2, 6), (7, 11), (12, 16), (17, 21), (22, 25)):
            grid.box(seg[0], seg[1], 32, 32, 28, 36, MAT_PV_SOLAR_BLUE)
        for seg in ((38, 41), (42, 46), (47, 51), (52, 56), (57, 61)):
            grid.box(seg[0], seg[1], 32, 32, 28, 36, MAT_PV_SOLAR_BLUE)
        # REASON ice-penetrating radar dipole crossbars below wings
        grid.box(6, 22, 29, 29, 32, 32, MAT_SILVER_MLI)
        grid.box(41, 57, 29, 29, 32, 32, MAT_SILVER_MLI)
        grid.line3d((14, 32, 32), (14, 29, 32), MAT_ALUMINUM_HULL)
        grid.line3d((49, 32, 32), (49, 29, 32), MAT_ALUMINUM_HULL)


def encode_rle_stream(grids):
    """
    Compact byte-pair RLE across all 49 64x64x64 volumes:
    - If run_len <= 127 and mat < 16: 1 or 2 bytes:
      We pack efficient variable runs:
      - Byte 0: if bit 7 == 0 -> (mat << 3) | (run_len - 1) for short runs 1..8 of mat 0..15! (1 byte!)
      - Byte 0: if bit 7 == 1 -> 0x80 | (mat & 0x0F), followed by 2-byte big-endian uint16 run_len (1..65535)! (3 bytes!)
    Let's check: long empty runs (thousands of zeros) take only 3 bytes, and 1..8 voxel runs take only 1 byte!
    """
    out = bytearray()
    for g in grids:
        cells = g.cells
        n = len(cells)
        i = 0
        while i < n:
            m = cells[i] & 0x0F
            j = i + 1
            max_j = min(n, i + 65535)
            while j < max_j and (cells[j] & 0x0F) == m:
                j += 1
            run = j - i
            if run <= 8:
                out.append(((m & 0x0F) << 3) | (run - 1))
            else:
                out.append(0x80 | (m & 0x0F))
                out.append((run >> 8) & 0xFF)
                out.append(run & 0xFF)
            i = j
    return bytes(out)


def emit_swift_blueprints(output_swift_path: str, specs, grids, extents, rle_bytes: bytes):
    b64 = base64.b64encode(rle_bytes).decode("ascii")
    # Wrap Base64 at 120 chars per line inside a Swift multiline string literal
    chunk_lines = [b64[i : i + 120] for i in range(0, len(b64), 120)]
    b64_multiline = "\n        ".join(chunk_lines)

    ext_lines = []
    for i_spec, ((idx, scase, dname, _, _, _, _, _), (hx, hy, hz)) in enumerate(zip(specs, extents)):
        comma = "," if i_spec + 1 < len(specs) else ""
        ext_lines.append(f"        SIMD3<Float>({hx:.4f}, {hy:.4f}, {hz:.4f}){comma} // {idx:2d}: {scase} ({dname})")
    ext_block = "\n".join(ext_lines)

    swift_src = f"""//
//  VoxelSatelliteBlueprints.swift
//  AOSUniverse
//
//  AUTO-GENERATED by Tools/bake_satellite_voxels.py — DO NOT EDIT MANUALLY.
//  Contains 49 canonical 64x64x64 3D spacecraft voxel volumes (indices 0..48)
//  baked from NASA .dae/.scn models in Documents/satellites + aerospace CSG templates.
//  Uncompressed: {len(grids) * 262144} bytes ({len(grids)} x 64^3) -> RLE packed: {len(rle_bytes)} bytes ({len(rle_bytes) / 1024.0:.1f} KB).
//

import Foundation
import simd

internal enum VoxelSatelliteBlueprints {{
    static let templateCount: Int = {len(grids)}
    static let masterGridSize: Int = 64
    static let cellsPerTemplate: Int = 64 * 64 * 64

    /// Tight normalized half-extents `(hx, hy, hz)` in `[0.18, 1.0]` around `[-1, 1]^3` for each template (`0..<{len(grids)}`),
    /// enabling the GPU DDA raymarcher to clip empty vacuum around flat wings and slender cylinders in 0 iterations.
    static let tightHalfExtents: [SIMD3<Float>] = [
{ext_block}
    ]

    /// Decodes all {len(grids)} canonical `64x64x64` spacecraft volumes into a flat `[UInt8]` buffer (`{len(grids) * 262144}` bytes)
    /// containing raw `VoxelSurfaceMaterial` IDs (`0...13`). Runs once on atlas texture build (`< 2 ms`).
    static func decodeAllMasterVolumes() -> [UInt8] {{
        let cleaned = rleBase64.filter {{ !$0.isWhitespace }}
        guard let compressed = Data(base64Encoded: cleaned) else {{
            return [UInt8](repeating: 0, count: templateCount * cellsPerTemplate)
        }}
        var output = [UInt8](repeating: 0, count: templateCount * cellsPerTemplate)
        var outIdx = 0
        let totalOut = output.count

        compressed.withUnsafeBytes {{ rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else {{ return }}
            let count = compressed.count
            var i = 0
            while i < count && outIdx < totalOut {{
                let b0 = ptr[i]
                i += 1
                let mat: UInt8
                let run: Int
                if (b0 & 0x80) == 0 {{
                    mat = (b0 >> 3) & 0x0F
                    run = Int(b0 & 0x07) + 1
                }} else {{
                    guard i + 1 < count else {{ break }}
                    mat = b0 & 0x0F
                    run = (Int(ptr[i]) << 8) | Int(ptr[i + 1])
                    i += 2
                }}
                let end = min(totalOut, outIdx + run)
                if mat != 0 {{
                    for k in outIdx..<end {{
                        output[k] = mat
                    }}
                }}
                outIdx = end
            }}
        }}
        return output
    }}

    private static let rleBase64: String = \"\"\"
        {b64_multiline}
        \"\"\"
}}
"""
    os.makedirs(os.path.dirname(output_swift_path), exist_ok=True)
    with open(output_swift_path, "w", encoding="utf-8") as f:
        f.write(swift_src)


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    default_models_dir = os.path.join(os.path.expanduser("~"), "Documents", "satellites", "Satellite", "models")
    default_output_swift = os.path.join(
        repo_root, "Sources", "AOSUniverse", "EarthSat", "VoxelSatelliteBlueprints.swift"
    )
    parser = argparse.ArgumentParser(description="Bake 49 64x64x64 NASA + Constellation Voxel Blueprints")
    parser.add_argument("--models-dir", default=default_models_dir)
    parser.add_argument("--hubble-cache", default="")
    parser.add_argument(
        "--output-swift",
        default=default_output_swift,
    )
    parser.add_argument("--preview-out", default="")
    args = parser.parse_args()

    model_key_by_case = {
        "issZarya": "iss",
        "hubbleScope": "hubble",
        "chandraScope": "chandra",
        "tessObserver": "tess",
        "swiftObserver": "swift",
        "keplerScope": "kepler",
        "terraEOS": "terra",
        "aquaEOS": "aqua",
        "auraEOS": "aura",
        "goesWeather": "goes",
        "jasonAltimeter": "jason",
        "cloudsatRadar": "cloudsat",
        "quikscatRadar": "quikscat",
        "eo1LandObs": "eo1",
        "tdrsUmbrella": "tdrs",
        "cubeSat1UWhip": "cubesat_1u",
        "sohoSolar": "soho",
        "parkerSolarProbe": "parker",
        "stereoSolar": "stereo",
        "lroLunar": "lro",
        "voyagerProbe": "voyager",
        "cassiniHuygens": "cassini",
        "pioneerProbe": "pioneer",
        "newHorizons": "new_horizons",
        "junoPinwheel": "juno",
        "mroMars": "mro",
        "mavenMars": "maven",
        "europaClipper": "europa_clipper",
        "dawnIon": "dawn",
        "rosettaComet": "rosetta",
        "osirisRex": "osiris_rex",
        "deepImpactEPOXI": "deep_impact",
    }

    grids = []
    extents = []
    preview_lines = []

    for idx, scase, dname, tumbles, stype, src, amap, post_tag in TEMPLATE_SPECS:
        if stype == "csg":
            g = src()
        elif stype == "scn":
            scn_path = os.path.join(args.models_dir, src)
            tris = load_hubble_triangles(scn_path, args.hubble_cache)
            g = auto_orient_and_voxelize(tris, model_key_by_case[scase], axis_map=amap)
        elif stype == "dae":
            dae_path = os.path.join(args.models_dir, src)
            excl = ("development_stand",) if scase == "europaClipper" else ()
            tris = load_dae_world_triangles(dae_path, exclude_node_substrings=excl)
            g = auto_orient_and_voxelize(tris, model_key_by_case[scase], axis_map=amap)
        else:
            raise ValueError(f"Unknown source type: {stype}")

        if post_tag:
            apply_post_refinement(g, post_tag)

        occ = g.non_empty_count()
        ext = g.tight_half_extents()
        grids.append(g)
        extents.append(ext)
        print(f"[{idx:2d}/48] {scase:22s} ({stype.upper()}) -> {occ:5d} voxels | tightAABB={ext}")

        top, front = g.ascii_projections()
        preview_lines.append(f"=== [{idx:2d}] {scase} — {dname} ({stype.upper()}, occ={occ}, aabb={ext}) ===")
        preview_lines.append("  TOP (X-Z):")
        for r in top:
            preview_lines.append("    " + r)
        preview_lines.append("  FRONT (X-Y):")
        for r in front:
            preview_lines.append("    " + r)
        preview_lines.append("")

    rle_bytes = encode_rle_stream(grids)
    emit_swift_blueprints(args.output_swift, TEMPLATE_SPECS, grids, extents, rle_bytes)
    print(f"\nWrote {args.output_swift}: {len(grids)} templates, RLE={len(rle_bytes)} bytes ({len(rle_bytes)/1024:.1f} KB)")

    if args.preview_out:
        with open(args.preview_out, "w", encoding="utf-8") as f:
            f.write("\n".join(preview_lines))
        print(f"Wrote ASCII visual audit to {args.preview_out}")


if __name__ == "__main__":
    main()
