"""Quad remesh for the mesh-ops task: Instant Meshes quads at a target count, xatlas UVs, then the original's textures
(base colour, metallic-roughness) and a tangent-space normal map baked onto the new surface.

Layout (data-oriented: flat numpy streams, every loop runs over chunks of thousands of items, never one item):

* The result is triangles in *quad pairs*: triangles 2k and 2k+1 are quad k as (a, b, c) + (a, c, d); any leftover
  triangles (Instant Meshes sometimes returns a quad with a repeated corner) follow, and then ``quad_pairs`` is False.
* The bake rasterises every new triangle into UV space by expanding its texel bounding box into candidate texels
  (``np.repeat``, ~4 M candidates a chunk), keeps those inside, and so gets, per filled texel, a triangle id and
  barycentrics. From those: the 3D point, the new surface's normal and tangent. The source's closest point (k nearest
  centroids, then exact point-triangle distance) gives source barycentrics, hence the source UV, colours and normal.
* The normal map stores the source normal in the new surface's tangent frame, exactly the frame the renderer rebuilds
  (``ng = normalize(N)``, ``t = normalize(T - ng*dot(ng,T))``, ``b = cross(ng,t)*sign(w)``). UVs are in the OBJ
  convention (v up) throughout, as the rest of ``mesh3d`` expects.
* Texels no triangle covers take their nearest filled texel (seam padding).
"""

from __future__ import annotations

import time
from dataclasses import dataclass, field

import numpy as np

from .. import mesh3d

CANDIDATES = 4_000_000  # texel candidates expanded per raster chunk
KNN = 12  # source triangles tested per query point (nearest centroids)
PAD = 4  # texels between UV charts


@dataclass
class RemeshResult:
    positions: np.ndarray  # float64 (nv, 3)
    triangles: np.ndarray  # int64 (T, 3), quad pairs first
    uvs: np.ndarray  # float32 (nv, 2), per vertex, OBJ convention (v up)
    normals: np.ndarray  # float32 (nv, 3)
    tangents: np.ndarray  # float32 (nv, 4): xyz and the handedness w
    base_rgb: np.ndarray | None  # uint8 (S, S, 3)
    metallic: np.ndarray | None  # float32 (S, S), 0-1
    roughness: np.ndarray | None
    normal_rgb: np.ndarray | None  # uint8 (S, S, 3)
    quad_pairs: bool
    quads: int
    stats: dict = field(default_factory=dict)
    filled: np.ndarray | None = None  # bool (S, S): texels a triangle covers (before padding)


class Surface:
    """Closest points on a triangle soup: the k nearest centroids, then the exact point-triangle distance."""

    def __init__(self, verts: np.ndarray, faces: np.ndarray, k: int = KNN):
        from scipy.spatial import cKDTree

        self.tris = np.asarray(verts, np.float64)[faces]  # (F, 3, 3)
        self.tree = cKDTree(self.tris.mean(axis=1))
        self.k = min(k, len(faces))

    def closest(self, pts: np.ndarray, chunk: int = 100_000):
        """(closest points, triangle index, distance) for each point."""
        import trimesh

        k = self.k
        out_p = np.empty_like(pts)
        out_f = np.empty(len(pts), np.int64)
        out_d = np.empty(len(pts))
        for s in range(0, len(pts), chunk):
            p = pts[s:s + chunk]
            _, idx = self.tree.query(p, k=k, workers=-1)
            idx = idx.reshape(len(p), k)
            rep = np.repeat(p, k, axis=0)
            cp = trimesh.triangles.closest_point(self.tris[idx.reshape(-1)], rep)
            d = np.linalg.norm(cp - rep, axis=1).reshape(-1, k)
            best = d.argmin(axis=1)
            rows = np.arange(len(p))
            out_p[s:s + chunk] = cp.reshape(-1, k, 3)[rows, best]
            out_f[s:s + chunk] = idx[rows, best]
            out_d[s:s + chunk] = d[rows, best]
        return out_p, out_f, out_d

    def sample(self, n: int, rng: np.random.Generator) -> np.ndarray:
        """n points spread over the surface by area."""
        a, b, c = self.tris[:, 0], self.tris[:, 1], self.tris[:, 2]
        cum = np.cumsum(np.linalg.norm(np.cross(b - a, c - a), axis=1))
        t = np.minimum(np.searchsorted(cum, rng.random(n) * cum[-1]), len(cum) - 1)
        r1, r2 = np.sqrt(rng.random(n))[:, None], rng.random(n)[:, None]
        return a[t] * (1 - r1) + b[t] * (r1 * (1 - r2)) + c[t] * (r1 * r2)

    def area(self) -> float:
        a, b, c = self.tris[:, 0], self.tris[:, 1], self.tris[:, 2]
        return float(np.linalg.norm(np.cross(b - a, c - a), axis=1).sum() / 2)


def _quad_run(V: np.ndarray, F: np.ndarray, vertex_count: int, crease: float):
    import pynanoinstantmeshes as pim

    v, f = pim.remesh(np.ascontiguousarray(V, np.float32), np.ascontiguousarray(F, np.uint32),
                      vertex_count=max(int(vertex_count), 50), creaseAngle=float(crease), smooth_iter=2,
                      deterministic=True)
    return np.asarray(v, np.float64), np.asarray(f, np.int64)


def _triangulate(F: np.ndarray) -> tuple[np.ndarray, bool, int]:
    """Quads (N, 4) to triangles: pairs first. Returns (triangles, pure quads, quad count)."""
    if F.shape[1] == 3:
        return F, False, 0
    s = np.sort(F, axis=1)
    distinct = 1 + (np.diff(s, axis=1) != 0).sum(axis=1)
    quads = F[distinct == 4]
    pairs = np.empty((len(quads) * 2, 3), np.int64)
    pairs[0::2] = quads[:, [0, 1, 2]]
    pairs[1::2] = quads[:, [0, 2, 3]]
    odd = F[distinct == 3]
    extra = []
    for q in odd.tolist():  # rare: a quad with one repeated corner is a triangle (keep the order, drop the repeat)
        t = [q[i] for i in range(4) if q[i] != q[(i + 1) % 4]]
        if len(set(t)) == 3 and len(t) == 3:
            extra.append(t)
    tris = np.concatenate([pairs, np.array(extra, np.int64).reshape(-1, 3)])
    return tris, len(extra) == 0, len(quads)


def _unwrap(V: np.ndarray, tris: np.ndarray, size: int):
    """xatlas: (vmap, indices, uvs). It keeps the triangle order."""
    import xatlas

    atlas = xatlas.Atlas()
    atlas.add_mesh(np.ascontiguousarray(V, np.float32), np.ascontiguousarray(tris, np.uint32))
    pack = xatlas.PackOptions()
    pack.padding = PAD
    pack.resolution = int(size)
    atlas.generate(xatlas.ChartOptions(), pack, verbose=False)
    vmap, idx, uvs = atlas[0]
    return np.asarray(vmap, np.int64), np.asarray(idx, np.int64), np.asarray(uvs, np.float32)


def vertex_tangents(pos: np.ndarray, uv: np.ndarray, tris: np.ndarray, normals: np.ndarray) -> np.ndarray:
    """Per-vertex tangents (n, 4): T = dP/du accumulated over the triangles at the vertex (area-weighted, unit per
    triangle), made orthogonal to the normal; w = +1 when cross(N, T) points along dP/dv (v up), else -1."""
    n = len(pos)
    p, q = pos[tris], uv[tris].astype(np.float64)
    e1, e2 = p[:, 1] - p[:, 0], p[:, 2] - p[:, 0]
    du1, dv1 = q[:, 1, 0] - q[:, 0, 0], q[:, 1, 1] - q[:, 0, 1]
    du2, dv2 = q[:, 2, 0] - q[:, 0, 0], q[:, 2, 1] - q[:, 0, 1]
    det = du1 * dv2 - du2 * dv1
    r = np.where(np.abs(det) > 1e-20, 1.0 / np.where(det == 0, 1, det), 0.0)[:, None]
    t = (e1 * dv2[:, None] - e2 * dv1[:, None]) * r
    b = (e2 * du1[:, None] - e1 * du2[:, None]) * r
    area = np.linalg.norm(np.cross(e1, e2), axis=1)[:, None]
    t = t / np.maximum(np.linalg.norm(t, axis=1, keepdims=True), 1e-30) * area
    b = b / np.maximum(np.linalg.norm(b, axis=1, keepdims=True), 1e-30) * area
    acc_t, acc_b = np.zeros((n, 3)), np.zeros((n, 3))
    for k in range(3):
        for c in range(3):
            acc_t[:, c] += np.bincount(tris[:, k], weights=t[:, c], minlength=n)
            acc_b[:, c] += np.bincount(tris[:, k], weights=b[:, c], minlength=n)
    nrm = normals.astype(np.float64)
    tg = acc_t - nrm * (acc_t * nrm).sum(axis=1, keepdims=True)
    length = np.linalg.norm(tg, axis=1, keepdims=True)
    bad = length[:, 0] < 1e-12
    if bad.any():  # no usable UV direction: any perpendicular
        axis = np.eye(3)[np.abs(nrm[bad]).argmin(axis=1)]
        tg[bad] = np.cross(nrm[bad], axis)
        length = np.linalg.norm(tg, axis=1, keepdims=True)
    tg = tg / np.maximum(length, 1e-30)
    w = np.where((np.cross(nrm, tg) * acc_b).sum(axis=1) >= 0, 1.0, -1.0)
    w[bad] = 1.0
    return np.concatenate([tg, w[:, None]], axis=1).astype(np.float32)


def rasterize(uv: np.ndarray, tris: np.ndarray, size: int):
    """Every texel whose centre lies in a triangle of the UV layout (OBJ convention, v up; image row 0 is the top).
    Returns (triangle id per texel or -1: int32 (size*size,), barycentrics float32 (size*size, 3))."""
    tri_id = np.full(size * size, -1, np.int32)
    bary = np.zeros((size * size, 3), np.float32)
    p = np.asarray(uv, np.float64)[tris] * size  # (T, 3, 2) texel space
    lo = np.clip(np.floor(p.min(axis=1)), 0, size - 1).astype(np.int64)
    hi = np.clip(np.ceil(p.max(axis=1)), 0, size).astype(np.int64)
    wh = np.maximum(hi - lo, 0)
    counts = wh[:, 0] * wh[:, 1]
    pa = p[:, 0]
    v0, v1 = p[:, 1] - pa, p[:, 2] - pa
    den = v0[:, 0] * v1[:, 1] - v1[:, 0] * v0[:, 1]
    counts = np.where(np.abs(den) < 1e-12, 0, counts)
    before = np.cumsum(counts) - counts
    s, n = 0, len(tris)
    while s < n:
        e = max(int(np.searchsorted(before, before[s] + CANDIDATES, side="right")), s + 1)
        cnt = counts[s:e]
        total = int(cnt.sum())
        if total:
            tid = np.repeat(np.arange(s, e), cnt)
            off = np.arange(total) - np.repeat(before[s:e] - before[s], cnt)
            wr = wh[tid, 0]
            ix, iy = lo[tid, 0] + off % wr, lo[tid, 1] + off // wr
            dx, dy = ix + 0.5 - pa[tid, 0], iy + 0.5 - pa[tid, 1]
            a, b, dd = v1[tid], v0[tid], den[tid]
            l1 = (dx * a[:, 1] - a[:, 0] * dy) / dd
            l2 = (b[:, 0] * dy - dx * b[:, 1]) / dd
            l0 = 1 - l1 - l2
            ok = (l0 >= -1e-4) & (l1 >= -1e-4) & (l2 >= -1e-4)
            flat = ((size - 1 - iy) * size + ix)[ok]
            tri_id[flat] = tid[ok]
            bary[flat] = np.stack([l0[ok], l1[ok], l2[ok]], axis=1)
        s = e
    return tri_id, bary


def _bilinear(img: np.ndarray, uv: np.ndarray) -> np.ndarray:
    """Bilinear samples of an image (H, W[, C]) at UVs (n, 2) with v up; (n, C) float32 (C = 1 for greyscale)."""
    a = img.reshape(img.shape[0], img.shape[1], -1).astype(np.float32, copy=False)
    h, w = a.shape[:2]
    x = np.clip(uv[:, 0] * w - 0.5, 0, w - 1)
    y = np.clip((1 - uv[:, 1]) * h - 0.5, 0, h - 1)
    x0, y0 = np.floor(x).astype(np.int64), np.floor(y).astype(np.int64)
    x1, y1 = np.minimum(x0 + 1, w - 1), np.minimum(y0 + 1, h - 1)
    fx, fy = (x - x0)[:, None].astype(np.float32), (y - y0)[:, None].astype(np.float32)
    return (a[y0, x0] * (1 - fx) * (1 - fy) + a[y0, x1] * fx * (1 - fy)
            + a[y1, x0] * (1 - fx) * fy + a[y1, x1] * fx * fy)


def _unit(a: np.ndarray) -> np.ndarray:
    return a / np.maximum(np.linalg.norm(a, axis=1, keepdims=True), 1e-20)


def remesh(mesh, quads: int, sharp_angle: float = 30.0, normal_map: bool = True, status=None) -> RemeshResult:
    """``mesh`` is a ``mesh_ops.Mesh``. See the module docstring."""
    from .mesh_ops import _weld

    say = status or (lambda text: None)
    stats: dict = {}
    t0 = time.perf_counter()
    quads = max(int(quads), 1)

    # 1. Instant Meshes on the welded source.
    say("Remeshing to quads")
    pos, tris = _weld(np.asarray(mesh.positions, np.float64), np.asarray(mesh.faces, np.int64))
    keep = (tris[:, 0] != tris[:, 1]) & (tris[:, 1] != tris[:, 2]) & (tris[:, 0] != tris[:, 2])
    tris = tris[keep]
    if len(tris) == 0:
        raise ValueError("the model has no triangles to remesh")
    vertex_count = max(quads // 4, 50)
    V, F = _quad_run(pos, tris, vertex_count, sharp_angle)
    if not (0.75 * quads <= len(F) <= 1.25 * quads) and len(F):
        V, F = _quad_run(pos, tris, vertex_count * quads / len(F), sharp_angle)
    stats["seconds_remesh"] = round(time.perf_counter() - t0, 3)

    # 2. Triangles in quad pairs.
    new_tris, pure, nquads = _triangulate(F)
    if len(new_tris) == 0:
        raise ValueError("the remesh came back empty; try more quads")
    stats.update(quads=int(nquads), triangles=int(len(new_tris)), pure_quads=bool(pure), input_triangles=int(len(tris)),
                 degenerate_quads=int(len(F) - nquads))

    # 3. UVs.
    t1 = time.perf_counter()
    say("Unwrapping")
    textured = mesh.uvs is not None and mesh.base_rgb is not None
    size = 2048 if not textured else int(np.clip(max(mesh.base_rgb.shape[:2]), 512, 4096))
    vmap, idx, uvs = _unwrap(V, new_tris, size)
    if not np.array_equal(vmap[idx], new_tris):
        raise RuntimeError("the unwrapper changed the triangle order")
    nv = V[vmap]
    normals = mesh3d.smooth_normals(nv, idx)
    tangents = vertex_tangents(nv, uvs, idx, normals)
    stats["seconds_unwrap"] = round(time.perf_counter() - t1, 3)
    stats["vertices"] = int(len(nv))
    stats["texture"] = size

    # 4. Bake.
    t2 = time.perf_counter()
    say("Baking the textures")
    src_surface = Surface(pos, tris)
    tri_id, bary = rasterize(uvs, idx, size)
    mask = tri_id >= 0
    stats["coverage"] = round(float(mask.mean()), 4)
    sel = np.flatnonzero(mask)
    tid, bw = tri_id[sel], bary[sel].astype(np.float64)
    vi = idx[tid]  # (n, 3) new vertex ids
    X = (nv[vi] * bw[:, :, None]).sum(axis=1)
    stats["seconds_raster"] = round(time.perf_counter() - t2, 3)
    cp, fi, _ = src_surface.closest(X)
    from trimesh.triangles import points_to_barycentric

    sb = points_to_barycentric(src_surface.tris[fi], cp)  # (n, 3) on the source triangle
    base = metallic = roughness = normal_rgb = None
    flat_count = size * size
    # Nearest filled texel for every texel (seam padding).
    from scipy import ndimage

    if sel.size < flat_count:
        _, (iy, ix) = ndimage.distance_transform_edt(~mask.reshape(size, size), return_indices=True)
        nearest = (iy.astype(np.int64) * size + ix).reshape(-1)
    else:
        nearest = np.arange(flat_count)

    def paint(vals: np.ndarray) -> np.ndarray:
        arr = np.zeros((flat_count, vals.shape[1]), np.float32)
        arr[sel] = vals
        return arr[nearest].reshape(size, size, -1)

    if textured:
        # Source UVs per corner: per position, or with their own triangles after an earlier reduce.
        src_uv_faces = mesh.uv_faces if mesh.uv_faces is not None else mesh.faces
        corner_uv = np.asarray(mesh.uvs, np.float64)[np.asarray(src_uv_faces)[keep]]  # (F, 3, 2) of the kept faces
        suv = (corner_uv[fi] * sb[:, :, None]).sum(axis=1)
        base = np.clip(paint(_bilinear(mesh.base_rgb, suv)) + 0.5, 0, 255).astype(np.uint8)
        if mesh.metallic is not None and mesh.roughness is not None:
            metallic = np.clip(paint(_bilinear(mesh.metallic, suv))[..., 0], 0, 1).astype(np.float32)
            roughness = np.clip(paint(_bilinear(mesh.roughness, suv))[..., 0], 0, 1).astype(np.float32)
    if normal_map:
        src_n = mesh3d.smooth_normals(pos, tris).astype(np.float64)  # per source vertex
        n_src = _unit((src_n[tris[fi]] * sb[:, :, None]).sum(axis=1))
        ng = _unit((normals[vi].astype(np.float64) * bw[:, :, None]).sum(axis=1))
        tg = (tangents[vi, :3].astype(np.float64) * bw[:, :, None]).sum(axis=1)
        w = np.where((tangents[vi, 3] * bw).sum(axis=1) >= 0, 1.0, -1.0)
        t = _unit(tg - ng * (ng * tg).sum(axis=1, keepdims=True))
        b = np.cross(ng, t) * w[:, None]
        ts = np.stack([(n_src * t).sum(axis=1), (n_src * b).sum(axis=1), (n_src * ng).sum(axis=1)], axis=1)
        normal_rgb = np.clip(paint(ts * 0.5 + 0.5) * 255.0 + 0.5, 0, 255).astype(np.uint8)
    stats["seconds_bake"] = round(time.perf_counter() - t2, 3)

    # 5. Shape check, both ways.
    t3 = time.perf_counter()
    new_surface = Surface(nv, idx)
    rng = np.random.default_rng(0)
    diag = float(np.linalg.norm(pos.max(0) - pos.min(0))) or 1.0
    d_out = new_surface.closest(src_surface.sample(60_000, rng))[2]  # source -> new
    d_in = src_surface.closest(new_surface.sample(60_000, rng))[2]  # new -> source
    area_ratio = new_surface.area() / max(src_surface.area(), 1e-30)
    worst = float(max(d_out.max(), d_in.max()) / diag * 100)
    stats.update(src_to_new_mean=round(float(d_out.mean() / diag * 100), 4), src_to_new_max=round(float(d_out.max() / diag * 100), 3),
                 new_to_src_mean=round(float(d_in.mean() / diag * 100), 4), new_to_src_max=round(float(d_in.max() / diag * 100), 3),
                 area_ratio=round(area_ratio, 4), seconds_check=round(time.perf_counter() - t3, 3))
    if worst > 5.0 or area_ratio < 0.8:
        stats["warning"] = f"the remesh lost shape (max {worst:.1f}% off); try more quads"
    stats["seconds_total"] = round(time.perf_counter() - t0, 3)
    print(f"[perf] remesh {stats['seconds_remesh']} s, unwrap {stats['seconds_unwrap']} s, bake {stats['seconds_bake']} s "
          f"(raster {stats['seconds_raster']} s), check {stats['seconds_check']} s; {nquads} quads, {size}px", flush=True)
    return RemeshResult(nv, idx, uvs, normals, tangents, base, metallic, roughness, normal_rgb, bool(pure), int(nquads),
                        stats, mask.reshape(size, size))
