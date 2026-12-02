"""MV-Adapter (Apache-2.0, github.com/huanngzh/MV-Adapter): one picture of an object → several consistent views of it
(front, sides, back…), for Hunyuan3D's multi-view shape model.

This is ``scripts/inference_i2mv_sdxl.py`` of the repo at the pinned commit (see ``modal_app.py``), in-process: SDXL
base (the ``sdxl`` download) with the fp16-safe VAE and the image-to-multiview adapter (``mv-adapter``), the
``ShiftSNRScheduler`` the script sets up, orthographic cameras whose Plücker rays condition each view, and the picture
as the reference. Everything is fp16 and stays on the GPU between jobs (≈ 8 GB: an L40S has room to spare).

**Number of views.** ``init_custom_adapter(num_views=6)`` only sets a default: the pipeline passes
``num_views = num_images_per_prompt`` to every attention processor on each call, which overrides it (the script
itself ignores its ``--num_views`` flag and uses ``len(azimuth_deg)``). So 1–6 requested azimuths are drawn as exactly
that many views, with no padding. The adapter was trained on 6 views; fewer work but are less constrained against each
other.

**Azimuths.** As in the script, 0 is the front, 90 the object's left side as the model sees it, 180 the back, 270 the
right side; the cameras use ``azimuth - 90``. The output is one PNG strip, the views side by side in the order asked.

**The picture** is cut out first: its transparency when it has some, otherwise near-white pixels (all channels ≥ 245)
are the background. The cut-out is scaled to 90 % of the canvas, centred on a grey canvas, as the script's
``preprocess_image`` does.

The import of ``mvadapter.utils`` (the repo's own camera helpers) pulls in nvdiffrast, open3d and trimesh through
``mesh_utils/__init__.py``, none of which the image has, so the two small camera functions the script uses are
vendored below (``mvadapter/utils/mesh_utils/camera.py`` and ``mvadapter/utils/geometry.py`` at the same commit).
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path

import numpy as np

from ..media import write_png
from . import Output, TaskSpec

REPO = Path(os.environ.get("AISTUDIO_MVADAPTER_REPO", "/opt/mv-adapter"))
MODEL_DIR = "mv-adapter"  # models root: adapter/mvadapter_i2mv_sdxl.safetensors, vae-fp16/ (an AutoencoderKL)
BASE_DIR = "sdxl"  # models root: SDXL 1.0 base, diffusers layout with fp16 files
ADAPTER_FILE = "mvadapter_i2mv_sdxl.safetensors"
MAX_VIEWS = 6
TRAINED_VIEWS = 6  # init_custom_adapter's num_views, as the script
BACKGROUND = 0.5  # the script's grey behind the cut-out
OBJECT_FRACTION = 0.9  # the cut-out's longer side, of the canvas
WHITE = 245  # a pixel with every channel at least this is background when the picture has no transparency
PICTURE_SUFFIXES = (".png", ".jpg", ".jpeg", ".webp")


def parse_azimuths(text: str) -> list[int]:
    """"0,90,180,270" → [0, 90, 180, 270]: whole degrees 0–359, one to six, no repeats; ValueError says what is wrong."""
    parts = [p.strip() for p in str(text).split(",")]
    if not any(parts):
        raise ValueError("azimuths: give at least one angle in degrees, like 0,90,180,270")
    out: list[int] = []
    for part in parts:
        try:
            angle = int(part)
        except ValueError:
            raise ValueError(f"azimuths: {part!r} is not a whole number of degrees") from None
        if not 0 <= angle <= 359:
            raise ValueError(f"azimuths: {angle} is outside 0–359 degrees")
        if angle in out:
            raise ValueError(f"azimuths: {angle} is given twice")
        out.append(angle)
    if len(out) > MAX_VIEWS:
        raise ValueError(f"azimuths: at most {MAX_VIEWS} views, got {len(out)}")
    return out


def check(task: TaskSpec, params: dict, inputs: dict) -> None:
    """The request's own errors, before any GPU work (the fake worker runs it too)."""
    if "image" not in inputs:
        raise ValueError("MV-Adapter needs a picture of the object")
    if Path(inputs["image"]).suffix.lower() not in PICTURE_SUFFIXES:
        raise ValueError("the picture must be a PNG, JPEG or WebP file")
    parse_azimuths(params["azimuths"])


def with_alpha(image) -> np.ndarray:
    """The picture as RGBA uint8 whose alpha marks the object: its own when it has transparency, else everything but
    near-white pixels."""
    rgba = np.array(image.convert("RGBA"))
    if rgba[..., 3].min() >= 250:  # opaque: white is the background
        near_white = (rgba[..., :3] >= WHITE).all(axis=-1)
        rgba[..., 3] = np.where(near_white, 0, 255).astype(np.uint8)
    return rgba


def prepare_picture(image, size: int):
    """The script's ``preprocess_image`` on ``with_alpha(image)``: crop to the alpha's bounding box (a pixel of margin),
    scale the longer side to 90 % of ``size``, centre on a ``size`` canvas, composite over grey. A PIL RGB image."""
    from PIL import Image

    rgba = with_alpha(image)
    ys, xs = np.where(rgba[..., 3] > 0)
    if ys.size == 0:
        raise ValueError("no object found in the picture (it is empty or all white): use a cut-out or an object on white")
    height, width = rgba.shape[:2]
    y0, y1 = max(ys.min() - 1, 0), min(ys.max() + 1, height)
    x0, x1 = max(xs.min() - 1, 0), min(xs.max() + 1, width)
    crop = rgba[y0:y1, x0:x1]
    h, w = crop.shape[:2]
    if h > w:
        w, h = int(w * (size * OBJECT_FRACTION) / h), int(size * OBJECT_FRACTION)
    else:
        h, w = int(h * (size * OBJECT_FRACTION) / w), int(size * OBJECT_FRACTION)
    crop = np.array(Image.fromarray(crop).resize((max(w, 1), max(h, 1))))
    h, w = crop.shape[:2]
    canvas = np.zeros((size, size, 4), np.uint8)
    top, left = (size - h) // 2, (size - w) // 2
    canvas[top:top + h, left:left + w] = crop
    canvas = canvas.astype(np.float32) / 255.0
    rgb = canvas[..., :3] * canvas[..., 3:4] + (1 - canvas[..., 3:4]) * BACKGROUND
    return Image.fromarray((rgb * 255).clip(0, 255).astype(np.uint8))


def strip(views: list, size: int):
    """The views side by side, left to right, on white: a PIL RGB image ``len(views) * size`` wide."""
    from PIL import Image

    sheet = Image.new("RGB", (size * len(views), size), (255, 255, 255))
    for i, view in enumerate(views):
        sheet.paste(view.convert("RGB").resize((size, size)), (i * size, 0))
    return sheet


def plucker_controls(azimuths: list[int], size: int, device):
    """The cameras' conditioning images, (views, 6, size, size) in [0, 1]: the script's
    ``get_orthogonal_camera(elevation 0, distance 1.8, azimuth - 90)`` poses (only ``c2w`` is used) and
    ``get_plucker_embeds_from_cameras_ortho``, vendored from MV-Adapter at 4277e0018232bac82bb2c103caf0893cedb711be
    (``mvadapter/utils/mesh_utils/camera.py`` ``get_c2w``, ``mvadapter/utils/geometry.py``
    ``get_opencv_from_blender`` and ``get_plucker_embeds_from_cameras_ortho``)."""
    import math

    import torch
    import torch.nn.functional as F

    n = len(azimuths)
    azimuth = torch.tensor([a - 90 for a in azimuths], dtype=torch.float32, device=device) * math.pi / 180
    elevation = torch.zeros(n, dtype=torch.float32, device=device) * math.pi / 180
    distance = torch.full((n,), 1.8, dtype=torch.float32, device=device)
    positions = torch.stack([distance * torch.cos(elevation) * torch.cos(azimuth),
                             distance * torch.cos(elevation) * torch.sin(azimuth),
                             distance * torch.sin(elevation)], dim=-1)
    up = torch.tensor([0, 0, 1], dtype=torch.float32, device=device)[None, :].repeat(n, 1)
    lookat = F.normalize(torch.zeros_like(positions) - positions, dim=-1)
    right = F.normalize(torch.cross(lookat, up, dim=-1), dim=-1)
    up = F.normalize(torch.cross(right, lookat, dim=-1), dim=-1)
    c2w3x4 = torch.cat([torch.stack([right, up, -lookat], dim=-1), positions[:, :, None]], dim=-1)
    c2w = torch.cat([c2w3x4, torch.zeros_like(c2w3x4[:, :1])], dim=1)
    c2w[:, 3, 3] = 1.0

    embeds = []
    for matrix in c2w:
        world_to_cam = matrix.inverse()  # blender → opencv
        world_to_cam[1, :] *= -1
        world_to_cam[2, :] *= -1
        r, t = world_to_cam[:3, :3], world_to_cam[:3, 3]
        position = F.normalize(-r.T @ t, dim=0)
        direction = r.T @ torch.tensor([0, 0, 1]).float().to(device)
        ray = torch.concat([direction, position])
        embeds.append(ray.unsqueeze(-1).unsqueeze(-1).repeat(1, size, size))
    return ((torch.stack(embeds) + 1.0) / 2.0).clamp(0, 1)


class MVAdapterWorker:
    def __init__(self):
        self.pipe = None

    def load(self, models_root: Path, status) -> None:
        import torch

        if str(REPO) not in sys.path:
            sys.path.insert(0, str(REPO))
        adapter = models_root / MODEL_DIR / "adapter"
        if not (adapter / ADAPTER_FILE).exists():
            raise FileNotFoundError(f"{adapter / ADAPTER_FILE} is missing: download mv-adapter first")
        from diffusers import AutoencoderKL
        from mvadapter.pipelines.pipeline_mvadapter_i2mv_sdxl import MVAdapterI2MVSDXLPipeline
        from mvadapter.schedulers.scheduling_shift_snr import ShiftSNRScheduler

        status("Loading MV-Adapter")
        vae = AutoencoderKL.from_pretrained(str(models_root / MODEL_DIR / "vae-fp16"))
        # The sdxl download keeps only the fp16 files.
        pipe = MVAdapterI2MVSDXLPipeline.from_pretrained(str(models_root / BASE_DIR), vae=vae, variant="fp16")
        pipe.scheduler = ShiftSNRScheduler.from_scheduler(pipe.scheduler, shift_mode="interpolated", shift_scale=8.0,
                                                          scheduler_class=None)
        pipe.init_custom_adapter(num_views=TRAINED_VIEWS)
        pipe.load_custom_adapter(str(adapter), weight_name=ADAPTER_FILE)
        pipe.to(device="cuda", dtype=torch.float16)
        pipe.cond_encoder.to(device="cuda", dtype=torch.float16)
        pipe.enable_vae_slicing()
        pipe.set_progress_bar_config(disable=True)
        self.pipe = pipe

    def run(self, task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
        import torch
        from PIL import Image

        check(task, params, inputs)
        azimuths = parse_azimuths(params["azimuths"])
        size, steps, guidance = int(params["size"]), params["steps"], params["guidance"]
        sink.status("Preparing the picture")
        with Image.open(inputs["image"]) as picture:
            reference = prepare_picture(picture, size)
        controls = plucker_controls(azimuths, size, "cuda")

        def on_step(pipe, i, t, kwargs):
            sink.check()
            sink.progress(i + 1, steps)
            return kwargs

        sink.check()
        sink.status("Drawing the views")
        start = time.monotonic()
        views = self.pipe(
            params["prompt"], height=size, width=size, num_inference_steps=steps, guidance_scale=guidance,
            num_images_per_prompt=len(azimuths), control_image=controls, control_conditioning_scale=1.0,
            reference_image=reference, reference_conditioning_scale=params["reference_scale"],
            negative_prompt=params["negative"], cross_attention_kwargs={"scale": 1.0},
            generator=torch.Generator(device="cuda").manual_seed(int(params["seed"])),
            callback_on_step_end=on_step, callback_on_step_end_tensor_inputs=["latents"]).images
        seconds = time.monotonic() - start
        sink.check()
        sink.status("Saving the views")
        path = out_dir / "views.png"
        write_png(np.asarray(strip(views, size)), path)
        return Output(path, "image", "image/png",
                      extra={"azimuths": azimuths, "viewSize": size, "steps": steps, "guidance": guidance,
                             "sampleSeconds": round(seconds, 2)})
