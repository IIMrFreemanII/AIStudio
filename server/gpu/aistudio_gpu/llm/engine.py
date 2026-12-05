"""The engine process: vLLM's OpenAI-compatible server (llama.cpp's ``llama-server`` for GGUF models, edge0-strata's
``serve/server.py`` for Edge0 strata packs) on localhost,
started from an installed model's manifest, with its startup log turned into phases ("Loading weights 41%") for the
app. The same class runs inside a Modal container
and on a GPU box. ``FakeEngine`` stands in for it in tests and with ``AISTUDIO_FAKE_LLM=1``."""

from __future__ import annotations

import asyncio
import json
import os
import re
import signal
import subprocess
import tempfile
import threading
import time
from collections import deque
from collections.abc import AsyncIterator, Callable
from pathlib import Path

import httpx

from . import sizing, store

Status = Callable[[str, "float | None"], None]  # (phase, progress 0…1 or None)

PHASES: list[tuple[re.Pattern, str]] = [
    # AIStudio's vLLM plugin (loadFormat "processed").
    (re.compile(r"Saving processed weights to", re.I), "Saving fast-start weights"),
    (re.compile(r"Loading processed weights from|No usable processed weights", re.I), "Loading weights"),
    (re.compile(r"Loading (safetensors )?checkpoint shards|Loading safetensors using|Loading weights|load_weights|"
                r"load_tensors|llama_model_load", re.I), "Loading weights"),
    (re.compile(r"server is listening|main: model loaded", re.I), "Starting server"),
    (re.compile(r"llama_context|llama_kv_cache", re.I), "Allocating KV cache"),
    (re.compile(r"flashinfer\.jit: Building|Building JIT module", re.I), "Building GPU kernels"),
    # After the KV cache line, vLLM tunes and compiles kernels for minutes on a model's first start on a GPU type
    # (DeepSeek V4.1 on B200: ≈8 min of FlashInfer autotune, 54 TileLang kernels); without these the app showed
    # "Allocating KV cache" all that time. The autotune lines go first: "kernel_warmup.py … autotune cache file". Not
    # any "autotune": the engine's config line ("enable_flashinfer_autotune=True") comes before the weights.
    (re.compile(r"Autotuning process starts|Running FlashInfer autotune|autotune cache file|\[AutoTuner\]", re.I),
     "Tuning GPU kernels"),
    (re.compile(r"TileLang begins to compile|Parallel Compiling", re.I), "Building GPU kernels"),
    (re.compile(r"JIT kernel warmup|Warming up .*attention", re.I), "Warming up kernels"),
    (re.compile(r"torch\.compile|Compiling a graph|Dynamo bytecode", re.I), "Compiling"),
    (re.compile(r"Capturing CUDA graph|CUDA graphs", re.I), "Capturing CUDA graphs"),
    # Not just "KV cache": vLLM's config lines ("Using fp8 data type to store kv cache") come before the weights.
    (re.compile(r"Available KV cache memory|GPU KV cache size|GPU blocks|KV cache layout", re.I),
     "Allocating KV cache"),
    (re.compile(r"Starting vLLM API server|Application startup complete|Uvicorn running", re.I), "Starting server"),
    (re.compile(r"Initializing|init engine|Initializing a V\d+ LLM engine|world_size", re.I), "Starting engine"),
    # edge0-strata (serve/server.py and the engine it starts).
    (re.compile(r"loading the model|\[strata\] .*(expert|weights|pack|mapping)", re.I), "Loading weights"),
]
PERCENT = re.compile(r"(\d{1,3})%")
RUNAI_CONCURRENCY = int(os.environ.get("AISTUDIO_RUNAI_CONCURRENCY", "16"))
MEDIA_ENV = "AISTUDIO_LLM_MEDIA"  # the uploads folder chats' images and videos are read from (vllm_command)
MAX_SEQS = int(os.environ.get("AISTUDIO_VLLM_MAX_SEQS", "64"))  # requests at once; 0 keeps vLLM's default
# Batch sizes vLLM records CUDA graphs for ("" keeps vLLM's: 19 sizes up to 128, recorded twice per start, once to
# measure their memory). One person's chats rarely run more than a few requests at once; bigger batches run without
# a graph (slower per step, still correct). On a B200 with Qwen3.8-Flash-Next: 3 s instead of 10–18 s.
GRAPH_SIZES = [int(s) for s in os.environ.get("AISTUDIO_VLLM_GRAPH_SIZES", "1,2,4,8").split(",") if s.strip()]
# vLLM's advice after measuring free memory: "Replace gpu_memory_utilization config with `--kv-cache-memory=N`
# (… GiB) to fit into requested memory". Passing it on later starts skips the measuring.
KV_ADVICE = re.compile(r"--kv-cache-memory=(\d+)`? \([\d.]+ GiB\) to fit into requested memory")
# vLLM's startup lines on what the KV cache holds: "GPU KV cache size: 1,234,560 tokens" and "Maximum concurrency for
# 131,072 tokens per request: 9.42x" (wording and commas vary by version; the "x" is optional).
KV_TOKENS = re.compile(r"KV cache size:\s*([\d,_]+)\s*tokens", re.I)
KV_CONCURRENCY = re.compile(r"Maximum concurrency for [\d,_]+ tokens per request:\s*([\d,]*\.?\d+)\s*x?", re.I)
REMEMBER_KV = os.environ.get("AISTUDIO_VLLM_REMEMBER_KV", "1") != "0"
# Multi-token prediction: models that ship MTP layers (Qwen3-Next and later, DeepSeek V3, GLM-4.5…) draft this many
# tokens per step with them, which the model then checks in one pass (same output, fewer steps). Qwen3.8-Flash-Next on
# a B200: replies 1.56× faster (191 → 298 tokens/s), starts ~40 s slower (more kernel warm-up). 0 turns it off.
# llama.cpp does the same for GGUF files that keep the layers ("MTP" quants: ``--spec-type draft-mtp``).
MTP_TOKENS = int(os.environ.get("AISTUDIO_VLLM_MTP_TOKENS", "2"))
# Edge0's engine: the edge0-strata folder of github.com/Edge0-AI/Edge0, built (build/strata) with its Python (.venv).
EDGE0_DIR = Path(os.environ.get("AISTUDIO_EDGE0_DIR", "/opt/edge0/edge0-strata"))
# The publisher's tuning for its own PC (24 GB card, PCIe DMA, 24 CPU workers, 32K tokens of KV in VRAM): on a
# cloud GPU the engine's defaults fit better.
EDGE0_DROP = ("--pool-workers", "--pcie-mode", "--pcie-frac", "--kv-resident", "--max-context", "--ple-io")
# The engine's "all-resident" verify path (taken when every expert fits in VRAM, as on an H100) hung the first decode
# window on H100 (2026-11-14: "verify: an earlier window never finished on the GPU"), as its authors saw on an RTX
# Spark, where it is off by default. 24 GB cards, which the engine is tested on, never take it.
EDGE0_ENV = {"STRATA_VERIFY_ALL_RESIDENT": "0"}
NOT_VLLM = store.NOT_VLLM


# DeepSeek V4.1 drafts with its bundled DSpark head (a block of 5 tokens), not with its next-token layers.
DSV41_DRAFT_TOKENS = 5
DSV41_B200_ATTENTION = {"backend": "FLASHINFER_MLA_SPARSE_DSV41", "indexer_kv_dtype": "mxfp4",
                        "indexer_sparse_logits": True}


def is_dsv41(manifest: dict) -> bool:
    facts = manifest.get("facts") or {}
    return str(manifest.get("modelType") or facts.get("model_type") or "").lower().startswith("deepseek_v41")


# Qwen4 drafts 3 tokens with its MTP layer (trained for several steps), and the drafts reuse the sparse-attention
# indexer's picks (vLLM's recipe).
QWEN4_DRAFT_TOKENS = int(os.environ.get("AISTUDIO_QWEN4_MTP_TOKENS", "3"))


def is_qwen4(manifest: dict) -> bool:
    facts = manifest.get("facts") or {}
    return str(manifest.get("modelType") or facts.get("model_type") or "").lower().startswith("qwen4_moe")


def speculative(manifest: dict) -> dict:
    """vLLM's ``--speculative-config`` for a model that drafts with its own layers."""
    if is_dsv41(manifest):
        return {"method": "dspark", "num_speculative_tokens": DSV41_DRAFT_TOKENS}
    if is_qwen4(manifest):
        return {"method": "mtp", "num_speculative_tokens": QWEN4_DRAFT_TOKENS, "index_share_for_mtp_iteration": True}
    return {"method": "mtp", "num_speculative_tokens": MTP_TOKENS}


INDEX = "model.safetensors.index.json"
DRAFT_PREFIX = "mtp."  # DeepSeek V4.1's DSpark weights, inside the target checkpoint


def dspark_draft_dir(weights: Path) -> Path | None:
    """A folder beside ``weights`` that holds only DeepSeek V4.1's DSpark draft weights, for vLLM's
    ``--speculative-config`` ``model``: links to the checkpoint's small files (config, tokenizer, template), links to
    the few shards with ``mtp.*`` tensors, and an index of those tensors alone. vLLM loads a draft from the files its
    index names; pointed at the full checkpoint, DSpark read all 48 shards (475 GiB, 145 s on a B200 start) for 97
    tensors in 3 of them. Made once (relative links survive on the Modal Volume); None when the checkpoint has no
    index or no draft tensors, or the folder can't be written, and vLLM then reads the checkpoint as before."""
    try:
        weight_map = json.loads((weights / INDEX).read_text())["weight_map"]
    except (OSError, ValueError, KeyError):
        return None
    draft = {name: file for name, file in weight_map.items() if name.startswith(DRAFT_PREFIX)}
    if not draft:
        return None
    out = weights.parent / "dspark"
    index = json.dumps({"metadata": {}, "weight_map": draft}, indent=1, sort_keys=True)
    links = sorted(set(draft.values())) + sorted(
        p.name for p in weights.iterdir() if p.is_file() and not p.name.endswith(".safetensors") and p.name != INDEX)
    try:
        if (out / INDEX).is_file() and (out / INDEX).read_text() == index and all((out / n).exists() for n in links):
            return out
        out.mkdir(exist_ok=True)
        for name in links:
            link = out / name
            if link.is_symlink() or link.exists():
                link.unlink()
            link.symlink_to(os.path.relpath(weights / name, out))  # relative: the Volume's mount point differs
        tmp = out / (INDEX + ".tmp")
        tmp.write_text(index)
        tmp.replace(out / INDEX)
    except OSError:
        return None
    return out


def mtp_on(manifest: dict) -> bool:
    """Whether a start drafts with the model's MTP layers: it has them, the model's "mtp" setting isn't off, and its
    engine arguments don't set their own speculative decoding (Edge0's engine always drafts, on its own). On this
    Mac drafting is off unless the model's "mtp" setting is true (it was slower on prose)."""
    extra = list(manifest.get("engineArgs") or [])
    if manifest.get("gpu") == sizing.MAC_GPU and manifest.get("mtp") is not True:
        return False
    if not (MTP_TOKENS and manifest.get("mtpLayers") and manifest.get("mtp", True) is not False):
        return False
    if manifest.get("engine") == "llamacpp":
        return not _has(extra, "--spec-type", "--spec-draft-model", "-md", "--model-draft")
    return manifest.get("engine") != "edge0" and not _has(extra, "--speculative-config", "-sc")


def _has(extra: list[str], *flags: str) -> bool:
    """Whether the user's engine arguments set one of ``flags`` ("--x", "--x=…", "-O3", "-cc.y=…" forms)."""
    return any(a == f or a.startswith(f + "=") or (f in ("-O", "-cc") and a.startswith(f)) for a in extra
               for f in flags)


def kv_setup(manifest: dict) -> str:
    """The key the measured KV cache size is remembered under (store.kv_setup, plus this server's defaults)."""
    drafts = speculative(manifest)["num_speculative_tokens"] if mtp_on(manifest) else 0
    return store.kv_setup(manifest, MAX_SEQS, GRAPH_SIZES, drafts)


def parse_kv_capacity(line: str) -> dict:
    """What a vLLM log line says about the KV cache: ``kv_tokens`` (int) and/or ``max_concurrency`` (float)."""
    out: dict = {}
    if m := KV_TOKENS.search(line):
        out["kv_tokens"] = int(re.sub(r"[,_]", "", m.group(1)))
    if m := KV_CONCURRENCY.search(line):
        out["max_concurrency"] = float(m.group(1).replace(",", ""))
    return out


def phase_of(line: str) -> tuple[str, float | None] | None:
    for pattern, name in PHASES:
        if pattern.search(line):
            m = PERCENT.search(line)
            return name, (min(100, int(m.group(1))) / 100 if m else None)
    return None


def vllm_command(manifest: dict, weights: Path, port: int, host: str = "127.0.0.1",
                 media: str | None = None, kv_bytes: int | None = None) -> list[str]:
    """vLLM's OpenAI server for a safetensors model. ``media``: the folder of uploads that chats may point at
    (``file://`` image and video URLs, see ``LLMService.resolve_uploads``), for models that take images.
    ``kv_bytes``: the KV cache size an earlier start of the same setup measured (skips measuring it again)."""
    n = int(manifest.get("count") or 1)
    cmd = ["vllm", "serve", str(weights), "--served-model-name", manifest["id"], "--host", host, "--port", str(port),
           "--tensor-parallel-size", str(n), "--max-model-len", str(int(manifest["context"])),
           "--gpu-memory-utilization", "0.90", "--enable-prefix-caching"]
    if manifest.get("toolParser"):
        cmd += ["--enable-auto-tool-choice", "--tool-call-parser", manifest["toolParser"]]
    if manifest.get("reasoningParser"):
        cmd += ["--reasoning-parser", manifest["reasoningParser"]]
    if n > 1 and manifest.get("experts"):
        cmd.append("--enable-expert-parallel")
    if manifest.get("loadFormat") == "runai":
        cmd += ["--load-format", "runai_streamer", "--model-loader-extra-config",
                json.dumps({"concurrency": RUNAI_CONCURRENCY})]
    elif manifest.get("loadFormat") == "processed":
        # AIStudio's vLLM plugin: loads the copy saved after vLLM's processing when it matches this setup, else the
        # checkpoint (then saves a copy for the next start). One copy per GPU kind: they differ (kernel layouts).
        cmd += ["--load-format", "aistudio_processed", "--model-loader-extra-config",
                json.dumps({"dir": str(weights.parent / "processed" / str(manifest.get("gpu") or "gpu"))})]
    if manifest.get("snapshot"):
        cmd.append("--enable-sleep-mode")  # weights go to CPU memory before the snapshot, back after the restore
    if media and manifest.get("vision"):
        cmd += ["--allowed-local-media-path", media]
    extra = list(manifest.get("engineArgs") or [])
    if MAX_SEQS and "--max-num-seqs" not in extra:
        # vLLM's default (1024 requests at once) is for shared servers. Here one person chats: a small cap means
        # fewer CUDA graphs to capture at every start, and models with linear-attention (Mamba / Gated DeltaNet)
        # layers need one state slot per request, which on one GPU may not fit 1024 (Qwen3.8-Flash-Next on a B200
        # had room for 761).
        cmd += ["--max-num-seqs", str(MAX_SEQS)]
    if GRAPH_SIZES and not _has(extra, "--compilation-config", "-cc", "-O", "--enforce-eager"):
        cmd += ["--compilation-config", json.dumps({"cudagraph_capture_sizes": GRAPH_SIZES})]
    if "mtpLayers" not in manifest:
        manifest = {**manifest, "mtpLayers": store.mtp_layers(weights)}
    if mtp_on(manifest):
        spec = speculative(manifest)
        if is_dsv41(manifest) and (draft := dspark_draft_dir(weights)):
            spec["model"] = str(draft)
        cmd += ["--speculative-config", json.dumps(spec)]
    if is_dsv41(manifest) and manifest.get("gpu") == "B200" and not _has(extra, "--attention-config"):
        # Blackwell's sparse-MLA kernels for V4.1 (vLLM's recipe); on Hopper vLLM picks the backend itself.
        cmd += ["--attention-config", json.dumps(DSV41_B200_ATTENTION)]
    if kv_bytes and not _has(extra, "--kv-cache-memory", "--gpu-memory-utilization"):
        cmd += ["--kv-cache-memory", str(int(kv_bytes))]
    return cmd + extra


def llama_server_path() -> str:
    """The llama-server to run: AISTUDIO_LLAMA_SERVER, else the app's installed copy, else the one on PATH."""
    if env := os.environ.get("AISTUDIO_LLAMA_SERVER"):
        return env
    installed = Path.home() / "Library/Application Support/AIStudio/llama.cpp/current/bin/llama-server"
    return str(installed) if installed.exists() else "llama-server"


def video_ffmpeg_dir() -> Path | None:
    """The folder with both ``ffmpeg`` and ``ffprobe``, which llama.cpp's video input runs: AISTUDIO_FFMPEG_DIR, else
    PATH, else Homebrew's (an app-launched server's PATH often lacks it). None when there is none."""
    import shutil

    dirs = [os.environ.get("AISTUDIO_FFMPEG_DIR")]
    if found := shutil.which("ffprobe"):
        dirs.append(str(Path(found).parent))
    dirs += ["/opt/homebrew/bin", "/usr/local/bin"]
    for d in filter(None, dirs):
        if all(os.access(Path(d) / b, os.X_OK) for b in ("ffmpeg", "ffprobe")):
            return Path(d)
    return None


def llama_video(manifest: dict) -> bool:
    """Whether a llama.cpp model watches videos: on This Mac (the pinned build reads them through ffmpeg; the Modal
    image's build is older), with a projector, and with ffmpeg and ffprobe here."""
    return (manifest.get("engine") == "llamacpp" and bool(manifest.get("mmproj"))
            and manifest.get("gpu") == sizing.MAC_GPU and video_ffmpeg_dir() is not None)


def free_port() -> int:
    import socket

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def llama_command(manifest: dict, weights: Path, port: int, host: str = "127.0.0.1",
                  media: str | None = None) -> list[str]:
    """llama.cpp's server for a GGUF model: every layer on the GPUs (split by layer across several), one slot with
    the whole context, tool calls through the model's own chat template, drafts from the file's MTP layers when it
    has them. With ``media`` (the uploads folder) a model that watches videos (``llama_video``) reads them from
    there, as ``file://<name>``."""
    n = int(manifest.get("count") or 1)
    cmd = [llama_server_path(), "-m", str(weights / manifest["ggufFile"]), "--alias", manifest["id"], "--host", host,
           "--port", str(port), "-c", str(int(manifest["context"])), "-np", "1", "-ngl", "999", "--jinja",
           "--no-webui"]
    if manifest.get("reasoningParser"):
        cmd += ["--reasoning-format", "deepseek"]
    if manifest.get("mmproj"):
        cmd += ["--mmproj", str(weights / manifest["mmproj"])]
    if n > 1:
        cmd += ["--split-mode", "layer"]
    if manifest.get("gpu") == sizing.MAC_GPU:
        # Everything resident (no lazy or paged weights); the n-gram table, when the model has one, stays in CPU memory.
        cmd += ["-lm", "none", "-lzm", "off", "-fa", "on"]
        if int((manifest.get("facts") or {}).get("cpu_bytes") or 0) > 0:
            cmd += ["-ot", "per_layer_token_embd=CPU"]
        if media and llama_video(manifest):
            cmd += ["--media-path", media, "--video-ffmpeg-dir", str(video_ffmpeg_dir())]
    if "mtpLayers" not in manifest:
        manifest = {**manifest, "mtpLayers": store.gguf_mtp_layers(weights / manifest["ggufFile"])}
    if mtp_on(manifest):
        cmd += ["--spec-type", "draft-mtp", "--spec-draft-n-max", str(MTP_TOKENS)]
    return cmd + list(manifest.get("engineArgs") or [])


def edge0_config(manifest: dict, pack: dict, weights: Path, engine_dir: Path = EDGE0_DIR) -> dict:
    """The strata server config for an Edge0 model: the pack's own ``model.json`` with its relative paths made
    absolute (under ``weights``), the engine built here, the context the manifest asks for, the n-gram embedding table
    read into memory (reading it from the Volume as needed would be slow), the publisher's PC tuning left out, and the
    model id as a name requests may use."""
    def path(v):
        return str(weights / v) if isinstance(v, str) and (v == "." or v.startswith("./")) else v

    args, given = [], [str(a) for a in pack.get("args") or []]
    i = 0
    while i < len(given):
        a = given[i]
        if a in EDGE0_DROP:
            i += 2  # the flag and its value
            continue
        args.append(path(a))
        i += 1
    args += ["--max-context", str(int(manifest["context"])), "--ple-io", "ram"]
    args += [str(a) for a in manifest.get("engineArgs") or []]  # the model's own tuning, last (it wins)
    cfg = {k: v for k, v in pack.items() if k not in ("log", "port", "gpu", "gpus_asked")}
    cfg.update({
        "exe": str(engine_dir / "build" / "strata"), "args": args, "cwd": str(weights),
        "env": {**EDGE0_ENV, **{k: path(v) for k, v in (pack.get("env") or {}).items()}},
        "aliases": [manifest["id"]],
    })
    if pack.get("tokenizer"):
        cfg["tokenizer"] = path(pack["tokenizer"])
    return cfg


def edge0_command(manifest: dict, config: Path, port: int, host: str = "127.0.0.1",
                  engine_dir: Path = EDGE0_DIR) -> list[str]:
    """edge0-strata's OpenAI server, which starts the engine with ``config`` (the model's engine arguments are in it)
    and answers for it."""
    return [str(engine_dir / ".venv" / "bin" / "python"), str(engine_dir / "serve" / "server.py"), "--engine", "strata",
            "--config", str(config), "--host", host, "--port", str(port)]


def edge0_env(engine_dir: Path = EDGE0_DIR) -> dict:
    """The CUDA 13 runtime libraries the engine's Python environment ships (as the pack's ``start.sh`` adds them)."""
    libs = sorted(str(d) for d in (engine_dir / ".venv" / "lib").glob("python*/site-packages/nvidia/cu13/lib"))
    if not libs:
        return {}
    return {"LD_LIBRARY_PATH": ":".join(libs + [p for p in [os.environ.get("LD_LIBRARY_PATH")] if p])}


def command(manifest: dict, weights: Path, port: int, media: str | None = None,
            kv_bytes: int | None = None) -> list[str]:
    if manifest.get("engine") == "edge0":
        if not (EDGE0_DIR / "build" / "strata").exists():
            raise EngineError(f"the Edge0 engine isn't installed on this server (no {EDGE0_DIR / 'build' / 'strata'})")
        pack = json.loads((weights / "model.json").read_text())
        config = Path(tempfile.mkdtemp(prefix="edge0-")) / "config.json"
        config.write_text(json.dumps(edge0_config(manifest, pack, weights), indent=2))
        return edge0_command(manifest, config, port)
    if manifest.get("engine") == "llamacpp":
        return llama_command(manifest, weights, port, media=media)
    return vllm_command(manifest, weights, port, media=media, kv_bytes=kv_bytes)


class EngineError(RuntimeError):
    pass


class EngineProcess:
    """One running engine (vLLM or llama.cpp, by the manifest). ``start`` returns at once; ``wait_ready`` blocks until
    it answers /health."""

    def __init__(self, manifest: dict, models_root: Path, on_status: Status, port: int = 8000,
                 env: dict | None = None):
        if manifest.get("engine") != "edge0" and "mtpLayers" not in manifest:  # installed before the field
            manifest = {**manifest, "mtpLayers": store.installed_mtp_layers(models_root, manifest)}
        self.manifest, self.models_root, self.on_status, self.port = manifest, models_root, on_status, port
        self.env = {**os.environ, **(edge0_env() if manifest.get("engine") == "edge0" else {}), **(env or {})}
        # vLLM's own wait for its engine can be shorter than loading a 500 GB checkpoint (DeepSeek V4.1-Flash; its
        # recipe sets an hour). The container's boot timeout still bounds the start.
        self.env.setdefault("VLLM_ENGINE_READY_TIMEOUT_S", "3600")
        self.proc: subprocess.Popen | None = None
        self.log: deque[str] = deque(maxlen=200)
        self.url = f"http://127.0.0.1:{port}"
        self.kv_tokens = 0  # requests' worth of KV cache vLLM reported at startup (0: not known; never for llama.cpp)
        self.max_concurrency = 0.0

    def start(self) -> None:
        weights = store.weights_dir(self.models_root, self.manifest["id"])
        self.kv_bytes = self._remembered_kv()
        cmd = command(self.manifest, weights, self.port, self.env.get(MEDIA_ENV), kv_bytes=self.kv_bytes)
        self.on_status("Starting engine", None)
        self.proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
                                     env=self.env, start_new_session=True)
        threading.Thread(target=self._read, daemon=True, name="vllm-log").start()

    def _read(self) -> None:
        assert self.proc and self.proc.stdout
        later = False  # past "Starting engine": its patterns also match lines from later on ("Initializing model")
        for line in self.proc.stdout:
            line = line.rstrip()
            self.log.append(line)
            print(line, flush=True)  # stays in the container's / service's log
            if (m := KV_ADVICE.search(line)) and not getattr(self, "kv_bytes", None):
                self._remember_kv(int(m.group(1)))
            if getattr(self, "manifest", {}).get("engine") not in NOT_VLLM:
                for k, v in parse_kv_capacity(line).items():
                    setattr(self, k, v)
            if getattr(self, "ready", False):
                continue  # what the engine says while serving isn't a start-up phase
            if (p := phase_of(line)) is not None:
                if p[0] == "Starting engine" and later:
                    continue
                later = later or p[0] != "Starting engine"
                self.on_status(*p)

    def wait_ready(self, timeout: float = 3600) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.proc is None or self.proc.poll() is not None:
                if getattr(self, "kv_bytes", None):  # maybe the remembered size no longer fits: measure next time
                    self._remember_kv(None)
                tail = "\n".join(list(self.log)[-25:])
                name = ENGINE_NAMES.get(self.manifest.get("engine"), "vLLM")
                raise EngineError(f"{name} exited while starting:\n{tail}" if tail else f"{name} exited while starting")
            try:
                r = httpx.get(self.url + "/health", timeout=2)
                if r.status_code == 200 and _loaded(r):
                    self.ready = True
                    self.on_status("Ready", 1.0)
                    return
            except httpx.HTTPError:
                pass
            time.sleep(1.0)
        raise EngineError(f"the engine didn't start in {round(timeout / 60)} min:\n" + "\n".join(list(self.log)[-25:]))

    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    # The KV cache size vLLM measured on the first start of a setup, passed as --kv-cache-memory on the later ones
    # (saves measuring free memory and recording the CUDA graphs once more to size them). Forgotten when a start
    # with it fails. Committed to the Volume with the rest after the start (modal_app.py).

    def _remembered_kv(self) -> int | None:
        if not REMEMBER_KV or self.manifest.get("engine") in NOT_VLLM:
            return None
        return store.kv_cache_memory(self.models_root, self.manifest["id"], kv_setup(self.manifest))

    def _remember_kv(self, nbytes: int | None) -> None:
        if not REMEMBER_KV:
            return
        try:
            store.save_kv_cache_memory(self.models_root, self.manifest["id"], kv_setup(self.manifest), nbytes)
        except OSError as e:
            print(f"[aistudio] couldn't save the KV cache size: {e}", flush=True)

    # Memory snapshots (vLLM with --enable-sleep-mode): warm up, sleep (weights to CPU memory, KV cache freed),
    # snapshot; after the restore, wake up.

    def warmup(self, requests: int = 2) -> None:
        body = {"model": self.manifest["id"], "messages": [{"role": "user", "content": "Hi"}], "max_tokens": 8}
        for _ in range(requests):
            httpx.post(self.url + "/v1/chat/completions", json=body, timeout=300).raise_for_status()

    def sleep(self, level: int = 1) -> None:
        httpx.post(self.url + "/sleep", params={"level": level}, timeout=600).raise_for_status()

    def wake_up(self) -> None:
        self.on_status("Waking up", None)
        httpx.post(self.url + "/wake_up", timeout=600).raise_for_status()
        self.wait_ready(timeout=600)

    async def chat(self, body: dict) -> AsyncIterator[bytes]:
        async with httpx.AsyncClient(timeout=httpx.Timeout(30.0, read=None)) as client:
            async with client.stream("POST", self.url + "/v1/chat/completions", json=body) as r:
                if r.status_code != 200:
                    detail = (await r.aread()).decode(errors="replace")[:2000]
                    raise EngineError(_error_text(r.status_code, detail))
                async for chunk in r.aiter_raw():
                    yield chunk

    def stop(self) -> None:
        if self.proc is None or self.proc.poll() is not None:
            return
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)
            self.proc.wait(timeout=30)
        except (ProcessLookupError, subprocess.TimeoutExpired):
            try:
                os.killpg(self.proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


VLLMProcess = EngineProcess  # the name modal_app.py and older code use
ENGINE_NAMES = {"llamacpp": "llama.cpp", "edge0": "Edge0's engine"}


def _loaded(r: httpx.Response) -> bool:
    """Whether a 200 from /health means the model is loaded: edge0-strata answers while it loads, with "loaded"."""
    try:
        body = r.json()
    except ValueError:
        return True
    return not isinstance(body, dict) or body.get("loaded") is not False


def _error_text(status: int, detail: str) -> str:
    try:
        d = json.loads(detail)
        msg = d.get("message") or (d.get("error") or {}).get("message") or d.get("detail") or detail
    except ValueError:
        msg = detail
    return f"the model server answered HTTP {status}: {msg}"


# The fake engine's widget: a slider that reports its value, and a button that sends a message.
FAKE_WIDGET = """<label>Strength <input id="s" type="range" min="0" max="1" step="0.1" value="0.8"></label>
<span id="v">0.8</span> <button id="b">Explain this</button>
<script>
  const s = document.getElementById("s"), v = document.getElementById("v");
  s.oninput = () => { v.textContent = s.value; aistudio.reportState({strength: Number(s.value)}); };
  document.getElementById("b").onclick = () => aistudio.sendPrompt("Explain strength " + s.value);
  aistudio.reportState({strength: 0.8});
</script>"""

# The fake engine's canned drafts for the "draft a commit message" and "draft a pull request" buttons.
FAKE_COMMIT = "Add hello.txt\n\nCreates hello.txt with a greeting from the agent."
FAKE_PR = "Add hello.txt\n\n## Summary\n- Adds hello.txt with a greeting\n\n## Test plan\n- cat hello.txt"
# The app's Movie Studio prompts: the writers' room (MovieWriters) and two shots for whichever scene is asked about.
# The bible, an outline of two one-scene sequences, every scene, and a critique.
FAKE_MOVIE_BIBLE = json.dumps({
    "title": "The Last Lantern", "logline": "A girl keeps a lighthouse lit through a storm.",
    "premise": "The lamp dies in the storm of the century. Mara, twelve, must carry oil up the cliff while her "
               "grandfather Tomas lies hurt; she relights it as a ship rounds the rocks.",
    "tone": "tense, tender, then fierce", "theme": "a music-box melody that grows into full strings",
    "characters": [{"id": "mara", "name": "Mara", "role": "protagonist", "goal": "keep the light burning",
                    "flaw": "afraid of the dark stairs", "arc": "from scared to steady",
                    "relationships": "Tomas's granddaughter", "look": "girl of 12, freckles, red raincoat",
                    "voice": "young girl, bright, brave", "motif": "a music box"},
                   {"id": "tomas", "name": "Tomas", "role": "mentor", "goal": "protect Mara",
                    "flaw": "too proud to ask for help", "arc": "learns to trust her", "relationships": "her grandfather",
                    "look": "man of 70, grey beard, wool sweater", "voice": "deep, gravelly, slow", "motif": "low cello"}],
    "locations": [{"id": "lighthouse", "name": "Lighthouse lamp room", "look": "brass lamp, salt-stained glass, night"},
                  {"id": "cliff", "name": "Cliff path", "look": "wet black rock, rain, a steep path"}]})
FAKE_MOVIE_OUTLINE = json.dumps({"sequences": [
    {"title": "The Lamp Dies", "act": 1, "summary": "The light goes out.", "scenes": [
        {"id": "s1", "heading": "INT. LIGHTHOUSE – NIGHT", "location": "lighthouse", "characters": ["mara", "tomas"],
         "summary": "The lamp goes dark.", "beat": "Mara wants the light on / the lamp dies / she must go alone",
         "mood": "tense strings", "seconds": 15}]},
    {"title": "The Run", "act": 3, "summary": "Mara brings the oil.", "scenes": [
        {"id": "s2", "heading": "EXT. CLIFF – NIGHT", "location": "cliff", "characters": ["mara"],
         "summary": "Mara runs for oil.", "beat": "she wants to reach the top / the wind / she makes it",
         "mood": "driving drums", "seconds": 15}]}]})
FAKE_MOVIE_SCENE = json.dumps({"action": "Wind howls. The lamp flickers out.",
                               "dialogue": [{"character": "mara", "text": "Grandpa, the light!", "delivery": "scared"}],
                               "mood": "tense strings"})
FAKE_MOVIE_CRITIQUE = json.dumps({"notes": "- Let the lamp die slower before Mara speaks.", "scenes": [
    {"id": "s1", "action": "Wind howls. The lamp flickers, gutters, and dies.",
     "dialogue": [{"character": "mara", "text": "Grandpa, the light!", "delivery": "scared"}]}]})
FAKE_MOVIE_SHOTS = json.dumps({"shots": [
    {"duration": 4, "framing": "wide", "camera": "slow push in", "keyframe": "a lighthouse lamp room at night",
     "motion": "the lamp flickers out", "characters": ["mara"], "dialogue": [], "talking": False, "continues": False,
     "transition": "fadeFromBlack", "sfx": "wind, rain on glass"},
    {"duration": 3, "framing": "close-up", "camera": "static", "keyframe": "close-up of a freckled girl, scared",
     "motion": "she turns and shouts", "characters": ["mara"],
     "dialogue": [{"character": "mara", "text": "Grandpa, the light!", "delivery": "scared"}], "talking": True,
     "continues": True, "transition": "cut", "sfx": "thunder"}]})
# Character chats: the memory keeper's update (MemoryPass in the app's CharacterCore).
FAKE_CHARACTER_MEMORY = json.dumps({"new_facts": ["The user loves hiking", "The user has a cat called Miso"],
                                    "forget": [], "affection_delta": 3, "stage": "flirting", "mood": "happy",
                                    "summary": "They met, talked about hiking, and the user told them about Miso the cat."})

FAKE_CHARACTER_DETAILS = json.dumps({"name": "Juno", "look": "a thin gold ring on her thumb",
                                     "personality": "Quick to laugh and slow to judge.",
                                     "backstory": "Grew up by the sea and moved to the city for work. Restores old bikes on weekends.",
                                     "speaking_style": "short texts with dry jokes",
                                     "likes": "night swims, vinyl, ramen, crosswords",
                                     "greeting": "Hey! I was told you're good company. Prove it?"})


# Scripts for "run a flow" / "run a slow flow" (the flow tool's JS), see FakeEngine.
FAKE_FLOW = """export const meta = { name: 'smoke-flow', description: 'Two reviewers, verify each finding, one edit', phases: [{ title: 'Review' }, { title: 'Verify' }, { title: 'Edit' }] }
const FINDINGS = { type: 'object', properties: { findings: { type: 'array', items: { type: 'object', properties: { title: { type: 'string' } }, required: ['title'] } } }, required: ['findings'] }
const found = await parallel(['bugs', 'style'].map(d => () => agent(`Review the project for ${d}. sleep 1`, { label: `review:${d}`, phase: 'Review', schema: FINDINGS })))
const checked = await verifyEach(found.flatMap(r => r.findings), { phase: 'Verify' })
const made = await agent('write flow.txt', { label: 'edit', phase: 'Edit', mode: 'edit' })
return { findings: checked.length, real: checked.filter(f => f.verdict.real).length, branch: made.branch }"""

FAKE_SLOW_FLOW = """export const meta = { name: 'slow-flow', description: 'Three slow agents', phases: [{ title: 'Wait' }] }
await parallel([1, 2, 3].map(i => () => agent(`Wait a while. sleep 20`, { label: `slow:${i}`, phase: 'Wait' })))
return 'finished'"""

SCHEMA_MARKER = "Reply with only JSON matching this schema"
SCHEMA_RETRY = "That reply wasn't valid JSON for the schema"
SLEEP = re.compile(r"\bsleep (\d+(?:\.\d+)?)", re.I)


def schema_instance(schema) -> object:
    """A value that fits a JSON schema: objects get every property, arrays one item, "x", 1, true, the first enum."""
    if not isinstance(schema, dict):
        return "x"
    if schema.get("enum"):
        return schema["enum"][0]
    kind = schema.get("type")
    if isinstance(kind, list):
        kind = next((k for k in kind if k != "null"), None)
    if kind == "object" or "properties" in schema:
        return {k: schema_instance(v) for k, v in (schema.get("properties") or {}).items()}
    if kind == "array":
        return [schema_instance(schema.get("items") or {})]
    if kind in ("number", "integer"):
        return 1
    if kind == "boolean":
        return True
    return "x"


def schema_reply(text: str) -> str | None:
    """The JSON instance for a message that holds the schema marker (everything after the first newline after it)."""
    i = text.find(SCHEMA_MARKER)
    if i < 0:
        return None
    rest = text[i:].partition("\n")[2]
    try:
        schema = json.JSONDecoder().raw_decode(rest.lstrip())[0]
    except ValueError:
        return None
    return json.dumps(schema_instance(schema))


class FakeEngine:
    """Answers like vLLM with a scripted reply: thinking, then text that repeats the last user message; a tool call
    (split over two chunks) when that message says "use a tool"; an error partway when it says "fail".

    Videos in the last message that it could read from disk add " [N video(s)]" to the reply. With the chat tools in
    the request, "ask me" calls ask_user and "show a widget" calls show_widget (then "Done: " and the result);
    "suggest" ends the reply with a <followups> block.

    With tools in the request and "create hello.txt" in the message, it acts as a coding agent: write_file, then
    run_command `cat hello.txt`, then "Done: " and the last tool result. With "add an upscale" it acts as the graph
    helper: get_graph, then edit_graph putting an ImageScale between `decode` and `save` (the text-to-image
    template's ids), then "Done: " and the first line of the result. With start_session offered and "start a session"
    in the message, it calls start_session (title "Hello file", brief "create hello.txt and show it", worktree on), then
    "Done: " and the result. "create hello.txt with a todo list" calls todo_write (two steps, the first in progress)
    before the hello.txt script. "Write the commit message now." / "Write the pull request now." answer with FAKE_COMMIT /
    FAKE_PR; the Movie Studio writers' room with FAKE_MOVIE_BIBLE/OUTLINE/SCENE/CRITIQUE and its shot prompts with
    FAKE_MOVIE_SHOTS. With the ui tools offered, "test the ui" calls ui_apps, then "Done: " and the result.
    Character chats: "Task: character memory" answers FAKE_CHARACTER_MEMORY, "Task: character details" FAKE_CHARACTER_DETAILS; "send a selfie", "send a video", "send a
    voice message" and "say it on camera" answer with a <photo>, <video>, <voice> or <talk> tag; and "who are you"
    answers "I'm {name}." with the name from the system prompt."""

    def __init__(self, manifest: dict, models_root: Path, on_status: Status, boot_seconds: float | None = None):
        self.manifest, self.on_status = manifest, on_status
        self.boot = float(os.environ.get("AISTUDIO_FAKE_LLM_BOOT", "0.3")) if boot_seconds is None else boot_seconds
        self.running = False
        self.kv_tokens, self.max_concurrency = 262144, 2.0

    def start(self) -> None:
        self.running = True
        self.on_status("Starting engine", None)

    def wait_ready(self, timeout: float = 60) -> None:
        steps = 4
        for i in range(steps):
            time.sleep(self.boot / steps)
            self.on_status("Loading weights", (i + 1) / steps)
        self.on_status("Ready", 1.0)

    def alive(self) -> bool:
        return self.running

    def warmup(self, requests: int = 2) -> None:
        pass

    def sleep(self, level: int = 1) -> None:
        self.on_status("Asleep", None)

    def wake_up(self) -> None:
        self.on_status("Waking up", None)
        self.on_status("Ready", 1.0)

    async def chat(self, body: dict) -> AsyncIterator[bytes]:
        mid = self.manifest["id"]
        last = ""
        messages = body.get("messages") or []
        tool_results = []
        user_texts = []  # every user message, latest first (the schema retry looks back for the marker)
        for m in messages:
            if m.get("role") == "user":
                c = m.get("content")
                user_texts.insert(0, c if isinstance(c, str) else " ".join(
                    p.get("text", "") for p in c or [] if isinstance(p, dict) and p.get("type") == "text"))
        for m in reversed(messages):
            if m.get("role") == "tool":
                tool_results.insert(0, str(m.get("content") or ""))
            if m.get("role") == "user":
                c = m.get("content")
                text = c if isinstance(c, str) else " ".join(p.get("text", "") for p in c or []
                                                             if isinstance(p, dict) and p.get("type") == "text")
                # The agent's own follow-ups after tool results that carry images or videos are not the user.
                if text.startswith(("The images from the tool results above", "The images and videos from",
                                    "The videos from")):
                    continue
                last = c if isinstance(c, str) else " ".join(p.get("text", "") for p in c or []
                                                             if isinstance(p, dict) and p.get("type") == "text")
                # Videos it could read (uploads resolved to files, as vLLM gets them) are counted in the reply.
                videos = [p for p in (c if isinstance(c, list) else []) if isinstance(p, dict)
                          and p.get("type") == "video_url" and str((p.get("video_url") or {}).get("url", ""))
                          .startswith("file://") and Path(p["video_url"]["url"][7:]).is_file()]
                if videos:
                    last += f" [{len(videos)} video{'s' if len(videos) > 1 else ''}]"
                break
        created = int(time.time())

        def chunk(delta: dict, finish: str | None = None) -> bytes:
            d = {"id": "chatcmpl-fake", "object": "chat.completion.chunk", "created": created, "model": mid,
                 "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            return f"data: {json.dumps(d)}\n\n".encode()

        schema_json = schema_reply(last)
        if schema_json is None and SCHEMA_RETRY in last:
            schema_json = next((r for t in user_texts if (r := schema_reply(t)) is not None), None)
        if (m := SLEEP.search(last)) is not None:
            await asyncio.sleep(float(m.group(1)))  # cancelled with the request when the client goes away
        if not body.get("stream"):
            reply = {"id": "chatcmpl-fake", "object": "chat.completion", "created": created, "model": mid,
                     "choices": [{"index": 0, "message": {"role": "assistant", "content": schema_json or f"You said: {last}"},
                                  "finish_reason": "stop"}],
                     "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}}
            yield json.dumps(reply).encode()
            return
        yield chunk({"role": "assistant", "content": ""})
        for piece in ("Thinking ", "about it."):
            await asyncio.sleep(0.01)
            yield chunk({"reasoning": piece, "reasoning_content": piece})
        if "fail" in last.lower():
            yield chunk({"content": "Partly"})
            raise EngineError("the fake engine failed on purpose")
        script = []
        tool_names = {(t.get("function") or {}).get("name") for t in body.get("tools") or []}
        if "start a session" in last.lower() and "start_session" in tool_names:
            script = [("start_session", {"title": "Hello file", "prompt": "create hello.txt and show it",
                                         "worktree": True})]
        elif "test the ui" in last.lower() and "ui_apps" in tool_names:
            script = [("ui_apps", {})]
        elif "run a slow flow" in last.lower() and "flow" in tool_names:
            script = [("flow", {"script": FAKE_SLOW_FLOW})]
        elif "run a flow" in last.lower() and "flow" in tool_names:
            script = [("flow", {"script": FAKE_FLOW})]
        elif "write flow.txt" in last.lower() and "write_file" in tool_names:
            script = [("write_file", {"path": "flow.txt", "content": "made by a flow\n"})]
        elif "create hello.txt with a todo list" in last.lower():
            script = [("todo_write", {"todos": [
                          {"content": "Write hello.txt", "status": "in_progress", "activeForm": "Writing hello.txt"},
                          {"content": "Show it", "status": "pending", "activeForm": "Showing it"}]}),
                      ("write_file", {"path": "hello.txt", "content": "hi from the agent\n"}),
                      ("run_command", {"command": "cat hello.txt"})]
        elif "create hello.txt" in last.lower():
            script = [("write_file", {"path": "hello.txt", "content": "hi from the agent\n"}),
                      ("run_command", {"command": "cat hello.txt"})]
        elif "add an upscale" in last.lower():
            script = [("get_graph", {}),
                      ("edit_graph", {"operations": [
                          {"op": "add", "id": "upscale", "type": "ImageScale",
                           "inputs": {"image": {"node": "decode", "output": "image"}, "factor": 2}},
                          {"op": "connect", "from": "upscale", "output": "image", "to": "save", "input": "image"}]})]
        elif "map the project" in last.lower() and "code_graph" in tool_names:
            # The read goes to the first location the graph returned (step 0's result), README.md when it has none.
            m = re.search(r"([\w./-]+\.\w+):(\d+)", tool_results[0]) if tool_results else None
            read_args = {"path": m.group(1), "offset": int(m.group(2)), "limit": 20} if m else {"path": "README.md"}
            script = [("code_graph", {"action": "query", "target": "greet"}), ("read_file", read_args)]
        elif "ask me" in last.lower():
            script = [("ask_user", {"questions": [{"question": "Which database should I use?", "header": "Database",
                                                   "options": [{"label": "SQLite (Recommended)",
                                                                "description": "One file, no server"},
                                                               {"label": "Postgres", "description": "A server"}]}]})]
        elif "show a widget" in last.lower():
            script = [("show_widget", {"title": "Strength", "html": FAKE_WIDGET})]
        if script and script[0][0] in ("ask_user", "show_widget") and script[0][0] not in tool_names:
            script = []  # the chat tools' scripts only when the chat offers them
        if body.get("tools") and script:
            step = len(tool_results)
            if step < len(script):
                name, args = script[step]
                yield chunk({"content": "Working on it."})
                yield chunk({"tool_calls": [{"index": 0, "id": f"call_{step}", "type": "function",
                                             "function": {"name": name, "arguments": json.dumps(args)}}]})
                yield chunk({}, "tool_calls")
                yield b"data: [DONE]\n\n"
                return
            last_result = (tool_results[-1].strip().splitlines() or [""])[0] if "upscale" in last.lower() \
                else tool_results[-1].strip().replace("\n", " ")
            words = f"Done: {last_result}".split(" ")
        elif schema_json is not None:
            words = schema_json.split(" ")
        elif "write the commit message now." in last.lower():
            words = FAKE_COMMIT.split(" ")
        elif "write the pull request now." in last.lower():
            words = FAKE_PR.split(" ")
        elif last.startswith("Task: bible"):
            words = FAKE_MOVIE_BIBLE.split(" ")
        elif last.startswith("Task: outline"):
            words = FAKE_MOVIE_OUTLINE.split(" ")
        elif last.startswith("Task: scene"):
            words = FAKE_MOVIE_SCENE.split(" ")
        elif last.startswith("Task: critique"):
            words = FAKE_MOVIE_CRITIQUE.split(" ")
        elif last.startswith("Task: character memory"):
            words = FAKE_CHARACTER_MEMORY.split(" ")
        elif last.startswith("Task: character details"):
            words = FAKE_CHARACTER_DETAILS.split(" ")
        elif "Break down this scene" in last:
            words = FAKE_MOVIE_SHOTS.split(" ")
        elif "send a selfie" in last.lower():
            words = "Here you go! <photo>a selfie in a red sweater at a sunny cafe, smiling</photo> Do you like it?".split(" ")
        elif "send a voice message" in last.lower():
            words = "Listen <voice>Hi there, I miss you already. See you tonight!</voice>".split(" ")
        elif "say it on camera" in last.lower():
            words = "Okay <talk>Hello from the beach, wish you were here.</talk>".split(" ")
        elif "send a video" in last.lower():
            words = "Watch this <video>waving at the camera on the beach at sunset</video>".split(" ")
        elif "who are you" in last.lower():
            system = next((m.get("content") for m in messages if m.get("role") == "system"), None)
            found = re.search(r"You are ([^,\n.]+), a ", system) if isinstance(system, str) else None
            words = f"I'm {found.group(1)}.".split(" ") if found else ["I'm", "nobody."]
        else:
            words = f"You said: {last}".split(" ")
        for i, w in enumerate(words):
            await asyncio.sleep(0.005)
            yield chunk({"content": w if i == 0 else " " + w})
        if "suggest" in last.lower() and schema_json is None:
            yield chunk({"content": "\n\n<followups>\n- Tell me more\n- Show an example\n</follow"})
            yield chunk({"content": "ups>"})
        finish = "stop"
        if "use a tool" in last.lower() and schema_json is None:
            yield chunk({"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                                         "function": {"name": "read_file", "arguments": "{\"path\": "}}]})
            yield chunk({"tool_calls": [{"index": 0, "function": {"arguments": "\"README.md\"}"}}]})
            finish = "tool_calls"
        yield chunk({}, finish)
        if (body.get("stream_options") or {}).get("include_usage"):
            usage = {"id": "chatcmpl-fake", "object": "chat.completion.chunk", "created": created, "model": mid,
                     "choices": [], "usage": {"prompt_tokens": 12, "completion_tokens": len(words) + 2,
                                              "total_tokens": 14 + len(words)}}
            yield f"data: {json.dumps(usage)}\n\n".encode()
        yield b"data: [DONE]\n\n"

    def stop(self) -> None:
        self.running = False


def fake_enabled() -> bool:
    return os.environ.get("AISTUDIO_FAKE_LLM", "") not in ("", "0")
