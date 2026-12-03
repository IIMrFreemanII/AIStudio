"""SeedVR2's size rule, batching and chunk plan, input checks, task specs and the fake worker for both tasks. The
real worker needs the library and a GPU (checked on Modal); everything here runs without either."""

import ast
import hashlib
import io
import json
import re
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aistudio_gpu import download
from aistudio_gpu.tasks import CONTAINERS, SEEDVR2_FALLBACKS, TASKS, make_worker
from aistudio_gpu.tasks.seedvr2 import (IMAGE_MAX_LONG, VIDEO_MAX_LONG, batch_frames, check, chunk_batches,
                                        chunk_plan, overlap_for, probe_video, target_size)

SERVER = Path(__file__).resolve().parent.parent


class _QuietSink:
    def __init__(self):
        self.statuses, self.steps = [], []

    def status(self, text): self.statuses.append(text)
    def progress(self, step, total): self.steps.append((step, total))
    def preview(self, *a): pass
    def check(self): pass


def _ffmpeg():
    import imageio_ffmpeg

    return imageio_ffmpeg.get_ffmpeg_exe()


def _clip(path, seconds=1.0, fps=12, size=(64, 48), audio=True):
    """A tiny H.264 clip (``size`` is width × height): its frames count up in brightness, with a tone."""
    from aistudio_gpu.media import tone, write_mp4, write_wav

    n = round(seconds * fps)
    frames = np.zeros((n, size[1], size[0], 3), np.float32)
    frames += (np.arange(n, dtype=np.float32) / n)[:, None, None, None]
    sound = None
    if audio:
        sound = path.with_suffix(".wav")
        write_wav(tone(seconds, 16000, 1, 3), 16000, sound)
    write_mp4(frames, path, fps=fps, audio=sound)
    return path


def _frame_count(path) -> int:
    import imageio_ffmpeg

    reader = imageio_ffmpeg.read_frames(str(path))
    next(reader)
    return sum(1 for _ in reader)


# --- the size rule -------------------------------------------------------------------------------------------------

def test_target_size_2x_and_4x():
    assert target_size(1280, 720, "2x", IMAGE_MAX_LONG) == (2560, 1440)
    assert target_size(1000, 500, "4x", IMAGE_MAX_LONG) == (4000, 2000)
    assert target_size(721, 481, "2x", IMAGE_MAX_LONG) == (1442, 962)  # odd sides double to even ones


def test_target_size_is_clamped_to_the_long_edge_cap():
    assert target_size(1920, 1080, "2x", IMAGE_MAX_LONG) == (3840, 2160)
    assert target_size(1920, 1080, "4x", IMAGE_MAX_LONG) == (4096, 2304)  # 7680 clamped to 4096
    assert target_size(1920, 1080, "4x", VIDEO_MAX_LONG) == (3840, 2160)  # a clip's cap is 3840
    assert target_size(3000, 2000, "2x", IMAGE_MAX_LONG) == (4096, 2730)
    assert target_size(1080, 1920, "4x", IMAGE_MAX_LONG) == (2304, 4096)  # portrait


def test_target_size_4k_for_landscape_portrait_square_and_odd_sizes():
    assert target_size(1280, 720, "4k", IMAGE_MAX_LONG) == (3840, 2160)
    assert target_size(720, 1280, "4k", IMAGE_MAX_LONG) == (2160, 3840)
    assert target_size(1000, 1000, "4k", IMAGE_MAX_LONG) == (3840, 3840)
    assert target_size(1001, 667, "4k", VIDEO_MAX_LONG) == (3840, 2558)
    assert target_size(667, 1001, "4k", VIDEO_MAX_LONG) == (2558, 3840)
    assert target_size(100, 50, "4k", IMAGE_MAX_LONG) == (3840, 1920)


def test_target_size_keeps_the_aspect_with_even_sides():
    for width, height in [(1, 1), (7, 5), (333, 1000), (1919, 1081), (640, 480), (2999, 1500), (256, 3001)]:
        for target in ("2x", "4x", "4k"):
            for cap in (IMAGE_MAX_LONG, VIDEO_MAX_LONG):
                try:
                    w, h = target_size(width, height, target, cap)
                except ValueError:
                    continue
                assert w % 2 == 0 and h % 2 == 0 and max(w, h) <= cap and max(w, h) > max(width, height)
                assert (w >= h) == (width >= height) or width == height
                short = min(w, h)
                assert abs(w / h - width / height) <= (2 / short) * max(w / h, width / height) + 1e-9


def test_target_size_refuses_an_input_that_is_already_big_enough():
    for args in [(3840, 2160, "4k", IMAGE_MAX_LONG), (4096, 2000, "2x", IMAGE_MAX_LONG),
                 (3840, 2160, "2x", VIDEO_MAX_LONG), (2160, 3840, "4x", VIDEO_MAX_LONG),
                 (5000, 100, "4k", IMAGE_MAX_LONG)]:
        with pytest.raises(ValueError, match="already at least that size"):
            target_size(*args)
    assert target_size(3839, 2160, "4k", VIDEO_MAX_LONG) == (3840, 2160)  # one pixel short still upscales
    with pytest.raises(ValueError, match="target must be"):
        target_size(100, 100, "8k", IMAGE_MAX_LONG)


# --- batching ------------------------------------------------------------------------------------------------------

def test_batch_frames_snaps_down_to_4n_plus_1():
    assert [batch_frames(n) for n in (0, 1, 2, 3, 4, 5, 8, 9, 21, 22, 24, 25, 80, 81)] == \
           [1, 1, 1, 1, 1, 5, 5, 9, 21, 21, 21, 25, 77, 81]
    assert all(batch_frames(n) % 4 == 1 for n in range(1, 120))


def test_overlap_and_chunk_batches():
    assert [overlap_for(b) for b in (1, 5, 9, 21, 81)] == [0, 0, 4, 4, 4]
    assert chunk_batches(21, 1920, 1080) == 4 and chunk_batches(21, 3840, 2160) == 4  # capped at four batches
    assert chunk_batches(81, 3840, 2160) == 1  # 77 new frames of 4K are already ≈ 3.8 GB
    assert chunk_batches(81, 1280, 720) == 4
    assert 1 <= chunk_batches(81, 7680, 4320) <= 4


def test_chunk_plan_covers_the_clip_in_whole_batches():
    # 21-frame batches share 4: 17 new frames each; two per chunk = 34; the first chunk takes the context's 4 as well.
    assert chunk_plan(100, 21, 2) == [(0, 38), (38, 34), (72, 28)]
    assert chunk_plan(38, 21, 2) == [(0, 38)] and chunk_plan(39, 21, 2) == [(0, 38), (38, 1)]
    assert chunk_plan(10, 21, 4) == [(0, 10)] and chunk_plan(0, 21, 4) == []
    assert chunk_plan(20, 5, 4) == [(0, 20)]  # 5-frame batches don't overlap
    for total, batch, per in [(900, 21, 4), (901, 81, 1), (7, 9, 3), (333, 33, 2)]:
        plan = chunk_plan(total, batch, per)
        assert plan[0][0] == 0 and sum(n for _, n in plan) == total
        assert all(start + n == nxt for (start, n), (nxt, _) in zip(plan, plan[1:]))
        step = batch - overlap_for(batch)
        # a later chunk is its context plus whole batches: context + per × step = batch + (per − 1) × step
        assert all(n == per * step for _, n in plan[1:-1])
        assert plan[0][1] == min(total, per * step + overlap_for(batch))


# --- inputs --------------------------------------------------------------------------------------------------------

def test_probe_video(tmp_path):
    info = probe_video(_clip(tmp_path / "a.mp4", seconds=1.0, fps=12, size=(64, 48)))
    assert (info["width"], info["height"], info["fps"], info["audio"]) == (64, 48, 12.0, True)
    assert info["seconds"] == pytest.approx(1.0, abs=0.1)
    assert probe_video(_clip(tmp_path / "b.mp4", audio=False))["audio"] is False
    (tmp_path / "junk.mp4").write_bytes(b"not a video")
    with pytest.raises(ValueError, match="no video"):
        probe_video(tmp_path / "junk.mp4")


def test_check_picture(tmp_path):
    spec = TASKS["upscale-image"]
    params = spec.normalize({})
    with pytest.raises(ValueError, match="needs a picture"):
        check(spec, params, {})
    with pytest.raises(ValueError, match="PNG, JPEG or WebP"):
        check(spec, params, {"image": tmp_path / "a.gif"})
    with pytest.raises(ValueError, match="can't be read"):
        check(spec, params, {"image": tmp_path / "missing.png"})
    big = tmp_path / "big.png"
    Image.new("RGB", (4100, 8), (1, 2, 3)).save(big)
    with pytest.raises(ValueError, match="already at least that size"):
        check(spec, params, {"image": big})
    small = tmp_path / "small.png"
    Image.new("RGB", (40, 30), (1, 2, 3)).save(small)
    check(spec, params, {"image": small})


def test_check_video(tmp_path):
    spec = TASKS["upscale-video"]
    params = spec.normalize({})
    with pytest.raises(ValueError, match="needs a video"):
        check(spec, params, {})
    for name in ("a.avi", "a.mkv", "a.gif"):
        with pytest.raises(ValueError, match="MP4, MOV, M4V or WebM"):
            check(spec, params, {"video": tmp_path / name})
    check(spec, params, {"video": _clip(tmp_path / "ok.mp4")})
    long = _clip(tmp_path / "long.mp4", seconds=31, fps=12, size=(32, 32), audio=False)
    with pytest.raises(ValueError, match=r"at most 30 s"):
        check(spec, params, {"video": long})
    check(spec, params, {"video": _clip(tmp_path / "edge.mp4", seconds=30, fps=12, size=(32, 32), audio=False)})
    with pytest.raises(ValueError, match="already at least that size"):
        check(spec, params, {"video": _clip(tmp_path / "wide.mp4", seconds=0.5, size=(3840, 16), audio=False)})


# --- registration ----------------------------------------------------------------------------------------------------

def test_task_specs():
    for task_id, kind, inputs in (("upscale-image", "image", ("image",)), ("upscale-video", "video", ("video",))):
        spec = TASKS[task_id]
        assert (spec.kind, spec.family, spec.gpu) == (kind, "seedvr2", "H100")
        assert spec.inputs == inputs and spec.optional_inputs == () and spec.models == ("seedvr2",)
        assert spec.fallback_gpus == SEEDVR2_FALLBACKS == ("H200",)
        assert spec.price_per_second > 0 and spec.price_on("H200") > spec.price_per_second
        assert spec.normalize({}) == {"seed": 0, "fast": True, "target": "4k", "color": "lab", "batch": 21,
                                     "tile": 1024}
        assert spec.normalize({"target": "2X", "fast": "false", "color": "wavelet_adaptive", "batch": 81}) == \
            {"seed": 0, "fast": False, "target": "2x", "color": "wavelet_adaptive", "batch": 81, "tile": 1024}
        for bad in ({"target": "8k"}, {"color": "ycbcr"}, {"batch": 0}, {"batch": 82}, {"tile": -1}, {"tile": 4097}, {"seed": -1}, {"steps": 4}):
            with pytest.raises(ValueError):
                spec.normalize(bad)
        info = spec.describe(True)
        assert info["fallbackGpu"] == "H200" and info["fallbackPricePerSecond"] == spec.price_on("H200")
        assert info["params"]["target"]["choices"] == ["2x", "4x", "4k"]
        assert info["params"]["color"]["choices"] == ["lab", "wavelet", "wavelet_adaptive", "hsv", "adain", "none"]
    assert CONTAINERS["seedvr2"] == (32768, 131072, 4)
    assert TASKS["upscale-image"].price_per_second == TASKS["upscale-video"].price_per_second


def test_download_entry():
    spec = download.MODELS["seedvr2"]
    assert spec["repo"] == "numz/SeedVR2_comfyUI"
    assert spec["revision"] == "09ced71023636e9bc8cdf9cdecfb2625d1e691e8"
    assert spec["allow"] == ["seedvr2_ema_3b_fp16.safetensors", "seedvr2_ema_7b_fp16.safetensors",
                             "ema_vae_fp16.safetensors"]
    assert download.GROUPS["seedvr2"] == ["seedvr2"]
    assert download.expand(["seedvr2"]) == ["seedvr2"]
    from aistudio_gpu.tasks.seedvr2 import DIT_FILES, VAE_FILE

    assert [*DIT_FILES.values(), VAE_FILE] == spec["allow"]  # the worker loads exactly the downloaded files


def test_modal_files_name_the_class_the_commit_and_both_tasks():
    check_source = (SERVER / "modal_check.py").read_text()
    classes = next(ast.literal_eval(node.value) for node in ast.parse(check_source).body
                   if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", "") == "CLASSES")
    assert classes["upscale-image"] == classes["upscale-video"] == "SeedVR2"
    assert "--input video=clip.mp4" in check_source and "--input image=photo.png" in check_source
    app = (SERVER / "modal_app.py").read_text()
    ast.parse(app)
    assert 'SEEDVR2_COMMIT = "4490bd1f482e026674543386bb2a4d176da245b9"' in app
    assert '"seedvr2": SeedVR2' in app and "class SeedVR2:" in app
    assert re.search(r'"AISTUDIO_SEEDVR2_REPO": SEEDVR2, "PYTHONPATH": SEEDVR2', app)


# --- the fake worker -------------------------------------------------------------------------------------------------

def _fake_run(tmp_path, monkeypatch, task_id, inputs, params=None):
    monkeypatch.setenv("AISTUDIO_FAKE_MODELS", "1")
    spec = TASKS[task_id]
    out = tmp_path / "out"
    out.mkdir(exist_ok=True)
    sink = _QuietSink()
    return make_worker(spec.family).run(spec, spec.normalize(params or {}), inputs, sink, out), sink


def test_fake_image_is_resized_to_the_target(tmp_path, monkeypatch):
    pic = tmp_path / "photo.png"
    Image.new("RGB", (40, 30), (200, 30, 30)).save(pic)
    for target, expected in (("4x", (160, 120)), ("2x", (80, 60)), ("4k", (3840, 2880))):
        out, sink = _fake_run(tmp_path, monkeypatch, "upscale-image", {"image": pic},
                              {"target": target, "fast": False})
        assert (out.kind, out.content_type, out.path.name) == ("image", "image/png", "upscaled.png")
        assert expected == target_size(40, 30, target, IMAGE_MAX_LONG)
        with Image.open(out.path) as result:
            assert result.size == expected
            assert np.asarray(result.convert("RGB")).reshape(-1, 3).mean(axis=0) == pytest.approx((200, 30, 30), abs=2)
        assert out.extra == {"gpu": "fake", "model": "7b", "fast": False, "target": target, "sampleSeconds": 0.0,
                             "fake": True, "width": expected[0], "height": expected[1]}
        assert sink.statuses and sink.steps == [(1, 1)]


def test_fake_image_keeps_transparency_and_refuses_what_check_refuses(tmp_path, monkeypatch):
    pic = tmp_path / "cutout.png"
    Image.new("RGBA", (20, 10), (255, 0, 0, 0)).save(pic)
    out, _ = _fake_run(tmp_path, monkeypatch, "upscale-image", {"image": pic}, {"target": "2x"})
    with Image.open(out.path) as result:
        assert result.mode == "RGBA" and result.size == (40, 20) and result.getpixel((5, 5))[3] == 0
    with pytest.raises(ValueError, match="needs a picture"):
        _fake_run(tmp_path, monkeypatch, "upscale-image", {})
    with pytest.raises(ValueError, match="PNG, JPEG or WebP"):
        _fake_run(tmp_path, monkeypatch, "upscale-image", {"image": tmp_path / "a.bmp"})


def test_fake_video_keeps_fps_frames_and_audio(tmp_path, monkeypatch):
    clip = _clip(tmp_path / "clip.mp4", seconds=1.0, fps=12, size=(64, 48))
    out, sink = _fake_run(tmp_path, monkeypatch, "upscale-video", {"video": clip}, {"target": "2x"})
    assert (out.kind, out.content_type, out.path.name) == ("video", "video/mp4", "upscaled.mp4")
    expected = target_size(64, 48, "2x", VIDEO_MAX_LONG)
    assert expected == (128, 96)
    info = probe_video(out.path)
    assert (info["width"], info["height"]) == expected and info["fps"] == 12.0 and info["audio"] is True
    assert _frame_count(out.path) == _frame_count(clip) == 12
    assert out.extra == {"gpu": "fake", "model": "3b", "fast": True, "target": "2x", "sampleSeconds": 0.0,
                         "fake": True, "width": 128, "height": 96, "frames": 12, "fps": 12.0, "seconds": 1.0,
                         "audio": True}
    assert sink.steps == [(1, 1)]


def test_fake_video_without_sound_and_at_4k(tmp_path, monkeypatch):
    clip = _clip(tmp_path / "quiet.mp4", seconds=0.5, fps=10, size=(96, 54), audio=False)
    out, _ = _fake_run(tmp_path, monkeypatch, "upscale-video", {"video": clip}, {"fast": False})
    assert (out.extra["width"], out.extra["height"]) == (3840, 2160) == target_size(96, 54, "4k", VIDEO_MAX_LONG)
    assert (out.extra["frames"], out.extra["fps"], out.extra["audio"], out.extra["model"]) == (5, 10.0, False, "7b")
    info = probe_video(out.path)
    assert (info["width"], info["height"], info["audio"]) == (3840, 2160, False)
    with pytest.raises(ValueError, match="at most 30 s"):
        _fake_run(tmp_path, monkeypatch, "upscale-video",
                  {"video": _clip(tmp_path / "long.mp4", seconds=31, fps=12, size=(32, 32), audio=False)})


def test_image_job_through_the_api_with_fake_models(tmp_path, monkeypatch):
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
    Image.new("RGB", (30, 20), (10, 120, 240)).save(buf, "PNG")
    data = buf.getvalue()
    name = hashlib.sha256(data).hexdigest() + ".png"
    with TestClient(create_app(manager, "t" * 40)) as client:
        tasks = {t["id"]: t for t in client.get("/v1/info", headers=auth).json()["tasks"]}
        assert tasks["upscale-image"]["kind"] == "image" and tasks["upscale-video"]["kind"] == "video"
        assert tasks["upscale-video"]["inputs"] == ["video"] and tasks["upscale-image"]["installed"]
        assert tasks["upscale-image"]["gpu"] == "H100"
        assert client.put(f"/v1/files/{name}", content=data,
                          headers={**auth, "Upload-Offset": "0"}).status_code in (200, 201)
        job = client.post("/v1/jobs", json={"task": "upscale-image", "params": {"target": "4x"},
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
        with Image.open(io.BytesIO(res.content)) as result:
            assert result.size == (120, 80)
