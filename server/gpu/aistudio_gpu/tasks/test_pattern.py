"""CPU test tasks: a moving gradient, with progress, previews, cancellation and an optional failure. They exercise
the whole job path (upload, events, result download) without a GPU or models."""

from __future__ import annotations

import math
import re
import time
from pathlib import Path

import numpy as np

from ..media import read_wav, tone, write_mp4, write_png, write_wav
from . import Output, TaskSpec


def pattern(width: int, height: int, t: float, seed: int) -> np.ndarray:
    y, x = np.mgrid[0:height, 0:width].astype(np.float32)
    phase = (seed % 97) / 97.0
    r = (x / max(width - 1, 1) + t + phase) % 1.0
    g = (y / max(height - 1, 1) + 0.5 * t) % 1.0
    b = np.full_like(r, 0.5 + 0.5 * np.sin(2 * np.pi * (t + phase)))
    return np.stack([r, g, b], axis=-1)


class TestPatternWorker:
    def load(self, models_root: Path, status) -> None:
        pass

    def run(self, task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
        steps = params["steps"]
        audio = task.kind == "audio"
        w, h = (0, 0) if audio else (params["width"], params["height"])
        sink.status("Sampling")
        for step in range(1, steps + 1):
            sink.check()
            time.sleep(params["step_seconds"])
            if params.get("fail_at") and step == params["fail_at"]:
                raise RuntimeError(f"test failure at step {step}")
            sink.progress(step, steps)
            if not audio:
                sink.preview(pattern(w, h, step / steps, params["seed"]), step, steps)
        sink.status("Encoding")
        if audio:
            return _audio(params["seconds"], params["sample_rate"], params["channels"], params["seed"], inputs,
                          out_dir)
        if task.kind == "video":
            n = params["length"]
            frames = np.stack([pattern(w, h, i / max(n, 1), params["seed"]) for i in range(n)])
            path = out_dir / "result.mp4"
            write_mp4(frames, path, fps=16)
            return Output(path, "video", "video/mp4")
        path = out_dir / "result.png"
        write_png(pattern(w, h, 0.0, params["seed"]), path)
        return Output(path, "image", "image/png")


def _animate(params: dict, inputs: dict[str, Path], out_dir: Path, fps: int = 24) -> Output:
    """The fake Wan-Animate (2: 24 fps; replacement: 30): the clip cut to start … start + seconds (the real worker's
    cut), re-timed to the model's rate at the clip's size, its first frame the picture, its sound kept when asked."""
    from PIL import Image

    from .wan_animate import cut_clip, read_frames

    FPS = fps

    clip = out_dir / "driving.mp4"
    has_audio = cut_clip(inputs["video"], clip, params["start"], params["seconds"])
    source, rate = read_frames(clip)
    h, w = source[0].shape[:2]
    n = max(1, int(len(source) / rate * FPS))
    frames = np.stack([source[min(len(source) - 1, round(i / FPS * rate))] for i in range(n)])
    frames[0] = np.asarray(Image.open(inputs["image"]).convert("RGB").resize((w, h)))
    path = out_dir / "result.mp4"
    keep = bool(params["keep_audio"] and has_audio)
    write_mp4(frames, path, fps=FPS, audio=clip if keep else None)
    return Output(path, "video", "video/mp4", extra={"frames": n, "width": w, "height": h, "fps": FPS,
                                                    "drivingFrames": len(source), "audio": keep})


# The talking tasks: their clip is as long as the speech, at the model's frame rate.
TALKING_FPS = {"wan22-s2v": 16, "longcat-avatar": 25, "infinitetalk": 25}


def _dub(inputs: dict[str, Path], seconds: float, out_dir: Path) -> Output:
    """The fake InfiniteTalk: the uploaded clip re-timed to 25 fps (its last frame held past its end), as long as the
    speech, with the speech muxed in."""
    import imageio_ffmpeg

    reader = imageio_ffmpeg.read_frames(str(inputs["video"]))
    meta = reader.__next__()
    w, h = meta["size"]
    source = [np.frombuffer(f, dtype=np.uint8).reshape(h, w, 3) for f in reader]
    if not source:
        raise ValueError("the clip has no frames")
    rate = float(meta.get("fps") or 16)
    n = max(1, math.ceil(seconds * 25))
    frames = np.stack([source[min(len(source) - 1, int(i / 25 * rate))] for i in range(n)])
    path = out_dir / "result.mp4"
    write_mp4(frames, path, fps=25, audio=inputs["audio"])
    return Output(path, "video", "video/mp4", extra={"frames": n, "width": w, "height": h,
                                                    "audioSeconds": round(seconds, 2), "sourceFrames": len(source)})


def _h3(task: TaskSpec, params: dict, inputs: dict[str, Path], out_dir: Path) -> Output:
    """The fake MiniMax H3: the real worker's checks, frame count (24 fps, 17·n + 5) and canvas; the first frame the
    start picture (or picture 1 of the references), the last the end picture; a 32 kHz stereo tone as its sound."""
    from PIL import Image

    from .minimax_h3 import FPS, SAMPLE_RATE, check, num_frames, target_size

    check(task, params, inputs)
    pictures = [k for k in ("image", "image1", "last_image") if k in inputs]
    first = Image.open(inputs[pictures[0]]).convert("RGB") if pictures else None
    h, w = target_size(params, first.size if first is not None else None)
    n = num_frames(params["seconds"])
    frames = np.empty((n, h, w, 3), dtype=np.uint8)  # uint8: a 15 s 768p clip in float would be gigabytes
    for i in range(n):
        frames[i] = (pattern(w, h, i / n, params["seed"]) * 255).astype(np.uint8)
    for name, index in (("image", 0), ("image1", 0), ("last_image", -1)):
        if name in inputs:
            frames[index] = np.asarray(Image.open(inputs[name]).convert("RGB").resize((w, h)), dtype=np.uint8)
    sound = out_dir / "sound.wav"
    write_wav(tone(n / FPS, SAMPLE_RATE, 2, params["seed"]), SAMPLE_RATE, sound)
    path = out_dir / "result.mp4"
    write_mp4(frames, path, fps=FPS, audio=sound)
    references = sum(1 for k in inputs if k.startswith(("image", "video", "audio")) and k not in ("image", "last_image"))
    videos = sorted(k for k in inputs if k.startswith("video"))
    return Output(path, "video", "video/mp4", extra={"frames": n, "width": w, "height": h, "seconds": n / FPS,
                                                    "sampleRate": SAMPLE_RATE, "audioChannels": 2,
                                                    "fast": params["fast"], "references": references,
                                                    "videos": videos, "distill": params.get("distill")})


class FakeModelWorker:
    """Stands in for a GPU model (``AISTUDIO_FAKE_MODELS=1``): the task's own parameters, steps, previews and output
    kind, from a test pattern on the CPU. Image-to-video starts from the uploaded image (and ends on ``last_image``),
    and an edit returns picture 1 tinted, so a client can check the upload arrived. Speech-to-video makes 16 frames per
    second of the uploaded audio (refusing more than ``max_seconds``), the first frame the uploaded picture, with the
    audio muxed in. For testing clients end to end without models."""

    def load(self, models_root: Path, status) -> None:
        pass

    def run(self, task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
        from PIL import Image

        if task.kind == "train":  # the real worker's dataset checks, then a tiny stand-in file
            from .training import read_dataset
            samples = read_dataset(inputs["dataset"])
            for step in range(1, 5):
                sink.check()
                sink.progress(step, 4)
            path = out_dir / "pytorch_lora_weights.safetensors"
            path.write_bytes(b"fake lora for " + str(len(samples)).encode() + b" pictures")
            return Output(path, "file", "application/octet-stream", extra={"pictures": len(samples), "steps": 4})
        if task.kind == "model3d":
            return _model3d(task, params, inputs, sink, out_dir)
        if task.id == "mv-adapter":
            return _mv_adapter(task, params, inputs, sink, out_dir)
        if task.family == "seedvr2":
            return _seedvr2(task, params, inputs, sink, out_dir)
        speech_seconds = None
        fps = TALKING_FPS.get(task.id, 16)
        if task.id in TALKING_FPS:  # as the real workers: the clip is as long as the audio, within its limit
            seconds = []
            for name in ("audio", "audio2"):
                if name in inputs:
                    samples, rate = read_wav(inputs[name])
                    seconds.append(samples.shape[1] / rate)
            speech_seconds = max(seconds)
            if speech_seconds > params["max_seconds"]:
                raise ValueError(f"the audio is {speech_seconds:.1f} s; at most {params['max_seconds']:g} s per clip")
        steps = params.get("steps") or 4
        sink.status("Sampling")
        for step in range(1, steps + 1):
            sink.check()
            time.sleep(0.02)
            sink.progress(step, steps)
            if task.kind != "audio":
                sink.preview(pattern(params.get("width") or 64, params.get("height") or 64, step / steps, params["seed"]),
                             step, steps)
        if task.kind == "audio":
            if task.id == "breeze-tts":  # the real worker's checks (text, a transcript with a reference)
                from .breeze import request
                request(params, inputs)
            # Each audio model's own rate and channels; length from its seconds (speech: from the text).
            rate, channels = {"music": (48000, 2), "sound": (44100, 2)}.get(task.family, (24000, 1))
            seconds = params.get("seconds") or min(10.0, max(1.0, len(params.get("text", "")) / 15))
            return _audio(seconds, rate, channels, params["seed"], inputs, out_dir)
        if task.family in ("h3-video", "h3-references"):
            return _h3(task, params, inputs, out_dir)
        if task.family == "h3-image":  # the real worker's checks (a prompt, pictures in order)
            from .minimax_h3_image import check
            check(task, params, inputs)
        if task.id == "infinitetalk":  # a dub: the uploaded clip's frames at 25 fps, as long as the speech
            return _dub(inputs, speech_seconds, out_dir)
        if task.id in ("wan-animate2", "wan-animate-replace"):  # the clip's cut, opening on the picture, with its sound
            return _animate(params, inputs, out_dir, fps=30 if task.id == "wan-animate-replace" else 24)
        w, h = params.get("width", 832), params.get("height", 480)  # tasks without a size: Wan's
        # LoRAs with a strength: the top row's brightness is their count / 4 (Wan pairs' low-noise files: the second
        # row's); a fine-tune (`model` other than base): the right-hand column turns white. So a client can check they
        # arrived. In video, 8-pixel bands.
        loras = sum(1 for k in inputs if re.fullmatch(r"lora\d", k) and params.get(f"{k}_strength", 1) != 0)
        pairs = sum(1 for k in inputs if re.fullmatch(r"lora\d_low", k))

        band = 1 if task.kind == "image" else 8  # video: 8-pixel bands, so they survive H.264

        def mark(image):
            if loras:
                image[:band] = loras / 4
            if pairs:
                image[band:2 * band] = pairs / 4
            if params.get("model") not in (None, "", "base"):
                image[:, -band:] = 1.0
            return image

        if task.kind == "image" and "image1" in inputs:
            # An edit: picture 1 at the asked size (0: its own), tinted red, with the bottom row's brightness the
            # number of pictures / 4, so a client can check the uploads arrived.
            first = Image.open(inputs["image1"]).convert("RGB")
            w, h = w or first.width, h or first.height
            image = np.asarray(first.resize((w, h)), dtype=np.float32) / 255.0
            image = image * np.array([0.5, 0.25, 0.25], dtype=np.float32) + np.array([0.5, 0, 0], dtype=np.float32)
            image[-1:] = sum(1 for k in ("image1", "image2", "image3", "image4") if k in inputs) / 4
            image = mark(image)
            path = out_dir / "result.png"
            write_png(image, path)
            return Output(path, "image", "image/png", extra={"loras": loras})
        if task.kind == "image":
            image = mark(pattern(w, h, 0.0, params["seed"]))
            path = out_dir / "result.png"
            write_png(image, path)
            return Output(path, "image", "image/png", extra={"loras": loras})
        n = params.get("length", 9) if speech_seconds is None else max(1, math.ceil(speech_seconds * fps))
        frames = np.stack([pattern(w, h, i / max(n, 1), params["seed"]) for i in range(n)])
        if "image" in inputs:
            start = Image.open(inputs["image"]).convert("RGB").resize((w, h))
            frames[0] = np.asarray(start, dtype=np.float32) / 255.0
        if "last_image" in inputs:  # the end frame, so a client can check it arrived
            end = Image.open(inputs["last_image"]).convert("RGB").resize((w, h))
            frames[-1] = np.asarray(end, dtype=np.float32) / 255.0
        frames = np.stack([mark(f) for f in frames])
        path = out_dir / "result.mp4"
        if speech_seconds is not None:
            write_mp4(frames, path, fps=fps, audio=inputs["audio"])
            return Output(path, "video", "video/mp4", extra={"frames": n, "width": w, "height": h,
                                                            "audioSeconds": round(speech_seconds, 2),
                                                            "speakers": 2 if "audio2" in inputs else 1})
        write_mp4(frames, path, fps=16)
        return Output(path, "video", "video/mp4")


def _audio(seconds: float, rate: int, channels: int, seed: int, inputs: dict[str, Path], out_dir: Path) -> Output:
    """The test tone; an uploaded ``reference`` clip is played first, so a client can check the upload arrived."""
    samples = tone(seconds, rate, channels, seed)
    if "reference" in inputs:
        ref, ref_rate = read_wav(inputs["reference"])
        if ref_rate == rate:
            ref = ref[:1].repeat(channels, axis=0) if ref.shape[0] != channels else ref
            samples = np.concatenate([ref, samples], axis=1)
    path = out_dir / "result.wav"
    write_wav(samples, rate, path)
    return Output(path, "audio", "audio/wav", extra={"sampleRate": rate, "channels": channels})


def _model3d(task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
    """A 3D job's stand-in: the real worker's checks, its steps, then a cube bundle (``mesh3d.export_model``) textured
    with the uploaded picture (grey without ``texture``), the picture as ``input.png``, the job's settings in
    ``info.json``. An uploaded ``mesh`` sets the cube's size (its file length in bytes / 1000, at least 0.5), so a
    client can check it arrived."""
    import io

    from PIL import Image

    from ..mesh3d import cube, export_model
    from .hunyuan3d import check, views_in

    check(task, params, inputs)
    views = views_in(inputs)
    steps = 0 if "mesh" in inputs else params["steps"]
    sink.status("Making the shape")
    for step in range(1, steps + 1):
        sink.check()
        time.sleep(0.01)
        sink.progress(step, steps)
    picture = Image.open(inputs["image"]).convert("RGBA")
    png = io.BytesIO()
    picture.save(png, "PNG")
    size = max(0.5, Path(inputs["mesh"]).stat().st_size / 1000) if "mesh" in inputs else 1.0
    positions, faces, uvs, uv_faces = cube(size)
    albedo = metallic = roughness = None
    info = {"seed": params["seed"], "steps": params["steps"], "facesTarget": params["faces"], "fromMesh": "mesh" in inputs,
            "pictureViews": ["front", *views], "shapeModel": None if "mesh" in inputs else ("2mv" if views else "2.1"),
            "fake": True}
    if params["texture"]:
        sink.status("Painting the views")
        side = 64
        albedo = np.asarray(picture.convert("RGB").resize((side, side)), np.uint8)
        metallic = np.zeros((side, side), np.uint8)
        roughness = np.full((side, side), 200, np.uint8)
        info["textureSize"] = int(params["texture_size"])
    sink.status("Saving the model")
    bundle = export_model(out_dir, positions, faces, uvs if albedo is not None else None,
                          uv_faces if albedo is not None else None, albedo, metallic, roughness,
                          picture_png=png.getvalue(), info=info)
    return Output(bundle, "model3d", "application/zip", extra=info)


def _mv_adapter(task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
    """MV-Adapter's stand-in: the real worker's checks and picture preparation (at the real 768 size), its steps, then
    the strip: one copy of the prepared picture per azimuth, each tinted differently, with the real worker's ``extra``
    keys plus ``fake``."""
    from PIL import Image

    from ..media import write_png
    from .mv_adapter import check, parse_azimuths, prepare_picture, strip

    check(task, params, inputs)
    azimuths = parse_azimuths(params["azimuths"])
    size, steps = int(params["size"]), params["steps"]
    sink.status("Preparing the picture")
    with Image.open(inputs["image"]) as picture:
        prepared = np.asarray(prepare_picture(picture, size), np.float32)
    sink.status("Drawing the views")
    for step in range(1, steps + 1):
        sink.check()
        time.sleep(0.005)
        sink.progress(step, steps)
    views = []
    for i in range(len(azimuths)):
        tint = np.array([1.0, 1.0, 1.0]) - 0.35 * np.roll(np.array([1.0, 0.0, 0.0]), i)  # a different channel dimmed
        views.append(Image.fromarray((prepared * tint * (1.0 - 0.05 * (i // 3))).clip(0, 255).astype(np.uint8)))
    path = out_dir / "views.png"
    write_png(np.asarray(strip(views, size)), path)
    return Output(path, "image", "image/png",
                  extra={"azimuths": azimuths, "viewSize": size, "steps": steps, "guidance": params["guidance"],
                         "sampleSeconds": 0.0, "fake": True})


def _seedvr2(task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
    """SeedVR2's stand-in: the real worker's checks and size rule; a picture is resized with Lanczos, a clip with
    ffmpeg's scale filter (every frame, the frame rate kept, the audio copied across). The real worker's ``extra``
    keys, gpu "fake", plus ``fake``."""
    import re
    import subprocess

    import imageio_ffmpeg
    from PIL import Image, ImageOps

    from .seedvr2 import IMAGE_MAX_LONG, VIDEO_MAX_LONG, check, probe_video, target_size

    check(task, params, inputs)
    which = "3b" if params["fast"] else "7b"
    extra = {"gpu": "fake", "model": which, "fast": params["fast"], "target": params["target"],
             "sampleSeconds": 0.0, "fake": True}
    sink.status("Upscaling 1/1")
    sink.check()
    if task.id == "upscale-image":
        with Image.open(inputs["image"]) as picture:
            picture = ImageOps.exif_transpose(picture)
            w, h = target_size(*picture.size, params["target"], IMAGE_MAX_LONG)
            path = out_dir / "upscaled.png"
            picture.convert("RGBA" if "A" in picture.getbands() else "RGB").resize((w, h), Image.Resampling.LANCZOS).save(path)
        sink.progress(1, 1)
        return Output(path, "image", "image/png", extra={**extra, "width": w, "height": h})
    info = probe_video(inputs["video"])
    w, h = target_size(info["width"], info["height"], params["target"], VIDEO_MAX_LONG)
    ffmpeg = imageio_ffmpeg.get_ffmpeg_exe()
    path = out_dir / "upscaled.mp4"
    for audio in (["-c:a", "copy"], ["-c:a", "aac", "-b:a", "192k"]):  # copy first, as the real worker
        cmd = [ffmpeg, "-y", "-v", "error", "-i", str(inputs["video"]), "-map", "0:v:0", "-map", "0:a:0?",
               "-vf", f"scale={w}:{h}:flags=lanczos", "-c:v", "libx264", "-crf", "20", "-preset", "veryfast",
               "-pix_fmt", "yuv420p", *audio, "-movflags", "+faststart", str(path)]
        done = subprocess.run(cmd, capture_output=True, text=True)
        if done.returncode == 0:
            break
    else:
        raise RuntimeError(f"ffmpeg could not scale the video: {done.stderr.strip()[-600:]}")
    stats = subprocess.run([ffmpeg, "-v", "info", "-i", str(path), "-map", "0:v:0", "-c", "copy", "-f", "null", "-"],
                           capture_output=True, text=True).stderr
    frames = int(re.findall(r"frame=\s*(\d+)", stats)[-1])  # the packets of the result: one per frame
    sink.progress(1, 1)
    return Output(path, "video", "video/mp4",
                  extra={**extra, "width": w, "height": h, "frames": frames, "fps": info["fps"],
                         "seconds": round(frames / info["fps"], 3), "audio": info["audio"]})
