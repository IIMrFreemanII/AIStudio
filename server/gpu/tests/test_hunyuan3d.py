"""Hunyuan3D 2.1's task spec and request checks, the 3D file writers (GLB, USDZ, the bundle) and the fake worker's
stand-in: what a client gets back from a 3D job, without the model."""

import json
import struct
import zipfile

import numpy as np
import pytest
from PIL import Image

from aistudio_gpu import mesh3d
from aistudio_gpu.tasks import TASKS, make_worker


class _QuietSink:
    def __init__(self):
        self.statuses, self.steps = [], []

    def status(self, text): self.statuses.append(text)
    def progress(self, step, total): self.steps.append((step, total))
    def preview(self, *a): pass
    def check(self): pass


def test_task_spec_defaults_and_limits():
    spec = TASKS["hunyuan3d"]
    assert (spec.kind, spec.family, spec.gpu) == ("model3d", "hunyuan3d", "L40S")
    assert spec.inputs == ("image",) and spec.models == ("hunyuan3d-21",)  # 2mv is an optional download
    assert spec.optional_inputs == ("mesh", "left", "back", "right")
    p = spec.normalize({})
    assert p["steps"] == 30 and p["guidance"] == 5.0 and p["resolution"] == 256 and p["faces"] == 40000
    assert p["texture"] is True and p["remove_background"] is True and p["texture_size"] == "2048"
    assert spec.normalize({"resolution": 300})["resolution"] == 288  # multiples of 32
    with pytest.raises(ValueError):
        spec.normalize({"texture_size": "1024"})
    with pytest.raises(ValueError):
        spec.normalize({"faces": 10})
    assert spec.price_per_second and spec.price_per_second > 0.000542  # the L40S plus its container


def test_download_catalog_has_the_weights():
    from aistudio_gpu.download import MODELS, expand

    assert expand(["hunyuan3d"]) == ["hunyuan3d-21", "hunyuan3d-2mv"]
    parts = MODELS["hunyuan3d-21"]["parts"]
    assert [p[2] for p in parts] == ["weights", "dinov2-giant"]
    assert all(len(p[1]) == 40 for p in parts)  # pinned commits
    mv = MODELS["hunyuan3d-2mv"]
    assert len(mv["revision"]) == 40 and "hunyuan3d-dit-v2-mv/model.fp16.safetensors" in mv["allow"]
    assert not any(a.endswith(".ckpt") for a in mv["allow"])  # one copy of the weights


def test_mv_config_points_2_0_targets_at_2_1():
    from aistudio_gpu.tasks.hunyuan3d import mv_config

    text = ("model:\n  target: hy3dgen.shapegen.models.Hunyuan3DDiT\n"
            "image_processor:\n  target: hy3dgen.shapegen.preprocessors.MVImageProcessorV2\n"
            "pipeline:\n  target: hy3dgen.shapegen.pipelines.Hunyuan3DDiTFlowMatchingPipeline\n")
    out = mv_config(text)
    assert "hy3dgen" not in out
    assert "hy3dshape.models.Hunyuan3DDiT" in out and "hy3dshape.preprocessors.MVImageProcessorV2" in out


def test_views_checked_and_ordered(tmp_path):
    from aistudio_gpu.tasks.hunyuan3d import check, views_in

    spec = TASKS["hunyuan3d"]
    pic = tmp_path / "front.png"
    pic.write_bytes(b"x")
    bad = tmp_path / "left.gif"
    bad.write_bytes(b"x")
    with pytest.raises(ValueError, match="left view"):
        check(spec, spec.normalize({}), {"image": pic, "left": bad})
    assert views_in({"image": pic, "right": pic, "left": pic}) == ["left", "right"]
    assert views_in({"image": pic}) == []


def test_request_checks(tmp_path):
    from aistudio_gpu.tasks.hunyuan3d import check

    spec = TASKS["hunyuan3d"]
    pic, glb = tmp_path / "a.png", tmp_path / "m.glb"
    with pytest.raises(ValueError, match="picture"):
        check(spec, spec.normalize({}), {})
    with pytest.raises(ValueError, match="texture"):
        check(spec, spec.normalize({"texture": False}), {"image": pic, "mesh": glb})
    with pytest.raises(ValueError, match="GLB"):
        check(spec, spec.normalize({}), {"image": pic, "mesh": tmp_path / "m.fbx"})
    check(spec, spec.normalize({}), {"image": pic, "mesh": glb})


def test_cut_out_keeps_transparency_and_calls_the_remover():
    from aistudio_gpu.tasks.hunyuan3d import cut_out

    calls = []

    def remover(img):
        calls.append(img.mode)
        out = img.convert("RGBA")
        out.putalpha(0)
        return out

    transparent = Image.new("RGBA", (8, 8), (255, 0, 0, 0))
    assert cut_out(transparent, remover, True) is not None and calls == []
    opaque = Image.new("RGB", (8, 8), (255, 0, 0))
    assert np.asarray(cut_out(opaque, remover, False))[..., 3].min() == 255 and calls == []
    assert np.asarray(cut_out(opaque, remover, True))[..., 3].max() == 0 and calls == ["RGB"]


def test_unify_splits_vertices_per_uv_and_flips_nothing():
    positions, faces, uvs, uv_faces = mesh3d.cube()
    verts, tris, gl_uvs, source = mesh3d.unify(positions, faces, uvs, uv_faces)
    assert len(verts) == 24 and len(tris) == 12  # 4 corners × 6 sides
    assert np.allclose(verts, positions[source])
    for k in range(3):  # each corner keeps its position and its UV
        assert np.allclose(verts[tris[:, k]], positions[faces[:, k]])
        assert np.allclose(gl_uvs[tris[:, k]], uvs[uv_faces[:, k]])


def test_smooth_normals_point_out_and_ignore_uv_seams():
    positions, faces, uvs, uv_faces = mesh3d.cube()
    verts, tris, _, _ = mesh3d.unify(positions, faces, uvs, uv_faces)
    normals = mesh3d.smooth_normals(verts, tris)
    assert np.allclose(np.linalg.norm(normals, axis=1), 1, atol=1e-5)
    assert (np.sum(normals * verts, axis=1) > 0).all()  # outward (the cube is centred)
    # The three copies of a corner made by the UV seams share one normal.
    corner = np.all(np.isclose(verts, positions[7]), axis=1)
    assert corner.sum() == 3 and np.allclose(normals[corner], normals[corner][0])
    assert np.allclose(normals[corner][0], np.ones(3) / np.sqrt(3), atol=1e-5)


def test_glb_layout_textured(tmp_path):
    positions, faces, uvs, uv_faces = mesh3d.cube(2.0)
    uvs_obj = uvs.copy()
    verts, tris, gl, _ = mesh3d.unify(positions, faces, uvs_obj, uv_faces)
    normals = mesh3d.smooth_normals(verts, tris)
    base = mesh3d.encode_jpeg(np.full((16, 16, 3), 200, np.uint8))
    mr = mesh3d.encode_jpeg(mesh3d.metal_rough_image(np.zeros((16, 16)), np.ones((16, 16))))
    path = tmp_path / "m.glb"
    mesh3d.write_glb(path, verts, tris, normals, gl, base, mr)
    gltf, blob = mesh3d.read_glb(path)
    prim = gltf["meshes"][0]["primitives"][0]
    assert set(prim["attributes"]) == {"POSITION", "NORMAL", "TEXCOORD_0"}
    acc = gltf["accessors"]
    assert acc[prim["attributes"]["POSITION"]]["count"] == 24 and acc[prim["indices"]]["count"] == 36
    assert acc[0]["min"] == [-1, -1, -1] and acc[0]["max"] == [1, 1, 1]
    for view in gltf["bufferViews"]:
        assert view["byteOffset"] % 4 == 0 and view["byteOffset"] + view["byteLength"] <= len(blob)
    pbr = gltf["materials"][0]["pbrMetallicRoughness"]
    assert "baseColorTexture" in pbr and "metallicRoughnessTexture" in pbr
    assert [im["mimeType"] for im in gltf["images"]] == ["image/jpeg", "image/jpeg"]
    view = gltf["bufferViews"][gltf["images"][0]["bufferView"]]
    assert blob[view["byteOffset"]:view["byteOffset"] + view["byteLength"]] == base
    idx_view = gltf["bufferViews"][acc[prim["indices"]]["bufferView"]]
    indices = np.frombuffer(blob, np.uint32, 36, idx_view["byteOffset"])
    assert np.array_equal(indices, tris.reshape(-1))


def test_glb_untextured_is_grey(tmp_path):
    positions, faces, _, _ = mesh3d.cube()
    normals = mesh3d.smooth_normals(positions, faces)
    path = tmp_path / "m.glb"
    mesh3d.write_glb(path, positions, faces, normals)
    gltf, _ = mesh3d.read_glb(path)
    assert "images" not in gltf and "TEXCOORD_0" not in gltf["meshes"][0]["primitives"][0]["attributes"]
    assert gltf["materials"][0]["pbrMetallicRoughness"]["baseColorFactor"][:3] == list(mesh3d.GRAY)


def test_glb_loads_in_trimesh(tmp_path):
    trimesh = pytest.importorskip("trimesh")
    bundle = mesh3d.export_model(tmp_path, *mesh3d.cube(), np.full((8, 8, 3), 0.5, np.float32),
                                 np.zeros((8, 8, 3), np.float32), np.ones((8, 8, 3), np.float32), b"png")
    assert bundle.exists()
    mesh = trimesh.load(tmp_path / "model.glb", force="mesh")
    assert len(mesh.faces) == 12 and np.allclose(mesh.extents, [1, 1, 1])


def test_export_flips_obj_uvs_to_gltf(tmp_path):
    positions, faces, uvs, uv_faces = mesh3d.cube()
    mesh3d.export_model(tmp_path, positions, faces, uvs, uv_faces, np.zeros((4, 4, 3), np.uint8))
    gltf, blob = mesh3d.read_glb(tmp_path / "model.glb")
    acc = gltf["accessors"][gltf["meshes"][0]["primitives"][0]["attributes"]["TEXCOORD_0"]]
    view = gltf["bufferViews"][acc["bufferView"]]
    gl = np.frombuffer(blob, np.float32, acc["count"] * 2, view["byteOffset"]).reshape(-1, 2)
    # Every OBJ UV (u, v) appears as (u, 1 - v).
    want = {(float(u), float(1 - v)) for u, v in uvs}
    assert {(float(u), float(v)) for u, v in gl} == want


def _usdz_entries(path):
    with zipfile.ZipFile(path) as z:
        infos = z.infolist()
        assert all(i.compress_type == zipfile.ZIP_STORED for i in infos)
        raw = path.read_bytes()
        offsets = []
        for i in infos:
            name_len, extra_len = struct.unpack_from("<HH", raw, i.header_offset + 26)
            offsets.append(i.header_offset + 30 + name_len + extra_len)
        return [i.filename for i in infos], offsets, z


def test_usdz_text_fallback_is_aligned(tmp_path):
    positions, faces, uvs, uv_faces = mesh3d.cube()
    verts, tris, gl, _ = mesh3d.unify(positions, faces, uvs, uv_faces)
    normals = mesh3d.smooth_normals(verts, tris)
    base = mesh3d.encode_jpeg(np.zeros((8, 8, 3), np.uint8))
    path = tmp_path / "m.usdz"
    assert mesh3d.write_usdz(path, verts, tris, normals, gl, base, base, prefer_usdc=False) == "usda"
    names, offsets, _ = _usdz_entries(path)
    assert names == ["model.usda", "base.jpg", "mr.jpg"]  # the root layer first
    assert all(o % 64 == 0 for o in offsets)
    with zipfile.ZipFile(path) as z:
        text = z.read("model.usda").decode()
    assert text.startswith("#usda 1.0") and 'upAxis = "Y"' in text and "@base.jpg@" in text
    assert text.count("(") > 24 and "faceVertexCounts = [3, 3" in text
    assert not (tmp_path / "m.usd-parts").exists()


def test_usdz_with_usd_core_opens(tmp_path):
    pytest.importorskip("pxr")
    from pxr import Usd, UsdGeom

    mesh3d.export_model(tmp_path, *mesh3d.cube(), np.full((8, 8, 3), 128, np.uint8), np.zeros((8, 8)),
                        np.ones((8, 8)), b"png")
    info = json.loads(zipfile.ZipFile(tmp_path / "model3d.zip").read("info.json"))
    assert info["usd"] == "usdc"
    stage = Usd.Stage.Open(str(tmp_path / "model.usdz"))
    mesh = UsdGeom.Mesh(stage.GetPrimAtPath("/Model/Mesh"))
    assert len(mesh.GetPointsAttr().Get()) == 24 and UsdGeom.GetStageUpAxis(stage) == "Y"
    names, offsets, _ = _usdz_entries(tmp_path / "model.usdz")
    assert names[0].endswith(".usdc") and "base.jpg" in names and all(o % 64 == 0 for o in offsets)


def _fake_run(tmp_path, monkeypatch, params, mesh=None, views=()):
    monkeypatch.setenv("AISTUDIO_FAKE_MODELS", "1")
    spec = TASKS["hunyuan3d"]
    pic = tmp_path / "chair.png"
    Image.new("RGB", (32, 32), (10, 200, 30)).save(pic)
    inputs = {"image": pic}
    if mesh is not None:
        inputs["mesh"] = mesh
    for view in views:
        inputs[view] = pic
    out = tmp_path / "out"
    out.mkdir(exist_ok=True)
    sink = _QuietSink()
    result = make_worker(spec.family).run(spec, spec.normalize(params), inputs, sink, out)
    return result, sink


def test_fake_worker_returns_a_textured_bundle(tmp_path, monkeypatch):
    out, sink = _fake_run(tmp_path, monkeypatch, {"steps": 3, "seed": 7})
    assert (out.kind, out.content_type, out.path.suffix) == ("model3d", "application/zip", ".zip")
    assert sink.steps == [(1, 3), (2, 3), (3, 3)]
    with zipfile.ZipFile(out.path) as z:
        assert sorted(z.namelist()) == sorted(mesh3d.BUNDLE_FILES)
        assert all(i.compress_type == zipfile.ZIP_STORED for i in z.infolist())
        info = json.loads(z.read("info.json"))
        assert info["textured"] and info["faces"] == 12 and info["seed"] == 7 and info["fake"]
        assert info["size"] == [1.0, 1.0, 1.0] and info["textureSize"] == 2048
        assert z.read("input.png").startswith(b"\x89PNG")
        assert z.read("model.glb")[:4] == b"glTF"


def test_fake_worker_untextured_and_from_a_mesh(tmp_path, monkeypatch):
    out, _ = _fake_run(tmp_path, monkeypatch, {"texture": False})
    info = json.loads(zipfile.ZipFile(out.path).read("info.json"))
    assert not info["textured"] and not info["fromMesh"]
    glb = tmp_path / "old.glb"
    glb.write_bytes(b"x" * 2000)  # the stand-in reads only its size: a 2 m cube
    out, sink = _fake_run(tmp_path, monkeypatch, {}, mesh=glb)
    info = json.loads(zipfile.ZipFile(out.path).read("info.json"))
    assert info["fromMesh"] and info["size"] == [2.0, 2.0, 2.0] and sink.steps == []
    with pytest.raises(ValueError, match="texture"):
        _fake_run(tmp_path, monkeypatch, {"texture": False}, mesh=glb)


def test_fake_worker_reports_the_views(tmp_path, monkeypatch):
    out, _ = _fake_run(tmp_path, monkeypatch, {"steps": 1}, views=("back", "left", "right"))
    info = json.loads(zipfile.ZipFile(out.path).read("info.json"))
    assert info["pictureViews"] == ["front", "left", "back", "right"] and info["shapeModel"] == "2mv"
    out, _ = _fake_run(tmp_path, monkeypatch, {"steps": 1})
    info = json.loads(zipfile.ZipFile(out.path).read("info.json"))
    assert info["pictureViews"] == ["front"] and info["shapeModel"] == "2.1"


def test_job_through_the_api_with_fake_models(tmp_path, monkeypatch):
    """A client's whole path: upload the picture, start the job, follow it, download the bundle."""
    import hashlib
    import io

    from fastapi.testclient import TestClient

    from aistudio_gpu.api import create_app
    from aistudio_gpu.files import FileStore
    from aistudio_gpu.jobs import JobManager
    from aistudio_gpu.local import LocalRunner
    from aistudio_gpu.wire import Kind, decode_all

    monkeypatch.setenv("AISTUDIO_FAKE_MODELS", "1")
    auth = {"Authorization": "Bearer " + "t" * 40}
    manager = JobManager(LocalRunner(tmp_path / "models"), FileStore(tmp_path / "uploads"), tmp_path / "results",
                         idle_seconds=120)
    buf = io.BytesIO()
    Image.new("RGB", (24, 24), (200, 40, 40)).save(buf, "PNG")
    data = buf.getvalue()
    name = hashlib.sha256(data).hexdigest() + ".png"
    with TestClient(create_app(manager, "t" * 40)) as client:
        task = {t["id"]: t for t in client.get("/v1/info", headers=auth).json()["tasks"]}["hunyuan3d"]
        assert task["kind"] == "model3d" and task["installed"] and task["optionalInputs"] == ["mesh", "left", "back", "right"]
        assert task["params"]["texture_size"]["choices"] == ["2048", "4096"]
        assert client.put(f"/v1/files/{name}", content=data,
                          headers={**auth, "Upload-Offset": "0"}).status_code in (200, 201)
        job = client.post("/v1/jobs", json={"task": "hunyuan3d", "params": {"steps": 2},
                                            "inputs": {"image": name}}, headers=auth).json()
        records = []
        with client.websocket_connect(f"/v1/jobs/{job['id']}/events?after=0", headers=auth) as ws:
            while True:
                try:
                    records += decode_all(ws.receive_bytes())
                except Exception:  # closed after the terminal record
                    break
        kinds = [r.kind for r in records]
        assert Kind.FINISHED in kinds and Kind.OUTPUT_READY in kinds
        ready = json.loads(next(r for r in records if r.kind == Kind.OUTPUT_READY).payload)
        assert ready["kind"] == "model3d" and ready["name"].endswith(".zip")
        res = client.get(f"/v1/jobs/{job['id']}/result", headers=auth)
        assert res.status_code == 200 and res.headers["content-type"].startswith("application/zip")
        with zipfile.ZipFile(io.BytesIO(res.content)) as z:
            assert sorted(z.namelist()) == sorted(mesh3d.BUNDLE_FILES)
            with Image.open(io.BytesIO(z.read("input.png"))) as cut:  # the picture, as RGBA
                assert cut.size == (24, 24) and cut.mode == "RGBA"


def test_hunyuan3d_falls_back_to_an_h100():
    """No free L40S (10+ minute queues were seen) → an H100, priced as one when the worker says it got one."""
    from aistudio_gpu.tasks import GPU_PRICES, TASKS, container_price

    spec = TASKS["hunyuan3d"]
    d = spec.describe(installed=True)
    assert d["gpu"] == "L40S" and d["fallbackGpu"] == "H100"
    assert spec.price_on("H100") == GPU_PRICES["H100"] + container_price("hunyuan3d")
