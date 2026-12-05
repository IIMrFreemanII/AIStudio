"""Running GGUF models with llama.cpp on this Mac: sizing, tensor sizes, file links, local installs, engine flags."""

from __future__ import annotations

import asyncio
import io
import os
import struct
import sys
from pathlib import Path
from urllib.parse import quote

import httpx
import pytest

from aistudio_gpu.llm import engine, facts as facts_mod, gguf, install as install_mod, sizing, store
from aistudio_gpu.llm.engine import FakeEngine, llama_command, llama_server_path, mtp_on
from aistudio_gpu.llm.facts import Facts, LinkError, LocalRef, facts_from_local_gguf, parse_link
from aistudio_gpu.llm.profiles import apply_effort, guess
from aistudio_gpu.llm.service import LLMService, LocalLLMService

GIB = 1 << 30
HOST = sizing.MacHost("Apple M4 Max", 48 * GIB, 36 * GIB)
QWEN4_TEMPLATE = "{% if reasoning_effort == 'xhigh' %}think hard{% endif %}<think></think>"


def mac_facts(weight_gib=20.0, cpu_gib=0.0, engine_="llamacpp", **kw) -> Facts:
    base = dict(repo="local/m", revision="local", sha=None, architecture="qwen4exp", model_type="qwen4exp",
                weight_bytes=int(weight_gib * GIB), files=1, quant={"method": "gguf", "type": "Q4_K_M"},
                dtype="Q4_K_M", native_context=262144, vision=False, layers=40, attention_layers=10,
                attention_heads=16, kv_heads=2, head_dim=128, kv_lora_rank=0, rope_head_dim=0, sliding_window=0,
                experts=128, gated=False, engine=engine_, cpu_bytes=int(cpu_gib * GIB), gguf_file="m.gguf")
    base.update(kw)
    return Facts(**base)


# MARK: sizing

def test_mac_option_fits():
    (o,) = sizing.mac_options(mac_facts(20), HOST)
    assert (o.gpu, o.count, o.usd_per_hour) == ("Mac", 1, 0)
    assert o.fits and o.max_context > 0 and o.kv_tokens >= o.max_context and not o.note
    assert o.weights_per_gpu_gb == pytest.approx(20 * GIB / 1e9)


def test_mac_option_too_big():
    (o,) = sizing.mac_options(mac_facts(60), HOST)
    assert not o.fits and o.max_context == 0 and o.kv_tokens == 0
    assert "GB of this Mac's 52 GB" in o.note


def test_mac_option_refuses_vllm_models():
    (o,) = sizing.mac_options(mac_facts(5, engine_="vllm"), HOST)
    assert not o.fits and o.note == "only GGUF models (llama.cpp) run on this Mac"
    assert o.max_context == 0 and o.kv_tokens == 0


def test_cpu_bytes_reduce_the_gpu_share():
    plain = sizing.mac_options(mac_facts(34), HOST)[0]
    split = sizing.mac_options(mac_facts(34, cpu_gib=11), HOST)[0]
    assert split.weights_per_gpu_gb == pytest.approx(plain.weights_per_gpu_gb - 11 * GIB / 1e9)
    assert split.kv_tokens >= plain.kv_tokens
    assert split.fits


def test_plan_with_host_uses_the_mac_and_without_is_unchanged():
    f = mac_facts(20)
    assert sizing.plan(f) == sizing.plan(f, host=None)
    p = sizing.plan(f, host=HOST)
    assert [o["gpu"] for o in p["options"]] == ["Mac"] and p["recommended"]["gpu"] == "Mac"
    assert p["recommended"]["usdPerHour"] == 0


def test_mac_host_public_and_sysctl(monkeypatch):
    assert HOST.public() == {"name": "Apple M4 Max", "memoryGB": 51.5, "gpuGB": 38.7}
    values = {"hw.memsize": str(64 * GIB), "iogpu.wired_limit_mb": "0", "machdep.cpu.brand_string": "Apple M9"}
    monkeypatch.setattr(sizing, "_sysctl", lambda k: values.get(k))
    monkeypatch.setattr(sys, "platform", "darwin")
    sizing.mac_host.cache_clear()
    try:
        h = sizing.mac_host()
        assert h == sizing.MacHost("Apple M9", 64 * GIB, int(64 * GIB * 0.75))
        values["iogpu.wired_limit_mb"] = "40000"
        sizing.mac_host.cache_clear()
        assert sizing.mac_host().gpu_bytes == 40000 << 20
        monkeypatch.setattr(sizing, "_sysctl", lambda k: None)  # everything unreadable
        sizing.mac_host.cache_clear()
        assert sizing.mac_host().name == "Mac"
        monkeypatch.setattr(sys, "platform", "linux")
        sizing.mac_host.cache_clear()
        assert sizing.mac_host() is None
    finally:
        sizing.mac_host.cache_clear()


# MARK: GGUF files

def gstr(s: str) -> bytes:
    b = s.encode()
    return struct.pack("<Q", len(b)) + b


def gguf_file(tensors: list[tuple[str, int, int]], kv: dict | None = None, data_bytes: int | None = None,
              align: int = 32) -> bytes:
    """A tiny GGUF: tensors are (name, offset, size in bytes of data); the data is zero bytes."""
    kv = {"general.architecture": "qwen4exp", "qwen4exp.block_count": 4, "qwen4exp.attention.head_count": 8,
          "qwen4exp.attention.head_count_kv": 2, "qwen4exp.embedding_length": 256, "qwen4exp.context_length": 32768,
          "tokenizer.chat_template": QWEN4_TEMPLATE, **(kv or {})}
    head = b"GGUF" + struct.pack("<IQQ", 3, len(tensors), len(kv))
    for k, v in kv.items():
        head += gstr(k) + (struct.pack("<II", 4, v) if isinstance(v, int) else struct.pack("<I", 8) + gstr(v))
    for name, offset, _ in tensors:
        head += gstr(name) + struct.pack("<I", 2) + struct.pack("<QQ", 4, 4) + struct.pack("<IQ", 0, offset)
    head += b"\0" * (-len(head) % align)
    end = max((o + s for _, o, s in tensors), default=0)
    return head + b"\0" * (data_bytes if data_bytes is not None else end)


TENSORS = [("blk.0.attn.weight", 0, 64), ("per_layer_token_embd.weight", 64, 1000), ("output.weight", 1064, 200)]


def test_tensor_sizes_and_alignment():
    data = gguf_file(TENSORS, kv={"general.alignment": 64}, align=64)
    sizes = gguf.tensor_sizes(io.BytesIO(data), len(data))
    assert sizes == {"blk.0.attn.weight": 64, "per_layer_token_embd.weight": 1000, "output.weight": 200}
    assert gguf.cpu_bytes(sizes) == 1000
    # Without the file size the last tensor is left out.
    partial = gguf.tensor_sizes(io.BytesIO(data), None)
    assert partial == {"blk.0.attn.weight": 64, "per_layer_token_embd.weight": 1000}
    assert gguf.cpu_bytes({"x": 1}) == 0
    assert gguf.metadata(io.BytesIO(data))["qwen4exp.block_count"] == 4


def test_tensor_sizes_default_alignment_and_sorting():
    shuffled = [TENSORS[2], TENSORS[0], TENSORS[1]]
    data = gguf_file(shuffled)
    assert gguf.tensor_sizes(io.BytesIO(data), len(data))["per_layer_token_embd.weight"] == 1000


def test_tensor_sizes_refuse_implausible_headers():
    bad = b"GGUF" + struct.pack("<IQQ", 3, 1 << 21, 0)
    with pytest.raises(gguf.GGUFError):
        gguf.tensor_sizes(io.BytesIO(bad), 1000)
    dims = b"GGUF" + struct.pack("<IQQ", 3, 1, 0) + gstr("t") + struct.pack("<I", 9)
    with pytest.raises(gguf.GGUFError):
        gguf.tensor_sizes(io.BytesIO(dims), 1000)


# MARK: file links

def write_gguf(path: Path, tensors=TENSORS) -> Path:
    path.write_bytes(gguf_file(tensors))
    return path


def test_parse_file_link(tmp_path):
    m = write_gguf(tmp_path / "model Q4_K_M.gguf")
    proj = write_gguf(tmp_path / "mmproj.gguf", [])
    ref = parse_link(f"file://{quote(str(m))}")
    assert ref == LocalRef(m)
    ref = parse_link(f"file://{quote(str(m))}?mmproj={quote(str(proj), safe='')}")
    assert ref == LocalRef(m, proj)


def test_parse_file_link_errors(tmp_path):
    (tmp_path / "a.bin").write_bytes(b"x")
    m = write_gguf(tmp_path / "ok.gguf")
    for link in ("file://relative/model.gguf", f"file://{tmp_path}/missing.gguf", f"file://{tmp_path}/a.bin",
                 f"file://{m}?mmproj=rel.gguf", f"file://{m}?mmproj={tmp_path}/none.gguf"):
        with pytest.raises(LinkError):
            parse_link(link)


def test_facts_from_local_gguf(tmp_path):
    m = write_gguf(tmp_path / "Qwen4-Q4_K_M.gguf")
    proj = write_gguf(tmp_path / "mmproj-F16.gguf", [])
    f = facts_from_local_gguf(LocalRef(m, proj))
    assert (f.engine, f.source, f.repo, f.revision) == ("llamacpp", "local", "local/Qwen4-Q4_K_M", "local")
    assert f.cpu_bytes == 1000 and f.quant["type"] == "Q4_K_M" and f.weight_bytes == m.stat().st_size
    assert f.vision and f.mmproj == "mmproj-F16.gguf" and f.gguf_file == "Qwen4-Q4_K_M.gguf"
    assert f.download == [{"name": m.name, "size": m.stat().st_size, "path": str(m.resolve())},
                          {"name": proj.name, "size": proj.stat().st_size, "path": str(proj.resolve())}]
    assert f.chat_template == QWEN4_TEMPLATE


def test_facts_from_local_split_gguf(tmp_path):
    first = write_gguf(tmp_path / "big-Q8_0-00001-of-00002.gguf")
    with pytest.raises(LinkError):
        facts_from_local_gguf(LocalRef(first))
    second = write_gguf(tmp_path / "big-Q8_0-00002-of-00002.gguf", [("t", 0, 16)])
    f = facts_from_local_gguf(LocalRef(first))
    assert [d["name"] for d in f.download] == [first.name, second.name]
    assert f.weight_bytes == first.stat().st_size + second.stat().st_size and f.files == 2
    assert f.repo == "local/big-Q8_0" and f.quant["type"] == "Q8_0"


def test_file_links_need_a_local_server(tmp_path):
    m = write_gguf(tmp_path / "ok-Q4_K_M.gguf")
    link = f"file://{m}"
    with pytest.raises(LinkError, match="only with a server on this Mac"):
        asyncio.run(LLMService(tmp_path / "models")._facts(link, {}))
    f = asyncio.run(LocalLLMService(tmp_path / "models")._facts(link, {}))
    assert f.source == "local" and f.cpu_bytes == 1000


def test_hf_gguf_facts_read_cpu_bytes(tmp_path):
    data = gguf_file(TENSORS)
    sha = "d" * 40

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/api/models/o/q4/revision/main":
            return httpx.Response(200, json={"id": "o/q4", "sha": sha, "siblings": [
                {"rfilename": "q4-Q4_K_M.gguf", "size": len(data)}]})
        if request.url.path.endswith("q4-Q4_K_M.gguf"):
            rng = request.headers.get("range")
            if rng:
                a, _, b = rng.removeprefix("bytes=").partition("-")
                a, b = int(a), min(int(b), len(data) - 1)
                return httpx.Response(206, content=data[a:b + 1],
                                      headers={"Content-Range": f"bytes {a}-{b}/{len(data)}"})
            return httpx.Response(200, content=data)
        return httpx.Response(404)

    transport = httpx.MockTransport(handler)
    f = asyncio.run(facts_mod.inspect(facts_mod.ModelRef("o/q4"), {}, httpx.AsyncClient(transport=transport),
                                      lambda: httpx.Client(transport=transport)))
    assert f.engine == "llamacpp" and f.cpu_bytes == 1000


# MARK: local install

def manifest(mid="m"):
    return {"id": mid, "name": mid, "engine": "llamacpp", "ggufFile": "m.gguf", "repo": "local/m", "gpu": "Mac",
            "count": 1, "context": 8192}


def test_install_hardlinks_local_files(tmp_path):
    (tmp_path / "src").mkdir()
    src = write_gguf(tmp_path / "src" / "m.gguf")
    before = src.read_bytes()
    root = tmp_path / "models"
    install_mod.install(root, manifest(), [{"name": "m.gguf", "size": len(before), "path": str(src)}], {},
                        lambda p: None)
    dest = store.weights_dir(root, "m") / "m.gguf"
    assert dest.stat().st_ino == src.stat().st_ino
    assert src.read_bytes() == before and store.installed(root, "m")


def test_install_copies_when_linking_fails(tmp_path, monkeypatch):
    (tmp_path / "src").mkdir()
    src = write_gguf(tmp_path / "src" / "m.gguf")

    def no_link(*a, **k):
        raise OSError("cross-device")

    monkeypatch.setattr(os, "link", no_link)
    root = tmp_path / "models"
    install_mod.install(root, manifest(), [{"name": "m.gguf", "size": 1, "path": str(src)}], {}, lambda p: None)
    dest = store.weights_dir(root, "m") / "m.gguf"
    assert dest.read_bytes() == src.read_bytes() and dest.stat().st_ino != src.stat().st_ino


def test_cancelled_copy_leaves_no_partial_file_and_keeps_the_source(tmp_path, monkeypatch):
    (tmp_path / "src").mkdir()
    src = write_gguf(tmp_path / "src" / "m.gguf")
    monkeypatch.setattr(os, "link", lambda *a, **k: (_ for _ in ()).throw(OSError("no")))
    dest = tmp_path / "out" / "m.gguf"
    with pytest.raises(InterruptedError):
        install_mod.place_local(src, dest, lambda: True)
    assert not dest.exists() and src.exists()


# MARK: engine

def mac_manifest(**kw):
    return {"id": "q4", "ggufFile": "m.gguf", "context": 32768, "gpu": "Mac", "count": 1, "engine": "llamacpp",
            "mtpLayers": 1, "reasoningParser": "qwen4", "facts": {"cpu_bytes": 1000}, **kw}


def test_llama_command_on_the_mac(tmp_path, monkeypatch):
    monkeypatch.delenv("AISTUDIO_LLAMA_SERVER", raising=False)
    cmd = llama_command(mac_manifest(engineArgs=["--temp", "0.3"]), tmp_path, 9999)
    assert cmd[cmd.index("-lm"):cmd.index("-lm") + 6] == ["-lm", "none", "-lzm", "off", "-fa", "on"]
    assert cmd[cmd.index("-ot") + 1] == "per_layer_token_embd=CPU"
    assert cmd[-2:] == ["--temp", "0.3"]
    assert "--spec-type" not in cmd  # MTP is off on the Mac by default
    no_table = llama_command(mac_manifest(facts={"cpu_bytes": 0}), tmp_path, 9999)
    assert "-ot" not in no_table and "-lm" in no_table
    assert "-lm" not in llama_command(mac_manifest(gpu="H100"), tmp_path, 9999)
    assert "-ot" not in llama_command(mac_manifest(gpu="H100"), tmp_path, 9999)


def fake_ffmpeg(tmp_path: Path, monkeypatch, *bins: str) -> Path:
    d = tmp_path / "ffbin"
    d.mkdir(exist_ok=True)
    for b in bins:
        (d / b).write_text("#!/bin/sh\n")
        (d / b).chmod(0o755)
    monkeypatch.setenv("AISTUDIO_FFMPEG_DIR", str(d))
    monkeypatch.setenv("PATH", str(tmp_path / "nothing"))
    return d


def test_llama_video_needs_the_mac_a_projector_and_ffmpeg_with_ffprobe(tmp_path, monkeypatch):
    d = fake_ffmpeg(tmp_path, monkeypatch, "ffmpeg", "ffprobe")
    assert engine.video_ffmpeg_dir() == d
    assert engine.llama_video(mac_manifest(mmproj="p.gguf"))
    assert not engine.llama_video(mac_manifest())  # no projector
    assert not engine.llama_video(mac_manifest(mmproj="p.gguf", gpu="H100"))  # the Modal image's older build
    cmd = llama_command(mac_manifest(mmproj="p.gguf"), tmp_path, 9999, media="/up")
    assert cmd[cmd.index("--media-path") + 1] == "/up" and cmd[cmd.index("--video-ffmpeg-dir") + 1] == str(d)
    assert "--media-path" not in llama_command(mac_manifest(mmproj="p.gguf"), tmp_path, 9999)
    assert "--media-path" not in llama_command(mac_manifest(), tmp_path, 9999, media="/up")


def test_llama_video_is_off_without_ffprobe(tmp_path, monkeypatch):
    fake_ffmpeg(tmp_path, monkeypatch, "ffmpeg")  # imageio-ffmpeg's bundle has no ffprobe
    monkeypatch.setattr(engine.os, "access", lambda p, mode: str(p).startswith(str(tmp_path)) and Path(p).exists())
    assert engine.video_ffmpeg_dir() is None
    assert not engine.llama_video(mac_manifest(mmproj="p.gguf"))


def test_llama_server_path(monkeypatch):
    monkeypatch.setenv("AISTUDIO_LLAMA_SERVER", "/opt/llama/bin/llama-server")
    assert llama_server_path() == "/opt/llama/bin/llama-server"
    assert llama_command(mac_manifest(), Path("/w"), 1)[0] == "/opt/llama/bin/llama-server"
    monkeypatch.delenv("AISTUDIO_LLAMA_SERVER")
    assert llama_server_path().endswith("llama-server")


def test_mtp_is_off_on_the_mac_unless_asked():
    assert mtp_on({"engine": "llamacpp", "mtpLayers": 1, "gpu": "H100"})
    assert not mtp_on(mac_manifest())
    assert not mtp_on(mac_manifest(mtp=False))
    assert mtp_on(mac_manifest(mtp=True))


def test_free_port():
    try:
        port = engine.free_port()
    except PermissionError:
        pytest.skip("the sandbox doesn't allow binding")
    assert 0 < port < 65536


# MARK: profiles

def test_qwen4_gguf_template_gets_the_qwen4_parser():
    f = mac_facts(chat_template=QWEN4_TEMPLATE)
    assert guess(f)["reasoningParser"] == "qwen4"
    assert guess(mac_facts(chat_template="<think>x</think>"))["reasoningParser"] == "llama.cpp"
    assert guess(mac_facts(chat_template=""))["reasoningParser"] is None


def test_llamacpp_qwen4_effort_sets_enable_thinking():
    m = {"engine": "llamacpp", "reasoningParser": "qwen4"}
    off = apply_effort({"reasoning_effort": "off"}, m)
    assert off["chat_template_kwargs"] == {"enable_thinking": False, "reasoning_effort": "off"}
    assert off["temperature"] == 0.7 and off["top_k"] == 20 and "reasoning_effort" not in off
    high = apply_effort({"reasoning_effort": "high"}, m)
    assert high["chat_template_kwargs"] == {"enable_thinking": True, "reasoning_effort": "xhigh"}
    assert "temperature" not in high
    # vLLM's Qwen4 still drops enable_thinking.
    v = apply_effort({"reasoning_effort": "high", "chat_template_kwargs": {"enable_thinking": True}},
                     {"reasoningParser": "qwen4"})
    assert v["chat_template_kwargs"] == {"reasoning_effort": "xhigh"}


# MARK: service

def test_listing_has_the_host_when_set(tmp_path):
    root = tmp_path / "models"
    with_host = LocalLLMService(root, engine_factory=lambda m, r, s: FakeEngine(m, r, s), host=HOST)
    assert asyncio.run(with_host.listing())["host"] == HOST.public()
    without = LocalLLMService(root, engine_factory=lambda m, r, s: FakeEngine(m, r, s))
    assert "host" not in asyncio.run(without.listing())


# MARK: no orphaned engines

def _spawn(tmp_path, name):
    import subprocess
    import threading
    script = tmp_path / name
    script.write_text("#!/bin/sh\nsleep 60\n")
    script.chmod(0o755)
    p = subprocess.Popen([str(script)])
    threading.Thread(target=p.wait, daemon=True).start()  # reaps it, so a dead child is not a zombie
    return p


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def test_reap_stale_kills_a_leftover_llama_server(tmp_path):
    p = _spawn(tmp_path, "llama-server")
    pid_file = tmp_path / "engine.pid"
    pid_file.write_text(str(p.pid))
    LocalLLMService(tmp_path / "models", pid_file=pid_file)
    assert p.poll() is not None or not _alive(p.pid)
    assert not pid_file.exists()


def test_reap_stale_leaves_unrelated_processes(tmp_path):
    p = _spawn(tmp_path, "unrelated-tool")
    try:
        pid_file = tmp_path / "engine.pid"
        pid_file.write_text(str(p.pid))
        LocalLLMService(tmp_path / "models", pid_file=pid_file)
        assert p.poll() is None
        assert not pid_file.exists()
    finally:
        p.kill()


def test_reap_stale_ignores_garbage_pid_file(tmp_path):
    pid_file = tmp_path / "engine.pid"
    pid_file.write_text("not a pid")
    LocalLLMService(tmp_path / "models", pid_file=pid_file)
    assert not pid_file.exists()


def test_shutdown_stops_the_engine_and_drops_the_pid_file(tmp_path):
    class Spy:
        stopped = 0

        def __init__(self, *a):
            pass

        def stop(self):
            Spy.stopped += 1

    pid_file = tmp_path / "engine.pid"
    svc = LocalLLMService(tmp_path / "models", engine_factory=Spy, pid_file=pid_file)
    svc.engine = ("m", Spy())
    pid_file.write_text("1")
    svc.shutdown()
    svc.shutdown()  # idempotent
    assert Spy.stopped == 1 and svc.engine is None and not pid_file.exists()
