"""Fine-tuned models ("variants") installed from links: a FLUX.1 dev, Qwen-Image or SDXL fine-tune from Civitai or
Hugging Face becomes ``<models>/variants/<family>/<id>/transformer`` (diffusers layout, bf16), next to the base model
it reuses for the text encoders and VAE. A job picks one with the task's ``model`` parameter; the worker swaps only the transformer.
SDXL fine-tunes (Juggernaut, Pony, Illustrious, NoobAI…) replace the UNet and both CLIP text encoders
(``unet``, ``text_encoder``, ``text_encoder_2``); the VAE stays the base's.

Sources: a single checkpoint file (FLUX: BFL or ComfyUI names, fp8/bf16/fp16 — converted by diffusers' single-file
loader; diffusers-named files are loaded directly. Qwen-Image: ComfyUI and diffusers files share the names, so they
are copied, scaled fp8 dequantized), or a Hugging Face diffusers repo (its ``transformer/`` folder).
Downloads follow ``fetch.py``'s rules: only Civitai and Hugging Face links, safetensors only, SHA-256 checked.

On Modal the import runs as a CPU function next to the models Volume (``modal_app.py``); on a GPU box, in a thread.
Progress goes to ``progress(dict)``: ``{"state": "downloading|converting|done|failed", "bytes", "total", "error"}``.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import threading
import time
from pathlib import Path
from typing import Callable
from urllib.parse import urljoin, urlsplit

from .fetch import DEFAULT_HOSTS, MAX_BYTES, REDIRECTS, _family, looks_like_safetensors

# The library's family → the base model folder whose text encoders and VAE a variant reuses.
FAMILIES = {"flux.1": "flux1-dev", "qwen-image": "qwen-image", "wan-2.2-t2v": "wan22-t2v", "wan-2.2-i2v": "wan22-i2v",
            "sdxl": "sdxl", "chroma": "chroma", "anima": "anima",
            "ltx-2.3": "ltx23",
            # MiniMax H3 has two transformer partitions in one base folder; each library family is one of them.
            "minimax-h3": "minimax-h3", "minimax-h3-ref": "minimax-h3"}
# The task family (tasks/__init__.py) → the library family its `model` parameter picks from.
TASK_FAMILIES = {"flux1-dev": "flux.1", "qwen-image": "qwen-image", "wan22-t2v": "wan-2.2-t2v",
                 "wan22-i2v": "wan-2.2-i2v", "sdxl": "sdxl", "chroma": "chroma", "anima": "anima",
                 "ltx23": "ltx-2.3", "h3-video": "minimax-h3", "h3-references": "minimax-h3-ref"}
# The transformers a family's variant can replace. Wan 2.2 A14B has two experts: `transformer` denoises the
# high-noise steps, `transformer_2` the low-noise ones; a fine-tune may ship either or both (the other stays the base's).
COMPONENTS = {"wan-2.2-t2v": ("transformer", "transformer_2"), "wan-2.2-i2v": ("transformer", "transformer_2"),
              "sdxl": ("unet", "text_encoder", "text_encoder_2"),
              "anima": ("transformer", "text_conditioner"),
              # H3's FL2VA / T2VA partition (`transformer/`) and its REF2VA one (`transformer_ref/`).
              "minimax-h3": ("transformer",), "minimax-h3-ref": ("transformer_ref",)}
# Families whose fine-tune is one checkpoint file (UNet + text encoders), and how their name reads in errors.
SINGLE_FILE = {"sdxl": "SDXL", "anima": "Anima"}
ROLES = {"high": "transformer", "low": "transformer_2"}


H3_FAMILIES = ("minimax-h3", "minimax-h3-ref")


def components(family: str) -> tuple[str, ...]:
    return COMPONENTS.get(family, ("transformer",))
ID = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
MAX_MODEL_BYTES = 48_000_000_000  # a bf16 Qwen-Image checkpoint is ≈ 41 GB

Progress = Callable[[dict], None]


def root(models_root: Path) -> Path:
    return models_root / "variants"


def variant_dir(models_root: Path, family: str, vid: str) -> Path:
    if family not in FAMILIES:
        raise ValueError(f"fine-tunes of {family!r} aren't supported (yet): {', '.join(FAMILIES)}")
    if not ID.match(vid):
        raise ValueError(f"bad model id {vid!r}")
    return root(models_root) / family / vid


def transformer_dir(models_root: Path, family: str, vid: str | None, component: str = "transformer",
                    kind: str = "fp8") -> Path:
    """The weights to load for one transformer: the base model's for ``base`` (or nothing), else the variant's — or
    the base's, when the variant doesn't replace that one (a Wan fine-tune of one expert). The base's is its copy of
    ``kind`` (else its fp8 one) once its bf16 weights were deleted (``fp8.weights_dir``)."""
    from .tasks import fp8

    base = fp8.weights_dir(models_root / FAMILIES[family] / component, fp8.is_text_encoder(component), kind)
    if not vid or vid == "base":
        return base
    d = variant_dir(models_root, family, vid)
    if not (d / ".complete").exists():
        return d / component  # not installed: the caller finds no weights there
    return d / component if (d / component).exists() else base


def variant_layout(models_root: Path, family: str, vid: str) -> str:
    """"full" (the released MiniMax H3 layout, the default) or "pruned" (AdaLN-pruned, ``tasks/h3_pruned.py``)."""
    return _read_json(variant_dir(models_root, family, vid) / "variant.json").get("layout") or "full"


def installed(models_root: Path, family: str, vid: str) -> bool:
    return (variant_dir(models_root, family, vid) / ".complete").exists()


def list_variants(models_root: Path) -> dict[str, list[dict]]:
    out: dict[str, list[dict]] = {}
    for family in FAMILIES:
        d = root(models_root) / family
        items = []
        for v in sorted(d.iterdir()) if d.exists() else []:
            if (v / ".complete").exists():
                meta = _read_json(v / "variant.json")
                items.append({"id": v.name, "name": meta.get("name", v.name), "bytes": meta.get("bytes")})
        out[family] = items
    return out


def remove(models_root: Path, family: str, vid: str) -> bool:
    d = variant_dir(models_root, family, vid)
    if not d.exists():
        return False
    shutil.rmtree(d, ignore_errors=True)
    return True


def _read_json(p: Path) -> dict:
    try:
        return json.loads(p.read_text())
    except (OSError, ValueError):
        return {}


# MARK: importing

def import_variant(models_root: Path, family: str, vid: str, name: str, files: list[dict] | None = None,
                   repo: str | None = None, progress: Progress = lambda _: None, tokens: dict | None = None,
                   extra_hosts: tuple[str, ...] = (), cancelled: Callable[[], bool] = lambda: False) -> Path:
    """Downloads and converts one variant; returns its folder. Raises on failure (and leaves nothing behind)."""
    from .tasks import fake_models

    dest = variant_dir(models_root, family, vid)
    base = models_root / FAMILIES[family]
    fake = fake_models()  # tests: no base model, no conversion — the file is kept as it is
    if not fake and not (base / ".complete").exists():
        raise RuntimeError(f"install the base model first ({FAMILIES[family]})")
    if (dest / ".complete").exists():
        progress({"state": "done"})
        return dest
    tokens = tokens if tokens is not None else {"civitai": os.environ.get("CIVITAI_TOKEN") or None,
                                                "huggingface": os.environ.get("HF_TOKEN") or None}
    parts = components(family)
    work = dest / ".work"
    shutil.rmtree(dest, ignore_errors=True)
    work.mkdir(parents=True)
    try:
        done: list[str] = []
        if repo:
            _download_repo_transformer(repo, work, tokens.get("huggingface"), progress, parts)
            done = [c for c in parts if (work / c).exists()]
        else:
            if not files:
                raise ValueError("nothing to import: give a file link or a Hugging Face repo")
            jobs = []
            if family in SINGLE_FILE:  # one checkpoint file holds the UNet and the text encoder(s)
                if len(files) != 1:
                    raise ValueError(f"an {SINGLE_FILE[family]} fine-tune is one checkpoint file")
                ckpt = work / "checkpoint.safetensors"
                download_file(files[0]["url"], ckpt, files[0].get("sha256"), tokens,
                              (lambda p: progress({**p, "file": 1, "files": 1})), extra_hosts, cancelled)
                progress({"state": "converting", "file": 1, "files": 1})
                _refuse_gguf(family, ckpt)
                if fake:
                    (work / parts[0]).mkdir()
                    os.replace(ckpt, work / parts[0] / "diffusion_pytorch_model.safetensors")
                else:
                    SINGLE_FILE_CONVERTERS[family](ckpt, base, work)
                    ckpt.unlink(missing_ok=True)
                done = [c for c in parts if (work / c).exists()]
            for f in [] if family in SINGLE_FILE else files:
                role = (f.get("role") or "").lower()
                if len(parts) > 1 and role not in ROLES:
                    raise ValueError("a Wan 2.2 fine-tune file must say which expert it is (high or low noise)")
                jobs.append((ROLES.get(role, parts[0]) if len(parts) > 1 else parts[0], f))
            if len({c for c, _ in jobs}) != len(jobs):
                raise ValueError("two files for the same transformer")
            for i, (component, f) in enumerate(jobs):
                ckpt = work / f"checkpoint-{component}.safetensors"
                download_file(f["url"], ckpt, f.get("sha256"), tokens,
                              (lambda p, i=i: progress({**p, "file": i + 1, "files": len(jobs)})), extra_hosts,
                              cancelled)
                progress({"state": "converting", "file": i + 1, "files": len(jobs)})
                _refuse_gguf(family, ckpt)
                out = work / component
                if fake:
                    out.mkdir()
                    os.replace(ckpt, out / "diffusion_pytorch_model.safetensors")
                else:
                    convert_checkpoint(family, ckpt, base, out, component)
                    ckpt.unlink(missing_ok=True)
                done.append(component)
        if not done:
            raise ValueError("nothing was imported")
        size = 0
        for component in done:
            os.replace(work / component, dest / component)
            size += sum(p.stat().st_size for p in (dest / component).glob("*") if p.is_file())
        meta = {"id": vid, "name": name, "family": family, "bytes": size, "components": done,
                "source": repo or [f.get("url") for f in files or []], "added": time.time()}
        if family in H3_FAMILIES:
            meta["layout"] = h3_layout(dest / done[0])
        (dest / "variant.json").write_text(json.dumps(meta))
        (dest / ".complete").write_text("{}")
        progress({"state": "done", "bytes": size})
        return dest
    except BaseException:
        shutil.rmtree(dest, ignore_errors=True)
        raise
    finally:
        shutil.rmtree(work, ignore_errors=True)


def download_file(url: str, dest: Path, sha256: str | None, tokens: dict, progress: Progress,
                  extra_hosts: tuple[str, ...] = (), cancelled: Callable[[], bool] = lambda: False) -> None:
    """One file from a Civitai / Hugging Face link (redirects to their CDNs followed, the key sent only to the site)."""
    import httpx

    parts = urlsplit(url)
    host = (parts.hostname or "").lower().removeprefix("www.")
    if host not in set(DEFAULT_HOSTS) | set(extra_hosts):
        raise ValueError(f"the server only downloads from {', '.join(DEFAULT_HOSTS)}, not {host or url!r}")
    if parts.scheme != "https" and not (parts.scheme == "http" and host in extra_hosts):
        raise ValueError("only https links")
    token = tokens.get(_family(host) or "")
    hasher, done, head = hashlib.sha256(), 0, b""
    with httpx.Client(timeout=httpx.Timeout(60.0, read=300.0), follow_redirects=False) as client:
        for hop in range(10):
            headers = {"User-Agent": "aistudio-gpu"}
            if hop == 0 and token:
                headers["Authorization"] = f"Bearer {token}"
            with client.stream("GET", url, headers=headers) as r:
                if r.status_code in REDIRECTS and "location" in r.headers:
                    url = urljoin(url, r.headers["location"])
                    continue
                if r.status_code in (401, 403):
                    raise PermissionError("the site wants an API key for this file (the civitai / huggingface "
                                          "Modal secret; a GPU box: CIVITAI_TOKEN / HF_TOKEN)")
                if r.status_code != 200:
                    raise RuntimeError(f"HTTP {r.status_code} from {urlsplit(url).hostname}")
                total = int(r.headers.get("content-length") or 0) or None
                if total and total > MAX_MODEL_BYTES:
                    raise ValueError(f"the file is {total / 1e9:.1f} GB; the limit is {MAX_MODEL_BYTES / 1e9:.0f} GB")
                last = 0.0
                with open(dest, "wb") as out:
                    for chunk in r.iter_bytes(1 << 20):
                        if cancelled():
                            raise InterruptedError("cancelled")
                        if len(head) < 9:
                            head += chunk[:9 - len(head)]
                            if len(head) == 9 and not (looks_like_safetensors(head) or head[:4] == GGUF_MAGIC):
                                raise ValueError("the link isn't a .safetensors (or Wan 2.2 .gguf) file")
                        out.write(chunk)
                        hasher.update(chunk)
                        done += len(chunk)
                        if time.monotonic() - last > 1.0:
                            last = time.monotonic()
                            progress({"state": "downloading", "bytes": done, "total": total})
                break
        else:
            raise RuntimeError("too many redirects")
    if sha256 and hasher.hexdigest() != sha256.lower():
        raise ValueError("the download doesn't match the file's published SHA-256; try again")
    progress({"state": "downloading", "bytes": done, "total": done})


def _download_repo_transformer(repo: str, work: Path, token: str | None, progress: Progress,
                               parts: tuple[str, ...] = ("transformer",)) -> None:
    """A Hugging Face diffusers repo's transformer folders (``owner/name`` or ``owner/name@revision``)."""
    os.environ.pop("HF_HUB_OFFLINE", None)
    from huggingface_hub import snapshot_download

    repo_id, _, revision = repo.partition("@")
    progress({"state": "downloading"})
    # Safetensors and their configs only: an SDXL repo also has flax, onnx and openvino copies.
    snapshot_download(repo_id, revision=revision or None, local_dir=work, token=token,
                      allow_patterns=[f"{c}/*.safetensors" for c in parts] + [f"{c}/*.json" for c in parts])
    for c in parts:
        d = work / c
        if d.exists() and any(p for p in d.glob("*.safetensors") if ".fp16" not in p.name):
            # fp16 copies next to the full-precision files (`x.fp16.safetensors`, shards `x.fp16-00001-of-…`, their
            # `….index.fp16.json`): keep one set, the plain files.
            for p in [*d.glob("*.fp16.safetensors"), *d.glob("*.fp16-*.safetensors"), *d.glob("*.fp16.json")]:
                p.unlink()
    for c in parts:
        if (work / c).exists() and not any((work / c).glob("*.safetensors")):
            shutil.rmtree(work / c)
    if not any((work / c).exists() for c in parts):
        raise ValueError(f"{repo} has no {' or '.join(parts)}/*.safetensors")


def convert_checkpoint(family: str, ckpt: Path, base: Path, out: Path, component: str = "transformer") -> None:
    """A single-file transformer checkpoint → a diffusers transformer folder (bf16), with the base's config."""
    import torch
    from diffusers import ChromaTransformer2DModel, FluxTransformer2DModel
    from safetensors import safe_open

    if family == "qwen-image":
        return copy_diffusers_named(ckpt, base / component, out)
    if family.startswith("wan-2.2"):
        return convert_wan(ckpt, base / component, out)
    if family == "ltx-2.3":
        return convert_ltx23(ckpt, base / component, out)
    if family in H3_FAMILIES:
        return convert_minimax_h3(ckpt, base / component, out)
    assert family in ("flux.1", "chroma")
    # Chroma is Flux's layout with a pruned modulation (its own diffusers class and single-file conversion).
    model_class = ChromaTransformer2DModel if family == "chroma" else FluxTransformer2DModel
    with safe_open(str(ckpt), "pt") as f:
        keys = list(f.keys())
    prefix = "transformer." if any(k.startswith("transformer.transformer_blocks.") for k in keys) else ""
    if any(k.startswith(prefix + "transformer_blocks.") for k in keys):
        # Already diffusers names: build from the base's config and load the weights as they are.
        from safetensors.torch import load_file

        config = model_class.load_config(str(base / "transformer"))
        with torch.device("meta"):
            model = model_class.from_config(config)
        state = {k[len(prefix):]: v.to(torch.bfloat16) for k, v in load_file(str(ckpt)).items()
                 if k.startswith(prefix)}
        model.load_state_dict(state, strict=True, assign=True)
    else:
        # BFL / ComfyUI names (`double_blocks.*`, `model.diffusion_model.*`), fp8 included: diffusers converts them.
        model = model_class.from_single_file(str(ckpt), config=str(base), subfolder="transformer",
                                             torch_dtype=torch.bfloat16, local_files_only=True)
    model.to(torch.bfloat16).save_pretrained(str(out), max_shard_size="5GB")


def convert_sdxl(ckpt: Path, base: Path, out: Path) -> None:
    """An SDXL single-file checkpoint (the original SGM layout Civitai serves: ``model.diffusion_model.*``,
    ``conditioner.embedders.*``) → diffusers folders ``out/unet``, ``out/text_encoder`` and ``out/text_encoder_2``
    (bf16), with the base's configs. The checkpoint's VAE is ignored: the base's stays."""
    import torch
    from diffusers import AutoencoderKL, StableDiffusionXLPipeline

    try:
        pipe = StableDiffusionXLPipeline.from_single_file(
            str(ckpt), config=str(base), vae=AutoencoderKL.from_pretrained(base / "vae", variant="fp16"),
            torch_dtype=torch.bfloat16, local_files_only=True)
    except Exception as e:  # noqa: BLE001
        raise ValueError(f"this file isn't a full SDXL checkpoint (UNet and both text encoders): {e}") from e
    for component in ("unet", "text_encoder", "text_encoder_2"):
        getattr(pipe, component).to(torch.bfloat16).save_pretrained(str(out / component), max_shard_size="5GB")


def convert_anima(ckpt: Path, base: Path, out: Path) -> None:
    """An Anima ComfyUI single-file checkpoint (the Cosmos-2.0 names under ``net.`` or ``model.diffusion_model.``, the
    text conditioner as ``llm_adapter.*``, fp8 or bf16) → ``out/transformer`` and, when the file has one,
    ``out/text_conditioner`` (bf16, sharded like the base). The VAE and Qwen3 text encoder in a full checkpoint are
    ignored: the base's stay. A file without ``llm_adapter`` keeps the base's text conditioner."""
    from diffusers.loaders.single_file_utils import convert_cosmos_transformer_checkpoint_to_diffusers
    from safetensors import safe_open

    probe = "blocks.0.self_attn.q_proj.weight"
    with safe_open(str(ckpt), "pt") as f:
        keys = set(f.keys())
        prefix = next((p for p in ANIMA_PREFIXES if p + probe in keys), None)
        if prefix is None:
            raise ValueError("this file isn't an Anima checkpoint (no blocks.0.self_attn.q_proj.weight)")
        adapter = prefix + "llm_adapter."
        conditioner = {k[len(adapter):]: _dequantized(f, keys, k) for k in keys if k.startswith(adapter)
                       and not k.endswith((".scale_weight", ".scale_input"))}
        original = {"net." + k[len(prefix):]: _dequantized(f, keys, k) for k in keys
                    if k.startswith(prefix) and not k.startswith(adapter)
                    and not k.endswith((".scale_weight", ".scale_input")) and k != "scaled_fp8"}
    state = convert_cosmos_transformer_checkpoint_to_diffusers(original)
    names = _base_names(base / "transformer")
    _check_complete(names, set(state))
    if conditioner:
        cond_names = _base_names(base / "text_conditioner")
        _check_complete(cond_names, set(conditioner))
        _write_shards(((n, conditioner.pop(n)) for n in cond_names), out / "text_conditioner")
        shutil.copy(base / "text_conditioner" / "config.json", out / "text_conditioner" / "config.json")
    _write_shards(((n, state.pop(n)) for n in names), out / "transformer")
    shutil.copy(base / "transformer" / "config.json", out / "transformer" / "config.json")


ANIMA_PREFIXES = ("net.", "model.diffusion_model.", "diffusion_model.", "")
SINGLE_FILE_CONVERTERS = {"sdxl": convert_sdxl, "anima": convert_anima}

PREFIXES = ("model.diffusion_model.", "diffusion_model.", "transformer.", "")
SHARD_BYTES = 5 * 2**30


def copy_diffusers_named(ckpt: Path, base_transformer: Path, out: Path) -> None:
    """A checkpoint whose transformer already has the base's diffusers names (Qwen-Image: ComfyUI and diffusers
    files alike), under any of ``PREFIXES``; the VAE and text encoders of a full checkpoint are left out. Weights are
    written as bf16 in 5 GB shards, one tensor at a time (memory stays around the largest tensor). fp8 files are
    accepted, ComfyUI's "scaled" ones too (each ``weight`` times its ``scale_weight``)."""
    from safetensors import safe_open

    names = _base_names(base_transformer)
    with safe_open(str(ckpt), "pt") as f:
        keys = set(f.keys())
        prefix = max(PREFIXES, key=lambda p: sum(1 for n in names if p + n in keys))
        _check_complete(names, {k[len(prefix):] for k in keys if k.startswith(prefix)})
        _write_shards(((n, _dequantized(f, keys, prefix + n)) for n in names), out)
    shutil.copy(base_transformer / "config.json", out / "config.json")


def convert_wan(ckpt: Path, base_transformer: Path, out: Path) -> None:
    """One Wan 2.2 expert: the official / ComfyUI names (``blocks.N.self_attn.q``…, KJ's scaled fp8 included) are
    renamed to diffusers' by diffusers' own converter; diffusers-named files are copied. A GGUF file (ComfyUI-GGUF's
    Q8_0, Q6_K, …) is dequantized first. bf16 output."""
    from safetensors import safe_open

    names = _base_names(base_transformer)
    if _is_gguf(ckpt):
        return _write_wan_state(load_gguf_state(ckpt), names, base_transformer, out)
    with safe_open(str(ckpt), "pt") as f:
        keys = set(f.keys())
        prefix = max(PREFIXES, key=lambda p: sum(1 for n in names if p + n in keys))
        diffusers_named = sum(1 for n in names if prefix + n in keys) > len(names) // 2
        if not diffusers_named:
            prefix = next((p for p in PREFIXES if any(k.startswith(p + "blocks.") for k in keys)), "")
            state = {k[len(prefix):]: _dequantized(f, keys, k) for k in keys if k.startswith(prefix)
                     and not k.endswith((".scale_weight", ".scale_input")) and k != "scaled_fp8"}
    if diffusers_named:
        return copy_diffusers_named(ckpt, base_transformer, out)
    from diffusers.loaders.single_file_utils import convert_wan_transformer_to_diffusers

    state = convert_wan_transformer_to_diffusers(state)
    _check_complete(names, set(state))
    _write_shards(((n, state.pop(n)) for n in names), out)
    shutil.copy(base_transformer / "config.json", out / "config.json")


LTX_SCALE_SUFFIXES = (".weight_scale", ".input_scale", ".scale_weight", ".scale_input", ".comfy_quant", ".scaled_fp8")


def convert_ltx23(ckpt: Path, base_transformer: Path, out: Path) -> None:
    """A ComfyUI LTX-2.3 single file (the original names under ``model.diffusion_model.``, next to the VAEs, the
    vocoder and the text projection; bf16 or fp8, ComfyUI's ``weight_scale`` files included) → the base's diffusers
    transformer folder (bf16). diffusers' ``convert_ltx2_transformer_to_diffusers`` renames the weights (and drops the
    embeddings connectors: the base's connectors stay); it doesn't know LTX-2.3's ``prompt_adaln_single`` /
    ``audio_prompt_adaln_single`` (diffusers: ``prompt_adaln`` / ``audio_prompt_adaln``, as its LoRA converter has
    them). Only the names are renamed up front; tensors are read, dequantized and written one at a time."""
    from diffusers.loaders.single_file_utils import convert_ltx2_transformer_to_diffusers
    from safetensors import safe_open

    names = _base_names(base_transformer)
    with safe_open(str(ckpt), "pt") as f:
        keys = set(f.keys())
        prefix = next((p for p in PREFIXES if any(k.startswith(p + "transformer_blocks.0.") for k in keys)), None)
        if prefix is None:
            raise ValueError("this file isn't an LTX-2.3 checkpoint (no transformer_blocks.0 weights)")
        kept = [k for k in keys if k.startswith(prefix) and not k.endswith(LTX_SCALE_SUFFIXES)]
        # name → the file's key (the converter only moves values, so the keys stand in for the tensors)
        renamed = convert_ltx2_transformer_to_diffusers({"model.diffusion_model." + k[len(prefix):]: k for k in kept})
        source = {n.replace("prompt_adaln_single", "prompt_adaln"): k for n, k in renamed.items()}
        _check_complete(names, set(source))
        _write_shards(((n, _dequantized(f, keys, source[n])) for n in names), out)
    shutil.copy(base_transformer / "config.json", out / "config.json")


H3_PREFIXES = ("model.diffusion_model.", "diffusion_model.", "")
H3_QUANT_FORMATS = ("int8", "float8", "asym_w4a8", "w4a8")  # ComfyUI formats this reads (not: int4, nvfp4…)
# A W4A8 weight's side tensors (comfy-kitchen's storage): per-group relative scales, per-row scales, the 16-level
# codebook and an optional per-group correction. They're read with their weight, never converted on their own.
W4A8_SUFFIXES = (".weight_s_rel", ".weight_s_channel", ".weight_codebook", ".weight_correction")
W4A8_ROWS = 4096  # rows decoded per batch: the codes and float32 values of one batch stay ≈ 0.5 GB for fc1


def h3_layout(transformer: Path) -> str:
    """"pruned" for a transformer folder saved by the AdaLN-pruned class, else "full"."""
    return "pruned" if "Pruned" in str(_read_json(transformer / "config.json").get("_class_name", "")) else "full"


def _h3_quant_note(fmt: str, note: dict) -> tuple:
    """(format, convrot, ConvRot group size, quantization group size) from one layer's note. W4A8 weights are always
    stored rotated (comfy-kitchen's decode rotates them back unconditionally), so their ConvRot is implied."""
    if not fmt.startswith(H3_QUANT_FORMATS):
        raise ValueError(f"this quantization ({fmt or 'unknown'}) isn't supported; pick the bf16, fp8, int8 or "
                         "w4a8 file")
    if "w4a8" in fmt:
        return fmt, True, int(note.get("convrot_groupsize") or 256), int(note.get("group_size") or 16)
    # ComfyUI writes e.g. {"format": "int8_tensorwise", "convrot": true, "convrot_groupsize": 256, "per_row": true}.
    return fmt, bool(note.get("convrot")), int(note.get("convrot_groupsize") or note.get("group_size") or 256), 0


def _h3_quant_info(f, keys: set, prefix: str = "") -> dict:
    """ComfyUI's per-layer quantization notes: ``X.weight`` → (format, convrot, ConvRot group, quant group). They
    come from the file's ``_quantization_metadata`` (``{"layers": {"blocks.0.attn.qkv_proj": {...}}}``, the only
    place W4A8 files keep them) and from ``X.comfy_quant`` tensors (uint8 holding JSON), which win where both exist.
    Refuses formats other than int8, fp8 and W4A8."""
    info = {}
    meta = (f.metadata() or {}).get("_quantization_metadata")
    if meta:
        try:
            layers = json.loads(meta).get("layers") or {}
        except (ValueError, AttributeError) as e:
            raise ValueError(f"unreadable _quantization_metadata ({e})") from e
        for layer, note in layers.items():
            key = prefix + layer + ".weight"
            if key in keys and isinstance(note, dict):
                info[key] = _h3_quant_note(str(note.get("format", "")), note)
    for k in sorted(keys):
        if not k.endswith(".comfy_quant"):
            continue
        try:
            note = json.loads(bytes(f.get_tensor(k).tolist()).decode())
            fmt = str(note.get("format", ""))
        except (ValueError, AttributeError) as e:
            raise ValueError(f"unreadable quantization note {k} ({e})") from e
        info[k[: -len("comfy_quant")] + "weight"] = _h3_quant_note(fmt, note)
    return info


def decode_w4a8(q, s_rel, s_channel, codebook=None, correction=None, group_size: int = 16,
                convrot_group: int = 256):
    """comfy-kitchen's W4A8 storage → the layer's float32 weight [N, K] in its original (unrotated) basis.

    Mirrors ``comfy_kitchen.backends.eager.w4a8_int8.dequantize_w4a8_int8_weight`` (Apache-2.0), 4-bit only:
    ``q`` int8 [N, K/2], two codes a byte (even column in the low nibble); a code picks one of the 16 ``codebook``
    levels (none: the uniform ``code - 8``), times its group's ``s_rel`` (stored as float8 e4m3 bytes), rounded and
    clamped to the int8 grid; that times the row's ``s_channel``, plus the group's ``correction`` if any; then each
    ConvRot group is rotated back by the self-inverse Hadamard matrix. Rows go in batches of ``W4A8_ROWS`` into one
    preallocated output, so the int64 codes never exist for the whole layer."""
    import torch

    from .tasks.h3_pruned import _hadamard

    n, cols = q.shape
    if s_rel.dim() != 2 or s_rel.shape[0] != n:
        raise ValueError(f"s_rel must be [{n}, K/{group_size}], got {list(s_rel.shape)}")
    groups = s_rel.shape[1]
    k = groups * group_size
    if cols * 2 != k:
        raise ValueError(f"packed width {cols} isn't 4-bit for K={k} (3-, 5- and 6-bit W4A8 aren't supported)")
    if k % convrot_group:
        raise ValueError(f"K={k} isn't a multiple of the ConvRot group size {convrot_group}")
    if s_rel.dtype == torch.uint8:  # safetensors keeps e4m3 scales as raw bytes
        s_rel = s_rel.view(torch.float8_e4m3fn)
    levels = (codebook.to(torch.float32) if codebook is not None
              else torch.arange(16, dtype=torch.float32) - 8.0)
    if levels.numel() != 16:
        raise ValueError(f"a 4-bit codebook has 16 levels, got {levels.numel()}")
    h = _hadamard(convrot_group, "cpu", torch.float32)
    out = torch.empty((n, k), dtype=torch.float32)
    packed = q.view(torch.uint8)
    for r in range(0, n, W4A8_ROWS):
        e = min(n, r + W4A8_ROWS)
        b = packed[r:e]
        codes = torch.stack((b & 15, b >> 4), dim=-1).reshape(e - r, k).long()
        v = levels[codes].view(e - r, groups, group_size)
        v.mul_(s_rel[r:e].to(torch.float32).unsqueeze(-1)).round_().clamp_(-127, 127)
        v.mul_(s_channel[r:e].to(torch.float32).view(-1, 1, 1))
        if correction is not None:
            v.add_(correction[:, r:e].t().to(torch.float32).unsqueeze(-1))
        out[r:e] = (v.view(e - r, k // convrot_group, convrot_group) @ h).view(e - r, k)
    return out


def _h3_tensor(f, keys: set, key: str, quant: dict):
    """One tensor of a ComfyUI H3 file. int8 weights: ``weight × weight_scale``, and with ConvRot the rows' groups
    rotated back by the (self-inverse) Hadamard matrix; fp8: times its scale; the rest as stored."""
    import torch

    t = f.get_tensor(key)
    if t.dtype == torch.int8 and key in quant and "w4a8" in quant[key][0]:
        _, _, convrot_group, group_size = quant[key]
        side = {s: f.get_tensor(key + s) if key + s in keys else None
                for s in ("_s_rel", "_s_channel", "_codebook", "_correction")}
        if side["_s_rel"] is None or side["_s_channel"] is None:
            raise ValueError(f"{key} is W4A8 but its s_rel / s_channel scales are missing")
        return decode_w4a8(t, side["_s_rel"], side["_s_channel"], side["_codebook"], side["_correction"],
                           group_size, convrot_group).to(torch.bfloat16).contiguous()
    if t.dtype == torch.int8:
        if key not in quant or not quant[key][0].startswith("int8"):
            raise ValueError(f"{key} is int8 but has no int8 quantization note; pick the bf16, fp8, int8 or w4a8 file")
        _, convrot, group, _ = quant[key]
        w = t.to(torch.float32) * f.get_tensor(key + "_scale").to(torch.float32)
        if convrot:
            from .tasks.h3_pruned import _hadamard

            n, k = w.shape
            if k % group:
                raise ValueError(f"{key}: {k} columns aren't a multiple of the ConvRot group size {group}")
            w = (w.reshape(n, k // group, group) @ _hadamard(group, "cpu", torch.float32)).reshape(n, k)
        return w.to(torch.bfloat16).contiguous()
    if t.dtype in (torch.float8_e4m3fn, torch.float8_e5m2):
        return _dequantized(f, keys, key)
    return t.contiguous()


def _h3_to_diffusers(state: dict, pruned: bool) -> dict:
    """ComfyUI names → diffusers' (``convert_minimax_h3_transformer_checkpoint_to_diffusers``, which splits the fused
    qkv and swaps the fc1 halves). A pruned file's own tensors (the timestep table, the folded AdaLN biases, the
    affine map) are renamed here, since that converter only knows the released layout. Consumes ``state``."""
    from diffusers.loaders.single_file_utils import convert_minimax_h3_transformer_checkpoint_to_diffusers

    extra = {}
    if pruned:
        for k in list(state):
            if k == "adaln_t_table":
                extra["time_embedder.table"] = state.pop(k)
            elif k in ("adaln_basis", "adaln_mean"):
                extra[k] = state.pop(k)
            elif k == "final_layer.adaln_proj.linear.bias":
                extra["norm_out.folded_bias"] = state.pop(k)
            elif k.startswith("blocks.") and k.endswith(".adaln_proj.linear.bias"):
                extra["transformer_" + k[: -len("linear.bias")] + "folded_bias"] = state.pop(k)
    return {**convert_minimax_h3_transformer_checkpoint_to_diffusers(state, {}, qkv_layout="stacked"), **extra}


PRUNED_AFFINE = "minimax-h3-pruned-affine"  # the reference pruned checkpoint's affine maps (download.py)


def convert_minimax_h3(ckpt: Path, base_transformer: Path, out: Path) -> None:
    """A ComfyUI MiniMax H3 transformer file (bf16, fp8 or ConvRot int8; the released layout or the community's
    AdaLN-pruned one) → a diffusers folder in the same layout (bf16, the class's float32 modules kept). The released
    layout is checked against the base's names and takes its config; the pruned one against a meta-device
    ``MiniMaxH3PrunedTransformer3DModel`` and gets ``PRUNED_CONFIG``. Memory: each block's tensors are read,
    dequantized, converted and written before the next block's, so it stays around one block (≈ 1 GB), never the
    whole file."""
    import torch
    from diffusers.models.transformers.transformer_minimax_h3 import MiniMaxH3Transformer3DModel
    from safetensors import safe_open

    from .tasks.h3_pruned import PRUNED_CONFIG, MiniMaxH3PrunedTransformer3DModel

    with safe_open(str(ckpt), "pt") as f:
        keys = set(f.keys())
        prefix = next((p for p in H3_PREFIXES if any(k.startswith(p + "blocks.0.") for k in keys)), None)
        if prefix is None:
            raise ValueError("this file isn't a MiniMax H3 checkpoint (no blocks.0 weights)")
        quant = _h3_quant_info(f, keys, prefix)
        source = {k[len(prefix):]: k for k in keys if k.startswith(prefix)
                  and not k.endswith(LTX_SCALE_SUFFIXES + W4A8_SUFFIXES) and k != "scaled_fp8"}
        pruned = "adaln_t_table" in source
        # The converted names, from the shapes alone (meta tensors): completeness is known before anything is written.
        probe = {n: torch.empty(f.get_slice(k).get_shape(), device="meta") for n, k in source.items()}
        have = set(_h3_to_diffusers(probe, pruned))
        # Some pruned files (DaSiWa's) leave out the affine map back to the released timestep embedding, which only
        # LoRAs trained on the released layout (the Turbo LoRA) need. Their timestep tables match the reference
        # pruned checkpoint's partition to ~1 %, so its map is borrowed (`minimax-h3-pruned-affine`, a few KB).
        affine = {}
        if pruned and not {"adaln_basis", "adaln_mean"} <= have:
            path = base_transformer.parent.parent / PRUNED_AFFINE / base_transformer.name / "adaln_affine.safetensors"
            if not path.exists():
                raise RuntimeError(f"install {PRUNED_AFFINE} first (this pruned file has no adaln_basis / adaln_mean)")
            from safetensors.torch import load_file

            affine = {k: v for k, v in load_file(str(path)).items() if k in ("adaln_basis", "adaln_mean")}
            have |= set(affine)
        if pruned:
            with torch.device("meta"):
                expected = list(MiniMaxH3PrunedTransformer3DModel(**PRUNED_CONFIG).state_dict())
            keep = MiniMaxH3PrunedTransformer3DModel._keep_in_fp32_modules
        else:
            expected = _base_names(base_transformer)
            keep = MiniMaxH3Transformer3DModel._keep_in_fp32_modules
        _check_complete(expected, have)
        wanted = set(expected)
        groups: dict[str, list[str]] = {}
        for n in source:
            groups.setdefault(".".join(n.split(".")[:2]) if n.startswith("blocks.") else "", []).append(n)

        def tensors():
            for name, t in affine.items():
                yield name, t.to(torch.float32).contiguous()
            for g in sorted(groups):
                state = {n: _h3_tensor(f, keys, source[n], quant) for n in groups[g]}
                for name, t in _h3_to_diffusers(state, pruned).items():
                    if name in wanted:
                        fp32 = any(m in name for m in keep or ())
                        yield name, t.to(torch.float32 if fp32 else torch.bfloat16).contiguous()

        _write_shards(tensors(), out)
    if pruned:
        (out / "config.json").write_text(json.dumps({"_class_name": "MiniMaxH3PrunedTransformer3DModel",
                                                     **PRUNED_CONFIG}, indent=2))
    else:
        shutil.copy(base_transformer / "config.json", out / "config.json")


GGUF_MAGIC = b"GGUF"


def _is_gguf(path: Path) -> bool:
    with open(path, "rb") as f:
        return f.read(4) == GGUF_MAGIC


def _refuse_gguf(family: str, ckpt: Path) -> None:
    if not family.startswith("wan-2.2") and _is_gguf(ckpt):
        raise ValueError("GGUF fine-tunes install for Wan 2.2 only; pick this model's .safetensors file")


def load_gguf_state(path: Path) -> dict:
    """Every tensor of a GGUF file as bf16, under its own names (dequantized one at a time by diffusers' GGUF code:
    Q8_0, Q6_K, Q5_K, Q4_K…; F16 / F32 as they are). GGUF stores dims reversed; the reader gives torch order."""
    import torch
    from diffusers.models.model_loading_utils import load_gguf_checkpoint
    from diffusers.quantizers.gguf.utils import dequantize_gguf_tensor

    state = load_gguf_checkpoint(str(path), return_tensors=True)
    for k in list(state):
        state[k] = dequantize_gguf_tensor(state[k]).to(torch.bfloat16).contiguous()
    return state


def _write_wan_state(state: dict, names: list[str], base_transformer: Path, out: Path) -> None:
    """A Wan expert's tensors (diffusers or official names, under any of ``PREFIXES``) → the base's layout."""
    prefix = max(PREFIXES, key=lambda p: sum(1 for n in names if p + n in state))
    if sum(1 for n in names if prefix + n in state) > len(names) // 2:
        state = {k[len(prefix):]: v for k, v in state.items() if k.startswith(prefix)}
    else:
        from diffusers.loaders.single_file_utils import convert_wan_transformer_to_diffusers

        prefix = next((p for p in PREFIXES if any(k.startswith(p + "blocks.") for k in state)), "")
        state = convert_wan_transformer_to_diffusers({k[len(prefix):]: v for k, v in state.items()
                                                      if k.startswith(prefix)})
    _check_complete(names, set(state))
    _write_shards(((n, state.pop(n)) for n in names), out)
    shutil.copy(base_transformer / "config.json", out / "config.json")


def _dequantized(f, keys: set, key: str):
    """One tensor as bf16; fp8 weights times their scale when the file has one: ``x.scale_weight`` (ComfyUI "scaled"
    fp8) or ``x.weight_scale`` (ComfyUI's mixed-precision files; for the key ``x.weight``)."""
    import torch

    t = f.get_tensor(key)
    if t.dtype in (torch.float8_e4m3fn, torch.float8_e5m2):
        scale = next((s for s in (key.rpartition(".")[0] + ".scale_weight", key + "_scale") if s in keys), None)
        t = t.to(torch.float32) * (f.get_tensor(scale).to(torch.float32) if scale else 1.0)
    return t.to(torch.bfloat16).contiguous()


def _check_complete(names: list[str], have: set) -> None:
    missing = [n for n in names if n not in have]
    if missing:
        raise ValueError(f"this file isn't a full fine-tune of the base model ({len(missing)} of its "
                         f"{len(names)} weights are missing, e.g. {missing[0]}); a LoRA goes in the LoRAs section")


def _write_shards(tensors, out: Path) -> None:
    """(name, bf16 tensor) pairs → diffusers' sharded layout (5 GB shards and an index), written as they come."""
    from safetensors.torch import save_file

    out.mkdir(parents=True, exist_ok=True)
    shard: dict = {}
    shard_bytes, files, weight_map = 0, [], {}

    def flush():
        nonlocal shard, shard_bytes
        if shard:
            name = f"part-{len(files) + 1:05d}.safetensors"
            save_file(shard, str(out / name), metadata={"format": "pt"})
            files.append(name)
            weight_map.update({k: name for k in shard})
            shard, shard_bytes = {}, 0

    for n, t in tensors:
        size = t.numel() * t.element_size()
        if shard_bytes + size > SHARD_BYTES:
            flush()
        shard[n] = t
        shard_bytes += size
    flush()
    final = {}
    for i, name in enumerate(files, 1):
        new = f"diffusion_pytorch_model-{i:05d}-of-{len(files):05d}.safetensors"
        os.replace(out / name, out / new)
        final[name] = new
    (out / "diffusion_pytorch_model.safetensors.index.json").write_text(json.dumps(
        {"metadata": {}, "weight_map": {k: final[v] for k, v in weight_map.items()}}))


def _base_names(transformer: Path) -> list[str]:
    """The base transformer's weight names (from its shard index, else its safetensors headers)."""
    index = transformer / "diffusion_pytorch_model.safetensors.index.json"
    if index.exists():
        return sorted(json.loads(index.read_text())["weight_map"])
    from safetensors import safe_open

    names = []
    for f in sorted(transformer.glob("*.safetensors")):
        with safe_open(str(f), "pt") as sf:
            names += list(sf.keys())
    return sorted(names)


# MARK: running imports

class Imports:
    """Imports running on this machine (a GPU box, tests): one thread each, progress kept here. The API's view of
    variants: ``start``, ``listing``, ``remove`` (the Modal front desk has its own, see ``modal_app.py``)."""

    def __init__(self, models_root: Path, extra_hosts: tuple[str, ...] = ()):
        self.models_root, self.extra_hosts = models_root, extra_hosts
        self.states: dict[str, dict] = {}
        self._cancel: dict[str, threading.Event] = {}
        self.lock = threading.Lock()

    def start(self, family: str, vid: str, name: str, files: list[dict] | None, repo: str | None) -> dict:
        variant_dir(self.models_root, family, vid)  # validates
        key = f"{family}/{vid}"
        with self.lock:
            if self.states.get(key, {}).get("state") in ("downloading", "converting", "starting"):
                return self.states[key]
            self.states[key] = {"state": "starting"}
            self._cancel[key] = threading.Event()

        def progress(p: dict):
            with self.lock:
                self.states[key] = {**self.states.get(key, {}), **p}

        def run():
            try:
                import_variant(self.models_root, family, vid, name, files, repo, progress,
                               extra_hosts=self.extra_hosts, cancelled=self._cancel[key].is_set)
            except BaseException as e:  # noqa: BLE001
                progress({"state": "failed", "error": f"{type(e).__name__}: {e}"})

        threading.Thread(target=run, daemon=True, name=f"import-{vid}").start()
        return self.states[key]

    def status(self) -> dict[str, dict]:
        with self.lock:
            return dict(self.states)

    def listing(self) -> dict:
        return {"families": list_variants(self.models_root),
                "imports": {k: v for k, v in self.status().items() if v.get("state") != "done"}}

    def remove(self, family: str, vid: str) -> bool:
        self.cancel(family, vid)
        with self.lock:
            self.states.pop(f"{family}/{vid}", None)
        return remove(self.models_root, family, vid)

    def cancel(self, family: str, vid: str) -> None:
        ev = self._cancel.get(f"{family}/{vid}")
        if ev:
            ev.set()
