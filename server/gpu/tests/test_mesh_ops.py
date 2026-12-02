"""The mesh-ops task: rotate, resize, pivot and reduce a GLB on the CPU, and the bundle it returns."""

import json
import zipfile

import numpy as np
import pytest

from aistudio_gpu import mesh3d
from aistudio_gpu.tasks import TASKS, make_worker

trimesh = pytest.importorskip("trimesh")
from aistudio_gpu.tasks.mesh_ops import MeshOpsWorker, load_glb  # noqa: E402

SPEC = TASKS["mesh-ops"]


class _Sink:
    def __init__(self):
        self.statuses, self.steps = [], []

    def status(self, text): self.statuses.append(text)
    def progress(self, step, total): self.steps.append((step, total))
    def preview(self, *a): pass
    def check(self): pass


def _texture():
    rng = np.random.default_rng(1)
    return rng.integers(0, 256, (16, 16, 3), dtype=np.uint8)


def _glb(tmp_path, name, positions, faces, uvs=None, uv_faces=None, texture=True, picture=b""):
    out = tmp_path / name
    out.mkdir()
    bundle = mesh3d.export_model(out, positions, faces, uvs, uv_faces, _texture() if texture and uvs is not None else None,
                                 picture_png=picture)
    with zipfile.ZipFile(bundle) as z:
        z.extract("model.glb", out)
    return out / "model.glb"


def _box(tmp_path, name="box", scale=(1, 2, 3), texture=True):
    p, f, uv, uf = mesh3d.cube(1.0)
    return _glb(tmp_path, name, p * np.array(scale, np.float32), f, uv, uf, texture)


def _run(tmp_path, glb, **params):
    out = tmp_path / f"out{len(list(tmp_path.iterdir()))}"
    out.mkdir()
    result = MeshOpsWorker().run(SPEC, SPEC.normalize(params), {"mesh": glb}, _Sink(), out)
    with zipfile.ZipFile(result.path) as z:
        names = z.namelist()
        z.extract("model.glb", out)
        info = json.loads(z.read("info.json"))
    return load_glb(out / "model.glb"), names, info, result


def _extent(m):
    return m.positions.max(0) - m.positions.min(0)


def test_round_trip_keeps_texture_and_uvs(tmp_path):
    p, f, uv, uf = mesh3d.cube(1.0)
    glb = _glb(tmp_path, "cube", p, f, uv, uf)
    src = load_glb(glb)
    out, names, info, result = _run(tmp_path, glb)
    assert sorted(names) == ["info.json", "model.glb", "model.usdz"]  # no input.png
    assert len(out.faces) == len(src.faces) == 12
    assert out.uvs is not None and out.base_rgb is not None and info["textured"] is True
    assert result.kind == "model3d" and result.extra["faces"] == 12
    # per-corner (position, UV) rows equal the input's, so the v flip happens once each way
    def corners(m):
        rows = np.concatenate([m.positions[m.faces].reshape(-1, 3), m.uvs[m.faces].reshape(-1, 2)], axis=1)
        return rows[np.lexsort(np.round(rows.T[::-1], 4))]

    assert np.abs(corners(src) - corners(out)).max() < 1e-4
    assert np.abs(corners(src)[:, 3:] - np.array([[0.0, 0.0]])).max() > 0  # not a trivial all-zero UV set
    assert info["ops"]["faces_before"] == 12


def test_rotate_x_swaps_y_and_z(tmp_path):
    glb = _box(tmp_path)
    out, *_ = _run(tmp_path, glb, rotate_x=90)
    assert np.allclose(_extent(out), [1, 3, 2], atol=1e-4)


def test_size_scales_uniformly(tmp_path):
    glb = _box(tmp_path)
    out, *_ = _run(tmp_path, glb, size=2.0, size_axis="height")
    e = _extent(out)
    assert abs(e[1] - 2.0) < 1e-4 and np.allclose(e / e[1], [0.5, 1, 1.5], atol=1e-4)
    out, *_ = _run(tmp_path, glb, size=6.0, size_axis="longest")
    assert abs(_extent(out)[2] - 6.0) < 1e-4


def test_pivot_modes(tmp_path):
    p, f, uv, uf = mesh3d.cube(1.0)
    glb = _glb(tmp_path, "off", p * np.array([1, 2, 3], np.float32) + np.array([5, 7, 9], np.float32), f, uv, uf)
    src = load_glb(glb)
    out, *_ = _run(tmp_path, glb, pivot="bottom")
    lo, hi = out.positions.min(0), out.positions.max(0)
    assert abs(lo[1]) < 1e-4 and abs(lo[0] + hi[0]) < 1e-4 and abs(lo[2] + hi[2]) < 1e-4
    out, *_ = _run(tmp_path, glb, pivot="ground")
    lo, hi = out.positions.min(0), out.positions.max(0)
    assert abs(lo[1]) < 1e-4
    assert np.allclose([lo[0], lo[2]], [src.positions.min(0)[0], src.positions.min(0)[2]], atol=1e-4)
    out, *_ = _run(tmp_path, glb, pivot="center")
    assert np.allclose((out.positions.min(0) + out.positions.max(0)) / 2, 0, atol=1e-4)


def _sphere(tmp_path, textured=True):
    s = trimesh.creation.uv_sphere(radius=0.5, count=[64, 64])
    pos = np.asarray(s.vertices)
    u = np.arctan2(pos[:, 2], pos[:, 0]) / (2 * np.pi) + 0.5
    v = np.arccos(np.clip(pos[:, 1] / 0.5, -1, 1)) / np.pi
    uvs = np.stack([u, v], 1).astype(np.float32)
    faces = np.asarray(s.faces, np.int64)
    # the wrap-around seam: corners far from their triangle's others get u moved so no triangle spans it
    return _glb(tmp_path, "sphere", pos, faces, uvs, faces, textured)


def test_faces_reduces_textured_mesh(tmp_path):
    pytest.importorskip("pymeshlab")
    glb = _sphere(tmp_path)
    n0 = len(load_glb(glb).faces)
    assert n0 > 7000
    out, names, info, _ = _run(tmp_path, glb, faces=1000)
    assert 800 <= len(out.faces) <= 1000
    assert out.uvs is not None and out.base_rgb is not None and info["textured"] is True
    assert out.uvs.min() >= -1e-4 and out.uvs.max() <= 1 + 1e-4
    assert info["ops"]["faces_before"] == n0


def test_faces_reduces_untextured_mesh(tmp_path):
    pytest.importorskip("pymeshlab")
    glb = _sphere(tmp_path, textured=False)
    out, _, info, _ = _run(tmp_path, glb, faces=1000)
    assert 800 <= len(out.faces) <= 1000 and out.uvs is None and info["textured"] is False


def test_faces_above_count_keeps_mesh(tmp_path):
    glb = _box(tmp_path)
    out, *_ = _run(tmp_path, glb, faces=300000)
    assert len(out.faces) == 12


def test_not_a_glb_raises(tmp_path):
    bad = tmp_path / "upload"
    bad.write_bytes(b"solid not a glb")
    with pytest.raises(ValueError, match="not a GLB"):
        _run(tmp_path, bad)


def test_flat_model_cannot_be_sized_along_empty_axis(tmp_path):
    p = np.array([[0, 0, 0], [1, 0, 0], [0, 0, 1]], np.float32)
    glb = _glb(tmp_path, "flat", p, np.array([[0, 1, 2]]), texture=False)
    with pytest.raises(ValueError, match="height"):
        _run(tmp_path, glb, size=1.0, size_axis="height")


def test_spec_prices_and_worker(monkeypatch):
    d = SPEC.describe(True)
    assert d["gpu"] == "CPU" and 0 < d["pricePerSecond"] < 0.0001
    assert SPEC.inputs == ("mesh",) and not SPEC.cpu_only
    monkeypatch.setenv("AISTUDIO_FAKE_MODELS", "1")
    assert isinstance(make_worker("mesh-ops"), MeshOpsWorker)


def test_bundle_with_picture_keeps_input_png(tmp_path):
    p, f, uv, uf = mesh3d.cube(1.0)
    out = tmp_path / "pic"
    out.mkdir()
    bundle = mesh3d.export_model(out, p, f, uv, uf, _texture(), picture_png=b"\x89PNGdata")
    with zipfile.ZipFile(bundle) as z:
        assert "input.png" in z.namelist() and z.read("input.png") == b"\x89PNGdata"


def _quad_glb(tmp_path, n=6):
    """An n x n grid of quads (triangles 2k, 2k+1 form quad k) with UVs, a texture and a normal map, exported with
    quadPairs, smooth normals and tangents, the way the app's own remesh writes it."""
    g = np.linspace(0, 1, n + 1)
    pos = np.array([[x - 0.5, y - 0.5, 0.2 * np.sin(3 * x)] for y in g for x in g], np.float32)
    uvs = np.array([[x, y] for y in g for x in g], np.float32)
    faces = []
    for j in range(n):
        for i in range(n):
            q = j * (n + 1) + i
            faces += [(q, q + 1, q + n + 2), (q, q + n + 2, q + n + 1)]
    faces = np.array(faces, np.int64)
    normal_map = np.full((8, 8, 3), (128, 128, 255), np.uint8)
    out = tmp_path / "quad"
    out.mkdir()
    bundle = mesh3d.export_model(out, pos, faces, uvs, faces, _texture(), picture_png=b"", normal_map_rgb=normal_map,
                                 quad_pairs=True)
    with zipfile.ZipFile(bundle) as z:
        z.extract("model.glb", out)
    return out / "model.glb"


def _prim(path):
    gltf, blob = mesh3d.read_glb(path)
    return gltf, blob, gltf["meshes"][0]["primitives"][0]


def _accessor(gltf, blob, prim, name, comps):
    acc = gltf["accessors"][prim["attributes"][name]]
    view = gltf["bufferViews"][acc["bufferView"]]
    return np.frombuffer(blob, np.float32, acc["count"] * comps, view.get("byteOffset", 0)).reshape(-1, comps)


def test_transform_keeps_quads_normal_map_and_tangents(tmp_path):
    src = _quad_glb(tmp_path)
    g1, b1, p1 = _prim(src)
    assert p1["extras"] == {"quadPairs": True} and "TANGENT" in p1["attributes"]
    assert "normalTexture" in g1["materials"][p1["material"]]
    mesh = load_glb(src)
    assert mesh.quad_pairs and mesh.normal_rgb is not None

    _, _, info, _ = _run(tmp_path, src, rotate_z=90.0, size=2.0, pivot="bottom")
    out = max(tmp_path.glob("out*"))
    g2, b2, p2 = _prim(out / "model.glb")
    assert p2["extras"] == {"quadPairs": True} and "TANGENT" in p2["attributes"]
    assert "normalTexture" in g2["materials"][p2["material"]]
    assert info["quads"] == len(mesh.faces) // 2
    tan = _accessor(g2, b2, p2, "TANGENT", 4)
    assert np.isfinite(tan).all() and abs(np.linalg.norm(tan[:, :3], axis=1) - 1).max() < 1e-3
    # Same vertex count as the source: nothing was welded or reduced.
    t1 = _accessor(g1, b1, p1, "TANGENT", 4)
    assert len(t1) == len(tan)


def test_faces_drops_quads_normal_map_and_tangents(tmp_path):
    pytest.importorskip("pymeshlab")
    src = _quad_glb(tmp_path)
    _, _, info, _ = _run(tmp_path, src, faces=20)
    _, _, prim = _prim(max(tmp_path.glob("out*")) / "model.glb")
    assert "extras" not in prim and "TANGENT" not in prim["attributes"]
    assert "quads" not in info
