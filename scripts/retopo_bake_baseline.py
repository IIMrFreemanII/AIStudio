#!/usr/bin/env python3
"""Baseline textured quad remeshes for the retopology benchmark (developer tool, not shipped in the app).

Runs the server's current quad remesh + texture bake (the Modal "Quads" step: Instant Meshes, xatlas UVs, closest-point
bake of base colour / metallic-roughness / tangent-space normal map; `server/gpu/aistudio_gpu/tasks/remesh.py`) locally
on every benchmark model and writes textured GLBs. It is the baseline the on-device bake is compared against.
The GLB is produced exactly as `mesh_ops.MeshOpsWorker` does it: `load_glb` -> `remesh(mesh, quads)` ->
`mesh3d.export_model` (per-position UVs, tangents, normal map, `extras.quadPairs`), then `model.glb` is copied out.

Bench folder layout:
    DIR/models/<name>.glb                       source models (read)
    DIR/bench.json                              optional {"targets": [...]} default (CLI flag overrides; else 1500,5000,15000)
    DIR/baked/modal/<name>-<target>.glb         textured quad GLBs (written)
    DIR/baked/modal/times.json                  "<name>-<target>" -> RemeshResult.stats (seconds per stage, quads, ...),
                                                merged with an existing file
    DIR/baked/modal/log.txt                     one appended line per run (or the error)

Needs numpy, scipy, trimesh, xatlas, pynanoinstantmeshes, Pillow (no GPU; ~6 s a run). Failures are logged and skipped.

Example:
    python scripts/retopo_bake_baseline.py --bench DIR --only chest,fox --targets 1500,5000
"""
from __future__ import annotations

import argparse
import json
import shutil
import sys
import tempfile
import time
import traceback
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "server" / "gpu"))

DEFAULT_TARGETS = [1500, 5000, 15000]


def bake_one(src: Path, target: int, out_glb: Path) -> dict:
    from aistudio_gpu import mesh3d
    from aistudio_gpu.tasks.mesh_ops import Mesh, load_glb
    from aistudio_gpu.tasks.remesh import remesh

    mesh = load_glb(src)
    r = remesh(mesh, target)  # sharp_angle 30, normal_map on: the app's defaults
    m = Mesh(r.positions, r.triangles, r.uvs, r.base_rgb, r.metallic, r.roughness, None, mesh.note, r.quad_pairs,
             r.normals, r.tangents, r.normal_rgb)
    with tempfile.TemporaryDirectory() as tmp:
        bundle = mesh3d.export_model(Path(tmp), m.positions, m.faces, m.uvs, None, m.base_rgb, m.metallic, m.roughness,
                                     picture_png=b"", info={}, normals=m.normals, tangents=m.tangents,
                                     normal_map_rgb=m.normal_rgb, quad_pairs=m.quad_pairs)
        shutil.copyfile(Path(bundle).parent / "model.glb", out_glb)
    return r.stats


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bench", required=True, help="bench folder (has models/)")
    ap.add_argument("--only", help="comma-separated model names")
    ap.add_argument("--targets", help="comma-separated quad targets")
    a = ap.parse_args()

    bench = Path(a.bench).expanduser()
    if a.targets:
        targets = [int(x) for x in a.targets.split(",")]
    else:
        try:
            targets = [int(x) for x in json.loads((bench / "bench.json").read_text())["targets"]]
        except (OSError, KeyError, ValueError):
            targets = DEFAULT_TARGETS
    models = sorted((bench / "models").glob("*.glb"))
    if a.only:
        want = set(a.only.split(","))
        models = [m for m in models if m.stem in want]
    if not models:
        print("no models found", file=sys.stderr)
        return 1

    out = bench / "baked" / "modal"
    out.mkdir(parents=True, exist_ok=True)
    times_path = out / "times.json"
    log = open(out / "log.txt", "a")
    failures = 0
    for m in models:
        for t in targets:
            key = f"{m.stem}-{t}"
            t0 = time.perf_counter()
            try:
                stats = bake_one(m, t, out / f"{key}.glb")
                times = json.loads(times_path.read_text()) if times_path.exists() else {}
                times[key] = stats
                times_path.write_text(json.dumps(times, indent=1, sort_keys=True))
                line = (f"{key}: {stats['quads']} quads, {stats['texture']}px, remesh {stats['seconds_remesh']} s, "
                        f"unwrap {stats['seconds_unwrap']} s, bake {stats['seconds_bake']} s, "
                        f"total {stats['seconds_total']} s, wall {time.perf_counter() - t0:.1f} s")
            except Exception as e:  # noqa: BLE001 - keep going, the error goes in the log
                failures += 1
                traceback.print_exc()
                line = f"{key}: FAILED {type(e).__name__}: {e}"
            print(line, flush=True)
            log.write(line + "\n")
            log.flush()
    log.close()
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
