"""Edited copies of installed LLMs: a published weight edit applied to an installed checkpoint, kept on the Volume as
a model of its own (the original stays).

The edit is a file of low-rank projections, one per edited tensor: ``<name>.B`` (a basis, [hidden, k], fp32) and
``<name>.s`` (a strength), meaning ``W' = W - s · B Bᵀ W`` on the output (hidden) dimension. OpenUncensored ships
one with Qwen4-35B-A3B-Uncensored (``edit.safetensors``: the refusal directions of layers 8–33, s = 1.5) so it can be
applied to the original's other formats. Here it goes onto Qwen's own FP8 checkpoint, which is half the size of
their BF16 one and fits one H100:

- tensors stored in bf16 (the attention and DeltaNet output projections, the shared experts) are edited in fp32
  and rounded once, as the publisher did;
- block-scaled fp8 tensors (the routed experts, 128×128 blocks with a ``weight_scale_inv`` each) are decoded, edited
  and encoded again with the same block scales (a block whose edited values no longer fit gets a larger scale), so
  values the edit leaves alone round back to the same fp8 codes;
- a fused tensor in the edit (``…mlp.experts.down_proj``, all experts in one) maps onto the checkpoint's
  per-expert tensors (``…mlp.experts.<e>.down_proj.weight``);
- shards without an edited tensor are copied byte for byte, and so are the tokenizer, processor and config files.

Checks: every tensor the edit names must be found, the bases must be orthonormal, and after the edit the part of
each edited tensor inside the basis must be ``|1 - s|`` of what it was (the summary reports the worst case).
``compare`` reads the publisher's own edited BF16 tensors for one layer (HTTP Range requests, no full download) and
measures how close the copy is to them.

This module's top level imports nothing heavy: the functions import torch and safetensors themselves."""

from __future__ import annotations

import json
import re
import shutil
import time
from pathlib import Path

from . import store

FP8_MAX = 448.0  # float8_e4m3fn
EXPERTS = re.compile(r"^(?P<prefix>.*\.experts)\.(?P<proj>[a-z_]+)$")
SCALE = "_scale_inv"


def load_edit(path: Path) -> dict[str, tuple[object, float]]:
    """{tensor name: (B, s)} from an edit file. Raises ``ValueError`` when a basis isn't orthonormal."""
    import torch
    from safetensors import safe_open

    out: dict[str, tuple[object, float]] = {}
    with safe_open(str(path), framework="pt") as f:
        keys = list(f.keys())
        for k in keys:
            if not k.endswith(".B"):
                continue
            name = k[:-2]
            if name + ".s" not in keys:
                raise ValueError(f"the edit has no strength for {name}")
            b = f.get_tensor(k).float()
            s = float(f.get_tensor(name + ".s").float().reshape(-1)[0])
            gram = b.T @ b
            if not torch.allclose(gram, torch.eye(gram.shape[0]), atol=1e-3):
                raise ValueError(f"the edit's basis for {name} isn't orthonormal")
            out[name] = (b, s)
    if not out:
        raise ValueError("the edit file has no tensors")
    return out


def targets(edit_names, ckpt_names) -> dict[str, list[str]]:
    """{edit name: the checkpoint tensors it applies to}. A fused expert tensor maps onto every expert's own.
    Raises ``ValueError`` for an edit tensor the checkpoint doesn't have."""
    have = set(ckpt_names)
    out: dict[str, list[str]] = {}
    for name in edit_names:
        if name in have:
            out[name] = [name]
            continue
        if m := EXPERTS.match(name):
            pat = re.compile(re.escape(m["prefix"]) + r"\.(\d+)\." + re.escape(m["proj"]) + r"\.weight$")
            found = sorted((n for n in have if pat.match(n)), key=lambda n: int(pat.match(n).group(1)))
            if found:
                out[name] = found
                continue
        raise ValueError(f"the checkpoint has no tensor for the edit's {name}")
    return out


def edited(w, b, s: float):
    """``W - s · B Bᵀ W`` in fp32."""
    w = w.float()
    return w - s * (b @ (b.T @ w))


def _expand(scale, rows: int, cols: int, block: tuple[int, int]):
    br, bc = block
    return scale.float().repeat_interleave(br, 0)[:rows].repeat_interleave(bc, 1)[:, :cols]


def decode_fp8(q, scale_inv, block=(128, 128)):
    """A block-scaled fp8 weight in fp32."""
    rows, cols = q.shape
    return q.float() * _expand(scale_inv, rows, cols, block)


def encode_fp8(w, scale_inv, block=(128, 128)):
    """``w`` (fp32) as fp8 codes with ``scale_inv`` per block, raised where a block's values no longer fit.
    Returns (codes, scales) in the checkpoint's dtypes."""
    import torch

    rows, cols = w.shape
    br, bc = block
    pr, pc = -(-rows // br) * br, -(-cols // bc) * bc
    padded = torch.zeros(pr, pc, dtype=torch.float32)
    padded[:rows, :cols] = w.abs()
    amax = padded.reshape(pr // br, br, pc // bc, bc).amax(dim=(1, 3))
    scale = torch.maximum(scale_inv.float(), (amax / FP8_MAX).clamp(min=1e-12))
    q = (w / _expand(scale, rows, cols, block)).clamp(-FP8_MAX, FP8_MAX).to(torch.float8_e4m3fn)
    return q, scale.to(scale_inv.dtype)


def kept_fraction(before, after, b) -> float:
    """How much of the part inside the basis is left: ‖Bᵀ W'‖ / ‖Bᵀ W‖."""
    num = (b.T @ after.float()).norm()
    den = (b.T @ before.float()).norm()
    return float(num / den) if float(den) > 0 else 0.0


def _shard_names(weights: Path) -> dict[str, str]:
    from .quantize import checkpoint_names

    return checkpoint_names(weights)


def plan(models_root: Path, mid: str, edit_path: Path) -> dict:
    """What an edit would change, without writing: the tensors per edit name and the shards touched."""
    weights = store.weights_dir(models_root, mid)
    names = _shard_names(weights)
    edit = load_edit(edit_path)
    t = targets(edit, names)
    shards = sorted({names[n] for ns in t.values() for n in ns})
    return {"model": mid, "edits": len(edit), "tensors": sum(len(v) for v in t.values()), "shards": shards,
            "strengths": sorted({s for _, s in edit.values()})}


def apply(models_root: Path, mid: str, edit_path: Path, new_id: str, edit_source: dict, name: str | None = None,
          log=print) -> dict:
    """Writes ``new_id``: ``mid``'s checkpoint with the edit applied. Returns a summary (tensors edited, the worst
    kept fraction against the expected ``|1 - s|``, seconds)."""
    from safetensors import safe_open
    from safetensors.torch import save_file

    start = time.monotonic()
    source = store.read(models_root, mid)
    if not source or not store.installed(models_root, mid):
        raise ValueError(f"{mid} isn't installed")
    if source.get("engine", "vllm") != "vllm":
        raise ValueError("edits apply to safetensors (vLLM) models only")
    if store.read(models_root, new_id) is not None:
        raise FileExistsError(f"a model named {new_id} already exists")
    src = store.weights_dir(models_root, mid)
    names = _shard_names(src)
    edit = load_edit(edit_path)
    plan_ = targets(edit, names)
    config = json.loads((src / "config.json").read_text())
    qc = config.get("quantization_config") or (config.get("text_config") or {}).get("quantization_config") or {}
    block = tuple(qc.get("weight_block_size") or (128, 128))
    by_tensor = {t: e for e, ts in plan_.items() for t in ts}
    by_shard: dict[str, list[str]] = {}
    for t in by_tensor:
        by_shard.setdefault(names[t], []).append(t)

    dst = store.weights_dir(models_root, new_id)
    dst.mkdir(parents=True, exist_ok=True)
    worst = {"kept": 0.0, "expected": 0.0, "tensor": None}
    edited_count = 0
    try:
        for p in sorted(src.iterdir()):
            if p.name.startswith(".") or not p.is_file():
                continue
            if p.name not in by_shard:
                shutil.copyfile(p, dst / p.name)
                continue
            tensors = {}
            with safe_open(str(p), framework="pt") as f:
                meta = f.metadata() or {"format": "pt"}
                for k in f.keys():
                    tensors[k] = f.get_tensor(k)
            for t in by_shard[p.name]:
                b, s = edit[by_tensor[t]]
                w = tensors[t]
                scale_key = t + SCALE if t + SCALE in tensors else None
                if w.element_size() == 1 and w.dtype.is_floating_point:
                    if scale_key is None:
                        raise ValueError(f"{t} is fp8 without a block scale")
                    before = decode_fp8(w, tensors[scale_key], block)
                    q, scale = encode_fp8(edited(before, b, s), tensors[scale_key], block)
                    after = decode_fp8(q, scale, block)
                    tensors[t], tensors[scale_key] = q, scale
                else:
                    before = w.float()
                    tensors[t] = edited(before, b, s).to(w.dtype)
                    after = tensors[t].float()
                kept, expected = kept_fraction(before, after, b), abs(1 - s)
                if abs(kept - expected) >= abs(worst["kept"] - worst["expected"]):
                    worst = {"kept": round(kept, 5), "expected": expected, "tensor": t}
                edited_count += 1
            save_file({k: v.contiguous() for k, v in tensors.items()}, str(dst / p.name), metadata=meta)
            log(f"edit: {p.name}: {len(by_shard[p.name])} tensors")
            del tensors
        (dst / ".complete").write_text(str(time.time()))
    except BaseException:
        shutil.rmtree(store.model_dir(models_root, new_id), ignore_errors=True)
        raise
    m = dict(source)
    for k in ("updated", "snapshot"):
        m.pop(k, None)
    m.update({"id": new_id, "name": name or f"{source.get('name') or mid} (edited)", "derivedFrom": mid,
              "edit": edit_source, "created": time.time(), "loadFormat": "auto",
              "mtpLayers": store.mtp_layers(dst)})
    store.write(models_root, m)
    return {"model": new_id, "from": mid, "tensors": edited_count, "worst": worst,
            "seconds": round(time.monotonic() - start, 1)}


# MARK: checking against the publisher's own edited weights


def remote_tensor(repo: str, revision: str, name: str, token: str | None = None):
    """One tensor of a Hugging Face safetensors checkpoint, read with Range requests (its shard isn't downloaded)."""
    import httpx
    import torch

    from .facts import endpoint

    base = f"{endpoint()}/{repo}/resolve/{revision}"
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    with httpx.Client(timeout=httpx.Timeout(120.0), follow_redirects=False) as c:
        def get(url: str, extra: dict | None = None) -> httpx.Response:
            r = c.get(url, headers={**headers, **(extra or {})})
            if r.status_code in (301, 302, 303, 307, 308):  # the CDN gets no login
                r = c.get(httpx.URL(url).join(r.headers["location"]), headers=extra or {})
            r.raise_for_status()
            return r

        index = get(f"{base}/model.safetensors.index.json").json()["weight_map"]
        url = f"{base}/{index[name]}"
        n = int.from_bytes(get(url, {"Range": "bytes=0-7"}).content[:8], "little")
        header = json.loads(get(url, {"Range": f"bytes=8-{7 + n}"}).content)
        info = header[name]
        lo, hi = info["data_offsets"]
        data = get(url, {"Range": f"bytes={8 + n + lo}-{8 + n + hi - 1}"}).content
    dtypes = {"BF16": torch.bfloat16, "F16": torch.float16, "F32": torch.float32}
    return torch.frombuffer(bytearray(data), dtype=dtypes[info["dtype"]]).reshape(info["shape"])


def compare(models_root: Path, mid: str, new_id: str, edit_path: Path, reference: dict, layer: int,
            token: str | None = None) -> dict:
    """How close ``new_id``'s edited tensors of one layer are to the publisher's (``reference``: {"repo",
    "revision"}), inside the edit's basis (the part the edit changes): the relative error of ours against theirs,
    next to the original's (unedited) against theirs. Ours should be far below the original's."""
    from safetensors import safe_open

    src, dst = store.weights_dir(models_root, mid), store.weights_dir(models_root, new_id)
    names = _shard_names(src)
    edit = load_edit(edit_path)
    config = json.loads((src / "config.json").read_text())
    qc = config.get("quantization_config") or {}
    block = tuple(qc.get("weight_block_size") or (128, 128))
    marker = f".layers.{layer}."
    out = {}

    def read(folder: Path, t: str):
        with safe_open(str(folder / names[t]), framework="pt") as f:
            w = f.get_tensor(t)
            if w.element_size() == 1 and w.dtype.is_floating_point:
                return decode_fp8(w, f.get_tensor(t + SCALE), block)
            return w.float()

    for ename, ts in targets([e for e in edit if marker in e], names).items():
        b, _ = edit[ename]
        ref = remote_tensor(reference["repo"], reference["revision"], ename, token).float()
        refs = [ref[i] for i in range(len(ts))] if len(ts) > 1 else [ref]
        err_new = err_old = norm = 0.0
        for t, r in zip(ts, refs):
            if tuple(r.shape) != tuple(read(src, t).shape):
                raise ValueError(f"{ename}: the reference's shape {tuple(r.shape)} doesn't match {t}")
            pr = b.T @ r
            err_new += float((b.T @ read(dst, t) - pr).norm() ** 2)
            err_old += float((b.T @ read(src, t) - pr).norm() ** 2)
            norm += float(pr.norm() ** 2)
        out[ename] = {"ours": round((err_new / norm) ** 0.5, 4), "original": round((err_old / norm) ** 0.5, 4),
                      "tensors": len(ts)}
    return out
