"""A Mac copy of an installed LLM: its weights converted to a Q4_K_M GGUF (+ a BF16 vision projector) with llama.cpp,
on CPUs, so the app can download it and run it on the Mac (``LocalLLMService``). ``<models>/gguf/<id>/`` holds the
finished copy and ``copy.json`` (written last: it marks a finished copy).

A model that already is a GGUF needs no copy: its own files are what the app downloads (``asIs``)."""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from collections.abc import Callable
from pathlib import Path

from ..tasks import CPU_PRICE, MEMORY_PRICE
from . import gguf as gguf_mod
from . import store

LLAMA_SHA = "8b8de44c287ae2390adbb7a6d7e251f514602c43"  # same pin as scripts/build-llama.sh
QUANT = "Q4_K_M"
# The tokenizer of Qwen4 fine-tunes (their Volume copies have no tokenizer.json): Qwen's own tokenizer-compat/.
QWEN4_TOKENIZER = ("Qwen/Qwen4-35B-A3B-FP8", "4d35041fcd017a5608bd83bb65388757919d029c")
# llama-quantize flags per GGUF architecture (llama.cpp PR #33685 for qwen4exp)
PROTECT = {"qwen4exp": ["--tensor-type", "hc_=q8_0", "--tensor-type", "ssm_beta=bf16",
                        "--tensor-type", "ssm_alpha=bf16", "--tensor-type", "ple_conv1d=bf16"]}
CPU, MEMORY_GIB = 16, 64  # the Modal function's resources (used for the price)
BITS_PER_WEIGHT = 4.9  # Q4_K_M including the protected tensors
CANCEL_POLL = 2.0  # seconds between checks for a cancel while a subprocess runs
PROGRESS_POLL = 5.0  # seconds between progress reports while converting
FOUR_BIT = ("nvfp4", "modelopt", "mxfp4")
SPLIT = re.compile(r"^(.*)-\d{5}-of-(\d{5})\.gguf$", re.I)


def out_dir(llm_root: Path, mid: str) -> Path:
    store.model_dir(llm_root, mid)  # validates the id
    return llm_root / "gguf" / mid


def usd_for(seconds: float) -> float:
    return seconds * (CPU * CPU_PRICE + MEMORY_GIB * MEMORY_PRICE)


def _source_files(llm_root: Path, manifest: dict) -> list[Path]:
    """A GGUF source's own files: the chosen file with its split siblings, and the projector."""
    weights = store.weights_dir(llm_root, manifest["id"])
    names: list[str] = []
    main = manifest.get("ggufFile")
    if main:
        m = SPLIT.match(main)
        if m:
            names += sorted(p.name for p in weights.glob("*.gguf")
                            if (s := SPLIT.match(p.name)) and s.group(1) == m.group(1) and s.group(2) == m.group(2))
        names = names or [main]
    if manifest.get("mmproj"):
        names.append(manifest["mmproj"])
    return [weights / n for n in dict.fromkeys(names)]


def _params(manifest: dict) -> float:
    facts = manifest.get("facts") or {}
    if facts.get("params"):
        return float(facts["params"])
    bits = (manifest.get("quant") or {}).get("bits") or 16
    return float(manifest.get("weightBytes") or 0) * 8 / bits


def _is_qwen4(manifest: dict) -> bool:
    return str(manifest.get("modelType") or (manifest.get("facts") or {}).get("model_type") or "").lower() \
        .startswith("qwen4_moe")


def plan(llm_root: Path, mid: str) -> dict:
    m = store.read(llm_root, mid)
    if m is None:
        raise LookupError(f"no model {mid}")
    base = {"possible": True, "reason": None, "note": None, "sourceBytes": int(m.get("weightBytes") or 0),
            "estimatedBytes": 0, "cpuBytes": 0, "minutes": 0, "usd": 0.0, "quant": QUANT, "asIs": False}
    engine = m.get("engine") or "vllm"
    if engine == "edge0":
        return {**base, "possible": False, "reason": "Edge0 packs can't be converted to GGUF"}
    if engine == "llamacpp":
        size = sum(p.stat().st_size for p in _source_files(llm_root, m) if p.exists())
        return {**base, "asIs": True, "estimatedBytes": size or base["sourceBytes"]}
    quant = m.get("quant") or {}
    est = _params(m) * BITS_PER_WEIGHT / 8 + (0.9e9 if m.get("vision") else 0)
    facts = m.get("facts") or {}
    cpu = float(facts.get("cpu_bytes") or 0) * 0.6875 if _is_qwen4(m) else 0.0  # Q4_K's 5.5 bits / 8
    kept = four_bit_type(m)
    gb = base["sourceBytes"] / 1e9
    minutes = 2 + gb * 0.35
    if kept:  # the converter keeps the source's 4-bit weights (GGUF has the type; Metal runs it): no requantizing
        est = base["sourceBytes"] + (0.9e9 if m.get("vision") else 0)
    return {**base, "estimatedBytes": int(est), "cpuBytes": int(cpu), "minutes": round(minutes, 1),
            "usd": round(usd_for(minutes * 60), 2), "quant": kept or QUANT,
            "note": f"already 4-bit: kept as {kept}, not quantized a second time" if kept else None}


def four_bit_type(m: dict) -> str | None:
    """The GGUF type a 4-bit source keeps (llama.cpp's converter stores NVFP4/MXFP4 weights as they are, even with
    --outtype bf16, and llama-quantize won't requantize them), else None."""
    quant = m.get("quant") or {}
    method = str(quant.get("method") or "").lower()
    if "mxfp4" in method:
        return "MXFP4"
    if any(k in method for k in FOUR_BIT) or quant.get("bits") == 4:
        return "NVFP4"
    return None


def files(llm_root: Path, mid: str) -> list[dict]:
    d = out_dir(llm_root, mid)
    if (d / "copy.json").is_file():
        paths = sorted(d.glob("*.gguf"))
    else:
        m = store.read(llm_root, mid)
        if m is None or m.get("engine") != "llamacpp":
            return []
        paths = [p for p in _source_files(llm_root, m) if p.is_file()]
    return [{"name": p.name, "size": p.stat().st_size} for p in paths]


def file_path(llm_root: Path, mid: str, name: str) -> Path:
    if name not in {f["name"] for f in files(llm_root, mid)}:
        raise LookupError(f"no file {name}")
    d = out_dir(llm_root, mid)
    if (d / "copy.json").is_file():
        return d / name
    return store.weights_dir(llm_root, mid) / name


def _stem(manifest: dict) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "-", str(manifest.get("name") or manifest["id"])).strip("-._") or manifest["id"]


def _symlink_dir(src: Path, dest: Path) -> None:
    dest.mkdir(parents=True, exist_ok=True)
    for f in src.iterdir():
        (dest / f.name).symlink_to(f.resolve())


def _fetch_tokenizer(work: Path) -> Path:
    from huggingface_hub import snapshot_download

    repo, rev = QWEN4_TOKENIZER
    snapshot_download(repo, revision=rev, allow_patterns=["tokenizer-compat/*"], local_dir=work / "hf")
    return work / "hf" / "tokenizer-compat"


def _sh(cmd: list[str], log: Path, cancelled: Callable[[], bool], tick: Callable[[], None] | None = None) -> None:
    """Runs a command (its own process group), output to ``log``. Kills it when ``cancelled()``; raises
    ``RuntimeError`` with the log's last 30 lines on a non-zero exit."""
    with open(log, "ab") as out:
        out.write(("$ " + " ".join(cmd) + "\n").encode())
        out.flush()
        proc = subprocess.Popen(cmd, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
        last_check = last_tick = time.monotonic()
        try:
            while True:
                try:
                    code = proc.wait(timeout=0.2)
                    break
                except subprocess.TimeoutExpired:
                    pass
                now = time.monotonic()
                if now - last_check >= CANCEL_POLL:
                    last_check = now
                    if cancelled():
                        raise InterruptedError("cancelled")
                if tick is not None and now - last_tick >= PROGRESS_POLL:
                    last_tick = now
                    tick()
        except BaseException:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            proc.wait()
            raise
    if code != 0:
        tail = "\n".join(log.read_text(errors="replace").splitlines()[-30:])
        raise RuntimeError(f"{Path(cmd[1] if cmd[0] == sys.executable else cmd[0]).name} exited with {code}:\n{tail}")


def run(llm_root: Path, mid: str, llama_dir: Path, work: Path, progress: Callable[[dict], None],
        cancelled: Callable[[], bool], fetch_tokenizer: Callable[[Path], Path] | None = None,
        nproc: int | None = None) -> dict:
    m = store.read(llm_root, mid)
    if m is None:
        raise LookupError(f"no model {mid}")
    p = plan(llm_root, mid)
    if not p["possible"]:
        raise ValueError(p["reason"])
    if p["asIs"]:
        result = {"state": "done", "files": files(llm_root, mid)}
        progress(result)
        return result
    dest = out_dir(llm_root, mid)
    stem = _stem(m)
    work.mkdir(parents=True, exist_ok=True)
    log = work / "log.txt"
    saving = False
    try:
        progress({"state": "running", "phase": "Preparing", "progress": None})
        src = work / "src"
        _symlink_dir(store.weights_dir(llm_root, mid), src)
        if _is_qwen4(m):
            compat = Path((fetch_tokenizer or _fetch_tokenizer)(work))
            cfg_path = compat / "tokenizer_config.json"
            cfg = json.loads(cfg_path.read_text())
            # Transformers 5's TokenizersBackend isn't known to the converter's pinned Transformers 4.57, where the
            # same BPE files load as Qwen2TokenizerFast.
            cfg["tokenizer_class"] = "Qwen2TokenizerFast"
            cfg_path.write_text(json.dumps(cfg, ensure_ascii=False, indent=1))
            (src / "tokenizer-compat").symlink_to(compat.resolve())
        convert = [sys.executable, str(llama_dir / "convert_hf_to_gguf.py"), str(src), "--outtype", "bf16"]
        bf16 = work / f"{stem}-BF16.gguf"
        expected = max(1.0, _params(m) * 2)

        def tick():
            try:
                done = bf16.stat().st_size / expected
            except OSError:
                return
            progress({"state": "running", "phase": "Converting", "progress": min(0.99, done)})

        progress({"state": "running", "phase": "Converting", "progress": 0.0})
        _sh([*convert, "--outfile", str(bf16), "--model-name", stem], log, cancelled, tick)
        if m.get("vision"):
            progress({"state": "running", "phase": "Converting", "progress": None})
            _sh([*convert, "--mmproj", "--outfile", str(work / f"mmproj-{stem}-BF16.gguf")], log, cancelled)
        projectors = sorted(work.glob("*mmproj*.gguf"))
        if not bf16.exists():  # the converter named it differently
            bf16 = next(f for f in sorted(work.glob("*.gguf")) if f not in projectors)
        with open(bf16, "rb") as f:
            arch = gguf_mod.metadata(f).get("general.architecture")
        kept = four_bit_type(m)
        tag = kept or QUANT
        name = stem if stem.lower().endswith(tag.lower()) else f"{stem}-{tag}"  # "…-NVFP4" names: not twice
        q = work / "out" / f"{name}.gguf"
        q.parent.mkdir()
        if kept:  # already 4-bit in the GGUF: kept as converted
            bf16.rename(q)
        else:
            progress({"state": "running", "phase": "Quantizing", "progress": None})
            _sh([str(llama_dir / "build" / "bin" / "llama-quantize"), *PROTECT.get(arch, []), str(bf16), str(q),
                 QUANT, str(nproc or os.cpu_count() or 1)], log, cancelled)
        progress({"state": "running", "phase": "Saving", "progress": None})
        saving = True
        bf16.unlink(missing_ok=True)
        shutil.rmtree(dest, ignore_errors=True)
        dest.mkdir(parents=True)
        for f in [q, *projectors]:
            shutil.move(str(f), dest / f.name)
        names = sorted(f.name for f in dest.glob("*.gguf"))
        (dest / "copy.json").write_text(json.dumps({"source": mid, "quant": kept or QUANT, "files": names,
                                                    "made": time.time(), "llamaSha": LLAMA_SHA}, indent=2))
    except BaseException:
        if saving:
            shutil.rmtree(dest, ignore_errors=True)
        raise
    finally:
        shutil.rmtree(work, ignore_errors=True)
    result = {"state": "done", "files": files(llm_root, mid)}
    progress(result)
    return result
