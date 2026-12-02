"""Hunyuan3D 2.1 (Tencent Hunyuan 3D 2.1 Community Licence: not the EU, UK or South Korea): a picture → a 3D model,
its shape and its PBR textures.

The official repo (``Tencent-Hunyuan/Hunyuan3D-2.1`` at a pinned commit, in its own Modal image with the two native
parts the texture step needs built: the CUDA rasterizer and the mesh inpainter, see ``modal_app.py``) has no
diffusers pipeline for the whole thing; this runs its two stages in-process the way ``gradio_app.py`` does:

1. **Shape** — ``Hunyuan3DDiTFlowMatchingPipeline`` (the 3.3B flow-matching DiT with its shape VAE, fp16): the
   picture, background removed (rembg's u2net, as the demo), to a mesh by marching cubes on an octree of
   ``resolution`` (256 the demo's default; 384 and 512 add detail and time). Then the demo's clean-up: floaters and
   degenerate faces removed, faces reduced to ``faces`` (40 000 by default, game-ready).
2. **Texture** (``texture``, on by default) — ``Hunyuan3DPaintPipeline``'s steps, written out here so the face count
   is ours (the repo always remeshes to 40 000) and the texture size too: xatlas unwraps the mesh, the multiview PBR
   diffusion model (2B, with DINOv2-giant) paints ``views`` views (6–9) of albedo and metallic-roughness at
   ``view_size``, Real-ESRGAN upscales them, and they are baked and inpainted into 4096² maps, saved at
   ``texture_size`` (2048 halves them, as the repo does). The paint model's seed is the repo's fixed 0.

An uploaded ``mesh`` (GLB or OBJ) skips stage 1: only its texture is (re)made from the picture.

**Multi-view** — optional ``left``, ``back`` and ``right`` pictures (the object turned 90° at a time, same framing as
the front ``image``) switch stage 1 to Hunyuan3D-2mv (the ``hunyuan3d-2mv`` download, resident beside 2.1 when it's
on the Volume): its config names the 2.0 package (``hy3dgen.shapegen``), whose classes 2.1's ``hy3dshape`` carries,
so the targets are rewritten and the checkpoint loaded with strict key checks. All the pictures also become the paint
model's references.

The result is the 3D bundle (``mesh3d.export_model``): GLB with the textures embedded, USDZ, the cut-out picture and
``info.json``. The repo's own GLB export needs Blender (``bpy``); ``mesh3d`` writes the GLB itself, with normals
smoothed across the UV seams, so ``bpy`` is stubbed (only its converter imports it).

Everything stays on the GPU between jobs (the user's rule): ≈ 7.4 GB of shape weights, ≈ 7 GB of paint weights,
DINOv2-giant and Real-ESRGAN, ≈ 29 GB with working memory at the defaults: an L40S.
"""

from __future__ import annotations

import io
import os
import sys
import time
import types
from pathlib import Path

import numpy as np

from . import Output, TaskSpec

REPO = Path(os.environ.get("AISTUDIO_HUNYUAN3D_REPO", "/opt/hunyuan3d"))
MODEL_DIR = "hunyuan3d-21"  # models root: weights/ (the tencent repo's two subfolders), dinov2-giant/
MV_DIR = "hunyuan3d-2mv"  # models root: hunyuan3d-dit-v2-mv/{config.yaml, model.fp16.safetensors} (optional)
VIEWS = ("left", "back", "right")  # the optional inputs beside the front `image`, in MVImageProcessorV2's order
PICTURE_SUFFIXES = (".png", ".jpg", ".jpeg", ".webp")
REALESRGAN = REPO / "hy3dpaint" / "ckpt" / "RealESRGAN_x4plus.pth"  # baked into the image
BAKE_SIZE = 4096  # the repo's texture_size; texture_size 2048 halves it on save, as its save_mesh(downsample=True)


def check(task: TaskSpec, params: dict, inputs: dict) -> None:
    """The request's own errors, before any GPU work (the fake worker runs it too)."""
    if "image" not in inputs:
        raise ValueError("Hunyuan3D needs a picture of the object")
    if "mesh" in inputs and not params["texture"]:
        raise ValueError("with a mesh, only its texture is made: turn texture on")
    if "mesh" in inputs and Path(inputs["mesh"]).suffix.lower() not in (".glb", ".gltf", ".obj", ".ply"):
        raise ValueError("the mesh must be a GLB, glTF, OBJ or PLY file")
    for view in VIEWS:
        if view in inputs and Path(inputs[view]).suffix.lower() not in PICTURE_SUFFIXES:
            raise ValueError(f"the {view} view must be a PNG, JPEG or WebP picture")


def views_in(inputs: dict) -> list[str]:
    """The extra views a request brings, in the model's order."""
    return [v for v in VIEWS if v in inputs]


def mv_config(text: str) -> str:
    """Hunyuan3D-2mv's config.yaml with its 2.0 targets (hy3dgen.shapegen.*) pointed at 2.1's hy3dshape package."""
    return text.replace("hy3dgen.shapegen.", "hy3dshape.")


def load_mv_shape(folder: Path, device: str, dtype):
    """Hunyuan3D-2mv as a 2.1 ``Hunyuan3DDiTFlowMatchingPipeline``: what the repo's ``from_single_file`` does, but
    the DiT and conditioner load strictly and the VAE's missing/unexpected keys are reported (the repo loads it with
    strict=False, which would hide a 2.0/2.1 mismatch)."""
    import safetensors.torch
    import yaml
    from hy3dshape.pipelines import Hunyuan3DDiTFlowMatchingPipeline, instantiate_from_config

    config = yaml.safe_load(mv_config((folder / "config.yaml").read_text()))
    flat = safetensors.torch.load_file(str(folder / "model.fp16.safetensors"), device="cpu")
    parts: dict[str, dict] = {}
    for key, value in flat.items():
        head, _, rest = key.partition(".")
        parts.setdefault(head, {})[rest] = value
    model = instantiate_from_config(config["model"])
    model.load_state_dict(parts["model"])
    vae = instantiate_from_config(config["vae"])
    missing, unexpected = vae.load_state_dict(parts["vae"], strict=False)
    # 2.1's ShapeVAE also holds the mesh→latent encoder and its pre_kl projection (encode() only, training);
    # 2mv's file has only the decode side (post_kl onwards).
    wrong = [k for k in missing if not k.startswith(("encoder.", "pre_kl."))] + list(unexpected)
    if wrong:
        raise RuntimeError(f"Hunyuan3D-2mv's VAE doesn't fit 2.1's ShapeVAE: {len(wrong)} keys off ({wrong[:6]})")
    print(f"[hunyuan3d-2mv] loaded ({len(missing)} encoder keys absent, unused for picture to 3D)", flush=True)
    conditioner = instantiate_from_config(config["conditioner"])
    if "conditioner" in parts:
        conditioner.load_state_dict(parts["conditioner"])
    return Hunyuan3DDiTFlowMatchingPipeline(vae=vae, model=model, scheduler=instantiate_from_config(config["scheduler"]),
                                            conditioner=conditioner,
                                            image_processor=instantiate_from_config(config["image_processor"]),
                                            device=device, dtype=dtype)


def cut_out(image, remover, remove: bool):
    """The picture as RGBA with the object alone: kept as it is when it already has transparency, else rembg (when
    ``remove``), else opaque."""
    rgba = image.convert("RGBA")
    alpha = np.asarray(rgba)[..., 3]
    if alpha.min() < 250 or not remove:
        return rgba
    return remover(image.convert("RGB")).convert("RGBA")


def png_bytes(image) -> bytes:
    buf = io.BytesIO()
    image.save(buf, "PNG")
    return buf.getvalue()


class Hunyuan3DWorker:
    def __init__(self):
        self.shape = None
        self.mv = None  # Hunyuan3D-2mv, when it's downloaded
        self.paint = None

    def load(self, models_root: Path, status) -> None:
        import torch

        root = models_root / MODEL_DIR
        weights = root / "weights"
        for part in ("hunyuan3d-dit-v2-1/model.fp16.ckpt", "hunyuan3d-paintpbr-v2-1/model_index.json"):
            if not (weights / part).exists():
                raise FileNotFoundError(f"{weights / part} is missing: download hunyuan3d first")
        for path in (REPO / "hy3dshape", REPO / "hy3dpaint", REPO):
            if str(path) not in sys.path:
                sys.path.insert(0, str(path))
        # Only the repo's OBJ → GLB converter uses Blender, and mesh3d writes the GLB instead.
        sys.modules.setdefault("bpy", types.ModuleType("bpy"))
        from torchvision_fix import apply_fix  # basicsr imports torchvision.transforms.functional_tensor

        apply_fix()
        os.environ.setdefault("U2NET_HOME", str(REPO / "u2net"))  # rembg's model, baked into the image

        from hy3dshape.pipelines import Hunyuan3DDiTFlowMatchingPipeline
        from hy3dshape.postprocessors import DegenerateFaceRemover, FaceReducer, FloaterRemover
        from hy3dshape.rembg import BackgroundRemover

        status("Loading Hunyuan3D shape")
        # An absolute path wins over HY3DGEN_MODELS in the repo's loader; it reads <path>/<subfolder>/model.fp16.ckpt.
        self.shape = Hunyuan3DDiTFlowMatchingPipeline.from_pretrained(str(weights), subfolder="hunyuan3d-dit-v2-1",
                                                                      device="cuda", dtype=torch.float16)
        self.remover = BackgroundRemover()
        self.floaters, self.degenerate, self.reducer = FloaterRemover(), DegenerateFaceRemover(), FaceReducer()
        mv = models_root / MV_DIR / "hunyuan3d-dit-v2-mv"
        if (mv / "model.fp16.safetensors").exists():
            status("Loading Hunyuan3D multi-view")
            try:  # never take the single-picture path down with it
                self.mv = load_mv_shape(mv, "cuda", torch.float16)
            except Exception as e:  # noqa: BLE001
                print(f"[hunyuan3d-2mv] not loaded, multi-view off: {e}", flush=True)
                self.mv = None
                torch.cuda.empty_cache()

        status("Loading Hunyuan3D paint")
        import utils.multiview_utils as multiview  # hy3dpaint/utils (on sys.path above)
        from textureGenPipeline import Hunyuan3DPaintConfig, Hunyuan3DPaintPipeline

        # The repo fetches the paint model with snapshot_download(repo id); hand it the folder on the Volume instead.
        multiview.huggingface_hub = types.SimpleNamespace(snapshot_download=lambda **_: str(weights))
        config = Hunyuan3DPaintConfig(6, 512)
        config.multiview_cfg_path = str(REPO / "hy3dpaint" / "cfgs" / "hunyuan-paint-pbr.yaml")
        config.custom_pipeline = str(REPO / "hy3dpaint" / "hunyuanpaintpbr")
        config.dino_ckpt_path = str(root / "dinov2-giant")
        config.realesrgan_ckpt_path = str(REALESRGAN)
        config.texture_size = BAKE_SIZE
        self.paint = Hunyuan3DPaintPipeline(config)
        torch.cuda.synchronize()
        status(None)

    def run(self, task: TaskSpec, params: dict, inputs: dict[str, Path], sink, out_dir: Path) -> Output:
        import torch
        import trimesh
        from PIL import Image

        from ..mesh3d import export_model

        check(task, params, inputs)
        timings: dict[str, float] = {}
        start = time.monotonic()
        sink.status("Removing the background" if params["remove_background"] else "Reading the picture")
        with Image.open(inputs["image"]) as picture:
            picture.load()
            cutout = cut_out(picture, self.remover, params["remove_background"])
        views = views_in(inputs)
        cutouts = {"front": cutout}
        for view in views:
            with Image.open(inputs[view]) as picture:
                picture.load()
                cutouts[view] = cut_out(picture, self.remover, params["remove_background"])
        timings["cutout"] = time.monotonic() - start
        sink.check()

        faces = params["faces"]
        if "mesh" in inputs:
            sink.status("Reading the mesh")
            mesh = trimesh.load(str(inputs["mesh"]), force="mesh")
            if len(mesh.faces) > faces:
                mesh = self.reducer(mesh, max_facenum=faces)
        else:
            steps = params["steps"]
            if views and self.mv is None:
                raise RuntimeError("the multi-view model isn't installed: download hunyuan3d-2mv")
            shape = self.mv if views else self.shape
            sink.status("Making the shape from the views" if views else "Making the shape")
            t = time.monotonic()

            def on_step(i, _t, _outputs):
                sink.check()
                sink.progress(i + 1, steps)

            with torch.inference_mode():
                mesh = shape(image=cutouts if views else cutout, num_inference_steps=steps,
                             guidance_scale=params["guidance"],
                             generator=torch.Generator().manual_seed(params["seed"]),
                             octree_resolution=params["resolution"], num_chunks=8000, enable_pbar=False,
                             callback=on_step, callback_steps=1)[0]
            if mesh is None or len(getattr(mesh, "faces", [])) == 0:
                raise RuntimeError("no surface came out of the picture: try a clearer object on a plain background")
            sink.status("Cleaning the mesh")
            mesh = self.floaters(mesh)
            mesh = self.degenerate(mesh)
            mesh = self.reducer(mesh, max_facenum=faces)
            timings["shape"] = time.monotonic() - t
        sink.check()

        info = {"seed": params["seed"], "steps": params["steps"], "guidance": params["guidance"],
                "resolution": params["resolution"], "facesTarget": faces, "fromMesh": "mesh" in inputs,
                "pictureViews": list(cutouts), "shapeModel": None if "mesh" in inputs else ("2mv" if views else "2.1")}
        if params["texture"]:
            t = time.monotonic()
            positions, pos_idx, uvs, uv_idx, albedo, metallic, roughness = self._paint(mesh, list(cutouts.values()),
                                                                                       params, sink)
            timings["texture"] = time.monotonic() - t
            info.update(textureSize=int(params["texture_size"]), views=params["views"],
                        viewSize=int(params["view_size"]))
        else:
            positions, pos_idx = np.asarray(mesh.vertices, np.float32), np.asarray(mesh.faces, np.int64)
            uvs = uv_idx = albedo = metallic = roughness = None
        sink.status("Saving the model")
        t = time.monotonic()
        bundle = export_model(out_dir, positions, pos_idx, uvs, uv_idx, albedo, metallic, roughness,
                              picture_png=png_bytes(cutout), info={**info, "seconds": timings})
        timings["export"] = time.monotonic() - t
        # The GPU this container got (an H100 when no L40S was free), so the job is priced on it.
        name = torch.cuda.get_device_name() if torch.cuda.is_available() else "cpu"
        gpu = next((k for k in ("B200", "H200", "H100", "A100", "L40S") if k in name), name)
        return Output(bundle, "model3d", "application/zip", extra={**info, "seconds": timings, "gpu": gpu})

    def _paint(self, mesh, references, params: dict, sink):
        """``Hunyuan3DPaintPipeline.__call__`` without its remesh and OBJ/GLB writing: returns the mesh with UVs (OBJ
        convention) and the albedo, metallic and roughness maps at ``texture_size``. ``references``: the cut-out
        pictures (front first), each a style reference of the paint model, as the repo's list form."""
        import copy

        import cv2
        import torch
        from PIL import Image
        from utils.uvwrap_utils import mesh_uv_wrap

        paint = self.paint
        config = paint.config
        config.max_selected_view_num = params["views"]
        config.resolution = int(params["view_size"])
        sink.status("Unwrapping the mesh")
        mesh = mesh_uv_wrap(mesh.copy())
        paint.render.load_mesh(mesh=mesh)
        sink.check()

        sink.status("Painting the views")
        vp = paint.view_processor
        elevs, azims, weights = vp.bake_view_selection(config.candidate_camera_elevs, config.candidate_camera_azims,
                                                       config.candidate_view_weights, config.max_selected_view_num)
        normal_maps = vp.render_normal_multiview(elevs, azims, use_abs_coor=True)
        position_maps = vp.render_position_multiview(elevs, azims)
        styles = []
        for reference in references:
            style = reference.resize((512, 512))
            white = Image.new("RGB", style.size, (255, 255, 255))
            white.paste(style, mask=style.getchannel("A"))
            styles.append(white)
        with torch.inference_mode():
            views = paint.models["multiview_model"](styles, normal_maps + position_maps, prompt="high quality",
                                                    custom_view_size=config.resolution, resize_input=True)
        sink.check()

        sink.status("Upscaling the views")
        enhanced = {"albedo": copy.deepcopy(views["albedo"]), "mr": copy.deepcopy(views["mr"])}
        for key in enhanced:
            for i in range(len(enhanced[key])):
                enhanced[key][i] = paint.models["super_model"](enhanced[key][i]).resize(
                    (config.render_size, config.render_size))
                sink.check()

        sink.status("Baking the textures")
        texture, mask = vp.bake_from_multiview(enhanced["albedo"], elevs, azims, weights)
        texture = vp.texture_inpaint(texture, (mask.squeeze(-1).cpu().numpy() * 255).astype(np.uint8))
        paint.render.set_texture(texture, force_set=True)
        texture_mr, mask_mr = vp.bake_from_multiview(enhanced["mr"], elevs, azims, weights)
        texture_mr = vp.texture_inpaint(texture_mr, (mask_mr.squeeze(-1).cpu().numpy() * 255).astype(np.uint8))
        paint.render.set_texture_mr(texture_mr)

        positions, pos_idx, uvs, uv_idx = paint.render.get_mesh(normalize=False)
        albedo = paint.render.get_texture()
        metallic, roughness = paint.render.get_texture_mr()
        size = int(params["texture_size"])
        if albedo.shape[0] != size:
            def shrink(a):
                return None if a is None else cv2.resize(a, (size, size), interpolation=cv2.INTER_AREA)

            albedo, metallic, roughness = shrink(albedo), shrink(metallic), shrink(roughness)
        return positions, pos_idx, uvs, uv_idx, albedo, metallic, roughness
