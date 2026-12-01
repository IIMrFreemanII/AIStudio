"""3D model files without a 3D library: GLB (glTF 2.0 binary), USDZ, and the bundle a 3D job returns.

A 3D job (``hunyuan3d``) returns one stored ZIP (``model3d``): ``model.glb`` (PBR textures embedded; what Unreal and
other engines import), ``model.usdz`` (for the app's viewer and Quick Look), ``input.png`` (the picture it was made
from, its background removed) and ``info.json`` (counts, size, timings). Stored, not deflated: the textures are JPEGs
already, and the app's own ZIP code (``CharacterCore.ZipArchive``) reads and writes stored archives.

Meshes come in as positions with their own triangle indices and, when textured, UVs with theirs (an OBJ's layout,
which the texture baker keeps). glTF and USD want one index per corner: ``unify`` makes a vertex per distinct
(position, UV) pair. Normals are smoothed per *point*, so the UV seams that split vertices don't show as creases.

USD: the stage is written as text, then as ``model.usdc`` when ``pxr`` (usd-core) is installed, as on the GPU server,
or kept as ``model.usda`` without it (the fake worker, the tests); either way this module zips the USDZ itself (the
root layer first, stored, every file 64-byte aligned, the textures beside it).
"""

from __future__ import annotations

import io
import json
import struct
import zipfile
from pathlib import Path

import numpy as np

BUNDLE_FILES = ("model.glb", "model.usdz", "input.png", "info.json")
GRAY = (0.8, 0.8, 0.8)  # the untextured material's colour


def unify(positions: np.ndarray, faces: np.ndarray, uvs: np.ndarray | None = None,
          uv_faces: np.ndarray | None = None) -> tuple[np.ndarray, np.ndarray, np.ndarray | None, np.ndarray]:
    """One vertex per distinct (position index, UV index) corner. Returns (positions, triangles, uvs or None, the
    source position index of each new vertex)."""
    faces = np.asarray(faces, np.int64).reshape(-1, 3)
    if uvs is None or uv_faces is None:
        return np.asarray(positions, np.float32), faces.astype(np.uint32), None, np.arange(len(positions))
    uv_faces = np.asarray(uv_faces, np.int64).reshape(-1, 3)
    if uv_faces.shape != faces.shape:
        raise ValueError("the UV triangles don't match the position triangles")
    pairs = np.stack([faces.reshape(-1), uv_faces.reshape(-1)], axis=1)
    unique, inverse = np.unique(pairs, axis=0, return_inverse=True)
    inverse = inverse.reshape(-1)
    return (np.asarray(positions, np.float32)[unique[:, 0]], inverse.reshape(-1, 3).astype(np.uint32),
            np.asarray(uvs, np.float32)[unique[:, 1]], unique[:, 0])


def smooth_normals(positions: np.ndarray, faces: np.ndarray) -> np.ndarray:
    """Area-weighted vertex normals, shared by every vertex at the same point (to 1e-6), so the seams where UV
    unwrapping split vertices (``unify``, xatlas) stay smooth. Vertices on no triangle get +Y."""
    positions = np.asarray(positions, np.float64)
    faces = np.asarray(faces, np.int64)
    tri = positions[faces]
    face_n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])  # length = 2 × area: area-weighted
    groups = np.unique(np.round(positions * 1e6).astype(np.int64), axis=0, return_inverse=True)[1].reshape(-1)
    acc = np.zeros((groups.max() + 1 if len(groups) else 0, 3))
    for k in range(3):
        np.add.at(acc, groups[faces[:, k]], face_n)
    length = np.linalg.norm(acc, axis=1, keepdims=True)
    acc = np.where(length > 1e-20, acc / np.maximum(length, 1e-20), [0.0, 1.0, 0.0])
    return acc[groups].astype(np.float32)


def encode_jpeg(rgb: np.ndarray, quality: int = 92) -> bytes:
    from PIL import Image

    buf = io.BytesIO()
    Image.fromarray(np.asarray(rgb, np.uint8), "RGB").save(buf, "JPEG", quality=quality)
    return buf.getvalue()


def metal_rough_image(metallic: np.ndarray, roughness: np.ndarray) -> np.ndarray:
    """glTF's metallicRoughness layout from two greyscale maps (0–1 or 0–255): roughness in G, metallic in B, R white
    (an engine reading it as ORM sees no occlusion)."""
    def u8(a):
        a = np.asarray(a)
        if a.ndim == 3:
            a = a[..., 0]
        return np.clip(a * 255.0 + 0.5, 0, 255).astype(np.uint8) if a.dtype.kind == "f" else a.astype(np.uint8)

    m, r = u8(metallic), u8(roughness)
    return np.stack([np.full_like(m, 255), r, m], axis=-1)


def write_glb(path: Path, positions: np.ndarray, faces: np.ndarray, normals: np.ndarray, uvs: np.ndarray | None = None,
              base_color: bytes | None = None, metal_rough: bytes | None = None, name: str = "model") -> None:
    """One mesh, one PBR material. ``uvs`` in glTF's convention (v down, from the image's top); ``base_color`` and
    ``metal_rough`` are JPEG bytes (needs ``uvs``). Without textures the material is plain grey, rough, not metal."""
    positions = np.ascontiguousarray(positions, np.float32)
    normals = np.ascontiguousarray(normals, np.float32)
    indices = np.ascontiguousarray(faces, np.uint32).reshape(-1)
    blob = bytearray()
    views: list[dict] = []

    def add(data: bytes, target: int | None = None) -> int:
        while len(blob) % 4:
            blob.append(0)
        view = {"buffer": 0, "byteOffset": len(blob), "byteLength": len(data)}
        if target is not None:
            view["target"] = target
        blob.extend(data)
        views.append(view)
        return len(views) - 1

    accessors = [
        {"bufferView": add(positions.tobytes(), 34962), "componentType": 5126, "count": len(positions),
         "type": "VEC3", "min": positions.min(0).tolist(), "max": positions.max(0).tolist()},
        {"bufferView": add(normals.tobytes(), 34962), "componentType": 5126, "count": len(normals), "type": "VEC3"},
    ]
    attributes = {"POSITION": 0, "NORMAL": 1}
    if uvs is not None:
        uvs = np.ascontiguousarray(uvs, np.float32)
        accessors.append({"bufferView": add(uvs.tobytes(), 34962), "componentType": 5126, "count": len(uvs),
                          "type": "VEC2"})
        attributes["TEXCOORD_0"] = len(accessors) - 1
    accessors.append({"bufferView": add(indices.tobytes(), 34963), "componentType": 5125, "count": len(indices),
                      "type": "SCALAR"})
    pbr: dict = {"metallicFactor": 0.0, "roughnessFactor": 0.9, "baseColorFactor": [*GRAY, 1.0]}
    images, textures = [], []

    def texture(data: bytes) -> int:
        images.append({"bufferView": add(data), "mimeType": "image/jpeg"})
        textures.append({"source": len(images) - 1, "sampler": 0})
        return len(textures) - 1

    if base_color is not None:
        if uvs is None:
            raise ValueError("a textured model needs UVs")
        pbr["baseColorFactor"] = [1.0, 1.0, 1.0, 1.0]
        pbr["baseColorTexture"] = {"index": texture(base_color)}
    if metal_rough is not None:
        pbr.update(metallicFactor=1.0, roughnessFactor=1.0, metallicRoughnessTexture={"index": texture(metal_rough)})
    gltf: dict = {
        "asset": {"version": "2.0", "generator": "AIStudio"},
        "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "name": name}],
        "meshes": [{"name": name, "primitives": [{"attributes": attributes, "indices": len(accessors) - 1,
                                                  "material": 0, "mode": 4}]}],
        "materials": [{"name": f"{name}_material", "pbrMetallicRoughness": pbr, "doubleSided": False}],
        "accessors": accessors, "bufferViews": views, "buffers": [{"byteLength": 0}],
    }
    if textures:
        gltf.update(images=images, textures=textures,
                    samplers=[{"magFilter": 9729, "minFilter": 9987, "wrapS": 10497, "wrapT": 10497}])
    while len(blob) % 4:
        blob.append(0)
    gltf["buffers"][0]["byteLength"] = len(blob)
    js = json.dumps(gltf, separators=(",", ":")).encode()
    js += b" " * (-len(js) % 4)
    total = 12 + 8 + len(js) + 8 + len(blob)
    with open(path, "wb") as f:
        f.write(struct.pack("<III", 0x46546C67, 2, total))
        f.write(struct.pack("<II", len(js), 0x4E4F534A) + js)
        f.write(struct.pack("<II", len(blob), 0x004E4942) + bytes(blob))


def read_glb(path: Path) -> tuple[dict, bytes]:
    """The JSON and the binary chunk of a GLB (for tests and checks)."""
    data = Path(path).read_bytes()
    magic, version, total = struct.unpack_from("<III", data, 0)
    if magic != 0x46546C67 or version != 2 or total != len(data):
        raise ValueError("not a glTF 2.0 binary")
    jlen, jtype = struct.unpack_from("<II", data, 12)
    gltf = json.loads(data[20:20 + jlen])
    off = 20 + jlen
    blen, btype = struct.unpack_from("<II", data, off)
    if jtype != 0x4E4F534A or btype != 0x004E4942:
        raise ValueError("unexpected GLB chunks")
    return gltf, data[off + 8:off + 8 + blen]


def _usda(positions, faces, normals, uvs, textured: bool, metal_rough: bool) -> str:
    """The stage as USD text: Y up, metres, one mesh with a UsdPreviewSurface (textures beside it: base.jpg,
    mr.jpg). USD's UVs have v up, so v is flipped from glTF's."""
    def arr(a, fmt):
        return ", ".join(fmt % tuple(row) for row in np.asarray(a).reshape(len(a), -1))

    lo, hi = np.asarray(positions).min(0), np.asarray(positions).max(0)
    parts = [
        '#usda 1.0\n(\n    defaultPrim = "Model"\n    metersPerUnit = 1\n    upAxis = "Y"\n)\n\n',
        'def Xform "Model" (\n    kind = "component"\n)\n{\n',
        '    def Mesh "Mesh" (\n        prepend apiSchemas = ["MaterialBindingAPI"]\n    )\n    {\n',
        f'        float3[] extent = [({lo[0]:.6f}, {lo[1]:.6f}, {lo[2]:.6f}), ({hi[0]:.6f}, {hi[1]:.6f}, {hi[2]:.6f})]\n',
        f'        int[] faceVertexCounts = [{", ".join(["3"] * len(faces))}]\n',
        f'        int[] faceVertexIndices = [{", ".join(str(int(i)) for i in np.asarray(faces).reshape(-1))}]\n',
        '        rel material:binding = </Model/Material>\n',
        f'        normal3f[] normals = [{arr(normals, "(%.5f, %.5f, %.5f)")}] (\n            interpolation = "vertex"\n        )\n',
        f'        point3f[] points = [{arr(positions, "(%.6f, %.6f, %.6f)")}]\n',
    ]
    if uvs is not None:
        st = np.asarray(uvs, np.float64).copy()
        st[:, 1] = 1.0 - st[:, 1]
        parts.append(f'        texCoord2f[] primvars:st = [{arr(st, "(%.6f, %.6f)")}] (\n'
                     '            interpolation = "vertex"\n        )\n')
    parts.append('        uniform token subdivisionScheme = "none"\n    }\n\n')
    parts.append('    def Material "Material"\n    {\n'
                 '        token outputs:surface.connect = </Model/Material/Surface.outputs:surface>\n\n'
                 '        def Shader "Surface"\n        {\n'
                 '            uniform token info:id = "UsdPreviewSurface"\n')
    if textured:
        parts.append('            color3f inputs:diffuseColor.connect = </Model/Material/Base.outputs:rgb>\n')
    else:
        parts.append(f'            color3f inputs:diffuseColor = ({GRAY[0]}, {GRAY[1]}, {GRAY[2]})\n')
    if metal_rough:
        parts.append('            float inputs:metallic.connect = </Model/Material/MetalRough.outputs:b>\n'
                     '            float inputs:roughness.connect = </Model/Material/MetalRough.outputs:g>\n')
    else:
        parts.append('            float inputs:metallic = 0\n            float inputs:roughness = 0.9\n')
    parts.append('            token outputs:surface\n        }\n')
    if textured:
        parts.append('\n        def Shader "ST"\n        {\n'
                     '            uniform token info:id = "UsdPrimvarReader_float2"\n'
                     '            string inputs:varname = "st"\n            float2 outputs:result\n        }\n')
        for shader, file, space, outs in (("Base", "base.jpg", "sRGB", "float3 outputs:rgb"),
                                          ("MetalRough", "mr.jpg", "raw", "float outputs:g\n            float outputs:b")):
            if shader == "MetalRough" and not metal_rough:
                continue
            parts.append(f'\n        def Shader "{shader}"\n        {{\n'
                         '            uniform token info:id = "UsdUVTexture"\n'
                         f'            asset inputs:file = @{file}@\n'
                         f'            token inputs:sourceColorSpace = "{space}"\n'
                         '            float2 inputs:st.connect = </Model/Material/ST.outputs:result>\n'
                         '            token inputs:wrapS = "repeat"\n            token inputs:wrapT = "repeat"\n'
                         f'            {outs}\n        }}\n')
    parts.append('    }\n}\n')
    return "".join(parts)


def _zip_aligned(path: Path, files: list[tuple[str, bytes]]) -> None:
    """A USDZ: stored entries whose data starts on a 64-byte boundary (padding in the local header's extra field)."""
    with zipfile.ZipFile(path, "w", zipfile.ZIP_STORED) as z:
        for name, data in files:
            info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED
            header = 30 + len(name.encode())
            offset = z.fp.tell() + header  # where the data would start with no extra field
            pad = -(offset + 4) % 64  # an extra-field record has a 4-byte header
            info.extra = struct.pack("<HH", 0x1986, pad) + b"\0" * pad
            z.writestr(info, data)


def write_usdz(path: Path, positions, faces, normals, uvs=None, base_color: bytes | None = None,
               metal_rough: bytes | None = None, prefer_usdc: bool = True) -> str:
    """A USDZ of the same model; returns "usdc" or "usda" (what the root layer is)."""
    path = Path(path)
    work = path.with_suffix(".usd-parts")
    work.mkdir(parents=True, exist_ok=True)
    textured = base_color is not None
    text = _usda(positions, faces, normals, uvs, textured, metal_rough is not None and textured)
    extras: list[tuple[str, bytes]] = []
    if textured:
        extras.append(("base.jpg", base_color))
        if metal_rough is not None:
            extras.append(("mr.jpg", metal_rough))
    for name, data in extras:
        (work / name).write_bytes(data)
    usda = work / "model.usda"
    usda.write_text(text)
    root, kind = ("model.usda", text.encode()), "usda"
    if prefer_usdc:
        try:
            from pxr import Sdf

            # The binary layer, zipped here like the text one: USD's own packagers move the textures under 0/ and
            # warn about their own rewritten paths; the stage is a single layer with its textures beside it already.
            usdc = work / "model.usdc"
            layer = Sdf.Layer.OpenAsAnonymous(str(usda))
            if not layer.Export(str(usdc)):
                raise RuntimeError("USD couldn't write the model")
            root, kind = ("model.usdc", usdc.read_bytes()), "usdc"
        except ImportError:
            pass  # no usd-core: the text layer
        except Exception as e:  # noqa: BLE001 — a broken USD install (its plugins) costs the binary layer, not the job
            print(f"USD couldn't write model.usdc ({e}); the USDZ holds model.usda instead", flush=True)
    _zip_aligned(path, [root] + extras)
    for f in work.iterdir():
        f.unlink()
    work.rmdir()
    return kind


def write_bundle(path: Path, glb: Path, usdz: Path, picture_png: bytes, info: dict) -> None:
    """The job's result: a stored ZIP of ``BUNDLE_FILES``."""
    with zipfile.ZipFile(path, "w", zipfile.ZIP_STORED) as z:
        z.write(glb, "model.glb")
        z.write(usdz, "model.usdz")
        if picture_png:
            z.writestr("input.png", picture_png)
        z.writestr("info.json", json.dumps(info, indent=1, sort_keys=True))


def export_model(out_dir: Path, positions, faces, uvs=None, uv_faces=None, base_color_rgb=None, metallic=None,
                 roughness=None, picture_png: bytes = b"", info: dict | None = None, name: str = "model") -> Path:
    """GLB + USDZ + bundle from a mesh (``uvs`` in the OBJ convention, v up, as the texture baker hands them) and
    its textures (RGB arrays, 0–1 or 0–255). Returns the bundle's path (``model3d.zip``)."""
    gl_uvs = None
    if uvs is not None:
        uvs = np.asarray(uvs, np.float32).copy()
        uvs[:, 1] = 1.0 - uvs[:, 1]  # OBJ (v up) → glTF (v down)
    verts, tris, gl_uvs, _ = unify(positions, faces, uvs, uv_faces)
    normals = smooth_normals(verts, tris)
    base = mr = None
    if base_color_rgb is not None:
        rgb = np.asarray(base_color_rgb)
        rgb = np.clip(rgb * 255.0 + 0.5, 0, 255).astype(np.uint8) if rgb.dtype.kind == "f" else rgb.astype(np.uint8)
        base = encode_jpeg(rgb[..., :3])
        if metallic is not None and roughness is not None:
            mr = encode_jpeg(metal_rough_image(metallic, roughness))
    glb, usdz = out_dir / "model.glb", out_dir / "model.usdz"
    write_glb(glb, verts, tris, normals, gl_uvs if base else None, base, mr, name=name)
    usd = write_usdz(usdz, verts, tris, normals, gl_uvs if base else None, base, mr)
    lo, hi = verts.min(0), verts.max(0)
    info = {**(info or {}), "faces": int(len(tris)), "vertices": int(len(verts)), "textured": base is not None,
            "size": [round(float(x), 5) for x in hi - lo], "usd": usd}
    bundle = out_dir / "model3d.zip"
    write_bundle(bundle, glb, usdz, picture_png, info)
    return bundle


def cube(size: float = 1.0) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """A cube whose six sides each have their own cell of a 3 × 2 UV atlas (positions, faces, uvs, uv_faces; OBJ
    layout): the fake worker's model. 8 positions, 24 UVs, 12 triangles."""
    h = size / 2
    positions = np.array([[x, y, z] for x in (-h, h) for y in (-h, h) for z in (-h, h)], np.float32)
    quads = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
    faces, uv_faces, uvs = [], [], []
    for side, (a, b, c, d) in enumerate(quads):
        u0, v0 = (side % 3) / 3, (side // 3) / 2
        uvs += [[u0, v0], [u0 + 1 / 3, v0], [u0 + 1 / 3, v0 + 0.5], [u0, v0 + 0.5]]
        k = 4 * side
        faces += [(a, b, c), (a, c, d)]
        uv_faces += [(k, k + 1, k + 2), (k, k + 2, k + 3)]
    return positions, np.array(faces, np.int64), np.array(uvs, np.float32), np.array(uv_faces, np.int64)
