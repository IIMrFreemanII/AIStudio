"""Installs an LLM from a link onto the deployed app's Volume, as the app's install sheet does (same facts, parsers,
GPU and context choice), and waits for the download. Downloads run on CPUs (``import_llm``), a few cents.

    python server/gpu/modal_install_llm.py https://huggingface.co/nvidia/Qwen3.8-Flash-Next-NVFP4 \
        [--id qwen3.8-flash-next-nvfp4] [--gpu B200 --count 1] [--context 131072] [--name "…"]
"""

from __future__ import annotations

import argparse
import asyncio
import json
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import modal  # noqa: E402

from aistudio_gpu.llm.service import LLMService  # noqa: E402

APP = "aistudio-gpu"


class Installer(LLMService):
    """The install sheet's logic against an empty local root; the download itself runs on the deployed app."""

    def __init__(self):
        super().__init__(Path(tempfile.mkdtemp()))
        self.spawned: dict = {}

    async def _start_install(self, manifest, files, tokens):
        installs = modal.Dict.from_name("aistudio-gpu-llm-installs")
        await installs.put.aio(manifest["id"], {"state": "starting", "name": manifest["name"]})
        fn = modal.Function.from_name(APP, "import_llm")
        await fn.spawn.aio(manifest, files, tokens)
        self.spawned = manifest
        return {"id": manifest["id"], "state": "starting"}

    def _installs(self):
        return {}


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("url")
    p.add_argument("--id")
    p.add_argument("--name")
    p.add_argument("--gpu")
    p.add_argument("--count", type=int)
    p.add_argument("--context", type=int)
    a = p.parse_args()
    body = {"url": a.url, **{k: v for k, v in (("id", a.id), ("name", a.name), ("gpu", a.gpu), ("count", a.count),
                                                ("context", a.context)) if v}}
    if a.id:
        try:
            next(iter(modal.Volume.from_name("aistudio-gpu-models").listdir(f"llm/{a.id}")))
            print(f"llm/{a.id} already exists on the Volume")
            return 1
        except (StopIteration, FileNotFoundError, modal.exception.NotFoundError):
            pass
    inst = Installer()
    started = asyncio.run(inst.install(body))
    m = inst.spawned
    print(json.dumps({k: m.get(k) for k in ("id", "repo", "gpu", "count", "context", "quant", "weightBytes",
                                            "toolParser", "reasoningParser", "engineArgs")}, indent=1), flush=True)
    installs = modal.Dict.from_name("aistudio-gpu-llm-installs")
    last = None
    while True:
        s = installs.get(started["id"]) or {}
        if s.get("state") != last or s.get("state") == "downloading":
            done = f" {s.get('bytes', 0) / 1e9:.1f}/{(s.get('total') or 0) / 1e9:.1f} GB" if "bytes" in s else ""
            print(f"{time.strftime('%H:%M:%S')} {s.get('state')}{done} {s.get('error') or ''}", flush=True)
            last = s.get("state")
        if s.get("state") in ("done", "failed", "cancelled"):
            return 0 if s["state"] == "done" else 1
        time.sleep(30)


if __name__ == "__main__":
    sys.exit(main())
