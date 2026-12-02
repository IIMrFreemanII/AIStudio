# Retopology benchmark

How we measure our own retopology tool (`Sources/Retopo`) against two existing remeshers. Nothing here ships in
the app.

## Pieces

- **`Retopo`** (library): the polygon mesh core (`PolyMesh`, flat CSR arrays), OBJ I/O, edge table, a BVH for
  closest-point queries, area-uniform sampling and the quality metrics (`Metrics.score`).
- **`RetopoBench`** + **`retopo-bench`** (executable): scores every result in a bench folder against its source,
  writes a Markdown report and renders wireframe sheets with Render3D.
- **`scripts/retopo_baselines.py`**: writes baseline results with Instant Meshes (`pynanoinstantmeshes`, the engine
  of today's Quads step) and QuadWild-BiMDF (GPL; run as separate local binaries, never shipped).

## Bench folder

```
bench.json                                {"targets": [1500, 5000, 15000], "methods": ["instant-meshes", "quadwild"]}
models/<name>.glb | .obj                  sources
results/<method>/<name>-<target>.obj      quad remeshes
results/<method>/times.json               {"<name>-<target>": seconds}
report/scores.json, scores.md, sheets/<name>.png
```

The set lives outside the repo (`~/Documents/AIStudio/retopo-bench`): 10 Hunyuan3D models generated from H3 Image
concepts (knight, fox, dragon, sword, chair, hover bike, robot, teapot, well, lantern), the chest (Hunyuan3D) and an
eagle from Tripo (thin feather sheets, open and non-manifold edges: the "broken input" case).

## Running

```bash
python scripts/retopo_baselines.py --bench ~/Documents/AIStudio/retopo-bench \
    --quadwild-bin /path/to/quadwild-bimdf/build/Build/bin --quadwild-src /path/to/quadwild-bimdf
xcodebuild build -scheme retopo-bench -destination 'platform=macOS' -derivedDataPath .build/xcode
.build/xcode/Build/Products/Debug/retopo-bench ~/Documents/AIStudio/retopo-bench [--only knight,fox] [--no-sheets]
```

QuadWild-BiMDF is built from github.com/cgg-bern/quadwild-bimdf with
`git submodule update --init --recursive --depth 1` (a full recursive clone is very slow) and
`cmake . -B build -DSATSUMA_ENABLE_BLOSSOM5=0 -DCMAKE_BUILD_TYPE=Release`.

## Metrics

| column | meaning |
|---|---|
| faces | faces written (the target is a request, not a guarantee) |
| poles % | interior vertices whose valence isn't 4, of all interior vertices |
| slivers % | quads with a corner under 35° or an aspect ratio over 3 |
| folds | edges between two quads whose normals oppose (dot < -0.3) |
| holes | boundary edges (the sources are closed, except the eagle) |
| non-manifold | edges with more than two faces |
| mean / worst err % | two-way surface distance over 60k samples each way, % of the source bounding-box diagonal |
| wins | models where the method has the lowest mean error at that target |
| failed | models where the method produced no result (crash or time limit) |

## Baseline findings (2026-12-02)

- **Instant Meshes** never fails and takes ~0.2 s, but punches holes into thin parts (135–482 boundary edges on
  average), has 5–12 % poles, and ignores features.
- **QuadWild** (tuned: Taubin-smoothed input, no sharp lines, snap back, weld open edges) has half the poles and
  few holes, but can't reach low counts on detailed models (7.8k quads asked 1.5k on the knight), produces more
  slivers and folds on thin parts, takes 3–50 s, and fails on the fox (patch tracing over the 60 s limit) and the
  eagle at 1.5k ("valence not handled").
- Our remesher has to beat Instant Meshes on holes, poles and folds at every target before it replaces the Quads
  step (retopo plan PR 6), and approach QuadWild's layout once the patch stage lands (PR 9).

## Mesh prep (`--prep`)

`retopo-bench <dir> --prep [--prep-targets 5000,20000] [--only a,b]` runs the PR 1 mesh core on every model:
`MeshCleanup.clean` (weld, degenerate and duplicate triangles, non-manifold edges and fans, orientation, floaters),
then `Resampler.isotropic` (even triangles at each target vertex count, kept on the cleaned surface). It writes
`prep/<model>-<target>.obj` and `report/prep.md` / `prep.json`: what cleanup fixed per model, and per result the
edge-length spread (CV), the 1st-percentile smallest angle, the share of valence-6 vertices, the error against the
source and the time. Build Release (`-configuration Release`) for real timings; Debug is about 8× slower.

## Surface rebuild (`--rebuild auto|always|never`)

`SurfaceRebuild` makes a closed, manifold surface from a broken one: generalized winding numbers (`WindingIndex`,
a BVH with dipole far field) on a two-level grid (`--rebuild-resolution`, default 128 cells on the longest side), a
morphological close (`--rebuild-close`, default 3 voxels) that fuses flaps and gaps such as AI-generated fur, an
optional open (`--rebuild-open`, default 0: on the bench it split thin parts into pieces), marching tetrahedra,
snapping back to the original where solidify changed nothing, and Taubin smoothing elsewhere. `auto` rebuilds when
cleanup fixed non-manifold edges, open edges are over 0.5 %, or the genus is above 50.
