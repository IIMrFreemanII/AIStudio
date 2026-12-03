"""SeedVR2 (ByteDance, Apache-2.0): one-step diffusion upscaling of a picture or a video clip, up to 4K.

The code is the ComfyUI node's standalone library (github.com/numz/ComfyUI-SeedVR2_VideoUpscaler v2.5.24 at the commit
pinned in ``modal_app.py``): its ``src.*`` modules are imported from the checkout (``AISTUDIO_SEEDVR2_REPO``); the
repo's top-level ``__init__.py`` (the ComfyUI node registration) never is. ``_process`` is this file's own
``inference_cli._process_frames_core``: the same four phases (VAE encode all batches → DiT upscale all → VAE decode all
→ colour correction and assembly), with an explicit configuration instead of argparse.

**Residency.** Both DiTs (3B ``fast``, 7B quality) and the VAE stay on the GPU between jobs (≈ 24 GB), the user's rule:
no per-job swapping. The library's model cache (``cache_model``, keyed by id: ``seedvr2_3b`` / ``seedvr2_7b``) keeps the
models, but its cleanup after each phase moves a cached model to its *offload device*, and the CLI's "none" means the
CPU as soon as caching is on (``cleanup_dit`` / ``cleanup_vae``: ``offload_target is None → cpu``). So the offload
device is set to the inference device itself (``cuda:0``): the move is then a no-op, the weights materialise straight
on the GPU, and only activations between phases (``tensor_offload_device``) go to the CPU. Each DiT has its own
generation context and runner (as the CLI's ``runner_cache``) and its own VAE copy (0.5 GB): a runner that picks up an
already-cached VAE skips the step that sets the VAE's dtype in its config (``_setup_vae_model``), so the shared
VAE would have been driven in float16 against bfloat16 weights. ``load()`` runs one tiny picture through each DiT so
both are on the GPU (and CUDA is warm) before the first job.

**Size.** The library takes the *short* side as ``resolution`` (``SideResize``: shorter edge → ``resolution``, long
edge ``int(resolution * long / short)``, then ``max_resolution`` on the long edge, bicubic with antialiasing), halves
down to even numbers (``true_target_dims``), pads to multiples of 16 for the network and trims the padding off again. So
its output can differ by a pixel or two from ``target_size`` (the aspect of the input, rounded differently); the worker
asks for ``resolution = target's short side`` and, when the frames come back at another size, resizes them to exactly
``target_size`` (bicubic, antialiased, on the GPU while converting to uint8).

**Clips** stream: ``chunk_plan`` cuts the input into chunks of whole batches (``batch`` frames, a 4n+1) overlapping by
4 frames, as many batches per chunk as keep the chunk's upscaled frames under ≈ 6 GB of RAM (at most 4). Each chunk
is read from ffmpeg, upscaled, converted to uint8 and written to the encoder before the next is read, so memory stays
flat however long the clip is (it is at most 30 s anyway). Continuity as in the CLI's streaming mode
(``_stream_video_chunks``): a chunk is run with the last 4 *input* frames of the one before it prepended as temporal
context, and the output frames of that context are dropped. Inside a chunk the library blends the 4 frames each
batch shares with the next (a Hann crossfade). Chunk sizes are chosen so every batch has exactly ``batch`` frames:
a chunk of ``context + m·(batch − 4)`` frames is ``m`` full batches, the first one (which has no context) gets
the 4 extra frames itself.

The result is H.264 (``-crf 16 -preset medium``, yuv420p) at the clip's own frame rate, its audio copied across
(AAC when the container can't take the source's codec).
"""

from __future__ import annotations

import itertools
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

from ..media import write_png
from . import Output, TaskSpec

REPO = Path(os.environ.get("AISTUDIO_SEEDVR2_REPO", "/opt/seedvr2"))
MODEL_DIR = "seedvr2"  # models root: the DiT files and the VAE, passed as the library's model_dir
DIT_FILES = {"3b": "seedvr2_ema_3b_fp16.safetensors", "7b": "seedvr2_ema_7b_fp16.safetensors"}
VAE_FILE = "ema_vae_fp16.safetensors"
DEVICE = "cuda:0"
IMAGE_MAX_LONG = 4096  # a picture's long edge, at most
VIDEO_MAX_LONG = 3840  # a clip's
FOUR_K = 3840
MAX_SECONDS = 30.0
OVERLAP = 4  # frames two batches share (and the temporal context a chunk starts with)
MAX_CHUNK_BATCHES = 4
CHUNK_BYTES = 6e9  # the upscaled frames of one chunk (bf16 in the library's output buffer), at most
TILE = 1024  # VAE tile size and overlap in pixels (encode and decode), the CLI's defaults
TILE_OVERLAP = 128
PICTURE_SUFFIXES = (".png", ".jpg", ".jpeg", ".webp")
VIDEO_SUFFIXES = (".mp4", ".mov", ".m4v", ".webm")
# What the CLI keeps in a generation context between runs (its ``runner_cache`` path).
KEEP = {"dit_device", "vae_device", "dit_offload_device", "vae_offload_device", "tensor_offload_device", "compute_dtype"}
PHASES = ("Encoding", "Upscaling", "Decoding", "Post-processing")


def _even(x: float) -> int:
    return 2 * round(x / 2)


def target_size(width: int, height: int, target: str, max_long: int) -> tuple[int, int]:
    """The result's (width, height) for an input of ``width × height``: 2× or 4× (``target`` "2x" / "4x") or 3840 on the
    long edge ("4k"), the long edge capped at ``max_long``, both sides even, the aspect kept as closely as even
    sizes allow. ValueError when that is no bigger than the input."""
    if target not in ("2x", "4x", "4k"):
        raise ValueError(f"target must be one of 2x, 4x, 4k, not {target!r}")
    long, short = max(width, height), min(width, height)
    scale = {"2x": 2.0, "4x": 4.0}.get(target) or FOUR_K / long
    new_long = _even(min(long * scale, max_long))
    if new_long > max_long:  # an odd cap rounded up
        new_long -= 2
    new_short = max(2, _even(short * new_long / long))
    if new_long <= long:
        raise ValueError(f"{width}×{height} is already at least that size ({target}, at most {max_long} px on the "
                         "long edge)")
    return (new_long, new_short) if width >= height else (new_short, new_long)


def batch_frames(n: int) -> int:
    """The largest 4k+1 that is at most ``n`` (the VAE's frame grouping), at least 1."""
    return max(1, (int(n) - 1) // 4 * 4 + 1)


def overlap_for(batch: int) -> int:
    """Frames shared by neighbouring batches: 4, or none when the batch is too small to step by (< 9 frames)."""
    return OVERLAP if batch >= 2 * OVERLAP + 1 else 0


def chunk_batches(batch: int, width: int, height: int) -> int:
    """Batches per chunk (1 to 4): as many as keep a chunk's upscaled frames (bf16, RGB) under ``CHUNK_BYTES``."""
    step = batch - overlap_for(batch)
    frame_bytes = width * height * 3 * 2
    return int(max(1, min(MAX_CHUNK_BATCHES, CHUNK_BYTES // (step * frame_bytes))))


def chunk_plan(total: int, batch: int, per_chunk: int) -> list[tuple[int, int]]:
    """``(first new frame, new frames)`` of each chunk of a ``total``-frame clip. A chunk is ``per_chunk`` batches of
    ``batch`` frames sharing ``overlap_for(batch)`` frames, the temporal context included: the first chunk has no
    context, so it takes the context's frames as new ones; later chunks take ``per_chunk × (batch − overlap)``."""
    overlap = overlap_for(batch)
    size = per_chunk * (batch - overlap)
    plan, start, count = [], 0, size + overlap
    while start < total:
        n = min(count, total - start)
        plan.append((start, n))
        start, count = start + n, size
    return plan


def picture_size(image) -> tuple[int, int]:
    """A PIL image's (width, height) as it is shown (EXIF orientation applied)."""
    width, height = image.size
    if image.getexif().get(0x0112) in (5, 6, 7, 8):
        width, height = height, width
    return width, height


def probe_video(path: Path) -> dict:
    """What ``ffmpeg -i`` says about a clip: ``width``, ``height`` (as shown: a phone clip's rotation applied),
    ``fps``, ``seconds`` (None when the container doesn't say) and whether it has ``audio``. ValueError when it isn't
    a readable video."""
    import imageio_ffmpeg

    text = subprocess.run([imageio_ffmpeg.get_ffmpeg_exe(), "-hide_banner", "-i", str(path)], capture_output=True,
                          text=True).stderr  # exits 1 ("at least one output file"): the stream lines are what we want
    video = re.search(r"Stream #\S+: Video: (.*)", text)
    if video is None:
        raise ValueError("the file has no video that can be read")
    line = video.group(1)
    size = re.search(r", (\d{2,5})x(\d{2,5})", line)
    rate = re.search(r"(\d+(?:\.\d+)?) fps", line) or re.search(r"(\d+(?:\.\d+)?) tbr", line)
    if size is None or rate is None:
        raise ValueError("the video's size or frame rate can't be read")
    width, height, fps = int(size.group(1)), int(size.group(2)), float(rate.group(1))
    turn = re.search(r"rotation of (-?\d+(?:\.\d+)?) degrees", text) or re.search(r"rotate\s*:\s*(-?\d+)", text)
    if turn and round(abs(float(turn.group(1)))) % 180 == 90:
        width, height = height, width
    when = re.search(r"Duration: (\d+):(\d+):(\d+(?:\.\d+)?)", text)
    seconds = int(when.group(1)) * 3600 + int(when.group(2)) * 60 + float(when.group(3)) if when else None
    return {"width": width, "height": height, "fps": fps, "seconds": seconds, "audio": "Audio:" in text}


def check(task: TaskSpec, params: dict, inputs: dict) -> None:
    """The request's own errors, before any GPU work (the fake worker runs it too)."""
    from PIL import Image

    if task.id == "upscale-video":
        if "video" not in inputs:
            raise ValueError("SeedVR2 needs a video clip to upscale")
        if Path(inputs["video"]).suffix.lower() not in VIDEO_SUFFIXES:
            raise ValueError("the clip must be an MP4, MOV, M4V or WebM file")
        info = probe_video(inputs["video"])
        if info["seconds"] is not None and info["seconds"] > MAX_SECONDS:
            raise ValueError(f"the clip is {info['seconds']:.1f} s; at most {MAX_SECONDS:g} s")
        target_size(info["width"], info["height"], params["target"], VIDEO_MAX_LONG)
        return
    if "image" not in inputs:
        raise ValueError("SeedVR2 needs a picture to upscale")
    if Path(inputs["image"]).suffix.lower() not in PICTURE_SUFFIXES:
        raise ValueError("the picture must be a PNG, JPEG or WebP file")
    try:
        with Image.open(inputs["image"]) as picture:
            width, height = picture_size(picture)
    except OSError:
        raise ValueError("the picture can't be read") from None
    target_size(width, height, params["target"], IMAGE_MAX_LONG)


def gb(n: float) -> str:
    return f"{n / 1e9:.1f}"


class _Progress:
    """The library's ``progress_callback(current, total, frames, phase)`` → the job's status line and progress bar:
    four phases per chunk, each worth the same share of the bar."""

    def __init__(self, sink, chunks: int = 1):
        self.sink, self.chunks, self.chunk = sink, max(1, chunks), 0

    def __call__(self, current: int, total: int, frames: int, phase: str) -> None:
        index = min(max(int(phase.split(":")[0][-1]) - 1, 0), len(PHASES) - 1)  # "Phase 2: Upscaling"
        label = f"Chunk {self.chunk + 1}/{self.chunks}: " if self.chunks > 1 else ""
        self.sink.status(f"{label}{PHASES[index]} {current}/{total}")
        done = (min(self.chunk, self.chunks - 1) * len(PHASES) + index) * 1000 + 1000 * current // max(total, 1)
        self.sink.progress(done, self.chunks * len(PHASES) * 1000)


class _Reader:
    """A clip's frames as uint8 RGB at a constant frame rate (ffmpeg's ``fps`` filter: duplicates or drops frames of a
    variable-rate phone clip), through one ffmpeg process."""

    def __init__(self, path: Path, info: dict):
        import imageio_ffmpeg

        self.width, self.height = info["width"], info["height"]
        self.errors = tempfile.TemporaryFile()
        self.proc = subprocess.Popen(
            [imageio_ffmpeg.get_ffmpeg_exe(), "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf",
             f"fps={info['fps']:g}", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
            stdout=subprocess.PIPE, stderr=self.errors)

    def read(self, count: int) -> np.ndarray | None:
        """Up to ``count`` frames [n, H, W, 3] (fewer at the end), None when there are none left."""
        frames = np.empty((count, self.height, self.width, 3), np.uint8)
        view, got = memoryview(frames).cast("B"), 0
        while got < len(view):
            n = self.proc.stdout.readinto(view[got:])
            if not n:
                break
            got += n
        n = got // (self.height * self.width * 3)
        return frames[:n] if n else None

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.stdout.close()
        self.proc.wait()
        self.errors.close()


class _Encoder:
    """Raw RGB frames in, an H.264 MP4 out (libx264 crf 16, yuv420p), through one ffmpeg process."""

    def __init__(self, path: Path, width: int, height: int, fps: float):
        import imageio_ffmpeg

        self.errors = tempfile.TemporaryFile()
        self.proc = subprocess.Popen(
            [imageio_ffmpeg.get_ffmpeg_exe(), "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s",
             f"{width}x{height}", "-r", f"{fps:g}", "-i", "-", "-an", "-c:v", "libx264", "-crf", "16", "-preset",
             "medium", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(path)],
            stdin=subprocess.PIPE, stderr=self.errors)

    def _failure(self) -> RuntimeError:
        self.errors.seek(0)
        return RuntimeError(f"ffmpeg could not encode the video: {self.errors.read().decode(errors='replace')[-600:]}")

    def write(self, frames: np.ndarray) -> None:
        try:
            self.proc.stdin.write(np.ascontiguousarray(frames).tobytes())
        except BrokenPipeError:
            raise self._failure() from None

    def close(self) -> None:
        self.proc.stdin.close()
        if self.proc.wait() != 0:
            raise self._failure()
        self.errors.close()

    def abort(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait()
        self.errors.close()


def mux_source_audio(silent: Path, source: Path, out: Path) -> None:
    """``silent``'s video with the first audio stream of ``source``: copied as it is, or as AAC when the MP4 can't take
    its codec (PCM from a MOV, Opus from a WebM)."""
    import imageio_ffmpeg

    last = ""
    for codec in (["-c:a", "copy"], ["-c:a", "aac", "-b:a", "192k"]):
        cmd = [imageio_ffmpeg.get_ffmpeg_exe(), "-y", "-v", "error", "-i", str(silent), "-i", str(source),
               "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy", *codec, "-movflags", "+faststart", str(out)]
        done = subprocess.run(cmd, capture_output=True, text=True)
        if done.returncode == 0:
            return
        last = done.stderr.strip()[-600:]
    raise RuntimeError(f"ffmpeg could not add the audio: {last}")


def to_uint8(frames, width: int, height: int) -> np.ndarray:
    """The library's output [T, H, W, C] (bf16 on the CPU, 0…1) as uint8, resized to exactly ``height × width`` when it
    came back at another size (a pixel or two), a few frames at a time on the GPU. [T, height, width, C]."""
    import torch
    import torch.nn.functional as F

    parts = []
    for i in range(0, frames.shape[0], 8):
        part = frames[i:i + 8].to(DEVICE).float()
        if part.shape[1:3] != (height, width):
            part = F.interpolate(part.permute(0, 3, 1, 2), size=(height, width), mode="bicubic", antialias=True,
                                 align_corners=False).permute(0, 2, 3, 1)
        parts.append((part.clamp(0, 1) * 255 + 0.5).to(torch.uint8).cpu().numpy())
    return np.concatenate(parts)


def library():
    """The SeedVR2 library's modules the worker uses (its ``src`` package, from ``REPO``)."""
    from types import SimpleNamespace

    if str(REPO) not in sys.path:
        sys.path.insert(0, str(REPO))
    from src.core.generation_phases import (decode_all_batches, encode_all_batches, postprocess_all_batches,
                                            upscale_all_batches)
    from src.core.generation_utils import (compute_generation_info, load_text_embeddings, prepare_runner,
                                           script_directory, setup_generation_context)
    from src.optimization.memory_manager import clear_memory
    from src.utils.debug import Debug

    return SimpleNamespace(
        decode_all_batches=decode_all_batches, encode_all_batches=encode_all_batches,
        postprocess_all_batches=postprocess_all_batches, upscale_all_batches=upscale_all_batches,
        compute_generation_info=compute_generation_info, load_text_embeddings=load_text_embeddings,
        prepare_runner=prepare_runner, script_directory=script_directory,
        setup_generation_context=setup_generation_context, clear_memory=clear_memory, Debug=Debug)


class SeedVR2Worker:
    def __init__(self):
        self.lib = None
        self.debug = None
        self.model_dir = ""
        self.slots: dict[str, dict] = {}  # "3b" / "7b" → {"ctx", "runner"}: one generation context per DiT

    def load(self, models_root: Path, status) -> None:
        import torch

        folder = models_root / MODEL_DIR
        for name in (*DIT_FILES.values(), VAE_FILE):
            if not (folder / name).exists():
                raise FileNotFoundError(f"{folder / name} is missing: download seedvr2 first")
        self.lib = library()
        self.debug = self.lib.Debug(enabled=False)
        self.model_dir = str(folder)
        # A first run through each DiT with a tiny picture materialises it (and the VAE) on the GPU and warms CUDA up.
        warm = torch.linspace(0, 1, 96 * 96 * 3, device=DEVICE).reshape(1, 96, 96, 3).half()
        for which in DIT_FILES:
            status(f"Loading SeedVR2 {which.upper()}")
            self._process(which, warm, resolution=192, max_resolution=192, batch=1, seed=0, color="lab")
            print(f"[seedvr2] {which} resident: {gb(torch.cuda.memory_allocated())} GB allocated", flush=True)
        status(None)

    def _process(self, which: str, frames, *, resolution: int, max_resolution: int, batch: int, seed: int, color: str,
                 tile: int = TILE, progress=None, interrupt=None):
        """``inference_cli._process_frames_core`` with an explicit configuration: ``frames`` [T, H, W, C] float16 in
        0…1 on the GPU → [T', H', W', C] bf16 in 0…1 on the CPU, the shorter side ``resolution`` (the long one at most
        ``max_resolution``), in batches of ``batch`` frames overlapping by ``overlap_for(batch)``."""
        import torch

        lib, debug = self.lib, self.debug
        overlap = overlap_for(batch)
        slot = self.slots.setdefault(which, {})
        if "ctx" in slot:  # clear the last run's data, keep the device set-up
            ctx = slot["ctx"]
            for key in [k for k in ctx if k not in KEEP]:
                del ctx[key]
        else:
            # Offload devices = the inference device, so the cached models never move (see the module docstring).
            ctx = lib.setup_generation_context(dit_device=DEVICE, vae_device=DEVICE, dit_offload_device=DEVICE,
                                               vae_offload_device=DEVICE, tensor_offload_device="cpu", debug=debug)
            slot["ctx"] = ctx
        ctx["interrupt_fn"] = interrupt  # checked between batches: a cancel stops mid-phase, the models stay loaded
        runner, cache_context = lib.prepare_runner(
            dit_model=DIT_FILES[which], vae_model=VAE_FILE, model_dir=self.model_dir, debug=debug, ctx=ctx,
            dit_cache=True, vae_cache=True, dit_id=f"seedvr2_{which}", vae_id=f"seedvr2_vae_{which}",
            block_swap_config={"blocks_to_swap": 0, "swap_io_components": False,
                               "offload_device": ctx["dit_offload_device"]},
            encode_tiled=tile > 0, encode_tile_size=(tile or TILE, tile or TILE),
            encode_tile_overlap=(TILE_OVERLAP, TILE_OVERLAP),
            decode_tiled=tile > 0, decode_tile_size=(tile or TILE, tile or TILE),
            decode_tile_overlap=(TILE_OVERLAP, TILE_OVERLAP),
            tile_debug="false", attention_mode="sdpa", torch_compile_args_dit=None, torch_compile_args_vae=None)
        ctx["cache_context"] = cache_context
        slot["runner"] = runner
        ctx["text_embeds"] = lib.load_text_embeddings(lib.script_directory, ctx["dit_device"], ctx["compute_dtype"],
                                                      debug)
        frames, _ = lib.compute_generation_info(
            ctx=ctx, images=frames, resolution=resolution, max_resolution=max_resolution, batch_size=batch,
            uniform_batch_size=False, seed=seed, prepend_frames=0, temporal_overlap=overlap, debug=debug)
        try:
            ctx = lib.encode_all_batches(
                runner, ctx=ctx, images=frames, debug=debug, batch_size=batch, uniform_batch_size=False, seed=seed,
                progress_callback=progress, temporal_overlap=overlap, resolution=resolution,
                max_resolution=max_resolution, input_noise_scale=0.0, color_correction=color)
            ctx = lib.upscale_all_batches(runner, ctx=ctx, debug=debug, progress_callback=progress, seed=seed,
                                          latent_noise_scale=0.0, cache_model=True)
            ctx = lib.decode_all_batches(runner, ctx=ctx, debug=debug, progress_callback=progress, cache_model=True)
            ctx = lib.postprocess_all_batches(ctx=ctx, debug=debug, progress_callback=progress,
                                              color_correction=color, prepend_frames=0, temporal_overlap=overlap,
                                              batch_size=batch)
            result = ctx.pop("final_video")
        finally:
            # This run's latents and frames go now, also after a failure: an out-of-memory error used to leave them on
            # the GPU until the next job, which then ran out of memory too.
            for c in {id(ctx): ctx, id(slot["ctx"]): slot["ctx"]}.values():
                for key in [k for k in c if k not in KEEP]:
                    del c[key]
            del frames
            lib.clear_memory(debug=debug, deep=True, force=True)
        if result.dtype in (torch.bfloat16, torch.float16):
            return result
        return result.to(torch.bfloat16)

    def run(self, task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
        import torch

        from .minimax_h3 import gpu_name

        check(task, params, inputs)
        which = "3b" if params["fast"] else "7b"
        torch.cuda.reset_peak_memory_stats()
        start = time.monotonic()
        if task.id == "upscale-video":
            output = self._run_video(task, params, inputs, sink, out_dir, which)
        else:
            output = self._run_image(task, params, inputs, sink, out_dir, which)
        # For the GPU check: both DiTs and the VAEs stay resident (allocated), and what the job needed on top (peak).
        print(f"[seedvr2] {task.id} {which} {params['target']}: {time.monotonic() - start:.1f} s, "
              f"{gb(torch.cuda.memory_allocated())} GB allocated after, {gb(torch.cuda.max_memory_allocated())} GB "
              "peak", flush=True)
        output.extra["gpu"] = gpu_name()
        return output

    def _run_image(self, task, params, inputs, sink, out_dir, which) -> Output:
        import torch
        from PIL import Image, ImageOps

        sink.status("Preparing the picture")
        with Image.open(inputs["image"]) as picture:
            picture = ImageOps.exif_transpose(picture)
            has_alpha = "A" in picture.getbands() or "transparency" in picture.info
            pixels = np.array(picture.convert("RGBA" if has_alpha else "RGB"))
        if has_alpha and pixels[..., 3].min() == 255:  # opaque after all
            pixels = pixels[..., :3]
        # Transparency (the library's edge-guided alpha upscaling) is kept when the picture has any; the CLI does the same
        # for an RGBA file.
        height, width = pixels.shape[:2]
        w, h = target_size(width, height, params["target"], IMAGE_MAX_LONG)
        frames = torch.from_numpy(pixels).to(DEVICE).half().div_(255).unsqueeze(0)
        sink.check()
        t0 = time.monotonic()
        result = self._process(which, frames, resolution=min(w, h), max_resolution=max(w, h), batch=1,
                               seed=int(params["seed"]), color=params["color"], tile=int(params.get("tile", TILE)), progress=_Progress(sink),
                               interrupt=sink.check)
        seconds = time.monotonic() - t0
        del frames
        sink.status("Saving the picture")
        path = out_dir / "upscaled.png"
        write_png(to_uint8(result[:1], w, h)[0], path)
        return Output(path, "image", "image/png",
                      extra={"model": which, "fast": bool(params["fast"]), "width": w, "height": h,
                             "target": params["target"], "sampleSeconds": round(seconds, 2)})

    def _run_video(self, task, params, inputs, sink, out_dir, which) -> Output:
        import torch

        source = Path(inputs["video"])
        info = probe_video(source)
        fps = info["fps"]
        w, h = target_size(info["width"], info["height"], params["target"], VIDEO_MAX_LONG)
        batch = batch_frames(params["batch"])
        overlap = overlap_for(batch)
        per_chunk = chunk_batches(batch, w, h)
        estimate = round(info["seconds"] * fps) if info["seconds"] else 0
        progress = _Progress(sink, len(chunk_plan(estimate, batch, per_chunk)) if estimate else 1)
        limit = int(MAX_SECONDS * fps) + 2  # a clip whose container didn't state its length
        silent = out_dir / "silent.mp4"
        result_path = out_dir / "upscaled.mp4"
        reader, encoder = _Reader(source, info), _Encoder(silent, w, h, fps)
        frames_in, tail, sample_seconds = 0, None, 0.0
        try:
            first = per_chunk * (batch - overlap) + overlap
            for index in itertools.count():
                new = reader.read(first if index == 0 else per_chunk * (batch - overlap))
                if new is None:
                    break
                frames_in += len(new)
                if frames_in > limit:
                    raise ValueError(f"the clip is longer than {MAX_SECONDS:g} s")
                sink.check()
                progress.chunk = index
                context = 0 if tail is None else len(tail)
                raw = new if tail is None else np.concatenate([tail, new])
                tail = new[-overlap:].copy() if overlap else None
                # On the GPU: the library colour-corrects against the (resized) input there, not on the CPU.
                frames = torch.from_numpy(raw).to(DEVICE).half().div_(255)
                t0 = time.monotonic()
                result = self._process(which, frames, resolution=min(w, h), max_resolution=max(w, h), batch=batch,
                                       seed=int(params["seed"]), color=params["color"], tile=int(params.get("tile", TILE)), progress=progress,
                                       interrupt=sink.check)
                sample_seconds += time.monotonic() - t0
                if len(result) != len(raw):  # padding is trimmed and overlaps blended: one frame out per frame in
                    raise RuntimeError(f"SeedVR2 returned {len(result)} frames for {len(raw)}")
                del frames, raw, new
                sink.status(f"Encoding video, chunk {index + 1}/{progress.chunks}")
                encoder.write(to_uint8(result[context:], w, h))
                del result
            if frames_in == 0:
                raise ValueError("the video has no frames")
            reader.close()
            sink.status("Encoding video")
            encoder.close()
        except BaseException:
            encoder.abort()
            reader.close()
            raise
        has_audio = info["audio"]
        if has_audio:
            sink.status("Adding the sound")
            mux_source_audio(silent, source, result_path)
            silent.unlink(missing_ok=True)
        else:
            os.replace(silent, result_path)
        return Output(result_path, "video", "video/mp4",
                      extra={"model": which, "fast": bool(params["fast"]), "width": w, "height": h,
                             "target": params["target"], "sampleSeconds": round(sample_seconds, 2),
                             "frames": frames_in, "fps": fps, "seconds": round(frames_in / fps, 3), "audio": has_audio})
