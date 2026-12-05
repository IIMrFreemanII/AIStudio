"""Mac copies: the plan, the conversion (with a fake llama.cpp tree), cancel and failure, and the /v1/llm routes."""

from __future__ import annotations

import json
import os
import struct
import sys
import threading
import time
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from aistudio_gpu.api import create_app
from aistudio_gpu.files import FileStore
from aistudio_gpu.jobs import JobManager
from aistudio_gpu.llm import gguf, gguf_copy, store
from aistudio_gpu.llm.service import LocalLLMService
from aistudio_gpu.local import LocalRunner
from aistudio_gpu.tasks import CPU_PRICE, MEMORY_PRICE

TOKEN = "t" * 40
AUTH = {"Authorization": f"Bearer {TOKEN}"}
GB = 10**9


def manifest(mid="qwen4-u", **kw) -> dict:
    m = {"id": mid, "name": "Qwen4 35B A3B Uncensored", "engine": "vllm", "modelType": "qwen4_moe",
         "weightBytes": 36 * GB, "vision": False, "quant": {"method": "fp8", "bits": 8},
         "facts": {"params": 35e9, "cpu_bytes": 16 * GB, "model_type": "qwen4_moe"}}
    m.update(kw)
    return m


def install(root: Path, m: dict, weights=("model.safetensors", "config.json")) -> dict:
    store.write(root, m)
    w = store.weights_dir(root, m["id"])
    w.mkdir(parents=True, exist_ok=True)
    for n in weights:
        (w / n).write_bytes(b"x" * 10)
    return m


# MARK: plan

def test_plan_gguf_source_is_as_is(tmp_path):
    m = install(tmp_path, manifest(engine="llamacpp", ggufFile="m-Q4_K_M.gguf", mmproj="mmproj-m.gguf"),
                weights=("m-Q4_K_M.gguf", "mmproj-m.gguf"))
    p = gguf_copy.plan(tmp_path, m["id"])
    assert p["possible"] and p["asIs"] and p["usd"] == 0 and p["minutes"] == 0
    assert p["estimatedBytes"] == 20


def test_plan_edge0_impossible(tmp_path):
    install(tmp_path, manifest(engine="edge0"))
    p = gguf_copy.plan(tmp_path, "qwen4-u")
    assert not p["possible"] and "Edge0" in p["reason"]


def test_plan_fp8_formula(tmp_path):
    install(tmp_path, manifest(modelType="llama", facts={"params": 8e9}, weightBytes=8 * GB, vision=True))
    p = gguf_copy.plan(tmp_path, "qwen4-u")
    minutes = 2 + 8 * 0.35
    assert p["possible"] and not p["asIs"] and p["note"] is None and p["quant"] == "Q4_K_M"
    assert p["estimatedBytes"] == int(8e9 * 4.9 / 8 + 0.9e9)
    assert p["cpuBytes"] == 0
    assert p["minutes"] == pytest.approx(minutes, abs=0.05)
    assert p["usd"] == round(minutes * 60 * (16 * CPU_PRICE + 64 * MEMORY_PRICE), 2)


def test_plan_params_estimated_from_bytes(tmp_path):
    install(tmp_path, manifest(modelType="llama", facts={}, weightBytes=8 * GB))
    assert gguf_copy.plan(tmp_path, "qwen4-u")["estimatedBytes"] == int(8e9 * 4.9 / 8)  # 8 GB of fp8 = 8 B params


def test_plan_nvfp4_note(tmp_path):
    install(tmp_path, manifest(quant={"method": "modelopt", "bits": 4}))
    p = gguf_copy.plan(tmp_path, "qwen4-u")
    assert "already 4-bit" in p["note"] and p["quant"] == "NVFP4"


def test_plan_mxfp4_keeps_its_type(tmp_path):
    install(tmp_path, manifest(quant={"method": "mxfp4", "bits": 4}))
    assert gguf_copy.plan(tmp_path, "qwen4-u")["quant"] == "MXFP4"


def test_plan_qwen4_cpu_bytes(tmp_path):
    install(tmp_path, manifest())
    assert gguf_copy.plan(tmp_path, "qwen4-u")["cpuBytes"] == int(16 * GB * 0.6875)


# MARK: run, with a fake llama.cpp tree

def gguf_bytes(arch: str) -> bytes:
    key = b"general.architecture"
    val = arch.encode()
    return (b"GGUF" + struct.pack("<IQQ", 3, 0, 1) + struct.pack("<Q", len(key)) + key + struct.pack("<I", 8)
            + struct.pack("<Q", len(val)) + val)


CONVERTER = '''
import json, pathlib, sys
a = sys.argv
src = pathlib.Path(a[1])
out = pathlib.Path(a[a.index("--outfile") + 1])
here = pathlib.Path(__file__).parent
calls = here / "calls.json"
log = json.loads(calls.read_text()) if calls.exists() else []
log.append(a[1:])
calls.write_text(json.dumps(log))
tok = src / "tokenizer-compat" / "tokenizer_config.json"
if tok.exists():
    (here / "tokenizer_seen.json").write_text(tok.read_text())
mode = (here / "mode.txt").read_text() if (here / "mode.txt").exists() else "ok"
if mode == "fail":
    print("line one"); print("boom: unsupported architecture", file=sys.stderr); sys.exit(1)
if mode == "sleep":
    (here / "pid.txt").write_text(str(__import__("os").getpid()))
    __import__("time").sleep(60)
arch = (here / "arch.txt").read_text()
if "--mmproj" in a:
    out = out.with_name("mmproj-prefixed-" + out.name)
out.write_bytes(open(here / "template.gguf", "rb").read() + b"-" * 100)
'''
QUANTIZE = '''#!{py}
import json, pathlib, shutil, sys
here = pathlib.Path(__file__).parent.parent.parent
(here / "quantize_argv.json").write_text(json.dumps(sys.argv[1:]))
gg = [x for x in sys.argv[1:] if x.endswith(".gguf")]
shutil.copy(gg[0], gg[1])
'''


def fake_llama(tmp_path: Path, arch="qwen4exp") -> Path:
    d = tmp_path / "llama"
    (d / "build" / "bin").mkdir(parents=True)
    (d / "convert_hf_to_gguf.py").write_text(CONVERTER)
    (d / "arch.txt").write_text(arch)
    (d / "template.gguf").write_bytes(gguf_bytes(arch))
    q = d / "build" / "bin" / "llama-quantize"
    q.write_text(QUANTIZE.format(py=sys.executable))
    q.chmod(0o755)
    return d


def fake_tokenizer(work: Path) -> Path:
    d = work / "hf" / "tokenizer-compat"
    d.mkdir(parents=True)
    (d / "tokenizer_config.json").write_text(json.dumps({"tokenizer_class": "TokenizersBackend", "x": 1}))
    return d


def never() -> bool:
    return False


def test_run_converts_quantizes_and_saves(tmp_path):
    root, llama = tmp_path / "models", fake_llama(tmp_path)
    install(root, manifest(vision=True))
    seen: list[dict] = []
    work = tmp_path / "work"
    r = gguf_copy.run(root, "qwen4-u", llama, work, seen.append, never, fake_tokenizer, nproc=3)
    out = root / "gguf" / "qwen4-u"
    names = sorted(p.name for p in out.iterdir())
    q4 = [n for n in names if n.endswith("-Q4_K_M.gguf")]
    assert q4 == ["Qwen4-35B-A3B-Uncensored-Q4_K_M.gguf"]
    assert any(n.startswith("mmproj-") for n in names)
    assert sorted(n for n in names if n != "copy.json") == sorted(f["name"] for f in r["files"])
    argv = json.loads((llama / "quantize_argv.json").read_text())
    assert argv[:8] == ["--tensor-type", "hc_=q8_0", "--tensor-type", "ssm_beta=bf16", "--tensor-type",
                        "ssm_alpha=bf16", "--tensor-type", "ple_conv1d=bf16"]
    assert argv[-2:] == ["Q4_K_M", "3"]
    meta = json.loads((out / "copy.json").read_text())
    assert meta["source"] == "qwen4-u" and meta["quant"] == "Q4_K_M" and meta["llamaSha"] == gguf_copy.LLAMA_SHA
    assert len(meta["files"]) == 2 and meta["made"] > 0
    phases = [p["phase"] for p in seen if p.get("phase")]
    order = [x for i, x in enumerate(phases) if i == 0 or x != phases[i - 1]]
    assert order == ["Preparing", "Converting", "Quantizing", "Saving"]
    assert seen[-1]["state"] == "done"
    assert not work.exists()
    # the converter saw the rewritten tokenizer and both runs (model, then projector)
    assert json.loads((llama / "tokenizer_seen.json").read_text())["tokenizer_class"] == "Qwen2TokenizerFast"
    calls = json.loads((llama / "calls.json").read_text())
    assert len(calls) == 2 and "--mmproj" not in calls[0] and "--mmproj" in calls[1]
    assert calls[0][calls[0].index("--outtype") + 1] == "bf16"
    assert [f["name"] for f in gguf_copy.files(root, "qwen4-u")] == [f["name"] for f in r["files"]]
    assert gguf_copy.file_path(root, "qwen4-u", q4[0]) == out / q4[0]
    with pytest.raises(LookupError):
        gguf_copy.file_path(root, "qwen4-u", "copy.json")


def test_run_nvfp4_source_is_kept_without_quantizing(tmp_path):
    # llama.cpp's converter keeps NVFP4 weights as GGUF NVFP4 (even with --outtype bf16) and llama-quantize refuses
    # to requantize them (seen on Modal with qwen3-4b-test-nvfp4): the converted file is the copy.
    root, llama = tmp_path / "models", fake_llama(tmp_path, arch="qwen3")
    install(root, manifest(modelType="qwen3", name="Small", quant={"method": "modelopt", "bits": 4}))
    seen: list[dict] = []
    gguf_copy.run(root, "qwen4-u", llama, tmp_path / "work", seen.append, never)
    out = root / "gguf" / "qwen4-u"
    assert (out / "Small-NVFP4.gguf").is_file()
    assert not (llama / "quantize_argv.json").exists()
    assert json.loads((out / "copy.json").read_text())["quant"] == "NVFP4"
    assert "Quantizing" not in [p.get("phase") for p in seen]


def test_run_other_architecture_has_no_protections(tmp_path):
    root, llama = tmp_path / "models", fake_llama(tmp_path, arch="llama")
    install(root, manifest(modelType="llama", name="Tiny"))
    gguf_copy.run(root, "qwen4-u", llama, tmp_path / "work", lambda p: None, never)
    argv = json.loads((llama / "quantize_argv.json").read_text())
    assert "--tensor-type" not in argv and argv[-2] == "Q4_K_M"
    assert not (llama / "tokenizer_seen.json").exists()
    assert (root / "gguf" / "qwen4-u" / "Tiny-Q4_K_M.gguf").is_file()


def test_run_cancel_kills_the_converter_and_cleans_up(tmp_path, monkeypatch):
    monkeypatch.setattr(gguf_copy, "CANCEL_POLL", 0.1)
    root, llama = tmp_path / "models", fake_llama(tmp_path)
    (llama / "mode.txt").write_text("sleep")
    install(root, manifest(modelType="llama"))
    flag = threading.Event()
    work = tmp_path / "work"
    threading.Timer(0.6, flag.set).start()
    with pytest.raises(InterruptedError):
        gguf_copy.run(root, "qwen4-u", llama, work, lambda p: None, flag.is_set)
    assert not work.exists() and not (root / "gguf" / "qwen4-u").exists()
    pid = int((llama / "pid.txt").read_text())
    time.sleep(0.2)
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)


def test_run_failure_reports_the_log_tail(tmp_path):
    root, llama = tmp_path / "models", fake_llama(tmp_path)
    (llama / "mode.txt").write_text("fail")
    install(root, manifest(modelType="llama"))
    work = tmp_path / "work"
    with pytest.raises(RuntimeError) as e:
        gguf_copy.run(root, "qwen4-u", llama, work, lambda p: None, never)
    assert "boom: unsupported architecture" in str(e.value) and "line one" in str(e.value)
    assert not work.exists() and not (root / "gguf" / "qwen4-u").exists()


def test_run_gguf_source_is_as_is(tmp_path):
    root = tmp_path / "models"
    install(root, manifest(engine="llamacpp", ggufFile="m-00001-of-00002.gguf", mmproj="mmproj-m.gguf"),
            weights=("m-00001-of-00002.gguf", "m-00002-of-00002.gguf", "mmproj-m.gguf", "other.gguf"))
    seen: list[dict] = []
    r = gguf_copy.run(root, "qwen4-u", tmp_path / "nowhere", tmp_path / "work", seen.append, never)
    assert [f["name"] for f in r["files"]] == ["m-00001-of-00002.gguf", "m-00002-of-00002.gguf", "mmproj-m.gguf"]
    assert seen == [r] and not (tmp_path / "work").exists()
    assert gguf_copy.file_path(root, "qwen4-u", "mmproj-m.gguf").parent.name == "weights"


# MARK: service and routes

@pytest.fixture()
def llm(tmp_path: Path):
    return LocalLLMService(tmp_path / "models", idle=60, lease=60, billed=True)


@pytest.fixture()
def client(tmp_path: Path, llm):
    runner = LocalRunner(tmp_path / "models", allow_gpu_tasks=False)
    manager = JobManager(runner, FileStore(tmp_path / "uploads"), tmp_path / "results")
    with TestClient(create_app(manager, TOKEN, llm=llm)) as c:
        yield c


def wait_state(client, mid, want, seconds=10):
    end = time.time() + seconds
    while time.time() < end:
        s = client.get(f"/v1/llm/models/{mid}/gguf", headers=AUTH).json()
        if s["state"] in want:
            return s
        time.sleep(0.05)
    raise AssertionError(f"state stayed {s}")


def test_routes_round_trip_and_ranged_download(tmp_path, client, monkeypatch):
    llama = fake_llama(tmp_path, arch="llama")
    monkeypatch.setenv("AISTUDIO_LLAMA_DIR", str(llama))
    root = tmp_path / "models"
    install(root, manifest(modelType="llama", name="Tiny"))
    url = "/v1/llm/models/qwen4-u/gguf"
    assert client.get(url + "/plan").status_code == 401
    p = client.get(url + "/plan", headers=AUTH).json()
    assert p["possible"] and p["quant"] == "Q4_K_M"
    assert client.get(url, headers=AUTH).json()["state"] == "none"
    r = client.post(url, headers=AUTH)
    assert r.status_code == 202 and r.json()["state"] in ("starting", "running", "done")
    done = wait_state(client, "qwen4-u", ("done", "failed"))
    assert done["state"] == "done", done
    assert [f["name"] for f in done["files"]] == ["Tiny-Q4_K_M.gguf"]
    assert done["usd"] >= 0
    size = done["files"][0]["size"]
    expected = (root / "gguf" / "qwen4-u" / "Tiny-Q4_K_M.gguf").read_bytes()
    assert len(expected) == size
    f = client.get(url + "/files/Tiny-Q4_K_M.gguf", headers=AUTH)
    assert f.status_code == 200 and f.content == expected and f.headers["accept-ranges"] == "bytes"
    part = client.get(url + "/files/Tiny-Q4_K_M.gguf", headers={**AUTH, "Range": "bytes=10-19"})
    assert part.status_code == 206 and part.content == expected[10:20]
    assert part.headers["content-range"] == f"bytes 10-19/{size}"
    assert client.get(url + "/files/Tiny-Q4_K_M.gguf",
                      headers={**AUTH, "Range": f"bytes={size}-"}).status_code == 416
    assert client.get(url + "/files/nope.gguf", headers=AUTH).status_code == 404
    assert client.get(url + "/files/copy.json", headers=AUTH).status_code == 404
    # a finished copy shows as done without a job (another process made it)
    llm_state = client.get(url, headers=AUTH).json()
    assert llm_state["state"] == "done"
    d = client.delete(url, headers=AUTH)
    assert d.status_code == 200 and d.json()["state"] == "none"
    assert not (root / "gguf" / "qwen4-u").exists()
    assert client.get(url, headers=AUTH).json()["state"] == "none"


def test_routes_cancel_a_running_conversion(tmp_path, client, monkeypatch):
    monkeypatch.setattr(gguf_copy, "CANCEL_POLL", 0.1)
    llama = fake_llama(tmp_path)
    (llama / "mode.txt").write_text("sleep")
    monkeypatch.setenv("AISTUDIO_LLAMA_DIR", str(llama))
    install(tmp_path / "models", manifest(modelType="llama"))
    url = "/v1/llm/models/qwen4-u/gguf"
    assert client.post(url, headers=AUTH).status_code == 202
    time.sleep(0.5)
    assert client.post(url, headers=AUTH).status_code == 409
    assert client.delete(url, headers=AUTH).json()["cancelling"] is True
    assert wait_state(client, "qwen4-u", ("cancelled",))["state"] == "cancelled"
    assert not (tmp_path / "models" / "gguf" / "qwen4-u").exists()


def test_routes_refuse_what_cannot_be_converted(tmp_path, client, monkeypatch):
    monkeypatch.delenv("AISTUDIO_LLAMA_DIR", raising=False)
    install(tmp_path / "models", manifest())
    install(tmp_path / "models", manifest("edge", engine="edge0"))
    install(tmp_path / "models", manifest("plain", engine="llamacpp", ggufFile="a.gguf"), weights=("a.gguf",))
    h = client.post("/v1/llm/models/qwen4-u/gguf", headers=AUTH)
    assert h.status_code == 400 and "can't convert" in h.text
    assert client.post("/v1/llm/models/edge/gguf", headers=AUTH).status_code == 400
    a = client.post("/v1/llm/models/plain/gguf", headers=AUTH)
    assert a.status_code == 202 and a.json()["state"] == "done" and a.json()["files"][0]["name"] == "a.gguf"
    assert client.get("/v1/llm/models/plain/gguf/files/a.gguf", headers=AUTH).status_code == 200
    assert client.get("/v1/llm/models/ghost/gguf/plan", headers=AUTH).status_code == 404
