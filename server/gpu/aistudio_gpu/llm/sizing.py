"""Which GPUs a model fits on, and the cheapest.

Per GPU it needs its share of the weights (tensor parallel splits them, expert parallel too; n-gram embedding
tables that vLLM keeps in CPU memory, ``Facts.cpu_bytes``, don't count), a fixed overhead
(CUDA context, activations, CUDA graphs, a vision encoder) and the KV cache for the context. vLLM is given 90% of the
memory; what's left after the weights and overhead is KV cache, which sets the longest context that fits.

- KV per token: 2 (K and V) × the layers with full attention × KV heads × head dim × bytes, split across GPUs by
  KV head (heads are copied when there are more GPUs than KV heads). Linear-attention layers (Gated DeltaNet,
  Mamba) keep a small fixed state, counted in the overhead. MLA models (DeepSeek) cache one latent per layer, which
  every GPU keeps whole.
- Options: L40S (at most 2: no NVLink), A100 80 GB, H100, H200 and B200, on 1, 2, 4 or 8 GPUs (the attention heads
  must split evenly). FP8 weights need Ada or newer to run at full speed; FP4 needs Hopper (MXFP4) or Blackwell
  (NVFP4).
- GGUF on llama.cpp splits the model by layers instead (no head constraint); its KV cache is split the same way.
- Edge0 models (strata packs) run on one GPU, which holds as many experts as fit and streams the rest from host
  memory; the engine sizes its own (int8) KV cache. Any GPU with 20 GiB fits; one that can't hold every expert is
  marked slower. The pick for them is an H100 (all experts in VRAM), not the cheapest.
- The pick: the cheapest option whose longest context reaches the one asked for; failing that, the longest.
  Options with a caveat (FP8 on A100) are picked only when nothing else fits.
"""

from __future__ import annotations

import functools
import os
import subprocess
import sys
from dataclasses import asdict, dataclass

from ..tasks import GPU_PRICES
from .facts import Facts

GIB = 1 << 30
# Usable memory per GPU as the driver reports it (MiB).
GPUS: dict[str, int] = {"L40S": 46068, "A100-80GB": 81920, "H100": 81559, "H200": 143771, "B200": 183359}
COUNTS = (1, 2, 4, 8)
MAX_COUNT = {"L40S": 2}
UTILIZATION = 0.90
OVERHEAD = 4 * GIB
VISION_OVERHEAD = 2 * GIB
MIN_CONTEXT = 8192
DEFAULT_CONTEXT = 131072
MAX_CONTEXT = 1_048_576  # 1M tokens: the most the app offers, whatever the model's native window
ADA_OR_NEWER = {"L40S", "H100", "H200", "B200"}
HOPPER_OR_NEWER = {"H100", "H200", "B200"}
EDGE0_MIN_VRAM = 20 * GIB
EDGE0_HEADROOM = 6 * GIB  # KV cache and activations, besides the experts
PREFERRED = {"edge0": "H100"}  # the GPU picked when it fits, whatever is cheaper


def max_gpus() -> int:
    return int(os.environ.get("AISTUDIO_LLM_MAX_GPUS", "8"))


@dataclass
class Option:
    gpu: str
    count: int
    fits: bool
    usd_per_hour: float
    max_context: int
    weights_per_gpu_gb: float
    kv_per_token_kb: float
    note: str = ""
    kv_tokens: int = 0  # tokens of KV cache the memory left holds (not capped at the context window); 0: no fit

    def public(self) -> dict:
        d = asdict(self)
        return {"gpu": d["gpu"], "count": d["count"], "fits": d["fits"], "usdPerHour": round(d["usd_per_hour"], 2),
                "maxContext": d["max_context"], "weightsPerGPUGB": round(d["weights_per_gpu_gb"], 1),
                "kvPerTokenKB": round(d["kv_per_token_kb"], 1), "note": d["note"], "kvTokens": d["kv_tokens"]}


# DeepSeek V4.1's cache per token on each GPU, at FP8: its attention compresses most layers' KV and keeps a short
# sliding window, so the config's heads say little. Measured on 4× H200 (2026-11-16): 46.9 GiB of KV per GPU held
# 9,125,959 tokens. A start measures the real size, and the server remembers it for the next one
# (EngineProcess._remember_kv).
DSV41_KV_BYTES = 46.9 * GIB / 9_125_959


# Qwen4's sparse attention also caches one indexer key per token on each full-attention layer: 128 values in fp8
# plus a 4-byte scale (vLLM's recipe sets the indexer cache to fp8), on every GPU (one shared key head).
QWEN4_INDEXER_BYTES = 128 + 4


def is_qwen4(f: Facts) -> bool:
    return f.model_type.lower().startswith("qwen4_moe")


def kv_bytes_per_token(f: Facts, count: int, kv_dtype_bytes: float = 2) -> float:
    """KV cache bytes per token on one of ``count`` GPUs."""
    if f.model_type.lower().startswith("deepseek_v41"):
        return DSV41_KV_BYTES * kv_dtype_bytes
    if is_qwen4(f):
        heads_per_gpu = max(1, -(-f.kv_heads // count))
        return f.attention_layers * (2 * heads_per_gpu * f.head_dim * kv_dtype_bytes + QWEN4_INDEXER_BYTES)
    if f.engine == "llamacpp":  # layers split across GPUs, and their caches with them
        per_layer = (f.kv_lora_rank + f.rope_head_dim) if f.kv_lora_rank else 2 * f.kv_heads * f.head_dim
        return f.attention_layers * per_layer * kv_dtype_bytes / count
    if f.kv_lora_rank:
        return f.attention_layers * (f.kv_lora_rank + f.rope_head_dim) * kv_dtype_bytes
    heads_per_gpu = max(1, -(-f.kv_heads // count))  # ceil: copied when count > KV heads
    return 2 * f.attention_layers * heads_per_gpu * f.head_dim * kv_dtype_bytes


def unsupported(f: Facts, gpu: str) -> str | None:
    method, bits = (f.quant.get("method") or ""), f.quant.get("bits")
    if "nvfp4" in method or (method in ("modelopt", "modelopt_fp4") and bits == 4):
        return None if gpu == "B200" else "NVFP4 needs B200"
    if "mxfp4" in method and gpu not in HOPPER_OR_NEWER:
        return "MXFP4 needs H100 or newer"
    if f.model_type.lower().startswith("deepseek_v41") and gpu not in HOPPER_OR_NEWER:
        return "DeepSeek V4.1 needs H100 or newer"  # FP4 experts and ue8m0-scaled FP8 kernels
    if is_qwen4(f) and gpu not in HOPPER_OR_NEWER:
        return "Qwen4 needs H100 or newer"  # its NVFP4 KV cache and sparse-attention kernels (vLLM's recipe)
    return None


def edge0_options(f: Facts) -> list[Option]:
    on_gpu = f.weight_bytes - f.cpu_bytes
    out = []
    for gpu, mib in GPUS.items():
        price = GPU_PRICES.get(gpu)
        if price is None:
            continue
        vram = mib * (1 << 20)
        note = "" if vram * UTILIZATION >= on_gpu + EDGE0_HEADROOM else "experts stream from host memory: slower"
        fits = vram >= EDGE0_MIN_VRAM
        context = min(f.native_context, MAX_CONTEXT)
        out.append(Option(gpu, 1, fits, price * 3600, context if fits else 0, min(on_gpu, vram) / 1e9, 0, note,
                          context if fits else 0))
    return out


def options(f: Facts, kv_dtype_bytes: float = 2, replicated_bytes: int = 0) -> list[Option]:
    if f.engine == "edge0":
        return edge0_options(f)
    out = []
    for gpu, mib in GPUS.items():
        price = GPU_PRICES.get(gpu)
        if price is None:
            continue
        for n in COUNTS:
            if n > max_gpus() or n > MAX_COUNT.get(gpu, 8):
                continue
            if n > 1 and f.engine != "llamacpp" and f.attention_heads and f.attention_heads % n:
                continue
            why = unsupported(f, gpu)
            on_gpus = f.weight_bytes - (f.cpu_bytes if f.engine != "llamacpp" else 0)  # less what stays in CPU memory
            weights = on_gpus / n + replicated_bytes
            budget = mib * (1 << 20) * UTILIZATION - weights - OVERHEAD - (VISION_OVERHEAD if f.vision else 0)
            per_token = kv_bytes_per_token(f, n, kv_dtype_bytes) or 1
            kv_tokens = int(budget / per_token) if budget > 0 else 0
            context = min(f.native_context, MAX_CONTEXT, kv_tokens)
            note = why or ""
            if not note and f.quant.get("method") == "fp8" and gpu not in ADA_OR_NEWER:
                note = "FP8 runs slower on A100"
            out.append(Option(gpu, n, why is None and context >= min(MIN_CONTEXT, f.native_context),
                              price * n * 3600, context, weights / 1e9, per_token / 1024, note, kv_tokens))
    return out


def recommend(opts: list[Option], context: int, prefer: str | None = None) -> Option | None:
    fitting = [o for o in opts if o.fits]
    if not fitting:
        return None
    if prefer and (o := next((o for o in fitting if o.gpu == prefer and not o.note and o.max_context >= context),
                             None)):
        return o
    # Options with a caveat ("FP8 runs slower on A100") stay in the list, but aren't picked when another fits.
    fitting = [o for o in fitting if not o.note] or fitting
    enough = [o for o in fitting if o.max_context >= context]
    if enough:
        return min(enough, key=lambda o: (o.usd_per_hour, o.count))
    return max(fitting, key=lambda o: (o.max_context, -o.usd_per_hour))


def default_context(f: Facts) -> int:
    return min(f.native_context, DEFAULT_CONTEXT)


# MARK: this Mac

MAC_GPU = "Mac"  # the gpu value in options and manifests for this Mac
MAC_GPU_SHARE = 0.75  # of the memory Metal may wire when the system gives no limit
MAC_OVERHEAD = 1.5 * GIB  # Metal context, compute buffers
MAC_SYSTEM_RESERVE = 8 * GIB  # memory left for macOS and apps


@dataclass(frozen=True)
class MacHost:
    name: str  # the chip, "Apple M4 Max"
    memory_bytes: int  # hw.memsize
    gpu_bytes: int  # Metal's wired limit (iogpu.wired_limit_mb), or MAC_GPU_SHARE of the memory

    def public(self) -> dict:
        return {"name": self.name, "memoryGB": round(self.memory_bytes / 1e9, 1), "gpuGB": round(self.gpu_bytes / 1e9, 1)}


def _sysctl(key: str) -> str | None:
    try:
        r = subprocess.run(["sysctl", "-n", key], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else None


@functools.cache
def mac_host() -> MacHost | None:
    """This machine when it's a Mac (None elsewhere)."""
    if sys.platform != "darwin":
        return None
    try:
        memory = int(_sysctl("hw.memsize") or 0)
    except ValueError:
        memory = 0
    try:
        wired = int(_sysctl("iogpu.wired_limit_mb") or 0)
    except ValueError:
        wired = 0
    gpu = wired * (1 << 20) if wired > 0 else int(memory * MAC_GPU_SHARE)
    return MacHost(_sysctl("machdep.cpu.brand_string") or "Mac", memory, gpu)


def mac_options(f: Facts, host: MacHost, kv_dtype_bytes: float = 2) -> list[Option]:
    """One option, this Mac, for GGUF models: weights resident (the CPU part, ``Facts.cpu_bytes``, out of Metal's
    share), the KV cache in what Metal's limit and the whole memory leave."""
    if f.repo.startswith("fake/"):  # the fake engine's test models (AISTUDIO_FAKE_LLM=1): nothing really loads
        return [Option(MAC_GPU, 1, True, 0.0, min(f.native_context, MAX_CONTEXT), 0.0, 0.0, "", f.native_context)]
    if f.engine != "llamacpp":
        return [Option(MAC_GPU, 1, False, 0.0, 0, 0.0, 0.0, "only GGUF models (llama.cpp) run on this Mac", 0)]
    on_gpu = f.weight_bytes - f.cpu_bytes
    vision = VISION_OVERHEAD if f.vision else 0
    per_token = kv_bytes_per_token(f, 1, kv_dtype_bytes) or 1
    budget = host.gpu_bytes * 0.95 - on_gpu - MAC_OVERHEAD - vision
    kv_tokens = int(budget / per_token) if budget > 0 else 0
    room = host.memory_bytes - MAC_SYSTEM_RESERVE - f.weight_bytes - vision
    kv_tokens = min(kv_tokens, int(room / per_token) if room > 0 else 0)
    context = min(f.native_context, MAX_CONTEXT, kv_tokens)
    fits = context >= min(MIN_CONTEXT, f.native_context)
    note = ""
    if not fits:
        need = (f.weight_bytes + MAC_SYSTEM_RESERVE + MIN_CONTEXT * per_token) / 1e9
        note = f"needs about {need:.0f} GB of this Mac's {host.memory_bytes / 1e9:.0f} GB"
    return [Option(MAC_GPU, 1, fits, 0.0, context, on_gpu / 1e9, per_token / 1024, note, kv_tokens)]


def plan(f: Facts, context: int | None = None, kv_dtype_bytes: float = 2, replicated_bytes: int = 0,
         host: MacHost | None = None) -> dict:
    """The options (cheapest first, those that fit first) and the recommended one, as the API returns them.
    With a ``host`` (this Mac), its single option instead of the cloud GPUs."""
    want = min(context or default_context(f), f.native_context, MAX_CONTEXT)
    opts = mac_options(f, host, kv_dtype_bytes) if host else options(f, kv_dtype_bytes, replicated_bytes)
    best = recommend(opts, want, PREFERRED.get(f.engine))
    ranked = sorted(opts, key=lambda o: (not o.fits, o.usd_per_hour, o.count))
    return {"context": want, "nativeContext": min(f.native_context, MAX_CONTEXT), "recommended": best.public() if best else None,
            "options": [o.public() for o in ranked]}
