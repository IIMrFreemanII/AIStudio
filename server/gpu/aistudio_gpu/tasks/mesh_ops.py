"""Mesh tools, CPU only: a GLB in, the same kind of 3D bundle out (``mesh3d.export_model``, without ``input.png``)
after optional changes, applied in this order (glTF space: metres, Y up, X width, Z depth):

1. rotate by ``rotate_x``, then ``rotate_y``, then ``rotate_z`` degrees about the origin;
2. size: scale uniformly so the extent along ``size_axis`` is ``size`` metres (0 keeps the scale);
3. pivot: ``bottom`` puts the bounding box's bottom centre at the origin, ``center`` its centre, ``ground`` only
   lowers it to y = 0, ``keep`` leaves it;
4. quads: remesh to about ``quads`` quads (``remesh.py``: Instant Meshes, xatlas UVs, the textures and a normal map
   baked from the original; ``faces`` is then ignored), else
   faces: reduce to at most ``faces`` triangles with pymeshlab's quadric edge collapse, keeping the texture.

Every run re-exports the model (GLB, USDZ, info), which is how the app gets a USDZ for an imported GLB.
trimesh reads the GLB (its UVs come back in the OBJ convention, v up, as ``export_model`` wants them); pymeshlab is
imported only when faces are reduced.
"""

from __future__ import annotations

import json
import tempfile
import zipfile
from dataclasses import dataclass, replace
from pathlib import Path

import numpy as np

from . import Output, TaskSpec


@dataclass
class Mesh:
    positions: np.ndarray  # float64 (N, 3)
    faces: np.ndarray  # int64 (F, 3)
    uvs: np.ndarray | None = None  # float32 (N, 2), OBJ convention (v up), one per position
    base_rgb: np.ndarray | None = None  # uint8 (H, W, 3)
    metallic: np.ndarray | None = None  # float32 (H, W), 0-1
    roughness: np.ndarray | None = None  # float32 (H, W), 0-1
    # After reducing a textured mesh the UVs are per corner (F * 3 rows) with their own triangles.
    uv_faces: np.ndarray | None = None
    note: str | None = None
    # Triangles 2k and 2k+1 form quad k (a GLB's primitive extras.quadPairs); decimating clears it.
    quad_pairs: bool = False
    # Remesh extras, exported as they are: per-vertex normals / tangents (N, 4) and the normal map (uint8 H×W×3).
    normals: np.ndarray | None = None
    tangents: np.ndarray | None = None
    normal_rgb: np.ndarray | None = None


def _images(visual):
    """(base colour RGB uint8, metallic, roughness) of a trimesh visual's material; None where it has none."""
    material = getattr(visual, "material", None)
    base = metallic = roughness = None
    image = getattr(material, "baseColorTexture", None) if material is not None else None
    if image is None and material is not None:
        image = getattr(material, "image", None)
    if image is not None:
        base = np.asarray(image.convert("RGB"), np.uint8)
    mr = getattr(material, "metallicRoughnessTexture", None) if material is not None else None
    if base is not None and mr is not None:
        arr = np.asarray(mr.convert("RGB"), np.float32) / 255.0
        roughness, metallic = arr[..., 1], arr[..., 2]
    return base, metallic, roughness


def load_glb(path: Path) -> Mesh:
    import trimesh

    path = Path(path)
    with open(path, "rb") as f:
        if f.read(4) != b"glTF":
            raise ValueError("not a GLB file")
    scene = trimesh.load(str(path), file_type="glb", force="scene", process=False)
    parts = [g for g in scene.dump(concatenate=False) if isinstance(g, trimesh.Trimesh) and len(g.faces)]
    if not parts:
        raise ValueError("the model has no triangles")
    note = None
    if len(parts) == 1:
        from .. import mesh3d

        m = parts[0]
        quad_pairs = False
        try:
            gltf = mesh3d.read_glb(path)[0]
            prim = gltf["meshes"][0]["primitives"][0]
            quad_pairs = bool(prim.get("extras", {}).get("quadPairs")) and len(m.faces) % 2 == 0
        except (ValueError, KeyError, IndexError):
            pass
        uv = getattr(m.visual, "uv", None)
        base, metallic, roughness = _images(m.visual)
        normal_rgb = None
        nimg = getattr(getattr(m.visual, "material", None), "normalTexture", None)
        if nimg is not None and uv is not None:
            normal_rgb = np.asarray(nimg.convert("RGB"), np.uint8)
        if uv is None or (base is None and normal_rgb is None):
            uv = base = metallic = roughness = normal_rgb = None
        elif base is None:
            metallic = roughness = None
        return Mesh(np.asarray(m.vertices, np.float64), np.asarray(m.faces, np.int64),
                    None if uv is None else np.asarray(uv, np.float32), base, metallic, roughness,
                    quad_pairs=quad_pairs, normal_rgb=normal_rgb)
    if any(getattr(p.visual, "uv", None) is not None and _images(p.visual)[0] is not None for p in parts):
        note = "texture dropped: several materials"
    m = trimesh.util.concatenate(parts)
    return Mesh(np.asarray(m.vertices, np.float64), np.asarray(m.faces, np.int64), note=note)


def rotation_matrix(x: float, y: float, z: float) -> np.ndarray:
    """Right-handed rotation by x degrees about X, then y about Y, then z about Z (about the origin)."""
    def rot(axis: int, deg: float) -> np.ndarray:
        c, s = np.cos(np.radians(deg)), np.sin(np.radians(deg))
        i, j = [(1, 2), (2, 0), (0, 1)][axis]
        r = np.eye(3)
        r[i, i] = c
        r[i, j] = -s
        r[j, i] = s
        r[j, j] = c
        return r

    return rot(2, z) @ rot(1, y) @ rot(0, x)


AXES = {"width": 0, "height": 1, "depth": 2}


def transform(mesh: Mesh, rotate=(0.0, 0.0, 0.0), size: float = 0.0, size_axis: str = "height",
              pivot: str = "keep") -> Mesh:
    pos = np.asarray(mesh.positions, np.float64)
    if any(rotate):
        pos = pos @ rotation_matrix(*rotate).T
    if size > 0:
        extent = pos.max(0) - pos.min(0)
        e = float(extent.max() if size_axis == "longest" else extent[AXES[size_axis]])
        if e <= 1e-12:
            raise ValueError(f"the model has no {size_axis} to resize (its extent is 0)")
        pos = pos * (size / e)
    lo, hi = pos.min(0), pos.max(0)
    if pivot == "bottom":
        pos = pos - np.array([(lo[0] + hi[0]) / 2, lo[1], (lo[2] + hi[2]) / 2])
    elif pivot == "center":
        pos = pos - (lo + hi) / 2
    elif pivot == "ground":
        pos = pos - np.array([0.0, lo[1], 0.0])
    return replace(mesh, positions=pos)


def _weld(pos: np.ndarray, faces: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """One vertex per point (to 1e-6 of the bounding box's diagonal): glTF splits vertices at UV seams."""
    diag = float(np.linalg.norm(pos.max(0) - pos.min(0))) or 1.0
    key = np.round(pos / (diag * 1e-6)).astype(np.int64)
    _, first, inverse = np.unique(key, axis=0, return_index=True, return_inverse=True)
    inverse = inverse.reshape(-1)
    return pos[first], inverse[faces]


def decimate(mesh: Mesh, faces: int) -> Mesh:
    """At most ``faces`` triangles by quadric edge collapse; a textured mesh keeps its texture (per-corner UVs)."""
    import pymeshlab

    pos, tris = _weld(mesh.positions, mesh.faces)
    if mesh.uvs is None or mesh.base_rgb is None:
        ms = pymeshlab.MeshSet()
        ms.add_mesh(pymeshlab.Mesh(vertex_matrix=np.ascontiguousarray(pos, np.float64),
                                   face_matrix=np.ascontiguousarray(tris, np.int32)))
        ms.meshing_decimation_quadric_edge_collapse(targetfacenum=faces, preservenormal=True, planarquadric=True,
                                                    preserveboundary=True)
        m = ms.current_mesh()
        return replace(mesh, positions=np.asarray(m.vertex_matrix(), np.float64),
                       faces=np.asarray(m.face_matrix(), np.int64), uvs=None, uv_faces=None, quad_pairs=False,
                       normal_rgb=None)
    from PIL import Image

    wedge = np.asarray(mesh.uvs, np.float64)[mesh.faces].reshape(-1, 2)  # one UV per corner
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        lines = ["mtllib m.mtl"]
        lines += [f"v {x:.9g} {y:.9g} {z:.9g}" for x, y, z in pos]
        lines += [f"vt {u:.9g} {v:.9g}" for u, v in wedge]
        lines.append("usemtl mat")
        lines += [f"f {a + 1}/{3 * i + 1} {b + 1}/{3 * i + 2} {c + 1}/{3 * i + 3}"
                  for i, (a, b, c) in enumerate(tris.tolist())]
        (d / "m.obj").write_text("\n".join(lines) + "\n")
        (d / "m.mtl").write_text("newmtl mat\nmap_Kd tex.png\n")
        Image.fromarray(np.full((4, 4, 3), 128, np.uint8), "RGB").save(d / "tex.png")  # the real texture is ours
        ms = pymeshlab.MeshSet()
        ms.load_new_mesh(str(d / "m.obj"))
        ms.meshing_decimation_quadric_edge_collapse_with_texture(targetfacenum=faces, preserveboundary=True,
                                                                 preservenormal=True, planarquadric=True)
        m = ms.current_mesh()
        out_pos, out_faces = np.asarray(m.vertex_matrix(), np.float64), np.asarray(m.face_matrix(), np.int64)
        out_uvs = np.asarray(m.wedge_tex_coord_matrix(), np.float32)
    return replace(mesh, positions=out_pos, faces=out_faces, uvs=out_uvs,
                   uv_faces=np.arange(len(out_faces) * 3).reshape(-1, 3), quad_pairs=False,
                   normal_rgb=None)


class MeshOpsWorker:
    def load(self, models_root: Path, status) -> None:
        pass  # nothing to load

    def run(self, task: TaskSpec, params: dict, inputs: dict, sink, out_dir: Path) -> Output:
        from .. import mesh3d

        sink.status("Reading the model")
        mesh = load_glb(Path(inputs["mesh"]))
        n0 = int(len(mesh.faces))
        sink.progress(1, 4)
        sink.check()

        rotate = [float(params["rotate_x"]), float(params["rotate_y"]), float(params["rotate_z"])]
        mesh = transform(mesh, rotate, float(params["size"]), params["size_axis"], params["pivot"])
        sink.progress(2, 4)
        sink.check()

        limit = int(params["faces"])
        quads = int(params.get("quads", 0))
        remeshed = None
        if quads > 0:
            from .remesh import remesh

            remeshed = remesh(mesh, quads, float(params.get("sharp_angle", 30.0)), bool(params.get("normal_map", True)),
                              sink.status)
            mesh = Mesh(remeshed.positions, remeshed.triangles, remeshed.uvs, remeshed.base_rgb, remeshed.metallic,
                        remeshed.roughness, None, mesh.note, remeshed.quad_pairs, remeshed.normals, remeshed.tangents,
                        remeshed.normal_rgb)
            if limit > 0:
                mesh.note = "faces ignored: remeshed to quads"
        elif 0 < limit < n0:
            sink.status("Reducing faces")
            mesh = decimate(mesh, limit)
        sink.progress(3, 4)
        sink.check()

        sink.status("Writing GLB and USDZ")
        lo, hi = mesh.positions.min(0), mesh.positions.max(0)
        info = {"ops": {"rotate": rotate, "size": float(params["size"]), "size_axis": params["size_axis"],
                        "pivot": params["pivot"], "faces_before": n0},
                "min": [round(float(x), 5) for x in lo], "max": [round(float(x), 5) for x in hi]}
        if mesh.note:
            info["note"] = mesh.note
        if remeshed is not None:
            info["ops"].update(quads=quads, sharp_angle=float(params.get("sharp_angle", 30.0)))
            info["remesh"] = remeshed.stats
            # Per-position UVs (no uv_faces): the vertex order stays, so the tangents and quad pairs line up.
            bundle = mesh3d.export_model(
                out_dir, mesh.positions, mesh.faces, mesh.uvs, None, mesh.base_rgb, mesh.metallic, mesh.roughness,
                picture_png=b"", info=info, normals=mesh.normals, tangents=mesh.tangents,
                normal_map_rgb=mesh.normal_rgb, quad_pairs=mesh.quad_pairs)
        else:
            textured = mesh.uvs is not None and mesh.base_rgb is not None
            uv_faces = mesh.uv_faces if mesh.uv_faces is not None else mesh.faces
            keep_uv = mesh.uvs is not None and (textured or mesh.normal_rgb is not None)
            # A baked normal map survives: export_model recomputes the tangents on the exported vertices.
            bundle = mesh3d.export_model(
                out_dir, mesh.positions, mesh.faces, mesh.uvs if keep_uv else None, uv_faces if keep_uv else None,
                mesh.base_rgb if textured else None, mesh.metallic if textured else None,
                mesh.roughness if textured else None, picture_png=b"", info=info, quad_pairs=mesh.quad_pairs,
                normal_map_rgb=mesh.normal_rgb if keep_uv else None)
        sink.progress(4, 4)
        with zipfile.ZipFile(bundle) as z:  # the counts export_model added (faces, vertices, textured, size, usd)
            extra = json.loads(z.read("info.json"))
        return Output(bundle, "model3d", "application/zip", extra=extra)
