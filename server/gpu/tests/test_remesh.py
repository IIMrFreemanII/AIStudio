"""The quad remesh of the mesh-ops task: quads, UVs, baked colour and normal map, GLB / USDZ output."""

import json
import zipfile

import numpy as np
import pytest

from aistudio_gpu import mesh3d
from aistudio_gpu.tasks import TASKS

trimesh = pytest.importorskip("trimesh")
pytest.importorskip("pynanoinstantmeshes")
pytest.importorskip("xatlas")
pytest.importorskip("scipy")
from aistudio_gpu.tasks import remesh as rm  # noqa: E402
from aistudio_gpu.tasks.mesh_ops import MeshOpsWorker, load_glb  # noqa: E402

SPEC = TASKS["mesh-ops"]
SIDE_COLORS = np.array([[220, 40, 40], [40, 200, 60], [50, 70, 230], [230, 220, 40], [200, 60, 220], [40, 210, 210]],
                       np.uint8)


class _Sink:
    def __init__(self):
        self.statuses = []

    def status(self, text): self.statuses.append(text)
    def progress(self, step, total): pass
    def preview(self, *a): pass
    def check(self): pass


def _grid_cube(n=12, size=1.0):
    """A cube of 6 × n × n × 2 triangles, each side its own vertices and its own cell of a 3 × 2 UV atlas, with a
    solid colour per side as the 192 × 128 texture. Returns (positions, faces, uvs) with one UV per position."""
    h = size / 2
    axes = [(0, 1, 2, -1), (0, 1, 2, 1), (1, 2, 0, -1), (1, 2, 0, 1), (2, 0, 1, -1), (2, 0, 1, 1)]
    pos, faces, uvs = [], [], []
    g = np.linspace(0, 1, n + 1)
    for side, (a, b, c, sign) in enumerate(axes):
        u0, v0 = (side % 3) / 3, (side // 3) / 2
        base = len(pos)
        for j in range(n + 1):
            for i in range(n + 1):
                p = [0.0, 0.0, 0.0]
                p[a], p[b], p[c] = (g[i] - 0.5) * size, (g[j] - 0.5) * size, sign * h
                pos.append(p)
                uvs.append([u0 + g[i] / 3, v0 + g[j] / 2])
        for j in range(n):
            for i in range(n):
                q = base + j * (n + 1) + i
                t = [(q, q + 1, q + n + 2), (q, q + n + 2, q + n + 1)]
                faces += [x if sign > 0 else x[::-1] for x in t]
    tex = np.zeros((128, 192, 3), np.uint8)
    for side in range(6):
        cx, cy = (side % 3) * 64, (1 - side // 3) * 64  # image rows run top-down, v up
        tex[cy:cy + 64, cx:cx + 64] = SIDE_COLORS[side]
    return np.array(pos, np.float32), np.array(faces, np.int64), np.array(uvs, np.float32), tex


def _write(tmp_path, name, pos, faces, uvs=None, tex=None):
    out = tmp_path / name
    out.mkdir()
    bundle = mesh3d.export_model(out, pos, faces, uvs, faces if uvs is not None else None, tex)
    with zipfile.ZipFile(bundle) as z:
        z.extract("model.glb", out)
    return out / "model.glb"


@pytest.fixture(scope="module")
def cube_glb(tmp_path_factory):
    pos, faces, uvs, tex = _grid_cube()
    return _write(tmp_path_factory.mktemp("cube"), "src", pos, faces, uvs, tex)


def _run(tmp_path, glb, **params):
    out = tmp_path / f"out{len(list(tmp_path.iterdir()))}"
    out.mkdir()
    sink = _Sink()
    result = MeshOpsWorker().run(SPEC, SPEC.normalize(params), {"mesh": glb}, sink, out)
    with zipfile.ZipFile(result.path) as z:
        z.extract("model.glb", out)
        z.extract("model.usdz", out)
        info = json.loads(z.read("info.json"))
    return out, info, sink


def _surface_points(res, n, seed=0):
    """n points on the new surface: (triangle ids, barycentrics, positions, uvs)."""
    rng = np.random.default_rng(seed)
    tri = rng.integers(0, len(res.triangles), n)
    r = rng.random((n, 2))
    bary = np.stack([1 - np.sqrt(r[:, 0]), np.sqrt(r[:, 0]) * (1 - r[:, 1]), np.sqrt(r[:, 0]) * r[:, 1]], axis=1)
    vi = res.triangles[tri]
    pts = (res.positions[vi] * bary[:, :, None]).sum(axis=1)
    uv = (res.uvs[vi].astype(np.float64) * bary[:, :, None]).sum(axis=1)
    return tri, bary, pts, uv


def test_cube_remesh_quads_and_textures(cube_glb, tmp_path):
    src = load_glb(cube_glb)
    res = rm.remesh(src, 600)
    assert res.quad_pairs and len(res.triangles) == 2 * res.quads
    assert 450 <= res.quads <= 750
    assert "warning" not in res.stats, res.stats
    # Baked base colour at 2,000 surface points vs the source colour at the closest source point.
    _, _, pts, uv = _surface_points(res, 2000)
    got = rm._bilinear(res.base_rgb, uv)
    surf = rm.Surface(src.positions, src.faces)
    cp, fi, _ = surf.closest(pts)
    from trimesh.triangles import points_to_barycentric

    sb = points_to_barycentric(surf.tris[fi], cp)
    suv = (src.uvs.astype(np.float64)[src.faces[fi]] * sb[:, :, None]).sum(axis=1)
    want = rm._bilinear(src.base_rgb, suv)
    assert np.abs(got - want).mean() < 10

    out, info, sink = _run(tmp_path, cube_glb, quads=600)
    assert sink.statuses[:1] == ["Reading the model"]
    assert {"Remeshing to quads", "Unwrapping", "Baking the textures"} <= set(sink.statuses)
    gltf, blob = mesh3d.read_glb(out / "model.glb")
    prim = gltf["meshes"][0]["primitives"][0]
    assert prim["extras"] == {"quadPairs": True}
    assert "TANGENT" in prim["attributes"]
    acc = gltf["accessors"][prim["attributes"]["TANGENT"]]
    assert acc["type"] == "VEC4" and acc["count"] == gltf["accessors"][prim["attributes"]["POSITION"]]["count"]
    mat = gltf["materials"][prim["material"]]
    assert gltf["images"][gltf["textures"][mat["normalTexture"]["index"]]["source"]]["mimeType"] == "image/png"
    assert info["quads"] == info["faces"] // 2 and info["remesh"]["quads"] == info["quads"]


def test_faces_ignored_note(cube_glb, tmp_path):
    out, info, _ = _run(tmp_path, cube_glb, quads=300, faces=100)
    assert info["note"] == "faces ignored: remeshed to quads"


def test_cube_normal_map_flat_faces(cube_glb):
    res = rm.remesh(load_glb(cube_glb), 600)
    z = res.normal_rgb[res.filled][:, 2].astype(np.float64) / 255 * 2 - 1
    assert z.mean() > 0.97


def test_sphere_normal_map_decodes_to_the_sphere_normal():
    ico = trimesh.creation.icosphere(5)
    from aistudio_gpu.tasks.mesh_ops import Mesh

    res = rm.remesh(Mesh(np.asarray(ico.vertices, np.float64), np.asarray(ico.faces, np.int64)), 300)
    assert res.base_rgb is None and res.normal_rgb is not None and res.quad_pairs
    tri, bary, pts, uv = _surface_points(res, 2000)
    vi = res.triangles[tri]
    ng = rm._unit((res.normals[vi].astype(np.float64) * bary[:, :, None]).sum(axis=1))
    tg = (res.tangents[vi, :3].astype(np.float64) * bary[:, :, None]).sum(axis=1)
    w = np.where((res.tangents[vi, 3] * bary).sum(axis=1) >= 0, 1.0, -1.0)
    t = rm._unit(tg - ng * (ng * tg).sum(axis=1, keepdims=True))
    b = np.cross(ng, t) * w[:, None]  # the renderer's frame
    ts = rm._bilinear(res.normal_rgb, uv).astype(np.float64) / 255 * 2 - 1
    n = rm._unit(t * ts[:, :1] + b * ts[:, 1:2] + ng * ts[:, 2:3])
    true = rm._unit(pts)
    assert (n * true).sum(axis=1).mean() > 0.97


def test_usdz_has_real_quads(cube_glb, tmp_path):
    out, info, _ = _run(tmp_path, cube_glb, quads=300)
    with zipfile.ZipFile(out / "model.usdz") as z:
        names = z.namelist()
        assert "normal.png" in names
        if "model.usda" in names:
            text = z.read("model.usda").decode()
        else:
            pxr = pytest.importorskip("pxr")
            z.extract("model.usdc", out)
            text = pxr.Usd.Stage.Open(str(out / "model.usdc")).GetRootLayer().ExportToString()
    line = next(l for l in text.splitlines() if "faceVertexCounts" in l)
    counts = line.split("= [", 1)[1].rsplit("]", 1)[0].split(",")
    assert len(counts) == info["quads"] and {c.strip() for c in counts} == {"4"}
    assert "UsdUVTexture" in text and "inputs:normal.connect" in text


def test_transform_keeps_quads_and_decimate_drops_them(cube_glb, tmp_path):
    out, info, _ = _run(tmp_path, cube_glb, quads=300)
    quad_glb = out / "model.glb"
    mesh = load_glb(quad_glb)
    assert mesh.quad_pairs and len(mesh.faces) == 2 * info["quads"]  # trimesh (process=False) keeps the face order
    out2, info2, _ = _run(tmp_path, quad_glb, rotate_y=30.0, size=2.0)
    assert mesh3d.read_glb(out2 / "model.glb")[0]["meshes"][0]["primitives"][0]["extras"] == {"quadPairs": True}
    assert info2["quads"] == info["quads"]
    pytest.importorskip("pymeshlab")
    out3, info3, _ = _run(tmp_path, quad_glb, faces=100)
    assert "extras" not in mesh3d.read_glb(out3 / "model.glb")[0]["meshes"][0]["primitives"][0]
    assert "quads" not in info3


def test_perf(cube_glb, tmp_path):
    print()
    rm.remesh(load_glb(cube_glb), 2000)
    ico = trimesh.creation.icosphere(6)
    pos = np.asarray(ico.vertices, np.float32)
    uvs = (pos[:, :2] * 0.5 + 0.5).astype(np.float32)
    tex = np.random.default_rng(2).integers(0, 256, (2048, 2048, 3), dtype=np.uint8)
    glb = _write(tmp_path, "sphere", pos, np.asarray(ico.faces, np.int64), uvs, tex)
    import time

    t = time.perf_counter()
    res = rm.remesh(load_glb(glb), 5000)
    total = time.perf_counter() - t
    print(f"[perf] icosphere(6) {len(ico.faces)} tris -> {res.quads} quads, 2048 texture: total {total:.2f} s; "
          f"remesh {res.stats['seconds_remesh']} s, unwrap {res.stats['seconds_unwrap']} s, bake {res.stats['seconds_bake']} s")
    assert res.stats["seconds_bake"] < 20


def test_transform_keeps_the_normal_map_and_tangents(cube_glb, tmp_path):
    out, info, _ = _run(tmp_path, cube_glb, quads=300, normal_map=True)
    out2, info2, _ = _run(tmp_path, out / "model.glb", pivot="bottom")
    g1, b1 = mesh3d.read_glb(out / "model.glb")
    g2, b2 = mesh3d.read_glb(out2 / "model.glb")
    p1, p2 = g1["meshes"][0]["primitives"][0], g2["meshes"][0]["primitives"][0]
    assert p2["extras"] == {"quadPairs": True} and "TANGENT" in p2["attributes"]
    assert "normalTexture" in g2["materials"][p2["material"]]

    def read(g, b, prim, name, comps):
        acc = g["accessors"][prim["attributes"][name]]
        v = g["bufferViews"][acc["bufferView"]]
        return np.frombuffer(b, np.float32, acc["count"] * comps, v["byteOffset"]).reshape(-1, comps)

    def keyed(g, b, prim, shift):
        pos = read(g, b, prim, "POSITION", 3) - shift
        uv, tan = read(g, b, prim, "TEXCOORD_0", 2), read(g, b, prim, "TANGENT", 4)
        key = np.round(np.concatenate([pos, uv], axis=1) * 1e4).astype(np.int64)
        order = np.lexsort(key.T)
        return key[order], tan[order]

    shift = np.array(g2["accessors"][p2["attributes"]["POSITION"]]["min"]) - np.array(
        g1["accessors"][p1["attributes"]["POSITION"]]["min"])
    shift = np.array([0.0, shift[1], 0.0], np.float32)  # pivot "bottom" moved the model; the key follows it
    k1, t1 = keyed(g1, b1, p1, np.zeros(3, np.float32))
    k2, t2 = keyed(g2, b2, p2, shift)
    # Same vertices (pivot also centres X and Z, so compare through the UV and the tangent only when counts agree).
    assert len(t1) == len(t2)
    assert np.abs(t1 - t2).max() < 1e-3
