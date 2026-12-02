"""MV-Adapter's task spec, azimuth parsing, picture preparation and the fake worker's strip."""

import hashlib
import io
import json

import numpy as np
import pytest
from PIL import Image

from aistudio_gpu.tasks import TASKS, make_worker
from aistudio_gpu.tasks.mv_adapter import check, parse_azimuths, prepare_picture, strip, with_alpha


class _QuietSink:
    def __init__(self):
        self.statuses, self.steps = [], []

    def status(self, text): self.statuses.append(text)
    def progress(self, step, total): self.steps.append((step, total))
    def preview(self, *a): pass
    def check(self): pass


def _object_on_white(width=200, height=100, box=(50, 20, 150, 80), colour=(200, 30, 30)):
    pic = np.full((height, width, 3), 255, np.uint8)
    x0, y0, x1, y1 = box
    pic[y0:y1, x0:x1] = colour
    return Image.fromarray(pic)


def test_task_spec_defaults_and_limits():
    spec = TASKS["mv-adapter"]
    assert (spec.kind, spec.family, spec.gpu) == ("image", "mv-adapter", "L40S")
    assert spec.inputs == ("image",) and spec.models == ("mv-adapter", "sdxl") and spec.optional_inputs == ()
    assert spec.price_per_second > 0
    p = spec.normalize({})
    assert p == {"seed": 0, "steps": 50, "guidance": 3.0, "reference_scale": 1.0, "prompt": "high quality",
                 "negative": "watermark, ugly, deformed, noisy, blurry, low contrast", "azimuths": "0,90,180,270",
                 "size": "768"}
    for bad in ({"steps": 0}, {"steps": 101}, {"guidance": -1}, {"guidance": 16}, {"reference_scale": 2.5},
                {"size": "512"}):
        with pytest.raises(ValueError):
            spec.normalize(bad)
    assert spec.normalize({"steps": 1, "guidance": 0, "reference_scale": 2})["steps"] == 1


def test_parse_azimuths():
    assert parse_azimuths("0,90,180,270") == [0, 90, 180, 270]
    assert parse_azimuths(" 270 , 0 ,45") == [270, 0, 45]
    assert parse_azimuths("359") == [359]
    assert parse_azimuths("0,45,90,180,270,315") == [0, 45, 90, 180, 270, 315]
    for bad, why in (("", "at least one"), (" , ", "at least one"), ("0,45,90,135,180,225,270", "at most 6"),
                     ("0,90,0", "twice"), ("360", "outside"), ("-5", "outside"), ("0,abc", "not a whole number"),
                     ("0,,90", "not a whole number"), ("1.5", "not a whole number")):
        with pytest.raises(ValueError, match=why):
            parse_azimuths(bad)


def test_check_needs_a_picture_and_good_azimuths(tmp_path):
    spec = TASKS["mv-adapter"]
    with pytest.raises(ValueError, match="needs a picture"):
        check(spec, spec.normalize({}), {})
    with pytest.raises(ValueError, match="PNG, JPEG or WebP"):
        check(spec, spec.normalize({}), {"image": tmp_path / "a.gif"})
    with pytest.raises(ValueError, match="twice"):
        check(spec, spec.normalize({"azimuths": "0,0"}), {"image": tmp_path / "a.png"})
    check(spec, spec.normalize({}), {"image": tmp_path / "a.png"})


def test_white_background_becomes_an_alpha_mask():
    rgba = with_alpha(_object_on_white())
    assert rgba.shape == (100, 200, 4)
    assert rgba[50, 100, 3] == 255 and rgba[5, 5, 3] == 0
    assert int((rgba[..., 3] > 0).sum()) == 100 * 60


def test_transparency_is_used_as_it_is():
    pic = np.zeros((40, 40, 4), np.uint8)
    pic[10:30, 10:30] = (255, 255, 255, 255)  # a white object: kept, since the picture has its own alpha
    rgba = with_alpha(Image.fromarray(pic))
    assert rgba[20, 20, 3] == 255 and rgba[0, 0, 3] == 0


def test_prepare_picture_centres_the_object_at_90_percent():
    out = prepare_picture(_object_on_white(), 768)  # a 100 x 60 object: wider than tall
    assert out.size == (768, 768) and out.mode == "RGB"
    a = np.asarray(out).astype(int)
    grey = np.abs(a - 128).max(axis=-1) <= 1  # the 0.5 background
    ys, xs = np.where(~grey)
    assert xs.max() - xs.min() + 1 == pytest.approx(768 * 0.9, abs=16)  # the longer side is ~90 % of the canvas
    assert (xs.min() + xs.max()) / 2 == pytest.approx(383.5, abs=3) and (ys.min() + ys.max()) / 2 == pytest.approx(383.5, abs=3)
    tall = prepare_picture(_object_on_white(100, 200, (30, 20, 70, 180)), 768)  # taller than wide
    ys = np.where(np.abs(np.asarray(tall).astype(int) - 128).max(axis=-1) > 1)[0]
    assert ys.max() - ys.min() + 1 == pytest.approx(768 * 0.9, abs=16)


def test_prepare_picture_rejects_an_empty_picture():
    with pytest.raises(ValueError, match="no object"):
        prepare_picture(Image.new("RGB", (30, 30), (255, 255, 255)), 768)


def test_strip_puts_views_left_to_right():
    views = [Image.new("RGB", (8, 8), c) for c in ((255, 0, 0), (0, 255, 0), (0, 0, 255))]
    sheet = strip(views, 8)
    assert sheet.size == (24, 8)
    assert [sheet.getpixel((i * 8 + 4, 4)) for i in range(3)] == [(255, 0, 0), (0, 255, 0), (0, 0, 255)]


def _fake_run(tmp_path, monkeypatch, params):
    monkeypatch.setenv("AISTUDIO_FAKE_MODELS", "1")
    spec = TASKS["mv-adapter"]
    pic = tmp_path / "chair.png"
    _object_on_white().save(pic)
    out = tmp_path / "out"
    out.mkdir(exist_ok=True)
    sink = _QuietSink()
    return make_worker(spec.family).run(spec, spec.normalize(params), {"image": pic}, sink, out), sink


def test_fake_worker_returns_a_strip(tmp_path, monkeypatch):
    out, sink = _fake_run(tmp_path, monkeypatch, {"steps": 3, "azimuths": "0,90,180", "seed": 4})
    assert (out.kind, out.content_type, out.path.suffix) == ("image", "image/png", ".png")
    assert sink.steps == [(1, 3), (2, 3), (3, 3)]
    assert out.extra["azimuths"] == [0, 90, 180] and out.extra["viewSize"] == 768
    assert out.extra["steps"] == 3 and out.extra["guidance"] == 3.0 and out.extra["fake"] is True
    assert "sampleSeconds" in out.extra
    with Image.open(out.path) as sheet:
        assert sheet.size == (3 * 768, 768)
        views = [np.asarray(sheet.convert("RGB"))[:, i * 768:(i + 1) * 768].reshape(-1, 3).mean(axis=0) for i in range(3)]
    assert len({tuple(np.round(v, 1)) for v in views}) == 3  # each view tinted differently


def test_fake_worker_default_is_four_views_and_refuses_bad_azimuths(tmp_path, monkeypatch):
    out, _ = _fake_run(tmp_path, monkeypatch, {"steps": 1})
    with Image.open(out.path) as sheet:
        assert sheet.size == (4 * 768, 768)
    assert out.extra["azimuths"] == [0, 90, 180, 270]
    with pytest.raises(ValueError, match="twice"):
        _fake_run(tmp_path, monkeypatch, {"steps": 1, "azimuths": "90,90"})


def test_job_through_the_api_with_fake_models(tmp_path, monkeypatch):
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
    _object_on_white().save(buf, "PNG")
    data = buf.getvalue()
    name = hashlib.sha256(data).hexdigest() + ".png"
    with TestClient(create_app(manager, "t" * 40)) as client:
        task = {t["id"]: t for t in client.get("/v1/info", headers=auth).json()["tasks"]}["mv-adapter"]
        assert task["kind"] == "image" and task["installed"] and task["inputs"] == ["image"]
        assert task["gpu"] == "L40S" and task["params"]["azimuths"]["default"] == "0,90,180,270"
        assert task["params"]["size"]["choices"] == ["768"]
        assert client.put(f"/v1/files/{name}", content=data,
                          headers={**auth, "Upload-Offset": "0"}).status_code in (200, 201)
        job = client.post("/v1/jobs", json={"task": "mv-adapter", "params": {"steps": 2, "azimuths": "0,180"},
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
        assert ready["kind"] == "image"
        res = client.get(f"/v1/jobs/{job['id']}/result", headers=auth)
        assert res.status_code == 200
        with Image.open(io.BytesIO(res.content)) as sheet:
            assert sheet.size == (2 * 768, 768)
