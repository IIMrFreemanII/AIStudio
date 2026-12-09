"""fp8 weights for the biggest models (MiniMax H3, H3 Image, LTX-2.3, LongCat Avatar): half the GPU memory for
their transformers and text encoders on the same GPU, and fp8 tensor-core matmuls for their Linear layers.

A converted ``nn.Linear`` keeps its weight as fp8 e4m3 with one float32 scale per output channel (``w_scale``, a second
parameter beside ``weight``): the format of unsloth's and Lightricks' fp8 files, made here from our own bf16 weights at
load time (on the GPU: a moment), so nothing new is downloaded. Layers that steer the whole model stay bf16: AdaLN
modulation, timestep and embedding projections, norms, output heads, and (in text encoders) the vision tower and LM
head. ``AISTUDIO_PRECISION_<FAMILY>=bf16`` keeps a family in bf16 (``wanted``).

Converted parts are stored as copies beside their bf16 folders (``save_copy``). For MiniMax H3, H3 Image and LTX-2.3
the bf16 folders were then deleted from the Volume (2026-11-29, the user's call): their copies are all there is
(``weights_dir``, ``copies_usable``), so those families run quantized only and their copies can't be made again without
downloading the bf16 weights. H3 and H3 Image load part by part (``copy_sources``): a part whose bf16 weights are back
on the Volume loads those and stores its copy beside the other parts' copies (how their fp8 copies were made again on
2026-12-09, when fp8 became their default once more).

Two ways to multiply (``AISTUDIO_FP8_MATMUL``):
- ``scaled`` (the default): fp8 tensor-core matmuls (``torch._scaled_mm``) with each activation row scaled to fp8 on
  the fly; needs an H100 or newer and torch 2.7 or newer (``_scaled_ok``). Falls back to ``dequant`` otherwise.
- ``dequant``: the weight turned back into bf16 for each multiply: weight memory halves, speed doesn't change.

Because ``weight`` and ``w_scale`` are both parameters, PEFT LoRAs wrap a converted layer as any ``nn.Linear`` (its
``compute_dtype`` keeps their factors in bf16), and ``adapters.WeightPark`` swaps both pointers on a mode change.
Fine-tune weights read from disk are quantized the same way (``quantize_into``)."""

from __future__ import annotations

import os
from contextlib import contextmanager

FP8_MAX = 448.0  # the largest e4m3 value
MATMUL = os.environ.get("AISTUDIO_FP8_MATMUL", "scaled").lower()
# Substrings of module names that stay bf16 (lower case).
TRANSFORMER_KEEP = ("adaln", "time", "norm", "embed", "modulation", "lora_", "scale_shift", "proj_out", "proj_in")
# T5's feed-forward output (``…DenseReluDense.wo``) stays: T5 runs it in fp32 where it can, and casts its input to
# that layer's weight dtype, which would be fp8.
TEXT_KEEP = ("embed", "lm_head", "visual", "vision", "multi_modal_projector", "norm", "lora_", "densereludense.wo")
MIN_FEATURES = 256  # smaller layers aren't worth it

_linear = None
_capability_ok = None
_quantize = None  # the row quantizer FP8Linear uses: compiled (fused) on first use, else the plain one


# Each family's precision when its ``AISTUDIO_PRECISION_*`` isn't set: fp4 for LTX-2.3 (the user's call, 2026-11-29),
# fp8 for the rest. MiniMax H3 and H3 Image were fp4 from 2026-11-29 and are fp8 again since 2026-12-09: fp4 left
# visible artifacts (the user's call; their fp4 copies were deleted).
DEFAULT_PRECISION = {"AISTUDIO_PRECISION_LTX": "fp4"}


def precision(env_name: str) -> str:
    """A family's ``AISTUDIO_PRECISION_*`` (H3, H3_IMAGE, LTX, LONGCAT): ``fp8``, ``bf16``, ``fp4`` / ``fp4w``
    (``tasks/fp4.py``: transformers in fp4, text encoders in fp8); unset, ``DEFAULT_PRECISION``."""
    default = DEFAULT_PRECISION.get(env_name, "fp8")
    value = os.environ.get(env_name, default).strip().lower()
    return value if value in ("fp8", "bf16", "fp4", "fp4w") else default


TRAIN_RESERVE_GB = 24.0  # GPU memory left free for activations and the optimizer when unpacking for training


@contextmanager
def training_weights(module, reserve_gb: float = TRAIN_RESERVE_GB):
    """For a LoRA training run: each fp8 / fp4 layer's weight unpacked to bf16 once (``w_train``), kept until the
    run ends. With gradients on, a quantized layer multiplies its unpacked weight; without this it unpacks again on
    every forward, twice per step under gradient checkpointing, which made fp4 training ≈ 1.5× slower than fp8
    (2026-11-29: fp4's unpack is a lookup over every value). Costs the layers' bf16 size while training; stops
    unpacking when fewer than ``reserve_gb`` would stay free (the rest unpack per forward, as before)."""
    import torch

    from . import fp4

    layers = [m for m in module.modules() if type(m).__name__ in ("FP8Linear", "FP4Linear")]
    kept = size = 0
    try:
        for m in layers:
            out_f, in_f = m.out_features, m.in_features
            need = out_f * in_f * 2
            if m.weight.is_cuda:
                free, _ = torch.cuda.mem_get_info(m.weight.device)
                if free - need < reserve_gb * 2**30:
                    break
            with torch.no_grad():
                if type(m).__name__ == "FP4Linear":
                    w = fp4.dequantize(m.weight, m.w_bs, m.w_ts, torch.float32)
                else:
                    w = m.weight.float() * m.w_scale.float()[:, None]
                m.w_train = w.to(getattr(m, "compute_dtype", torch.bfloat16))
                del w
            kept, size = kept + 1, size + need
        if layers:
            print(f"training: {kept} of {len(layers)} quantized layers unpacked to bf16 ({size / 2**30:.1f} GB)",
                  flush=True)
        yield kept
    finally:
        for m in layers:
            m.__dict__.pop("w_train", None)
        if torch.cuda.is_available():
            torch.cuda.empty_cache()


def wanted(env_name: str) -> bool:
    """Whether a family's weights are quantized at all (fp8 or fp4) rather than kept bf16."""
    return precision(env_name) != "bf16"


def is_text_encoder(name: str) -> bool:
    return any(k in name.lower() for k in ("text_encoder", "conditioner", "encoder_model"))


def convert_parts(parts: dict, device: str = "cuda", skip: tuple[str, ...] = ("vae", "vocoder", "audio"),
                  label: str = "", mode: str = "fp8") -> dict:
    """Converts a pipeline's transformers and text encoders (name → module) in place, the text encoders with
    ``TEXT_KEEP``; VAEs, vocoders and audio encoders stay as they are. ``mode`` ``fp4``/``fp4w`` (``precision``)
    turns the transformers into fp4 instead, text encoders still fp8. Logs and returns each part's sizes."""
    from . import fp4
    import time

    start = time.monotonic()
    out = {}
    for name, module in parts.items():
        if module is None or any(k in name.lower() for k in skip) or not hasattr(module, "named_modules"):
            continue
        if mode in ("fp4", "fp4w") and not is_text_encoder(name):
            out[name] = fp4.convert(module, TRANSFORMER_KEEP, device, mode)
        else:
            out[name] = convert(module, TEXT_KEEP if is_text_encoder(name) else TRANSFORMER_KEEP, device)
    print(f"{label or 'fp8'}: {out} in {time.monotonic() - start:.1f} s", flush=True)
    return out


def quantize_weight(w):
    """(fp8 weight, float32 scale per output row) for a 2-D weight, on the weight's device."""
    import torch

    w = w.float()
    scale = (w.abs().amax(dim=1) / FP8_MAX).clamp(min=1e-12)
    return (w / scale[:, None]).clamp(-FP8_MAX, FP8_MAX).to(torch.float8_e4m3fn), scale


def is_fp8(t) -> bool:
    import torch

    return t.dtype in (torch.float8_e4m3fn, torch.float8_e5m2)


def scale_name(weight_name: str) -> str | None:
    """``…to_q.weight`` → ``…to_q.w_scale`` (None for a name that isn't a weight)."""
    return weight_name[: -len("weight")] + "w_scale" if weight_name.endswith("weight") else None


def quantize_into(weight, scale, tensor) -> None:
    """Copies a bf16/fp32 tensor read from disk into a converted layer's fp8 ``weight`` and its ``scale``, in place."""
    q, s = quantize_weight(tensor.to(weight.device))
    weight.data.copy_(q)
    scale.data.copy_(s)


def _scaled_ok() -> bool:
    """fp8 tensor cores (an H100 or newer) and a torch whose row-scaled ``_scaled_mm`` is fast: on torch 2.6
    (LongCat's image) it took about twice as long as the bf16 matmul on an H100, so the weight is dequantized there
    (bf16 speed, fp8 memory); on torch 2.15 (B200) it beats bf16."""
    global _capability_ok
    if _capability_ok is None:
        import torch

        version = tuple(int(p) for p in torch.__version__.split("+")[0].split(".")[:2])
        _capability_ok = (torch.cuda.is_available() and torch.cuda.get_device_capability() >= (8, 9)
                          and version >= (2, 7))
        if torch.cuda.is_available() and not _capability_ok:
            print(f"fp8: torch {torch.__version__} on {torch.cuda.get_device_name()}: dequantized bf16 matmuls",
                  flush=True)
    return _capability_ok


def linear_class():
    """The ``FP8Linear`` class (made on first use, so this module imports without torch on the front desk)."""
    global _linear
    if _linear is not None:
        return _linear
    import torch
    import torch.nn.functional as F
    from torch import nn

    def quantize_rows(a):
        """Each row of ``a`` scaled into fp8: (fp8 rows, float32 scale per row, as applied)."""
        sa = (a.abs().amax(dim=1, keepdim=True).float() / FP8_MAX).clamp(min=1e-12)
        qa = (a / sa.to(a.dtype)).clamp(-FP8_MAX, FP8_MAX).to(torch.float8_e4m3fn)
        return qa, sa.to(a.dtype).float()

    def quantize(a):
        # Unfused, these five element-wise steps cost more than the fp8 matmul saves at LTX's and H3's sizes (B200,
        # torch 2.15: 1.11 ms against bf16's 0.79 for LTX's layers at 3,840 tokens); one compiled kernel makes it
        # 0.70. ``AISTUDIO_FP8_COMPILE=0`` keeps the plain steps; a compile that fails falls back to them.
        global _quantize
        if _quantize is None:
            _quantize = quantize_rows
            if os.environ.get("AISTUDIO_FP8_COMPILE", "1") != "0":
                compiled = torch.compile(quantize_rows, dynamic=True)
                try:
                    out = compiled(a)
                    _quantize = compiled
                    return out
                except Exception as e:  # noqa: BLE001 (no Triton, an old compiler, …)
                    print(f"fp8: compiling the input quantization failed ({e}); unfused", flush=True)
        return _quantize(a)

    class FP8Linear(nn.Linear):
        def forward(self, x):
            global MATMUL
            if x.dtype in (torch.float8_e4m3fn, torch.float8_e5m2):  # a caller cast its input to our weight's dtype
                x = x.to(getattr(self, "compute_dtype", torch.bfloat16))
            grads = torch.is_grad_enabled() and x.requires_grad  # LoRA training: the scaled matmul has no backward
            if MATMUL == "scaled" and x.is_cuda and x.dtype == torch.bfloat16 and _scaled_ok() and not grads:
                try:
                    return self._scaled(x)
                except RuntimeError as e:  # an unsupported shape or GPU: multiply the slow way from now on
                    print(f"fp8: fast matmul unavailable ({e}); dequantizing weights instead", flush=True)
                    MATMUL = "dequant"
            w = getattr(self, "w_train", None)  # unpacked once for a training run (training_weights)
            if w is None:
                w = self.weight.to(x.dtype) * self.w_scale.to(x.dtype)[:, None]
            elif w.dtype != x.dtype and not torch.is_autocast_enabled(x.device.type):
                w = w.to(x.dtype)
            return F.linear(x, w, self.bias)

        def _scaled(self, x):
            shape = x.shape
            a = x.reshape(-1, shape[-1])
            if not a.is_contiguous():
                a = a.contiguous()
            qa, sa = quantize(a)
            bias = self.bias if self.bias is not None and self.bias.dtype == x.dtype else None
            y = torch._scaled_mm(qa, self.weight.t(), scale_a=sa, scale_b=self.w_scale[None, :], bias=bias,
                                 out_dtype=x.dtype)
            if self.bias is not None and bias is None:
                y = y + self.bias.to(y.dtype)
            return y.reshape(*shape[:-1], y.shape[-1])

    FP8Linear.quantize = staticmethod(quantize)
    FP8Linear.quantize_rows = staticmethod(quantize_rows)
    _linear = FP8Linear
    return _linear


def convert(model, keep: tuple[str, ...] = TRANSFORMER_KEEP, device: str = "cuda") -> dict:
    """Turns ``model``'s bf16 ``nn.Linear`` layers into fp8 in place, each moved to ``device`` first (so a model
    loaded on the CPU never needs its bf16 copy on the GPU); the rest of the model stays where it is. PEFT-wrapped
    layers are converted through their ``base_layer``. Returns sizes for the log."""
    import torch
    from torch import nn

    cls = linear_class()
    done = kept = before = after = 0
    for name, m in list(model.named_modules()):
        if type(m) is not nn.Linear:
            continue
        nbytes = m.weight.numel() * m.weight.element_size()
        small = min(m.in_features, m.out_features) < MIN_FEATURES or m.in_features % 16 or m.out_features % 16
        if m.weight.dtype != torch.bfloat16 or small or any(k in name.lower() for k in keep):
            kept += nbytes
            continue
        q, s = quantize_weight(m.weight.data.to(device))
        m.weight = nn.Parameter(q, requires_grad=False)
        m.w_scale = nn.Parameter(s, requires_grad=False)
        if m.bias is not None:
            m.bias.data = m.bias.data.to(device)
        m.__class__ = cls
        # A library that hooked the layer's forward and unhooked it again (LongCat's LoRAs) may leave the plain
        # Linear forward behind as an instance attribute: it would run bf16 math on the fp8 weight.
        if getattr(m.__dict__.get("forward"), "__func__", None) is nn.Linear.forward:
            del m.__dict__["forward"]
        m.compute_dtype = torch.bfloat16  # what PEFT gives a LoRA on this layer (else fp8: rounded factors)
        done += 1
        before += nbytes
        after += q.numel() + s.numel() * 4
    if done:
        pin_dtype(model, torch.bfloat16)
    if torch.cuda.is_available():
        torch.cuda.empty_cache()
    return {"layers": done, "bf16_gb": round(before / 1e9, 2), "fp8_gb": round(after / 1e9, 2),
            "kept_gb": round(kept / 1e9, 2)}


def pin_dtype(model, dtype) -> None:
    """diffusers' and transformers' ``model.dtype`` is the first floating parameter's dtype, which may now be fp8 (and
    would cast the inputs to it): report the compute dtype instead."""
    cls = type(model)
    if getattr(cls, "_fp8_pinned", False):
        return
    model.__class__ = type(cls.__name__, (cls,), {"dtype": property(lambda self: dtype), "_fp8_pinned": True})


# MARK: fp8 / fp4 copies on disk

# Converted modules stored beside their bf16 folder (``<folder>-fp8``, or ``<folder>-fp4`` for a transformer converted
# by ``fp4.convert``), so a cold start reads half the bytes (fp4: about a quarter): the module's own tensors (fp8 or
# fp4 weights with their scales, the rest as they were), its config, the buffers it doesn't save itself, and a marker
# written last. Made by the worker from the module it just converted, so loading one gives exactly what converting at
# load gives. A marker from another format or keep list is stale: the copy is made again. The fp4 modes ``fp4`` and
# ``fp4w`` share a copy (the same tensors; the mode is set at load); text encoders keep their fp8 copy in both.
COPY_FORMAT = 1
COPY_MARKER = ".fp8-copy.json"
SHARD_BYTES = 5 * 2**30


def copy_kind(name: str, mode: str) -> str:
    """The copy a part (pipeline name) loads from under ``mode`` (``precision``): ``fp4`` for a transformer in an
    fp4 mode, else ``fp8``."""
    return "fp4" if mode in ("fp4", "fp4w") and not is_text_encoder(name) else "fp8"


def copy_dir(src, kind: str = "fp8") -> "Path":
    from pathlib import Path

    src = Path(src)
    return src.with_name(f"{src.name}-{kind}")


def _copy_meta(text_encoder: bool, kind: str = "fp8") -> dict:
    keep = TEXT_KEEP if text_encoder else TRANSFORMER_KEEP
    meta = {"format": COPY_FORMAT, "keep": list(keep), "min_features": MIN_FEATURES}
    if kind == "fp4":
        from . import fp4

        meta["fp4_format"] = fp4.COPY_FORMAT
    return meta


def copy_ready(src, text_encoder: bool = False, kind: str = "fp8") -> bool:
    """Whether ``src`` has a current copy of this kind (this format and keep list)."""
    import json

    marker = copy_dir(src, kind) / COPY_MARKER
    try:
        meta = json.loads(marker.read_text())
    except (OSError, ValueError):
        return False
    return all(meta.get(k) == v for k, v in _copy_meta(text_encoder, kind).items())


def _base_class(module):
    """The model's own class (``pin_dtype`` puts a subclass of the same name in front of it)."""
    for cls in type(module).__mro__:
        if "_fp8_pinned" not in cls.__dict__:
            return cls
    return type(module)


def save_copy(module, src, text_encoder: bool = False) -> bool:
    """Writes ``module`` (converted by ``convert``, or ``fp4.convert``: then the fp4 copy) as ``src``'s copy, unless
    a current one is there. PEFT's wrappers are unwrapped and LoRA factors left out (LoRAs load on top as usual); a
    tensor shared by two names is stored once; fp4 weights go in as bytes (safetensors has no fp4 type) and the
    tile-layout scales are left out (made again at load). Returns whether it wrote one."""
    import json
    import shutil
    import time
    import uuid

    import torch
    from safetensors.torch import save_file

    from . import fp4

    kind = "fp4" if fp4.has_fp4(module) else "fp8"
    if copy_ready(src, text_encoder, kind):
        return False
    start = time.monotonic()
    out = copy_dir(src, kind)
    f4 = getattr(torch, "float4_e2m1fn_x2", None)
    tmp = out.with_name(f"{out.name}.partial-{uuid.uuid4().hex[:8]}")
    tmp.mkdir(parents=True)
    try:
        state = {}
        for k, v in module.state_dict(keep_vars=False).items():
            if ".lora_" in k or k.endswith(".w_blocked"):
                continue
            state[k.replace(".base_layer.", ".")] = v
        seen, aliases, tensors = {}, {}, {}
        for k, v in state.items():
            key = (v.device, v.untyped_storage().data_ptr(), v.storage_offset(), tuple(v.shape), v.dtype)
            if key in seen:
                aliases[k] = seen[key]
            else:
                seen[key] = k
                tensors[k] = v
        shard, size, n = {}, 0, 0
        for k, v in tensors.items():
            t = v.detach()
            shard[k] = (t.view(torch.uint8) if f4 is not None and t.dtype == f4 else t).to("cpu").contiguous()
            size += v.numel() * v.element_size()
            if size >= SHARD_BYTES:
                save_file(shard, str(tmp / f"model-{n:05d}.safetensors"))
                shard, size, n = {}, 0, n + 1
        if shard:
            save_file(shard, str(tmp / f"model-{n:05d}.safetensors"))
        saved = set(state) | {k.replace(".base_layer.", ".") for k in module.state_dict()}
        extra = {}
        for k, b in module.named_buffers():
            k = k.replace(".base_layer.", ".")
            if k not in saved and ".lora_" not in k and b.dtype in (torch.float32, torch.bfloat16, torch.float16,
                                                                      torch.int64, torch.int32, torch.bool):
                extra[k] = b.detach().to("cpu").contiguous()
        if extra:
            save_file(extra, str(tmp / "buffers.safetensors"))
        if hasattr(module, "save_config"):  # diffusers
            module.save_config(str(tmp))
        elif hasattr(getattr(module, "config", None), "save_pretrained"):  # transformers
            module.config.save_pretrained(str(tmp))
        cls = _base_class(module)
        meta = {**_copy_meta(text_encoder, kind), "class": f"{cls.__module__}:{cls.__qualname__}", "aliases": aliases}
        (tmp / COPY_MARKER).write_text(json.dumps(meta))
        if out.exists():  # stale (another format), or another container finished first
            if copy_ready(src, text_encoder, kind):
                shutil.rmtree(tmp, ignore_errors=True)
                return False
            shutil.rmtree(out, ignore_errors=True)
        tmp.rename(out)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    gb = sum(f.stat().st_size for f in out.glob("*.safetensors")) / 1e9
    print(f"{kind}: stored {out.name} ({gb:.1f} GB) in {time.monotonic() - start:.0f} s", flush=True)
    return True


def _import(path: str):
    import importlib

    module, _, qualname = path.partition(":")
    obj = importlib.import_module(module)
    for part in qualname.split("."):
        obj = getattr(obj, part)
    return obj


def _skeleton(cls, folder, init_kwargs: dict):
    """The model built with its parameters on the meta device (its buffers real), from the copy's config."""
    from accelerate import init_empty_weights

    if hasattr(cls, "load_config") and hasattr(cls, "from_config"):  # diffusers
        config = cls.load_config(str(folder))
        with init_empty_weights():
            return cls.from_config(config, **init_kwargs)
    config = cls.config_class.from_pretrained(str(folder))  # transformers
    with init_empty_weights():
        return cls._from_config(config, **init_kwargs)


def load_copy(src, device: str = "cuda", init_kwargs: dict | None = None, threads: int = 8, kind: str = "fp8",
              mode: str = "fp4"):
    """``src``'s copy of this ``kind`` as a ready module on ``device``: the shards read in parallel straight onto it,
    the fp8 layers made ``FP8Linear`` (fp4 ones ``FP4Linear`` in ``mode``, their tile-layout scales made again)
    before the tensors are assigned, the saved buffers put back."""
    import json
    import time
    from concurrent.futures import ThreadPoolExecutor

    import torch
    from safetensors.torch import load_file
    from torch import nn

    start = time.monotonic()
    folder = copy_dir(src, kind)
    meta = json.loads((folder / COPY_MARKER).read_text())
    model = _skeleton(_import(meta["class"]), folder, init_kwargs or {})
    files = sorted(folder.glob("model-*.safetensors"))
    with ThreadPoolExecutor(max(1, threads)) as pool:
        parts = list(pool.map(lambda f: load_file(str(f), device=device), files))
    state = {k: v for p in parts for k, v in p.items()}
    for alias, name in meta.get("aliases", {}).items():
        state[alias] = state[name]
    cls = linear_class()
    for name in [k[: -len(".w_scale")] for k in state if k.endswith(".w_scale")]:
        m = model.get_submodule(name)
        m.__class__ = cls
        m.w_scale = nn.Parameter(torch.empty(m.out_features, device="meta"), requires_grad=False)
        m.compute_dtype = torch.bfloat16
    fp4_layers = [k[: -len(".w_ts")] for k in state if k.endswith(".w_ts")]
    if fp4_layers:
        from . import fp4

        cls4 = fp4.linear_class()
        for name in fp4_layers:
            m = model.get_submodule(name)
            m.__class__ = cls4
            state[f"{name}.weight"] = state[f"{name}.weight"].view(torch.float4_e2m1fn_x2)
            for leaf in ("weight", "w_bs", "w_ts"):  # shaped as stored, so the assignment takes them
                setattr(m, leaf, nn.Parameter(torch.empty_like(state[f"{name}.{leaf}"], device="meta"),
                                              requires_grad=False))
            m.compute_dtype = torch.bfloat16
            m.fp4_mode = mode
    missing, unexpected = model.load_state_dict(state, strict=False, assign=True)
    if missing or unexpected:
        raise RuntimeError(f"{kind} copy {folder.name}: {len(missing)} missing (e.g. {missing[:2]}), "
                           f"{len(unexpected)} unexpected (e.g. {unexpected[:2]})")
    for name in fp4_layers:
        m = model.get_submodule(name)
        m.w_blocked = nn.Parameter(fp4.blocked(m.w_bs.data), requires_grad=False)
    buffers = folder / "buffers.safetensors"
    if buffers.exists():
        for k, v in load_file(str(buffers), device=device).items():
            owner, _, leaf = k.rpartition(".")
            model.get_submodule(owner)._buffers[leaf] = v
    model.to(device)
    model.eval()
    for p in model.parameters():
        p.requires_grad_(False)
    pin_dtype(model, torch.bfloat16)
    print(f"{kind}: loaded {folder.name} in {time.monotonic() - start:.1f} s", flush=True)
    return model


def has_weights(folder) -> bool:
    """Whether a folder holds safetensors weights (a bf16 folder whose weights were deleted holds none)."""
    from pathlib import Path

    return any(Path(folder).glob("*.safetensors"))


def _has_copy(src) -> bool:
    return any((copy_dir(src, kind) / COPY_MARKER).exists() for kind in ("fp8", "fp4"))


def copy_only(src) -> bool:
    """Whether a part's bf16 weights are gone and only its copy is left (H3, H3 Image, LTX since 2026-11-29)."""
    return not has_weights(src) and _has_copy(src)


def weights_dir(src, text_encoder: bool = False, kind: str = "fp8"):
    """The folder to read a part's weights from in place (``adapters._copy_weights``, ``WeightPark``): ``src`` while it
    holds its bf16 weights, else its current copy of ``kind`` (what the loaded layers are: ``copy_kind``), else its
    fp8 copy; those loaders take a copy of the loaded kind as stored and convert another. Unchanged when none is
    there: the caller reports the missing weights."""
    from pathlib import Path

    src = Path(src)
    if has_weights(src):
        return src
    for k in dict.fromkeys((kind, "fp8")):
        if copy_ready(src, text_encoder, k):
            return copy_dir(src, k)
    return src


def load_kind(src, name: str, mode: str):
    """The copy a part loads from under ``mode``: the one ``copy_kind`` names when current; for a part whose bf16
    weights are gone (``copy_only``) and that has no fp4 copy yet, its fp8 one (the worker converts it to fp4 and
    stores that copy); else None."""
    want = copy_kind(name, mode)
    te = is_text_encoder(name)
    if copy_ready(src, te, want):
        return want
    if want == "fp4" and copy_only(src) and copy_ready(src, te, "fp8"):
        return "fp8"
    return None


def copy_source(folder):
    """The bf16 folder whose copy ``folder`` is, or None when ``folder`` isn't a copy."""
    from pathlib import Path

    folder = Path(folder)
    if not (folder / COPY_MARKER).exists():
        return None
    for kind in ("fp8", "fp4"):
        if folder.name.endswith(f"-{kind}"):
            return folder.with_name(folder.name[: -len(kind) - 1])
    return None


def copies_usable(sources: dict, env_name: str, margin_gib: float = 40) -> bool:
    """Whether a worker loads its parts (name → bf16 folder) from their copies: fp8 or fp4 wanted, every copy that
    mode reads current (``copy_kind``), and a CUDA GPU with room for them beside ``margin_gib`` (else the bf16 path
    with its own offload fallback). When a part has only its copy left (``copy_only``) there is no bf16 path, so
    instead of False this raises, saying why the copies can't be used."""
    import torch

    mode = precision(env_name)
    only = [name for name, src in sources.items() if copy_only(src)]

    def no(reason: str) -> bool:
        if only:
            raise RuntimeError(f"{', '.join(only)}: only a copy is on the Volume (the bf16 weights were deleted), "
                               f"and {reason}")
        return False

    if mode == "bf16":
        return no(f"{env_name}=bf16 needs the bf16 weights")
    if not torch.cuda.is_available():
        return no("the copies load on a CUDA GPU only")
    kinds = {name: load_kind(src, name, mode) for name, src in sources.items()}
    stale = [name for name, kind in kinds.items() if kind is None]
    if stale:
        return no(f"the {mode} copy of {', '.join(stale)} is missing or out of date")
    size = sum(f.stat().st_size for name, src in sources.items()
               for f in copy_dir(src, kinds[name]).glob("*.safetensors"))
    if torch.cuda.get_device_properties(0).total_memory - size < margin_gib * 2**30:
        return no("this GPU is too small for them (the offload fallback loads the bf16 weights)")
    return True


def copy_sources(sources: dict, env_name: str, margin_gib: float = 40) -> dict:
    """The parts (name → bf16 folder) a worker loads from their copies, part by part: those whose copy for the mode
    is current; a part without one that still has its bf16 weights loads those (the worker converts it and stores the
    copy, as on a first cold start). So bf16 weights downloaded again for one part make its copy beside the others'
    copies (H3's transformers in fp8 again, 2026-12-09). Raises, saying why, where a part has neither, or a copy is
    all a part has and copies can't load (bf16 wanted, no CUDA GPU, too small a GPU)."""
    import torch

    mode = precision(env_name)
    only = [name for name, src in sources.items() if copy_only(src)]

    def no(reason: str) -> dict:
        if only:
            raise RuntimeError(f"{', '.join(only)}: only a copy is on the Volume (the bf16 weights were deleted), "
                               f"and {reason}")
        return {}

    if mode == "bf16":
        return no(f"{env_name}=bf16 needs the bf16 weights")
    if not torch.cuda.is_available():
        return no("the copies load on a CUDA GPU only")
    kinds = {name: load_kind(src, name, mode) for name, src in sources.items()}
    lost = [name for name, kind in kinds.items() if kind is None and not has_weights(sources[name])]
    if lost:
        raise RuntimeError(f"{', '.join(lost)}: neither the bf16 weights nor a current {mode} copy is on the Volume")
    picked = {name: src for name, src in sources.items() if kinds[name] is not None}
    size = sum(f.stat().st_size for name, src in picked.items()
               for f in copy_dir(src, kinds[name]).glob("*.safetensors"))
    if picked and torch.cuda.get_device_properties(0).total_memory - size < margin_gib * 2**30:
        return no("this GPU is too small for them (the offload fallback loads the bf16 weights)")
    return picked


def load_copies(sources: dict, init_kwargs: dict | None = None, mode: str = "fp8") -> dict:
    """Every part (name → bf16 folder) from its copy for ``mode`` (``precision``, ``load_kind``), on the GPU."""
    return {name: load_copy(src, "cuda", (init_kwargs or {}).get(name), kind=load_kind(src, name, mode) or
                            copy_kind(name, mode), mode=mode)
            for name, src in sources.items()}


def save_copies(parts: dict, sources: dict) -> bool:
    """Stores the converted parts (name → module) as their folders' copies (fp8, or fp4 for fp4 parts) where a
    current one is missing.
    Returns whether it wrote any (the worker's first job then commits the Volume)."""
    wrote = False
    for name, src in sources.items():
        module = parts.get(name)
        if module is not None:
            wrote |= save_copy(module, src, is_text_encoder(name))
    return wrote


class LinearNamed:
    """While open, ``FP8Linear`` calls itself "Linear": for LongCat's LoRA builder, which only wraps modules whose class
    has that name (its forward wrapper works with any)."""

    def __enter__(self):
        self.cls = linear_class()
        self.name = self.cls.__name__
        self.cls.__name__ = "Linear"
        return self

    def __exit__(self, *exc):
        self.cls.__name__ = self.name
        return False
