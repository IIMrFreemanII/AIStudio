#!/usr/bin/env python3
"""Baseline quad remeshes for the retopology benchmark (developer tool, not shipped in the app).

Bench folder layout:
    DIR/models/<name>.glb|.obj          source models (read)
    DIR/bench.json                      optional {"targets": [...], "methods": [...]} defaults (CLI flags override)
    DIR/results/<method>/<name>-<target>.obj   quads as `f a b c d`, 1-based, vertices + faces only (written)
    DIR/results/<method>/times.json     "<name>-<target>" -> remesh seconds (merged with an existing file)
    DIR/results/<method>/log.txt        one appended line per run (or the error)
    DIR/results/quadwild/work/<name>-<target>/   QuadWild work folders, kept for debugging

Methods:
    instant-meshes  pynanoinstantmeshes, crease 30, 2 smoothing iterations, deterministic; one retry if the face
                    count is outside 0.75-1.25 x target.
    quadwild        Taubin-smooth the input (3 passes at >= 10k, 6 at >= 3k, else 10; sharp features off), run
                    `quadwild` then `quad_from_patches` (cwd = QuadWild source dir; configs use relative paths),
                    rerun only quad_from_patches while faces are outside 0.8-1.25 x target, snap onto the original
                    surface, weld boundary-edge vertices closer than 0.25 x mean edge.
    Gotchas: main.txt is read with fscanf in a fixed field order, so scaleFact must be replaced IN PLACE; below
    a patch floor (~10k quads at sharp 35) the face count stops following scaleFact, hence the smoothing passes.

Example:
    python scripts/retopo_baselines.py --bench DIR --methods instant-meshes,quadwild --targets 1500,5000
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
import pynanoinstantmeshes as pim
import trimesh
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

DEFAULT_BIN = Path("/private/tmp/claude-501/qw/src/build/Build/bin")
DEFAULT_SRC = Path("/private/tmp/claude-501/qw/src")
DEFAULT_METHODS = ["instant-meshes", "quadwild"]
DEFAULT_TARGETS = [1500, 5000, 15000]
TIMEOUT_S = 60  # per QuadWild binary call; stuck quantizations fail fast
Polys = list[list[int]]


# ---- OBJ / loading ----------------------------------------------------------------------------------------------

def write_obj(path: Path, v: np.ndarray, polys: Polys) -> None:
    with open(path, "w") as f:
        f.write("".join(f"v {x:.7f} {y:.7f} {z:.7f}\n" for x, y, z in v))
        f.write("".join("f " + " ".join(str(i + 1) for i in p) + "\n" for p in polys))


def read_obj(path: Path) -> tuple[np.ndarray, Polys]:
    v: list[list[float]] = []
    polys: Polys = []
    for line in open(path):
        if line.startswith("v "):
            v.append([float(x) for x in line.split()[1:4]])
        elif line.startswith("f "):
            polys.append([int(t.split("/")[0]) - 1 for t in line.split()[1:]])
    return np.asarray(v, np.float64), polys


def load_model(path: Path) -> trimesh.Trimesh:
    """Load a model as one welded triangle mesh (scene node transforms applied)."""
    loaded = trimesh.load(path, force="scene" if path.suffix.lower() == ".glb" else None)
    if isinstance(loaded, trimesh.Scene):
        if hasattr(loaded, "to_geometry"):
            loaded = loaded.to_geometry()
        else:
            loaded = trimesh.util.concatenate(list(loaded.dump()))
    return trimesh.Trimesh(np.asarray(loaded.vertices).copy(), np.asarray(loaded.faces).copy(), process=True)


# ---- Instant Meshes ---------------------------------------------------------------------------------------------

def instant_meshes(mesh: trimesh.Trimesh, target: int) -> tuple[np.ndarray, Polys]:
    def run(vc: float) -> tuple[np.ndarray, np.ndarray]:
        v, f = pim.remesh(np.asarray(mesh.vertices, np.float32), np.asarray(mesh.faces, np.uint32),
                          vertex_count=max(int(vc), 50), creaseAngle=30.0, smooth_iter=2, deterministic=True)
        return np.asarray(v, np.float64), np.asarray(f, np.int64)

    vc = max(target // 4, 50)
    v, f = run(vc)
    if not (0.75 * target <= len(f) <= 1.25 * target):
        v, f = run(vc * target / max(len(f), 1))
    return v, [list(map(int, p)) for p in f]


# ---- QuadWild ---------------------------------------------------------------------------------------------------

def taubin_passes(target: int) -> int:
    return 3 if target >= 10_000 else 6 if target >= 3_000 else 10


def triangulate(polys: Polys) -> np.ndarray:
    return np.array([[p[0], p[i], p[i + 1]] for p in polys for i in range(1, len(p) - 1)], np.int64)


def run_bin(args: list[str], cwd: Path) -> subprocess.CompletedProcess:
    try:
        r = subprocess.run(args, cwd=cwd, capture_output=True, text=True, timeout=TIMEOUT_S)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{Path(args[0]).name} timed out after {TIMEOUT_S} s") from None
    if r.returncode != 0:
        raise RuntimeError(f"{Path(args[0]).name} exit {r.returncode}: {r.stderr[-300:].strip()}")
    return r


def weld_boundary(v: np.ndarray, polys: Polys, frac: float = 0.25) -> tuple[np.ndarray, Polys]:
    """Merge boundary-edge vertices closer than frac * mean edge (closes QuadWild's seam cracks), drop collapsed faces."""
    edges = np.array([(p[i], p[(i + 1) % len(p)]) for p in polys for i in range(len(p))])
    tol = frac * float(np.linalg.norm(v[edges[:, 0]] - v[edges[:, 1]], axis=1).mean())
    keys = np.sort(edges, axis=1)
    uniq, counts = np.unique(keys, axis=0, return_counts=True)
    bverts = np.unique(uniq[counts == 1])
    n = len(v)
    lab = np.arange(n)
    if len(bverts) > 1:
        pairs = cKDTree(v[bverts]).query_pairs(tol, output_type="ndarray")
        if len(pairs):
            a, b = bverts[pairs[:, 0]], bverts[pairs[:, 1]]
            _, comp = connected_components(coo_matrix((np.ones(len(a)), (a, b)), shape=(n, n)), directed=False)
            lab = comp
    new_n = int(lab.max()) + 1
    new_v = np.zeros((new_n, 3))
    np.add.at(new_v, lab, v)
    new_v /= np.bincount(lab, minlength=new_n)[:, None]
    out: Polys = []
    for p in polys:
        q = [int(lab[i]) for i in p]
        r = [q[i] for i in range(len(q)) if q[i] != q[i - 1]]
        if len(r) >= 3:
            out.append(r)
    return new_v, out


def snap_to_surface(mesh: trimesh.Trimesh, pts: np.ndarray, k: int = 12, chunk: int = 100_000) -> np.ndarray:
    """Closest surface points: k nearest triangle centroids, then exact point-triangle distance (no rtree needed)."""
    tris = np.asarray(mesh.vertices)[mesh.faces]
    tree = cKDTree(tris.mean(axis=1))
    k = min(k, len(tris))
    out = np.empty_like(pts)
    for s in range(0, len(pts), chunk):
        p = pts[s:s + chunk]
        idx = tree.query(p, k=k)[1].reshape(len(p), -1)
        rep = np.repeat(p, k, axis=0)
        cp = trimesh.triangles.closest_point(tris[idx.reshape(-1)], rep)
        d = np.linalg.norm(cp - rep, axis=1).reshape(-1, k)
        out[s:s + chunk] = cp.reshape(-1, k, 3)[np.arange(len(p)), d.argmin(axis=1)]
    return out


def quadwild(mesh: trimesh.Trimesh, target: int, bin_dir: Path, src_dir: Path, work: Path) -> tuple[np.ndarray, Polys]:
    work.mkdir(parents=True, exist_ok=True)
    smoothed = trimesh.Trimesh(mesh.vertices.copy(), mesh.faces.copy(), process=False)
    trimesh.smoothing.filter_taubin(smoothed, lamb=0.5, nu=-0.53, iterations=taubin_passes(target))
    write_obj(work / "in.obj", np.asarray(smoothed.vertices), smoothed.faces.tolist())
    (work / "prep.txt").write_text("do_remesh 1\nsharp_feature_thr -1\nalpha 0.01\nscaleFact 1\n")
    run_bin([str(bin_dir / "quadwild"), str(work / "in.obj"), "2", str(work / "prep.txt")], src_dir)
    rem = work / "in_rem_p0.obj"
    if not rem.exists():
        raise RuntimeError("quadwild produced no in_rem_p0.obj")

    base_cfg = (src_dir / "config/main_config/flow_noalign_lemon.txt").read_text().splitlines()

    def quantize(scale: float) -> tuple[np.ndarray, Polys]:
        cfg = work / "main.txt"
        # fixed fscanf field order: replace the value in place, never move the line
        cfg.write_text("\n".join(f"scaleFact {scale}" if l.startswith("scaleFact") else l for l in base_cfg) + "\n")
        run_bin([str(bin_dir / "quad_from_patches"), str(rem), "123", str(cfg)], src_dir)
        cands = sorted(work.glob("*_quadrangulation_smooth.obj"), key=lambda p: p.stat().st_mtime)
        if not cands:
            raise RuntimeError("quad_from_patches produced no *_quadrangulation_smooth.obj")
        return read_obj(cands[-1])

    rv, rp = read_obj(rem)
    prep = trimesh.Trimesh(rv, triangulate(rp), process=False)
    avg_edge = float(prep.edges_unique_length.mean())
    scale = max(float(np.sqrt(prep.area / max(target, 1)) / avg_edge), 0.05)
    v, polys = quantize(scale)
    for _ in range(4):
        if 0.8 * target <= len(polys) <= 1.25 * target or not polys:
            break
        scale *= (len(polys) / target) ** 0.5
        v, polys = quantize(scale)
    if not polys:
        raise RuntimeError("empty quadrangulation")
    v = snap_to_surface(mesh, v)  # back onto the unsmoothed surface
    return weld_boundary(v, polys)


# ---- driver -----------------------------------------------------------------------------------------------------

def merge_times(path: Path, key: str, seconds: float) -> None:
    times = json.loads(path.read_text()) if path.exists() else {}
    times[key] = seconds
    path.write_text(json.dumps(times, indent=1, sort_keys=True))


def find_models(bench: Path, only: set[str] | None) -> list[Path]:
    models = sorted(p for p in (bench / "models").iterdir() if p.suffix.lower() in (".glb", ".obj"))
    return [p for p in models if not only or p.stem in only]


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bench", type=Path, required=True)
    ap.add_argument("--methods")
    ap.add_argument("--targets")
    ap.add_argument("--quadwild-bin", type=Path, default=DEFAULT_BIN)
    ap.add_argument("--quadwild-src", type=Path, default=DEFAULT_SRC)
    ap.add_argument("--only")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()

    cfg = json.loads((a.bench / "bench.json").read_text()) if (a.bench / "bench.json").exists() else {}
    methods = a.methods.split(",") if a.methods else cfg.get("methods", DEFAULT_METHODS)
    targets = sorted(int(t) for t in (a.targets.split(",") if a.targets else cfg.get("targets", DEFAULT_TARGETS)))
    only = set(a.only.split(",")) if a.only else None
    for m in methods:
        if m not in DEFAULT_METHODS:
            ap.error(f"unknown method {m!r}")

    for path in find_models(a.bench, only):
        name = path.stem
        mesh: trimesh.Trimesh | None = None
        for method in methods:
            out_dir = a.bench / "results" / method
            out_dir.mkdir(parents=True, exist_ok=True)
            for target in targets:
                key = f"{name}-{target}"
                out = out_dir / f"{key}.obj"
                if out.exists() and not a.force:
                    print(f"skip {method} {key}", flush=True)
                    continue
                line = ""
                try:
                    if mesh is None:
                        mesh = load_model(path)
                    t0 = time.time()
                    if method == "instant-meshes":
                        v, polys = instant_meshes(mesh, target)
                    else:
                        v, polys = quadwild(mesh, target, a.quadwild_bin, a.quadwild_src,
                                            a.bench / "results/quadwild/work" / key)
                    seconds = round(time.time() - t0, 2)
                    write_obj(out, v, polys)
                    merge_times(out_dir / "times.json", key, seconds)
                    quads = sum(len(p) == 4 for p in polys)
                    line = f"{method} {key}: {len(polys)} faces ({quads} quads) {seconds}s"
                except Exception as e:  # log and continue with the next run
                    line = f"{method} {key}: ERROR {str(e)[:300]}".replace("\n", " ")
                print(line, flush=True)
                with open(out_dir / "log.txt", "a") as log:
                    log.write(line + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
