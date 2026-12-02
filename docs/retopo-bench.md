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

## Direction field (`--field`)

`retopo-bench <dir> --field [--field-targets 5000,20000] [--only a,b]` solves the 4-RoSy orientation field
(`OrientationField.solve`) on each `prep/<model>-<target>.obj`, so run `--prep` first (or pass both flags). It
smooths directions with Gauss-Seidel sweeps over a vertex hierarchy, using graph colours so vertices of one colour
update together, on Metal when available. Open boundaries are hard constraints. Sharp edges over `--field-sharp`
degrees (groups shorter than `--field-min-feature` edges are dropped as noise) pull softly with `--field-feature`
(1 = as strong as all neighbours): on resampled meshes creases zigzag, and hard constraints there left pole pairs all
along them. The field is also pulled toward the principal curvature direction, weighted by anisotropy
(`--field-curvature`, 0 = plain Instant Meshes smoothing), which removes the stray pole pairs smoothing alone leaves
on tubes such as a torus. Poles are triangles where the field turns by a quarter: + becomes a valence-3 vertex and −
a valence-5 vertex in quads.

Outputs: `field/<model>-<target>.dirs.f32` (little-endian Float32 xyz per vertex), `field/*.sing.i8` (Int8 per
triangle: 0, 1 for +, 3 for −) and `report/field.md` / `field.json` (sizes, feature counts and how far the field is off
the sharp edges, poles, mean angle between neighbours, hierarchy and solve time). Other flags: `--field-iterations`, `--field-cpu` (no
Metal), `--field-compare` (also a CPU solve and the pole count with the curvature guide off). Timings need a
Release build.

Findings (2026-12-02, 12 models, Release): hard sharp-edge constraints gave 2042 poles at 5k and 3743 at 20k;
soft edges at strength 1 give 1285 and 1775 with the field 6° off the creases on average (the chest: 102 → 10).
The GPU solve takes ~0.01 s at 20k vertices and 0.04–0.08 s at 100k, against 0.06 s and 0.18 s on the CPU; at that
size building the hierarchy on the CPU (0.17 s) costs more than the solve.

## Our remesher (`--remesh`)

`retopo-bench <dir> --remesh [--only a,b] [--remesh-targets 1500,5000]` runs `QuadRemesher.remesh` on every model
and writes `results/ours/<model>-<target>.obj`, `times.json` and `remesh.json` (every stage's report); add `"ours"`
to `bench.json`'s methods and run the normal scoring. The pipeline:
- clean, and rebuild the surface when it's broken;
- resample evenly at half the quad size;
- direction field;
- position field (Instant Meshes' 4-PoSy on the same hierarchy);
- extraction (`QuadExtract`) at twice the quad size, then one split of every face into quads (pure quads, like
  Instant Meshes' pure-quad mode), smoothing and projection onto the cleaned surface.

Extraction:
- merges vertices that share a lattice point (most confident first, refusing merges of clusters that drifted a
  lattice step apart);
- connects lattice neighbours and traces faces in angular order;
- splits faces of 5–8 sides into quads and merges triangle pairs;
- splits open loops at pinch vertices, fills loops of up to 24 edges, and zips longer ones shut along chords of at
  most 1.5 lattice cells (`zipChord`): it keeps cutting off the quad, or failing that the triangle, with the
  shortest closing chord that isn't already an edge and faces the same way as the surface around it, so convex
  corners of real open boundaries are left alone.

One calibration pass rescales the lattice when the face count misses the target by more than 3 %. Flags:
`--remesh-mixed` keeps triangles (no subdivision), `--remesh-fill`, `--remesh-zip` (chord in lattice cells, 0 = off),
`--remesh-resolution`, `--remesh-method`.

Findings (2026-12-02, 12 models, Release, means per target 1500 / 5000 / 15000):

| | Instant Meshes | ours |
|---|---|---|
| holes (open edges) | 135 / 261 / 482 | 1 / 2 / 12 (before zipping: 55 / 132 / 139) |
| folds | 108 / 208 / 432 | 69 / 86 / 114 (54 / 55 / 94) |
| slivers % | 3.5 / 2.4 / 1.5 | 2.9 / 1.1 / 0.4 (2.0 / 0.7 / 0.3) |
| poles % | 11.5 / 7.7 / 5.0 | 10.1 / 7.5 / 5.6 (9.8 / 7.1 / 5.4) |
| mean / worst error % | 0.5 / 0.2 / 0.1 · 6.3 / 3.7 / 2.5 | 0.6 / 0.2 / 0.1 · 8.6 / 5.9 / 3.1 |
| seconds | 0.1–0.2 | 0.9 / 2.3 / 8.8 |

QuadWild leaves 42 / 34 / 35 open edges.

- **Holes:** before zipping they were long slits about one lattice cell wide along the rims of parts thinner than a
  quad (the knight's tabard and arm plates, the lantern; 70 % of hole vertices sat where the part is thinner than
  a quad), where both sides of a sheet land in one lattice cell. Most of those loops also touched themselves at a
  vertex or two, so the plain filler skipped them. Zipping closes them as a strip of quads wrapped round the rim.
  Chords of 1.2 or 2.0 cells score the same within noise.
- **Folds:** the new ones are those wrapped rims (on the knight 92 % of folds are on parts thinner than two quads):
  a sheet thinner than a quad turns 180° within a quad or two, and the metric counts that as a fold. Their quads
  look rough; quads small enough to follow the thickness are the density stage's job (PR 8).
- **Triangles:** in mixed mode the triangles (3–10 %) sit at the ends of quad rows (dislocations of the position
  field), each with a valence-5 neighbour; that's why pure quads is the default.
- **Error:** the worst error is higher because the surface is cleaned and rebuilt first (the fox's fur flaps are
  trimmed), and because thin parts collapse at 1500.
- **Time:** goes mostly to the dense resample; the fields and extraction take 0.1–0.3 s.

## Symmetry (`--remesh-symmetry off|auto|x|y|z`)

`RemeshOptions.symmetry` (an axis) or `autoSymmetry` remeshes one side of a mirror plane and mirrors it, so the
result is exactly symmetric (vertex positions match their mirror twins to the bit):
- **Plane:** `Symmetry.fit` mirrors 1,500 surface samples and measures their mean distance to the surface (÷ the
  bounding diagonal) at the bounding-box centre and the area centroid, then refines the offset by halving steps.
  `detect` takes the best axis when that misfit is at most 1 % (auto); otherwise no symmetry.
- **Half:** `Symmetry.cut` clips the cleaned surface at the plane (new vertices exactly on it). The resampled half's
  border vertices snap onto the plane; the direction field treats that border as a hard edge as usual.
- **Seam:** the position field slides the lattice origin of plane-border vertices along the lattice direction that
  crosses the plane, so a lattice line lies on it. The half's own hole filler leaves loops touching the plane open.
- **Mirror:** `Symmetry.mirror` snaps border vertices within half a cell onto the plane and shares them with their
  mirror images (an interior edge with both ends there keeps its farther end separate, else it would get four
  faces). Then the seam gaps are filled, the whole mesh is smoothed and projected onto the half plus its mirror
  image, subdivided, and `Symmetry.symmetrize` averages each vertex with its mirror twin.

Findings (2026-12-02, auto, 11 models; the knight's best misfit is 1.00 % so auto leaves it alone; means at
1500 / 5000 / 15000, plain → symmetric):
- planes found: x on 9 models, z on the eagle and the teapot (spout along x), all at misfit ≤ 0.44 %, in 0.03–0.6 s;
- folds 650 → 553, 737 → 620, 843 → 862; poles 9.6 → 9.6, 7.1 → 6.6, 5.4 → 5.4 %;
- holes 8 → 12, 22 → 48, 14 → 20 (the chair at 5k is a mirrored pair of 24-edge holes on the seat sides the
  filler couldn't close, not the seam); non-manifold edges 18 → 12, 24 → 12, 4 → 12 (mirrored pairs on thin parts);
- mean error 0.57 → 0.61, 0.23 → 0.28, 0.14 → 0.17 % (the models aren't exactly symmetric), worst 8.3 → 7.7,
  5.3 → 5.2, 3.2 → 3.1 %;
- time 0.9 → 0.8, 2.3 → 1.5, 8.9 → 4.4 s (half the surface to resample and solve).

## Guide loops (`--remesh-loops`)

Guide curves are surface polylines (`GuideCurves`: flat points, CSR ranges, closed flag, label) the quad edge loops
should follow. The user draws them in the 3D viewer (Loops), or `CharacterLoops` (RetopoIO) finds them.

- **In the remesh (`GuideLines`, a segment hash):** dense vertices within `GuideOptions.hard` (0.75 dense edges) lock
  their direction along the guide; out to `band` (2 quads) the direction is pulled with `weight` (10) × (1 − d/band)².
  The position solver puts a lattice line on the guide (the mirror seam's slide, now per vertex: `lineN`, `lineD`),
  and after the remesh vertices within `snap` (0.3 quads) move onto it. With symmetry the guides are mirrored too.
- **Score:** `GuideField.alignment` samples the guides every 0.25 quads; a sample is covered when a quad edge within
  0.15 quads runs within 25° of the guide. On a sphere with two tilted loops at 1500 quads: coverage 0.13 → 0.96.
- **Fitting the quad size:** loops shorter than 8 quads around (open curves under 3) and the shorter of two curves
  closer than a quad on average are skipped (`GuideCurves.fitting`, `guidesSkipped` in the report).
- **CharacterLoops:** renders the model from the front (+Z; then −Z, ±X), runs Apple Vision's face landmarks (again on
  a view framed on the face) and body pose, casts the 2D points back with `SurfaceIndex.allHits`, and builds: eye rings
  (contour × 1.35 and an ellipse around the socket), mouth rings (lips × 1.15 and an ellipse up to the nose), the
  nose-to-mouth folds (open curves), and plane-section rings at the neck, shoulders, elbows and knees (three each),
  each the smallest section loop around the joint, with size checks against the bone length (2.4×). A face without a
  body pose gets a neck ring from below the chin when a neck-sized section loop spans the face's centre line.

Findings (2026-12-02, three Hunyuan3D characters in `retopo-bench/characters`: a realistic man, a cartoon girl, a
woman's bust; `--remesh-loops`, Release Retopo in a Debug bench):

| | man 1.5k / 5k | cartoon 1.5k / 5k | bust 1.5k / 5k |
|---|---|---|---|
| loops found | 21 | 17 | 8 |
| used (fit the quad size) | 12 / 15 | 5 / 16 | 4 / 8 |
| coverage, plain remesh | 0.29 / 0.18 | 0.22 / 0.15 | 0.16 / 0.08 |
| coverage, with loops | 0.61 / 0.75 | 0.52 / 0.57 | 0.53 / 0.60 |

- By kind at 5k on the man: knees 0.19 → 0.87–0.98, neck 0.16 → 0.68–0.89, elbows 0.26 → 0.66–0.75, eyes 0.04 → 0.16–0.38.
  The result swings ±0.1 between nearby settings (the field is sensitive near small loops).
- Face loops on a full body are only a few quads around at these counts; they need more density on the face (PR 8).
- Cost: folds 24 → 40 at 1.5k and 54 → 90 at 5k (mostly the bust's hair and the cartoon's face), poles +1 pt, slivers
  +0.3–0.6 pt, mean error the same. The snap does not add folds (snap 0: same folds, coverage 0.34 instead of 0.75).
- Finding the loops takes 1.5–2.1 s (4 renders + Vision).

## Density (`--remesh-adaptive`, `--remesh-thickness`, `--face-detail`)

Uneven quad sizes: `DensityField.compute` gives each vertex of the working mesh a relative edge length (1 = the
uniform size), normalised so the face count stays at the target. Sources multiply a density (quads per area):

- **Curvature** (`adaptive` 0–1): (1 + bending per quad ÷ 0.35 rad)^(2 · adaptive), bending smoothed over about a quad.
- **Thickness** (off by default): parts thinner than two quads get smaller quads, from a ray along −normal.
- **Paint** (`DensityPaint` stamps: centre, radius, factor), from the Detail brush; with character loops a stamp
  over the face (centred on the eyes and mouth, 1.8× their spread) at `faceDetail` 4.
- Then the largest/smallest ratio is clamped to 4, the growth limited to 0.3 per quad (gradation), and normalised.

The sizes ride through the dense resample (split midpoints average, collapses keep or average, compaction remaps),
the position field (each vertex on its own lattice spacing; coarse levels average their children) and the
extraction (residuals and merge distances use the pair's mean size). Guide loops are judged against the local size.

Findings (2026-12-02, 12 models, means at 1500 / 5000 / 15000):

| | even | adaptive 0.5 | adaptive 0.5 + thickness |
|---|---|---|---|
| worst error % | 8.6 / 5.9 / 3.1 | 9.4 / 4.8 / 2.3 | 7.8 / 5.4 / 2.6 |
| poles % | 10.1 / 7.5 / 5.6 | 14.1 / 10.8 / 8.0 | 13.7 / 11.4 / 9.3 |
| folds | 69 / 86 / 114 | 81 / 108 / 154 | 79 / 108 / 157 |
| holes | 1 / 2 / 12 | 6 / 7 / 12 | 24 / 33 / 9 |

- Adaptive cuts the worst error by a fifth to a quarter at 5k and 15k; size changes cost poles (+3–4 pt) and folds.
  It stays opt-in (Off / Some 0.4 / Strong 0.8). Thickness added holes without fewer folds, so it is off.
- Face detail 4 with character loops (characters, coverage of the used loops at 1500 / 5000): man 0.61 → 0.64 /
  0.75 → 0.82 (eyes 0.16 → 0.46, 18 of 21 loops used instead of 15), cartoon 0.52 → 0.57 / 0.57 → 0.72 (eyes
  0.50 → 0.84), bust 0.53 → 0.77 / 0.60 → 0.71 (all 8 loops at 1500). Poles +0.5–1.7 pt.
- Painted stamps: a factor-4 stamp on a sphere gives edges 0.047 inside vs 0.082 far away; the count stays.

## Bake (`--bake`, `--bake-score`)

`retopo-bench <dir> --bake [--only a,b] [--bake-targets 1500,5000] [--bake-size 2048] [--bake-cpu]` takes every
`results/ours/<model>-<target>.obj` (run `--remesh` first), unwraps it, bakes the source GLB onto it and writes
`baked/ours/<model>-<target>.glb` plus `baked/ours/bake.json` (unwrap and bake reports). `--bake-score` renders the
source and every `baked/<method>/*.glb` from 4 views (384 px, unlit base colour and the full lit render) and writes
`report/bake.md`, `report/bake.json` and `report/bake-sheets/<model>.png`. The image error is the mean absolute sRGB
difference against the source over pixels either image covers, so it measures shape, texture and normal map
together. `scripts/retopo_bake_baseline.py --bench <dir>` runs today's Modal Quads step locally (Instant Meshes,
xatlas, the closest-point bake in `server/gpu/aistudio_gpu/tasks/remesh.py`) into `baked/modal/` for comparison.

The pieces (all in `Retopo`, Swift + Metal + Accelerate, no outside libraries):
- **`UVUnwrap`:** charts grow from the largest faces while every face stays within 60° of the chart's and the seed's
  normal and within `maxChartSize` × √area of the seed (long parts split); small charts merge. Each chart is
  flattened with LSCM (Accelerate sparse Cholesky on the normal equations, two far-apart pins), kept only when it is
  flip-free and no more distorted or spread out than a planar projection (else the projection, else one chart per
  face), scaled to its 3D area, turned to its minimum-area rectangle, and packed with a profile skyline on 2-texel
  cells (4 rotations, charts nest into each other's outlines), the scale found by bisection.
- **`Baker`:** splits vertices per chart, writes quad-pair triangles, smooth normals and glTF tangents, rasterises
  the atlas, and for every covered texel casts a ray from 2 % of the source diagonal outside the low-poly surface
  back along its normal. Up to 4 hits are walked; front-facing hits count and the one nearest the low-poly
  surface wins, on Metal (classic ray tracing) or the identical CPU path, with the closest source point as the
  fallback. It samples base colour, metallic-roughness and the source's shading normal (plus its normal map),
  encodes the normal in the frame Render3D rebuilds, and fills empty texels from the nearest covered one.
- **`GLBWriter` / `PNGCodec`:** one primitive with `extras.quadPairs`, POSITION/NORMAL/TANGENT/TEXCOORD_0 and three PNG
  maps. `BakeSource.load` (RetopoBench) reads a source GLB through Render3D's loader.

Findings (2026-12-02, 12 models, Release, 2048 px, means per target 1500 / 5000 / 15000):

| | Modal (Instant Meshes + xatlas + closest point) | ours |
|---|---|---|
| colour error | 27.9 / 14.8 / 7.9 | 23.2 / 11.4 / 6.5 |
| lit error | 20.7 / 11.9 / 7.0 | 17.4 / 9.4 / 6.0 |
| unwrap s | 0.24 / 0.53 / 2.13 | 0.09 / 0.11 / 0.15 |
| bake s | 7.9 | 0.24 (CPU rays: ~0.6) |
| atlas fill | 0.53–0.72 (xatlas) | 0.44–0.70 (mean 0.54) |

- Most of the error gap is the remesh itself (ours keeps thin parts such as the knight's cape); on the chest, where
  both meshes are clean, the bakes score the same.
- Rays hit for 97–100 % of texels; the rest are where the low poly is more than 2 % of the size away from the source
  (thin parts at 1500).
- The rectangle packer filled 0.2–0.46; the profile skyline and a bug fix in the minimum-area rotation brought it to
  0.54. LSCM alone sometimes collapsed a chart (lantern at 15k: fill 0.19); comparing it with the projection fixed it.
