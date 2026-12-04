"""Makes an edited copy of an installed LLM on the deployed app (llm/edit.py): a published low-rank weight edit applied
on CPUs (a few cents), installed as a model of its own next to the original. ``--plan`` only checks that the edit's
tensors are all in the checkpoint.

    python server/gpu/modal_edit_llm.py qwen4-35b-a3b-fp8 --plan
    python server/gpu/modal_edit_llm.py qwen4-35b-a3b-fp8 --id qwen4-35b-a3b-uncensored-fp8 \\
        --name "Qwen4 35B A3B Uncensored (FP8)" --compare-layer 20

``--compare-layer`` reads the publisher's own edited tensors of that layer over HTTP (its 0.5 GB expert tensor took
about 20 minutes on 2026-12-04) and reports how close the copy is to them, inside the edit's directions.

The default edit is OpenUncensored's for Qwen4-35B-A3B (their repo's ``edit.safetensors``, pinned by revision and
SHA-256); ``--repo/--revision/--file/--sha256`` name another.
"""

from __future__ import annotations

import argparse
import json
import sys
import time

import modal

APP = "aistudio-gpu"
QWEN4_UNCENSORED = {"repo": "OpenUncensored/Qwen4-35B-A3B-Uncensored",
                    "revision": "15ce532f46dc7bf6a542b48f87fc869454c16046", "file": "edit.safetensors",
                    "sha256": "e21d8173df3f732ae308ce8fbcee6bdf97f51701817b956d5c45ad21a009ce91"}


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("model", help="the installed model to edit")
    p.add_argument("--plan", action="store_true", help="only check that the edit fits the checkpoint")
    p.add_argument("--id", default="", help="the new model's id")
    p.add_argument("--name", default="", help="the new model's name in the app")
    p.add_argument("--compare-layer", type=int, default=-1,
                   help="also compare this layer with the edit repo's own edited weights")
    for k in ("repo", "revision", "file", "sha256"):
        p.add_argument(f"--{k}", default=QWEN4_UNCENSORED[k])
    a = p.parse_args()
    edit = {k: getattr(a, k) for k in ("repo", "revision", "file", "sha256")}
    plan = modal.Function.from_name(APP, "edit_llm_plan").remote(a.model, edit)
    print(json.dumps(plan, indent=1))
    if a.plan:
        return 0
    if not a.id:
        p.error("--id names the new model")
    start = time.monotonic()
    result = modal.Function.from_name(APP, "edit_llm").remote(a.model, edit, a.id, a.name, a.compare_layer)
    print(json.dumps(result, indent=1))
    print(f"edit: done in {time.monotonic() - start:.0f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
