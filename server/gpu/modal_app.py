"""AIStudio's GPU server on Modal: pay only while a GPU works.

    pip install modal && modal setup                       # once, signs in
    modal secret create huggingface HF_TOKEN=hf_…          # for FLUX.1 dev, SD 3.5 (gated); skip for Wan, SDXL only
    modal secret create civitai CIVITAI_TOKEN=…            # optional: LoRA links from Civitai (most need a key)
    modal run server/gpu/modal_download.py --models wan22,flux,qwen,qwen-edit,sd,audio   # the weights, on CPUs (modal_download.py)
    modal deploy server/gpu/modal_app.py                   # prints the URL of `api`; GPUs need a payment method
    # Modal dashboard › Settings › Proxy Auth Tokens → new token; in the app: Servers › + › GPU server,
    # the URL and the token as  wk-….ws-…

Layout:
- ``api``: the front desk (FastAPI on 1 CPU core, proxy-auth protected; it relays LLM streams too). Checking it, uploading, and the CPU test
  tasks never start a GPU. It scales to zero 5 min after the last request.
- ``WanT2V`` / ``WanI2V`` / ``WanS2V`` (speech to video; Wan's own code in its own image), ``LongCatAvatar`` and
  ``InfiniteTalk`` (lip-sync: a talking clip from a picture, or a clip re-synced to new speech; each repo's own code
  in its own image, H100), ``QwenImage`` and ``QwenImageEdit`` (H100), ``Flux`` (L40S): GPU workers, one per model
  family, each with the models loaded once per container. They scale to zero ``AISTUDIO_IDLE`` seconds (default 120) after their last job.
- ``SD35`` (Stable Diffusion 3.5 Large, with its Turbo mode) and ``SDXL`` (L40S): the same, for the Stable Diffusion
  family. SD 3.5 is gated: accept the licences of both repos (``stable-diffusion-3.5-large`` and ``…-large-turbo``)
  with the Hugging Face account of the ``huggingface`` secret.
- ``Hunyuan3D`` (Hunyuan3D 2.1, a picture to a textured 3D model; the repo's own code and CUDA rasterizer in its own
  image, L40S).
- ``MVAdapter`` (MV-Adapter: consistent views of an object from one picture, SDXL with a multi-view adapter; the repo's
  pipeline code in its own image, L40S).
- ``SeedVR2`` (SeedVR2 upscaling of pictures and clips to 4K, the 3B and 7B DiTs resident together; the ComfyUI node's
  library at a pinned commit in its own image, H100, H200 when none is free).
- ``Music`` (ACE-Step 1.5 XL), ``Sound`` (Stable Audio 3), ``Speech`` (Qwen3-TTS) and ``Breeze`` (Breeze TTS 2,
  non-commercial), on L40S: the same, for audio.
  ACE-Step and Qwen3-TTS pin their own torch and transformers versions, so each has its own container image.
- Volume ``aistudio-gpu-models``: the weights, written once by ``modal_download.py``.
- ``LLM`` / ``LLMSnap`` / ``LLMLlamaCpp``: one container per installed language model (vLLM's OpenAI server, or llama.cpp's for
  GGUF, on the GPUs its manifest names: ``LLM.with_options(gpu="H200:2")(model=id)``). The app keeps it warm with keepalives while a chat is open;
  it scales to zero ``AISTUDIO_LLM_IDLE`` seconds (default 180) after the last chat or keepalive.
- Volume ``aistudio-gpu-uploads``: the clients' uploads (start images, reference clips, LoRAs), kept across sessions
  up to ``AISTUDIO_UPLOADS_GB`` (default 50; least recently used go first). Workers copy inputs straight from it.

Environment variables at deploy time: ``AISTUDIO_IDLE``, ``AISTUDIO_GPU_WAN`` (default H100),
``AISTUDIO_GPU_FLUX`` (default L40S), ``AISTUDIO_GPU_AVATAR`` (LongCat Avatar and InfiniteTalk, default H100), ``AISTUDIO_GPU_HUNYUAN3D`` (Hunyuan3D 2.1 picture to 3D, default L40S, fallback ``AISTUDIO_GPU_HUNYUAN3D_FALLBACK``, default H100), ``AISTUDIO_GPU_MV_ADAPTER`` (MV-Adapter, default L40S), ``AISTUDIO_GPU_SEEDVR2`` (SeedVR2 upscaling, default H100, fallback ``AISTUDIO_GPU_SEEDVR2_FALLBACK``, default H200), ``AISTUDIO_GPU_H3`` (MiniMax H3,
default B200) and ``AISTUDIO_GPU_H3_FALLBACK`` (the GPUs to take when none is free, comma-separated, default none: a smaller card swaps the models), ``AISTUDIO_GPU_H3_IMAGE`` (MiniMax H3 Image, default B200, fallback ``AISTUDIO_GPU_H3_IMAGE_FALLBACK``), ``AISTUDIO_GPU_LTX`` (LTX-2.3 with its distilled transformer resident, default B200) and ``AISTUDIO_GPU_LTX_FALLBACK`` (default none), ``AISTUDIO_GPU_QWEN`` (Qwen-Image and Qwen-Image-Edit, default H100; on a 48 GB
L40S their weights are stored in fp8), ``AISTUDIO_GPU_SD`` (SDXL, default L40S), ``AISTUDIO_GPU_SD35`` (SD 3.5 Large with Turbo resident beside it, default H100), ``AISTUDIO_GPU_ANIMA`` (Anima, default L40S), ``AISTUDIO_GPU_CHROMA`` (Chroma1-HD with Flash resident beside it, default H100), ``AISTUDIO_GPU_AUDIO`` (default L40S),
``AISTUDIO_UPLOADS_GB`` (default 50), ``AISTUDIO_LLM_IDLE`` (default 180),
``AISTUDIO_VLLM`` (the vLLM version, default 0.33.0), ``AISTUDIO_LLAMA_IMAGE`` (llama.cpp's server image),
``AISTUDIO_PRECISION_H3`` / ``_H3_IMAGE`` / ``_LTX`` / ``_LONGCAT`` (``fp8``, the default for H3, H3 Image (again
since 2026-12-09: fp4 left visible artifacts) and LongCat, ``fp4``, LTX's default since 2026-11-29, ``fp4w`` or
``bf16``: those models' weights, see ``tasks/fp8.py`` and ``tasks/fp4.py``; H3 and H3 Image keep only their fp8 copies
on the Volume, so for them ``bf16`` fails with a message), ``HF_ENABLE_PARALLEL_LOADING`` (default yes), ``AISTUDIO_LLM_MAX_GPUS`` (default 8), ``AISTUDIO_LLM_VOLUME`` (a separate v2 Volume for language models; unset,
they live on the models Volume).
"""


import os
from pathlib import Path

import modal

import aistudio_gpu  # noqa: F401  (maps MLXCOMFY_* variables from before the rename to their AISTUDIO_* names)
from aistudio_gpu.tasks import ANIMATE2_FALLBACKS, ANIMATE_REPLACE_FALLBACKS, CONTAINERS, H3_FALLBACKS, H3_IMAGE_FALLBACKS, HUNYUAN3D_FALLBACKS, LTX_FALLBACKS, MIN_CPU, SEEDVR2_FALLBACKS  # noqa: E402

IDLE = int(os.environ.get("AISTUDIO_IDLE", "120"))
# GPU containers per media model: up to this many of one model's jobs run at once, each on its own GPU (the app sends
# that many together and shows the extra model loads in its cost sheet). The LLMs keep one each.
GPU_CONTAINERS = int(os.environ.get("AISTUDIO_GPU_CONTAINERS", "4"))
GPU_WAN = os.environ.get("AISTUDIO_GPU_WAN", "H100")
GPU_FLUX = os.environ.get("AISTUDIO_GPU_FLUX", "L40S")
GPU_AUDIO = os.environ.get("AISTUDIO_GPU_AUDIO", "L40S")
GPU_H3 = os.environ.get("AISTUDIO_GPU_H3", "B200")
# Every part resident: a B200 for H3, an H200 for LTX (fallbacks only when set, and then they swap).
GPU_H3_FALLBACK = os.environ.get("AISTUDIO_GPU_H3_FALLBACK", "")
H3_GPUS = [GPU_H3, *H3_FALLBACKS]
GPU_LTX = os.environ.get("AISTUDIO_GPU_LTX", "B200")
GPU_LTX_FALLBACK = os.environ.get("AISTUDIO_GPU_LTX_FALLBACK", "")
LTX_GPUS = [GPU_LTX, *LTX_FALLBACKS]
# MiniMax H3 Image keeps all its weights on one GPU: a B200 (fallbacks only when set, and then it swaps).
GPU_H3_IMAGE = os.environ.get("AISTUDIO_GPU_H3_IMAGE", "B200")
GPU_H3_IMAGE_FALLBACK = os.environ.get("AISTUDIO_GPU_H3_IMAGE_FALLBACK", "")
H3_IMAGE_GPUS = [GPU_H3_IMAGE, *H3_IMAGE_FALLBACKS]
# Wan-Animate-2 keeps its weights and each segment's reference cache on one GPU: an H200, else a B200.
GPU_ANIMATE2 = os.environ.get("AISTUDIO_GPU_ANIMATE2", "H200")
GPU_ANIMATE2_FALLBACK = os.environ.get("AISTUDIO_GPU_ANIMATE2_FALLBACK", "B200")
ANIMATE2_GPUS = [GPU_ANIMATE2, *ANIMATE2_FALLBACKS]
# Wan-Animate v1 (replacement): an H100, an H200 when none is free.
GPU_ANIMATE_REPLACE_FALLBACK = os.environ.get("AISTUDIO_GPU_ANIMATE_REPLACE_FALLBACK", "H200")
ANIMATE_REPLACE_GPUS = [GPU_WAN, *ANIMATE_REPLACE_FALLBACKS]
GPU_QWEN = os.environ.get("AISTUDIO_GPU_QWEN", "H100")
GPU_SD = os.environ.get("AISTUDIO_GPU_SD", "L40S")
GPU_SD35 = os.environ.get("AISTUDIO_GPU_SD35", "H100")
GPU_ANIMA = os.environ.get("AISTUDIO_GPU_ANIMA", "L40S")
GPU_CHROMA = os.environ.get("AISTUDIO_GPU_CHROMA", "H100")
GPU_AVATAR = os.environ.get("AISTUDIO_GPU_AVATAR", "H100")
GPU_HUNYUAN3D = os.environ.get("AISTUDIO_GPU_HUNYUAN3D", "L40S")
# Hunyuan3D: an H100 when no L40S is free (its CUDA extensions are built for 8.0–9.0).
GPU_HUNYUAN3D_FALLBACK = os.environ.get("AISTUDIO_GPU_HUNYUAN3D_FALLBACK", "H100")
HUNYUAN3D_GPUS = [GPU_HUNYUAN3D, *HUNYUAN3D_FALLBACKS]
GPU_MV_ADAPTER = os.environ.get("AISTUDIO_GPU_MV_ADAPTER", "L40S")
# SeedVR2: an H200 when no H100 is free (the same weights, more room).
GPU_SEEDVR2 = os.environ.get("AISTUDIO_GPU_SEEDVR2", "H100")
GPU_SEEDVR2_FALLBACK = os.environ.get("AISTUDIO_GPU_SEEDVR2_FALLBACK", "H200")
SEEDVR2_GPUS = [GPU_SEEDVR2, *SEEDVR2_FALLBACKS]
MODELS = Path("/models")
UPLOADS = Path("/uploads")
UPLOADS_GB = float(os.environ.get("AISTUDIO_UPLOADS_GB", "50"))
LLM_IDLE = int(os.environ.get("AISTUDIO_LLM_IDLE", "180"))
VLLM_VERSION = os.environ.get("AISTUDIO_VLLM", "0.33.0")
FLASHINFER_VERSION = os.environ.get("AISTUDIO_FLASHINFER", "0.7.2.post1")  # the one vLLM 0.33.0 depends on
FLASHINFER_CUDA = os.environ.get("AISTUDIO_FLASHINFER_CUDA", "cu129")  # matches the CUDA 12.9 base image
LLM_BOOT_TIMEOUT = int(os.environ.get("AISTUDIO_LLM_BOOT_TIMEOUT", "1800"))  # a start that takes longer is given up
CUDA_BASE = os.environ.get("AISTUDIO_CUDA_IMAGE", "nvidia/cuda:12.9.1-devel-ubuntu24.04")
# vLLM's own image for Qwen4 (qwen4_moe: Qwen4-35B-A3B and its fine-tunes), which the pinned vLLM release doesn't
# know yet: the "qwen4" tag of 2026-12-04, pinned by its amd64 digest (Modal keeps whatever a moving tag first pulled).
QWEN4_VLLM_IMAGE = os.environ.get(
    "AISTUDIO_QWEN4_VLLM_IMAGE",
    "vllm/vllm-openai@sha256:5db74326d369be645e368454e81e0fd46e5bc0b383996254838bd776ebcd88ae")
# Pinned: Modal keeps an image built from a moving tag, so "server-cuda" would stay whatever build it first pulled.
# b12407 (2026-11-15) drafts with a GGUF's MTP layers (--spec-type draft-mtp).
LLAMA_IMAGE = os.environ.get("AISTUDIO_LLAMA_IMAGE", "ghcr.io/ggml-org/llama.cpp:server-cuda-b12407")
# Edge0's engine (edge0-strata, github.com/Edge0-AI/Edge0) for Edge0 strata packs: built from a pinned commit with
# the llama.cpp (ggml) commit its EDGE0.md names (the archive's SHA-256 computed here; the doc records none), for
# A100, L40S, H100/H200 and B200. Its default NVFP4 path (w4a8)
# runs on all of them; only the optional w4a4 one needs an RTX-class Blackwell card.
EDGE0_COMMIT = os.environ.get("AISTUDIO_EDGE0_COMMIT", "7b60076641ccd4adeec8b9a41874a24c477fec02")
EDGE0_GGML = "3cf03257f219afbe7334045ff7c6a06ac68c627d"
EDGE0_GGML_SHA256 = "c076d7534afa0e5d0ec2a0d425b11e791c16f3de0d727221aea071cef156a280"
EDGE0_CUDA_ARCHS = os.environ.get("AISTUDIO_EDGE0_CUDA_ARCHS", "80-real;89-real;90-real;100-real")
EDGE0_CUDA_IMAGE = os.environ.get("AISTUDIO_EDGE0_CUDA_IMAGE", "nvidia/cuda:13.0.3-devel-ubuntu24.04")


def _secret_if_exists(name: str) -> str:
    """The secret's name when it exists in the workspace (checked when deploying), else "" (deploy without it).
    Inside the containers the choice made at deploy time comes back through the environment."""
    if not name or not modal.is_local():
        return name
    try:
        modal.Secret.from_name(name).hydrate()
        return name
    except Exception:  # noqa: BLE001 — not created (yet)
        return ""


# Logins for LoRA links the front desk downloads: HF_TOKEN (gated repos), CIVITAI_TOKEN (most Civitai files).
HF_SECRET = _secret_if_exists(os.environ.get("AISTUDIO_HF_SECRET", "huggingface"))
CIVITAI_SECRET = _secret_if_exists(os.environ.get("AISTUDIO_CIVITAI_SECRET", "civitai"))

app = modal.App("aistudio-gpu")
volume = modal.Volume.from_name("aistudio-gpu-models", create_if_missing=True)
uploads = modal.Volume.from_name("aistudio-gpu-uploads", create_if_missing=True)
# Language models can live on their own Volume (AISTUDIO_LLM_VOLUME, a v2 Volume: higher read throughput than the
# models Volume, which is v1), mounted at /llm-models; unset, they stay under /models/llm.
LLM_VOLUME = os.environ.get("AISTUDIO_LLM_VOLUME", "")
LLM_ROOT = Path("/llm-models") if LLM_VOLUME else MODELS
llm_volume = (modal.Volume.from_name(LLM_VOLUME, version=2, create_if_missing=True) if LLM_VOLUME else volume)
LLM_VOLUMES = {MODELS: volume, LLM_ROOT: llm_volume} if LLM_VOLUME else {MODELS: volume}
events = modal.Queue.from_name("aistudio-gpu-events", create_if_missing=True)
cancels = modal.Dict.from_name("aistudio-gpu-cancels", create_if_missing=True)
# Fine-tune imports in progress ("family/id" → state), written by `import_model`, read by the front desk.
imports = modal.Dict.from_name("aistudio-gpu-imports", create_if_missing=True)
# LLM engines (id → {state, phase, progress, started, beat, gpu, count, …}), written by the LLM containers.
llm_state = modal.Dict.from_name("aistudio-gpu-llm", create_if_missing=True)
# LLM installs in progress (id → state; "id:cancel" → True), written by `import_llm`.
llm_installs = modal.Dict.from_name("aistudio-gpu-llm-installs", create_if_missing=True)

# LLM Mac copies in progress (id → state; "id:cancel" → True), written by `gguf_copy_llm`.
llm_ggufs = modal.Dict.from_name("aistudio-gpu-llm-ggufs", create_if_missing=True)

SERVER_DEPS = ["fastapi==0.162.2", "httpx==0.28.1", "numpy==2.5.4", "pillow", "imageio-ffmpeg"]
TORCH_DEPS = ["torch==2.15.0", "diffusers==0.42.1", "transformers==5.22.2", "accelerate==1.15.0", "peft==0.21.2",
              "sentencepiece", "ftfy", "safetensors", "huggingface_hub"]
# Also inside the containers, so the module defines the same things there as here.
env = {"AISTUDIO_GPU_WAN": GPU_WAN, "AISTUDIO_GPU_FLUX": GPU_FLUX, "AISTUDIO_GPU_AUDIO": GPU_AUDIO,
       "AISTUDIO_GPU_QWEN": GPU_QWEN, "AISTUDIO_GPU_SD": GPU_SD, "AISTUDIO_GPU_SD35": GPU_SD35, "AISTUDIO_GPU_ANIMA": GPU_ANIMA, "AISTUDIO_GPU_CHROMA": GPU_CHROMA, "AISTUDIO_GPU_AVATAR": GPU_AVATAR, "AISTUDIO_GPU_HUNYUAN3D": GPU_HUNYUAN3D, "AISTUDIO_GPU_HUNYUAN3D_FALLBACK": GPU_HUNYUAN3D_FALLBACK, "AISTUDIO_GPU_MV_ADAPTER": GPU_MV_ADAPTER, "AISTUDIO_GPU_SEEDVR2": GPU_SEEDVR2, "AISTUDIO_GPU_SEEDVR2_FALLBACK": GPU_SEEDVR2_FALLBACK, "AISTUDIO_GPU_H3": GPU_H3, "AISTUDIO_GPU_H3_FALLBACK": GPU_H3_FALLBACK,
       "AISTUDIO_GPU_LTX": GPU_LTX, "AISTUDIO_GPU_LTX_FALLBACK": GPU_LTX_FALLBACK,
       "AISTUDIO_GPU_H3_IMAGE": GPU_H3_IMAGE, "AISTUDIO_GPU_H3_IMAGE_FALLBACK": GPU_H3_IMAGE_FALLBACK,
       "AISTUDIO_GPU_ANIMATE2": GPU_ANIMATE2, "AISTUDIO_GPU_ANIMATE2_FALLBACK": GPU_ANIMATE2_FALLBACK,
       "AISTUDIO_GPU_ANIMATE_REPLACE_FALLBACK": GPU_ANIMATE_REPLACE_FALLBACK,
       "AISTUDIO_IDLE": str(IDLE), "AISTUDIO_UPLOADS_GB": str(UPLOADS_GB), "AISTUDIO_HF_SECRET": HF_SECRET,
       "AISTUDIO_CIVITAI_SECRET": CIVITAI_SECRET, "HF_HUB_DISABLE_TELEMETRY": "1", "HF_HUB_OFFLINE": "1",
       "AISTUDIO_LLM_IDLE": str(LLM_IDLE), "AISTUDIO_VLLM": VLLM_VERSION,
       "AISTUDIO_LLM_MAX_GPUS": os.environ.get("AISTUDIO_LLM_MAX_GPUS", "8"), "AISTUDIO_LLM_VOLUME": LLM_VOLUME,
       # fp8 weights (tasks/fp8.py) for the biggest models, or bf16; and diffusers reading a model's shards in
       # parallel (≈ 2× the models Volume's read speed of one file at a time, measured 2026-11-28).
       **{f"AISTUDIO_PRECISION_{k}": os.environ.get(f"AISTUDIO_PRECISION_{k}", default)
          for k, default in (("H3", "fp8"), ("H3_IMAGE", "fp8"), ("LTX", "fp4"), ("LONGCAT", "fp8"))},
       "HF_ENABLE_PARALLEL_LOADING": os.environ.get("HF_ENABLE_PARALLEL_LOADING", "yes"),
       "AISTUDIO_PROFILE": os.environ.get("AISTUDIO_PROFILE", "0"),
       "AISTUDIO_CUDA_GRAPHS": os.environ.get("AISTUDIO_CUDA_GRAPHS", "1")}

front_image = (modal.Image.debian_slim(python_version="3.12").uv_pip_install(*SERVER_DEPS).env(env)
               .add_local_python_source("aistudio_gpu"))
# Downloads LLMs onto the volume (no torch needed).
llm_import_image = (modal.Image.debian_slim(python_version="3.12").uv_pip_install(*SERVER_DEPS, "huggingface_hub")
                    .env(env).add_local_python_source("aistudio_gpu"))
# "Make Mac copy": llama.cpp (CPU build of llama-quantize, the converter's Python requirements) for llm/gguf_copy.py.
# The commit is the one of scripts/build-llama.sh (llm/gguf_copy.py keeps the same pin; duplicated: importing it needs
# the aistudio_gpu package, which this module already imports, but the image is defined before the app code runs).
LLAMA_SHA = "8b8de44c287ae2390adbb7a6d7e251f514602c43"
gguf_image = (modal.Image.debian_slim(python_version="3.12").apt_install("build-essential", "cmake", "curl")
              .run_commands(
                  f"mkdir -p /llama && curl -sSL https://codeload.github.com/ggml-org/llama.cpp/tar.gz/{LLAMA_SHA}"
                  " | tar xz --strip-components 1 -C /llama",
                  "cd /llama && cmake -B build -DGGML_NATIVE=OFF -DLLAMA_CURL=OFF -DBUILD_SHARED_LIBS=OFF"
                  " -DCMAKE_BUILD_TYPE=Release && cmake --build build -j 16 --target llama-quantize",
                  "pip install -r /llama/requirements/requirements-convert_hf_to_gguf.txt huggingface_hub",
                  "pip install -e /llama/gguf-py")
              .env({**env, "AISTUDIO_LLAMA_DIR": "/llama", "HF_HUB_OFFLINE": "0"})
              .add_local_python_source("aistudio_gpu"))
# llm-compressor, for the NVFP4 versions of installed LLMs (llm/quantize.py); it pins its own torch and transformers.
# fla-core: the fast kernels for Qwen3.5/3.8's linear-attention layers during calibration; torchvision: Qwen-VL's
# processors.
LLMCOMPRESSOR = os.environ.get("AISTUDIO_LLMCOMPRESSOR", "0.15.0")
quant_image = (modal.Image.debian_slim(python_version="3.12")
               .uv_pip_install(f"llmcompressor=={LLMCOMPRESSOR}", "httpx==0.28.1", "fla-core", "torchvision")
               # online, unlike the workers: the calibration set (mlabonne/open-perfectblend) comes from the Hub
               .env({**env, "HF_HUB_OFFLINE": "0", "HF_DATASETS_OFFLINE": "0"}).add_local_python_source("aistudio_gpu"))
# llama.cpp's server for GGUF models (its CUDA build; the binary lives in /app).
llama_image = (modal.Image.from_registry(LLAMA_IMAGE, add_python="3.12").entrypoint([])
               .uv_pip_install("httpx").env({**env, "PATH": "/app:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                                             "LD_LIBRARY_PATH": "/app"})
               .add_local_python_source("aistudio_gpu"))
# Edge0's engine: /opt/edge0/edge0-strata/build/strata and the Python (.venv) that runs its OpenAI server.
edge0_image = (modal.Image.from_registry(EDGE0_CUDA_IMAGE, add_python="3.12").entrypoint([])
               .apt_install("git", "cmake", "ninja-build", "curl", "ca-certificates", "build-essential")
               .uv_pip_install("httpx", "uv")
               .run_commands(
                   "git init -q /opt/edge0 && cd /opt/edge0 && git remote add origin https://github.com/Edge0-AI/Edge0.git"
                   f" && git fetch -q --depth 1 origin {EDGE0_COMMIT} && git checkout -q FETCH_HEAD",
                   "cd /opt/edge0/edge0-strata && mkdir -p third_party/llama.cpp"
                   f" && curl -fsSL -o /tmp/ggml.tar.gz https://github.com/ggml-org/llama.cpp/archive/{EDGE0_GGML}.tar.gz"
                   f" && echo '{EDGE0_GGML_SHA256}  /tmp/ggml.tar.gz' | sha256sum -c -"
                   " && tar -xzf /tmp/ggml.tar.gz --strip-components=1 -C third_party/llama.cpp && rm /tmp/ggml.tar.gz",
                   "cd /opt/edge0/edge0-strata && cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release"
                   f" -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc '-DCMAKE_CUDA_ARCHITECTURES={EDGE0_CUDA_ARCHS}'"
                   " -DSTRATA_ENABLE_CUDA=ON -DSTRATA_GGML_DIR=/opt/edge0/edge0-strata/third_party/llama.cpp"
                   " && cmake --build build --target strata",
                   "cd /opt/edge0/edge0-strata && uv venv -q --python \"$(command -v python3.12 || command -v python3)\" .venv"
                   " && uv pip install -q --python .venv/bin/python -r requirements.txt")
               .env({**env, "AISTUDIO_EDGE0_DIR": "/opt/edge0/edge0-strata"})
               .add_local_python_source("aistudio_gpu"))
# vLLM's OpenAI server (with Run:ai's streamer, the optional fast loader); its compile, Triton and CUDA-graph caches
# live on the models volume, so restarts reuse them.
# FlashInfer's prebuilt kernels: without them vLLM builds FlashInfer's MoE and all-reduce kernels on the container's
# CPUs at every first start (over 25 min for Qwen3.8-Flash-Next on 8 CPUs). The version must match the
# flashinfer-python that vLLM pulls in, and the CUDA tag the base image.
vllm_base = (modal.Image.from_registry(CUDA_BASE, add_python="3.12").entrypoint([])
             .uv_pip_install(f"vllm[runai]=={VLLM_VERSION}", "httpx")
             .uv_pip_install(f"flashinfer-cubin=={FLASHINFER_VERSION}", extra_index_url="https://flashinfer.ai/whl")
             .uv_pip_install(f"flashinfer-jit-cache=={FLASHINFER_VERSION}",
                             extra_index_url=f"https://flashinfer.ai/whl/{FLASHINFER_CUDA}")
             .env({**env, "VLLM_CACHE_ROOT": f"{LLM_ROOT}/llm/.cache/vllm",
                   "TORCHINDUCTOR_CACHE_DIR": f"{LLM_ROOT}/llm/.cache/inductor",
                   "TRITON_CACHE_DIR": f"{LLM_ROOT}/llm/.cache/triton",
                   "FLASHINFER_WORKSPACE_BASE": f"{LLM_ROOT}/llm/.cache/flashinfer",
                   # TileLang's kernels and CuTe DSL's (which caches under XDG_CACHE_HOME) were compiled again at every
                   # start into the container's home folder: ≈2 min of DeepSeek V4.1's warm-up on a B200.
                   "TILELANG_CACHE_DIR": f"{LLM_ROOT}/llm/.cache/tilelang",
                   "XDG_CACHE_HOME": f"{LLM_ROOT}/llm/.cache/xdg",
                   # vLLM's CUDA 13 wheels bring NVRTC 13 (nvidia-cuda-nvrtc). Its builtins library sits beside them,
                   # off the loader's path, and the kernels some models compile at load time need it: DeepSeek V4.1's
                   # FP8 weight repacking (humming) failed with "failed to open libnvrtc-builtins.so.13.0". CUDA 12
                   # and 13 libraries have different names, so both folders can be on the path.
                   "LD_LIBRARY_PATH": "/usr/local/cuda/lib64:/usr/local/lib/python3.12/site-packages/nvidia/cu13/lib"})
             # AIStudio's vLLM plugin: the aistudio_processed load format (weights saved after vLLM's processing).
             .add_local_dir(Path(__file__).parent / "vllm_plugin", "/opt/aistudio_vllm_plugin", copy=True)
             .run_commands("python -m pip install --no-deps --no-build-isolation /opt/aistudio_vllm_plugin"))
vllm_image = vllm_base.add_local_python_source("aistudio_gpu")
# vLLM's Qwen4 image as published, with the same cache folders on the Volume. AIStudio's loader plugin isn't in it (fast
# start and GPU snapshots are refused for these models: store.patch). Modal can't tell the image's Python version,
# so it brings its own (/usr/local/bin/python3) for the container code; the vllm command keeps the image's
# (/usr/bin/python3, its shebang), where vLLM is installed.
vllm_qwen4_image = (modal.Image.from_registry(QWEN4_VLLM_IMAGE, add_python="3.12").entrypoint([])
                    .uv_pip_install("httpx==0.28.1")
                    .env({**env, "VLLM_CACHE_ROOT": f"{LLM_ROOT}/llm/.cache/vllm-qwen4",
                          "TORCHINDUCTOR_CACHE_DIR": f"{LLM_ROOT}/llm/.cache/inductor-qwen4",
                          "TRITON_CACHE_DIR": f"{LLM_ROOT}/llm/.cache/triton-qwen4",
                          "FLASHINFER_WORKSPACE_BASE": f"{LLM_ROOT}/llm/.cache/flashinfer-qwen4",
                          "TILELANG_CACHE_DIR": f"{LLM_ROOT}/llm/.cache/tilelang-qwen4",
                          "XDG_CACHE_HOME": f"{LLM_ROOT}/llm/.cache/xdg-qwen4"})
                    .add_local_python_source("aistudio_gpu"))
# The same, for GPU memory snapshots: sleep/wake endpoints on, and inductor compiling in one thread (Modal's advice
# for snapshots that include torch.compile). Local code goes last: Modal refuses build steps after it.
vllm_snap_image = (vllm_base.env({"VLLM_SERVER_DEV_MODE": "1", "TORCHINDUCTOR_COMPILE_THREADS": "1"})
                   .add_local_python_source("aistudio_gpu"))
gpu_image = (modal.Image.debian_slim(python_version="3.12").uv_pip_install(*SERVER_DEPS, *TORCH_DEPS).env(env)
             .add_local_python_source("aistudio_gpu"))
# Qwen-Image-Edit's processor (transformers' Qwen2-VL image and video processors) needs torchvision, and so does
# diffusers' Cosmos transformer (Anima: it resizes the padding mask); only those workers get it, so the other GPU
# images stay as they are.
TORCHVISION = "torchvision==0.29.2"
edit_image = (modal.Image.debian_slim(python_version="3.12").uv_pip_install(*SERVER_DEPS, *TORCH_DEPS, TORCHVISION)
              .env(env).add_local_python_source("aistudio_gpu"))
# Fine-tune imports also read GGUF files (Wan 2.2 checkpoints from ComfyUI-GGUF), with the gguf package.
GGUF = "gguf==0.17.1"
import_image = (modal.Image.debian_slim(python_version="3.12").uv_pip_install(*SERVER_DEPS, *TORCH_DEPS, GGUF)
                .env(env).add_local_python_source("aistudio_gpu"))

# ACE-Step 1.5's own code at a pinned commit, with the versions its uv.lock pins (torch 2.10 + CUDA 12.8, transformers
# 4.57) and its bundled nano-vllm for the planner; flash-attn from the prebuilt wheel its lock file names (py3.11).
ACESTEP_COMMIT = "ca1e85fe9430179831e6bc6be790c332190a3866"
FLASH_ATTN = ("https://github.com/mjun0812/flash-attention-prebuild-wheels/releases/download/v0.7.12/"
              "flash_attn-2.8.3+cu128torch2.10-cp311-cp311-linux_x86_64.whl")
music_image = (
    modal.Image.debian_slim(python_version="3.11")
    .apt_install("git", "ffmpeg", "libsndfile1")
    .run_commands("git init -q /opt/acestep && cd /opt/acestep && git remote add origin "
                  f"https://github.com/ace-step/ACE-Step-1.5 && git fetch -q --depth 1 origin {ACESTEP_COMMIT} && "
                  "git checkout -q FETCH_HEAD")
    .uv_pip_install("torch==2.10.0", "torchaudio==2.10.0", "torchvision==0.25.0",
                    index_url="https://download.pytorch.org/whl/cu128")
    .uv_pip_install("transformers==4.57.6", "diffusers==0.37.1", "accelerate==1.12.0", "safetensors==0.7.0",
                    "vector-quantize-pytorch==1.27.20", "torchao==0.15.0", "numba==0.63.1", "numpy==2.3.5",
                    "scipy==1.17.0", "soundfile==0.13.1", "loguru==0.7.3", "einops==0.8.2", "peft==0.18.1",
                    "modelscope==1.34.0", "xxhash==3.6.0", "pytorch-wavelets==1.3.0", "pywavelets==1.9.0",
                    "toml==0.10.2", "diskcache==5.6.3", "pyyaml", "tqdm", "huggingface_hub", FLASH_ATTN,
                    "fastapi==0.162.2", "pillow", "imageio-ffmpeg")
    .run_commands("uv pip install --system --no-deps /opt/acestep/acestep/third_parts/nano-vllm")
    .env({**env, "PYTHONPATH": "/opt/acestep", "ACESTEP_CHECKPOINTS_DIR": f"{MODELS}/ace-step-xl/checkpoints"})
    .add_local_python_source("aistudio_gpu"))

# Qwen3-TTS: its package pins transformers 4.57.3; installed without its demo UI (gradio).
speech_base = (
    modal.Image.debian_slim(python_version="3.12")
    .apt_install("sox", "libsndfile1", "ffmpeg")
    .uv_pip_install("torch==2.10.0", "torchaudio==2.10.0", "transformers==4.57.3", "accelerate==1.12.0", "librosa",
                    "soundfile", "sox", "onnxruntime", "einops", "huggingface_hub", "safetensors",
                    "fastapi==0.162.2", "numpy", "pillow", "imageio-ffmpeg")
    .uv_pip_install("qwen-tts==0.1.1", extra_options="--no-deps"))
speech_image = speech_base.env(env).add_local_python_source("aistudio_gpu")

# Breeze TTS 2's inference code at a pinned commit, on the same packages: it pins qwen-tts 0.1.1 and transformers 4.57.3
# too (and torch 2.9.1; it runs eagerly, which 2.10 does as well). Its `breeze_infer` and `models` packages sit at the
# repo's root, hence the PYTHONPATH.
BREEZE_COMMIT = "daa6cb2efe5471f09369229f322d20bb956cb3c3"
breeze_image = (
    speech_base
    .apt_install("git")
    .run_commands("git init -q /opt/breeze && cd /opt/breeze && git remote add origin "
                  f"https://github.com/breezeblue-ai/breeze-tts && git fetch -q --depth 1 origin {BREEZE_COMMIT} "
                  "&& git checkout -q FETCH_HEAD")
    .env({**env, "PYTHONPATH": "/opt/breeze"})
    .add_local_python_source("aistudio_gpu"))


# Wan 2.2's official code (S2V is not in diffusers) at a pinned commit, with its requirements.txt versions for torch
# 2.8 (CUDA 12.8) and transformers 4.51.3 (its last supported), and flash-attn from a prebuilt wheel for that torch:
# the repo's attention is written for it (variable-length sequences with padding masks); without it the worker falls
# back to PyTorch's SDPA, which ignores those masks. No dashscope. `import wan` also loads the repo's Animate model, so
# peft, scipy and regex come too; numpy stays below 2, as the repo requires.
WAN22_COMMIT = "1ea34ff48f87168174e12956e200b1d908b1c5ff"
FLASH_ATTN_TORCH28 = ("https://github.com/mjun0812/flash-attention-prebuild-wheels/releases/download/v0.7.16/"
                      "flash_attn-2.8.3+cu128torch2.8-cp311-cp311-linux_x86_64.whl")
s2v_base = (
    modal.Image.debian_slim(python_version="3.11")
    .apt_install("git", "ffmpeg", "libsndfile1")
    .run_commands("git init -q /opt/wan22 && cd /opt/wan22 && git remote add origin "
                  f"https://github.com/Wan-Video/Wan2.2 && git fetch -q --depth 1 origin {WAN22_COMMIT} && "
                  "git checkout -q FETCH_HEAD")
    .uv_pip_install("torch==2.8.0", "torchvision==0.23.0", "torchaudio==2.8.0",
                    index_url="https://download.pytorch.org/whl/cu128")
    .uv_pip_install("transformers==4.51.3", "tokenizers==0.21.4", "diffusers==0.35.1", "accelerate==1.10.1",
                    "numpy==1.26.4", "opencv-python-headless==4.11.0.86", "easydict==1.13", "ftfy==6.3.1",
                    "einops==0.8.1", "librosa==0.11.0", "soundfile==0.13.1", "decord==0.6.0", "safetensors==0.6.2",
                    "peft==0.17.1", "scipy", "regex", "tqdm", "imageio", "imageio-ffmpeg", "huggingface_hub<1.0",
                    "fastapi==0.162.2", "pillow", "httpx==0.28.1", FLASH_ATTN_TORCH28)
    .env({**env, "PYTHONPATH": "/opt/wan22"}))
s2v_image = s2v_base.add_local_python_source("aistudio_gpu")

# Wan-Animate v1's replacement mode: the S2V image (the same official repo and commit) plus what the repo's
# preprocessing imports (requirements_animate.txt): onnxruntime for the YOLO and ViTPose trackers, SAM2 at the repo's
# commit from source on the path (its setup builds a CUDA extension the image can't; the video predictor runs without
# it), moviepy 1 (it writes its videos with moviepy.editor), loguru, matplotlib, pandas, SAM2's hydra and iopath.
SAM2_COMMIT = "0e78a118995e66bb27d78518c4bd9a3e95b4e266"
animate_image = (
    s2v_base
    .uv_pip_install("onnxruntime-gpu==1.22.0", "moviepy==1.0.3", "loguru==0.7.3", "matplotlib==3.10.3",
                    "pandas==2.3.1", "hydra-core==1.3.2", "omegaconf==2.3.0", "iopath==0.1.10")
    .run_commands("git init -q /opt/sam2 && cd /opt/sam2 && git remote add origin "
                  f"https://github.com/facebookresearch/sam2 && git fetch -q --depth 1 origin {SAM2_COMMIT} && "
                  "git checkout -q FETCH_HEAD")
    .env({"PYTHONPATH": "/opt/wan22:/opt/sam2"})
    .add_local_python_source("aistudio_gpu"))


# LongCat-Video-Avatar 1.6: the official repo at a pinned commit with its requirements.txt pins (torch 2.6 + CUDA
# 12.4, transformers 4.41, diffusers 0.35.1) and the parts of requirements_avatar.txt the avatar pipeline imports
# (librosa, pyloudnorm, scipy; not its vocal separator, Triton client or OpenAI SDK). flash-attn is the official
# prebuilt wheel for that torch (the repo's config turns FlashAttention-2 on). Python 3.11, not the repo's 3.10:
# Modal's image builder no longer has 3.10 (InfiniteTalk's image too).
LONGCAT_COMMIT = "58eb336edc5c8c63389838727e40b8c18434e54e"
FLASH_ATTN_TORCH26 = ("https://github.com/Dao-AILab/flash-attention/releases/download/v2.7.4.post1/"
                      "flash_attn-2.7.4.post1+cu12torch2.6cxx11abiFALSE-cp311-cp311-linux_x86_64.whl")
avatar_image = (
    modal.Image.debian_slim(python_version="3.11")
    .apt_install("git", "ffmpeg", "libsndfile1")
    .run_commands("git init -q /opt/longcat && cd /opt/longcat && git remote add origin "
                  f"https://github.com/meituan-longcat/LongCat-Video && git fetch -q --depth 1 origin {LONGCAT_COMMIT} "
                  "&& git checkout -q FETCH_HEAD")
    .uv_pip_install("torch==2.6.0", "torchvision==0.21.0", "torchaudio==2.6.0",
                    index_url="https://download.pytorch.org/whl/cu124")
    .uv_pip_install("numpy==1.26.4", "transformers==4.41.0", "loguru==0.7.2", "diffusers==0.35.1", "einops==0.8.0",
                    "ftfy==6.2.0", "psutil==6.0.0", "av==12.0.0", "opencv-python-headless==4.9.0.80",
                    "imageio==2.37.0", "imageio-ffmpeg==0.6.0", "scipy==1.15.3", "soundfile==0.13.1",
                    "soxr==0.5.0.post1", "librosa==0.11.0", "pyloudnorm==0.1.1", "accelerate==1.1.1",
                    "safetensors==0.4.5", "sentencepiece==0.2.0", "protobuf<5", "huggingface_hub<1.0",
                    "fastapi==0.162.2", "pillow", "httpx==0.28.1", FLASH_ATTN_TORCH26)
    .env({**env, "PYTHONPATH": "/opt/longcat"})
    .add_local_python_source("aistudio_gpu"))

# InfiniteTalk: the official repo at a pinned commit with its README's torch 2.4.1 + CUDA 12.1, xformers 0.0.28 and
# flash-attn 2.7.4.post1 (the official wheel), and its requirements.txt at their lowest supported versions; not
# gradio, dashscope or the Kokoro TTS demo (misaki), which its pipeline never imports.
INFINITETALK_COMMIT = "50aa0a94184315407a991ae804d9b58d6d311ba8"
FLASH_ATTN_TORCH24 = ("https://github.com/Dao-AILab/flash-attention/releases/download/v2.7.4.post1/"
                      "flash_attn-2.7.4.post1+cu12torch2.4cxx11abiFALSE-cp311-cp311-linux_x86_64.whl")
infinitetalk_image = (
    modal.Image.debian_slim(python_version="3.11")
    .apt_install("git", "ffmpeg", "libsndfile1")
    .run_commands("git init -q /opt/infinitetalk && cd /opt/infinitetalk && git remote add origin "
                  f"https://github.com/MeiGen-AI/InfiniteTalk && git fetch -q --depth 1 origin {INFINITETALK_COMMIT} "
                  "&& git checkout -q FETCH_HEAD "
                  # An unused import of inspect.ArgSpec, which Python 3.11 removed (the repo targets 3.10).
                  "&& sed -i '/^from inspect import ArgSpec$/d' wan/multitalk.py "
                  "&& ! grep -n ArgSpec wan/multitalk.py")
    .uv_pip_install("torch==2.4.1", "torchvision==0.19.1", "torchaudio==2.4.1", "xformers==0.0.28",
                    index_url="https://download.pytorch.org/whl/cu121")
    .uv_pip_install("numpy==1.26.4", "opencv-python-headless==4.9.0.80", "diffusers==0.33.1", "transformers==4.49.0",
                    "tokenizers==0.21.0", "accelerate==1.1.1", "tqdm", "imageio", "imageio-ffmpeg", "easydict",
                    "ftfy", "scikit-image", "loguru", "xfuser==0.4.1", "pyloudnorm", "optimum-quanto==0.2.6",
                    "scenedetect", "moviepy==1.0.3", "decord==0.6.0", "librosa==0.10.2.post1", "soundfile", "einops",
                    "safetensors", "sentencepiece", "huggingface_hub<1.0", "fastapi==0.162.2", "pillow",
                    "httpx==0.28.1", FLASH_ATTN_TORCH24)  # diffusers 0.33+: wan/multitalk.py needs no_init_weights
    .env({**env, "PYTHONPATH": "/opt/infinitetalk"})
    # Import everything the worker does, so a missing name fails the build rather than a GPU container. The repo (and
    # xfuser) touch CUDA on import, so this one cached step runs on a small GPU.
    .run_commands("cd /opt/infinitetalk && python -c 'import wan, wan.configs, src.audio_analysis.wav2vec2'",
                  gpu="T4")
    .add_local_python_source("aistudio_gpu"))


# Hunyuan3D 2.1: the official repo at a pinned commit on CUDA 12.4's devel image (nvcc builds its rasterizer for Ampere,
# Ada and Hopper without a GPU), with its requirements.txt pins (torch 2.5.1, diffusers 0.30.0, transformers 4.46.0)
# minus the demo's web server, Blender (mesh3d writes the GLB), deepspeed and the training tools; usd-core for the USDZ.
# basicsr and realesrgan import torch in their setup.py, so they install without build isolation. Real-ESRGAN's
# weights and rembg's u2net come from their GitHub releases, checked by hash. Python 3.11 (the repo targets 3.10,
# which Modal's builder no longer has). The last step imports everything the worker does, so a missing piece fails
# the build rather than a GPU container.
HUNYUAN3D_COMMIT = "82920d643c0dc2f7bfd7255f45f62d386edfe60c"
REALESRGAN = ("https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth",
              "4fa0d38905f75ac06eb49a7951b426670021be3018265fd191d2125df9d682f1")
U2NET = ("https://github.com/danielgatis/rembg/releases/download/v0.0.0/u2net.onnx",
         "8d10d2f3bb75ae3b6d527c77944fc5e7dcd94b29809d47a739a7a728a912b491")
HY3D = "/opt/hunyuan3d"
# mesh-ops (CPU only): trimesh reads the GLB, pymeshlab reduces its faces, usd-core writes the USDZ.
# pymeshlab loads its filter plugins only when a filter runs, so the build runs a decimation (plain and textured) to
# catch a missing system library (libcom_err was one) here instead of in a job.
mesh_image = (modal.Image.debian_slim(python_version="3.12")
              .apt_install("libgl1", "libglib2.0-0", "libgomp1", "libcom-err2", "libkrb5-3", "libgssapi-krb5-2",
                           "libopengl0", "libp11-kit0")
              .uv_pip_install(*SERVER_DEPS, "trimesh==5.2.2", "pymeshlab==2025.7.post1", "usd-core==26.11")
              .run_commands("python -c \"import pymeshlab, pxr.Usd; ms = pymeshlab.MeshSet(); ms.create_sphere(subdiv=4); "
                            "ms.meshing_decimation_quadric_edge_collapse(targetfacenum=200); "
                            "ms.compute_texcoord_parametrization_triangle_trivial_per_wedge(); "
                            "ms.meshing_decimation_quadric_edge_collapse_with_texture(targetfacenum=100); "
                            "print('pymeshlab ok', ms.current_mesh().face_number())\"")
              .env(env).add_local_python_source("aistudio_gpu"))
hunyuan3d_image = (
    modal.Image.from_registry("nvidia/cuda:12.4.1-devel-ubuntu22.04", add_python="3.11").entrypoint([])
    .apt_install("git", "curl", "build-essential", "libgl1", "libglib2.0-0", "libegl1", "libgomp1")
    .run_commands(f"git init -q {HY3D} && cd {HY3D} && git remote add origin "
                  f"https://github.com/Tencent-Hunyuan/Hunyuan3D-2.1 && git fetch -q --depth 1 origin {HUNYUAN3D_COMMIT} "
                  "&& git checkout -q FETCH_HEAD")
    .uv_pip_install("torch==2.5.1", "torchvision==0.20.1", index_url="https://download.pytorch.org/whl/cu124")
    .uv_pip_install("numpy==1.24.4", "ninja==1.11.1.1", "pybind11==2.13.4", "setuptools<72", "wheel",
                    "transformers==4.46.0", "diffusers==0.30.0", "accelerate==1.1.1", "pytorch-lightning==1.9.5",
                    "huggingface-hub==0.30.2", "safetensors==0.4.4", "scipy==1.14.1", "einops==0.8.0",
                    "pandas==2.2.2", "opencv-python-headless==4.10.0.84", "imageio==2.36.0", "scikit-image==0.24.0",
                    "rembg==2.0.65", "onnxruntime==1.16.3", "trimesh==4.4.7", "pymeshlab==2022.2.post3",
                    "xatlas==0.0.9", "omegaconf==2.3.0", "pyyaml==6.0.2", "configargparse==1.7", "tqdm==4.66.5",
                    "psutil==6.0.0", "torchmetrics==1.6.0", "timm==1.0.11", "torchdiffeq==0.2.5", "usd-core==26.11",
                    "fastapi==0.162.2", "pillow", "httpx==0.28.1", "imageio-ffmpeg")
    .run_commands("python -m pip install -q --no-build-isolation basicsr==1.4.2 realesrgan==0.3.0 numpy==1.24.4")
    # Modal's added Python was built with clang, so its sysconfig would link extensions with clang++, which the CUDA
    # image doesn't have: gcc for both.
    .env({"TORCH_CUDA_ARCH_LIST": "8.0;8.6;8.9;9.0", "CC": "gcc", "CXX": "g++", "LDSHARED": "gcc -pthread -shared",
          "LDCXXSHARED": "g++ -pthread -shared"})
    .run_commands(f"cd {HY3D}/hy3dpaint/custom_rasterizer && python -m pip install -q --no-build-isolation .",
                  f"cd {HY3D}/hy3dpaint/DifferentiableRenderer && c++ -O3 -Wall -shared -std=c++11 -fPIC "
                  "$(python -m pybind11 --includes) mesh_inpaint_processor.cpp -o mesh_inpaint_processor"
                  "$(python -c 'import sysconfig; print(sysconfig.get_config_var(\"EXT_SUFFIX\"))')",
                  f"mkdir -p {HY3D}/hy3dpaint/ckpt {HY3D}/u2net",
                  f"curl -fsSL -o {HY3D}/hy3dpaint/ckpt/RealESRGAN_x4plus.pth {REALESRGAN[0]} && "
                  f"echo '{REALESRGAN[1]}  {HY3D}/hy3dpaint/ckpt/RealESRGAN_x4plus.pth' | sha256sum -c -",
                  f"curl -fsSL -o {HY3D}/u2net/u2net.onnx {U2NET[0]} && "
                  f"echo '{U2NET[1]}  {HY3D}/u2net/u2net.onnx' | sha256sum -c -")
    .env({**env, "AISTUDIO_HUNYUAN3D_REPO": HY3D, "U2NET_HOME": f"{HY3D}/u2net"})
    .run_commands(f"cd {HY3D} && python -c \"import sys, types; "
                  f"sys.path[:0] = ['{HY3D}/hy3dshape', '{HY3D}/hy3dpaint', '{HY3D}']; "
                  "sys.modules['bpy'] = types.ModuleType('bpy'); "
                  "from torchvision_fix import apply_fix; apply_fix(); "
                  "import custom_rasterizer, rembg, realesrgan, xatlas, pymeshlab, pxr.UsdUtils; "
                  "import hy3dshape.pipelines, hy3dshape.postprocessors, textureGenPipeline, utils.uvwrap_utils; "
                  "from DifferentiableRenderer import mesh_inpaint_processor\"")
    .add_local_python_source("aistudio_gpu"))

# MV-Adapter (picture to consistent views): the repo's pipeline code at a pinned commit (it has no setup.py or
# pyproject: the checkout goes on PYTHONPATH) in a plain CUDA-wheel image. Its requirements.txt is mostly for the
# texturing and demo parts (nvdiffrast, open3d, pymeshlab, cvcuda, gradio, pytorch-lightning, spandrel, controlnet_aux),
# none of which the picture-to-views pipeline imports, so only what `mvadapter.pipelines.pipeline_mvadapter_i2mv_sdxl`,
# `mvadapter.schedulers.scheduling_shift_snr` and the worker import is installed: torch, diffusers, transformers (CLIP),
# peft, accelerate, safetensors, einops. Versions are those of the repo's era (Dec 2024: diffusers 0.31 with transformers 4.46;
# its pipeline copies StableDiffusionXLPipeline and uses diffusers.models.attention_processor.Attention, which newer
# diffusers releases moved on from), and the Hunyuan3D image's torch 2.5.1 CUDA 12.4 wheels. The repo's
# `mvadapter.utils` is NOT imported (its __init__ pulls nvdiffrast): the worker vendors the camera helpers. The last
# step imports what the worker does, so a missing piece fails the build rather than a GPU container.
MV_ADAPTER_COMMIT = "4277e0018232bac82bb2c103caf0893cedb711be"
MV_ADAPTER = "/opt/mv-adapter"
mv_adapter_image = (
    modal.Image.debian_slim(python_version="3.11").apt_install("git")
    .run_commands(f"git init -q {MV_ADAPTER} && cd {MV_ADAPTER} && git remote add origin "
                  f"https://github.com/huanngzh/MV-Adapter && git fetch -q --depth 1 origin {MV_ADAPTER_COMMIT} "
                  "&& git checkout -q FETCH_HEAD")
    .uv_pip_install("torch==2.5.1", index_url="https://download.pytorch.org/whl/cu124")
    .uv_pip_install("numpy==1.26.4", "diffusers==0.31.0", "transformers==4.46.3", "accelerate==1.1.1", "peft==0.13.2",
                    "huggingface-hub==0.26.2", "safetensors==0.4.5", "einops==0.8.0", "omegaconf==2.3.0",
                    "fastapi==0.162.2", "pillow", "httpx==0.28.1", "imageio-ffmpeg")
    .env({**env, "AISTUDIO_MVADAPTER_REPO": MV_ADAPTER, "PYTHONPATH": MV_ADAPTER})
    .run_commands("python -c \"import torch, diffusers, transformers, peft, einops; "
                  "from mvadapter.pipelines.pipeline_mvadapter_i2mv_sdxl import MVAdapterI2MVSDXLPipeline; "
                  "from mvadapter.schedulers.scheduling_shift_snr import ShiftSNRScheduler; "
                  "print('mvadapter ok', diffusers.__version__, transformers.__version__)\"")
    .add_local_python_source("aistudio_gpu"))

# SeedVR2 (upscaling pictures and clips): the ComfyUI node's repo at its last code commit (v2.5.24; the commits after it
# only touch the docs), whose standalone `src` package the worker imports with the repo on PYTHONPATH. The repo's
# top-level `__init__.py` (the ComfyUI node registration) is never imported, so ComfyUI's own modules aren't needed.
# Versions are the ones of the repo's era on CUDA 12.8 wheels (its requirements.txt leaves them open): torch 2.8 with
# torchvision 0.23 (the library's transforms), diffusers and peft (its layers use diffusers' RMSNorm and timestep
# embedding), rotary_embedding_torch, omegaconf (the model configs), einops, safetensors, gguf (imported by its model
# loader even for fp16 files) and OpenCV (its alpha upscaling); numpy stays under 2.3 for OpenCV. matplotlib is in its
# requirements but nothing under `src` imports it. peft pulls in transformers, pinned to 4.56 (peft 0.17 imports
# `HybridCache`, which transformers 5 removed). The last step imports what the worker does, so a missing piece fails
# the build rather than a GPU container.
SEEDVR2_COMMIT = "4490bd1f482e026674543386bb2a4d176da245b9"
SEEDVR2 = "/opt/seedvr2"
seedvr2_image = (
    modal.Image.debian_slim(python_version="3.11").apt_install("git", "ffmpeg")
    .run_commands(f"git init -q {SEEDVR2} && cd {SEEDVR2} && git remote add origin "
                  f"https://github.com/numz/ComfyUI-SeedVR2_VideoUpscaler && git fetch -q --depth 1 origin {SEEDVR2_COMMIT} "
                  "&& git checkout -q FETCH_HEAD")
    .uv_pip_install("torch==2.8.0", "torchvision==0.23.0", index_url="https://download.pytorch.org/whl/cu128")
    .uv_pip_install("numpy==2.2.6", "diffusers==0.35.1", "peft==0.17.1", "transformers==4.56.2", "safetensors==0.7.0", "einops==0.8.0",
                    "omegaconf==2.3.0", "rotary_embedding_torch==0.8.9", "opencv-python-headless==4.12.0.88",
                    "gguf==0.17.1", "psutil", "tqdm", "pillow", "fastapi==0.162.2", "httpx==0.28.1", "imageio-ffmpeg")
    .env({**env, "AISTUDIO_SEEDVR2_REPO": SEEDVR2, "PYTHONPATH": SEEDVR2,
          "PYTORCH_CUDA_ALLOC_CONF": "expandable_segments:True"})
    .run_commands("python -c \"import torch, torchvision, diffusers, peft, einops, omegaconf, cv2, gguf, psutil, tqdm, "
                  "rotary_embedding_torch; "
                  "from src.core.generation_phases import encode_all_batches, upscale_all_batches, decode_all_batches, "
                  "postprocess_all_batches; "
                  "from src.core.generation_utils import compute_generation_info, load_text_embeddings, prepare_runner, "
                  "script_directory, setup_generation_context; "
                  "from src.optimization.memory_manager import clear_memory; "
                  "from src.utils.debug import Debug; "
                  "print('seedvr2 ok', torch.__version__, diffusers.__version__)\"")
    .add_local_python_source("aistudio_gpu"))


def _imports():
    # Captured in the memory snapshot, so a cold container skips importing torch and diffusers.
    import diffusers  # noqa: F401
    import torch  # noqa: F401

    import aistudio_gpu.modal_runner  # noqa: F401


def _music_imports():
    import torch  # noqa: F401
    from acestep import handler, inference, llm_inference  # noqa: F401

    import aistudio_gpu.modal_runner  # noqa: F401


def _s2v_imports():
    # Not `wan` itself: importing it touches CUDA (a default argument calls torch.cuda.current_device()), and the
    # snapshot is taken without a GPU. The worker imports it when it loads.
    import torch  # noqa: F401

    import aistudio_gpu.modal_runner  # noqa: F401


def _repo_imports():
    # LongCat and InfiniteTalk: torch only; their repos set up CUDA state as they load, which the GPU-less
    # snapshot can't hold. The workers import them in `load`.
    import torch  # noqa: F401

    import aistudio_gpu.modal_runner  # noqa: F401


def _speech_imports():
    import qwen_tts  # noqa: F401
    import torch  # noqa: F401

    import aistudio_gpu.modal_runner  # noqa: F401


def _breeze_imports():
    import qwen_tts  # noqa: F401
    import torch  # noqa: F401
    import transformers  # noqa: F401

    import aistudio_gpu.modal_runner  # noqa: F401


def _container(family: str) -> dict:
    """A family's memory (request, limit) and CPU from ``tasks.CONTAINERS``, which its price also counts."""
    request, limit, cpu = CONTAINERS[family]
    return {"memory": (request, limit), **({"cpu": cpu} if cpu > MIN_CPU else {})}


def _gpu_class(image=gpu_image, timeout=60 * 60, snapshot=True, **kwargs):
    return app.cls(image=image, volumes={MODELS: volume, UPLOADS: uploads}, scaledown_window=IDLE, timeout=timeout,
                   enable_memory_snapshot=snapshot, max_containers=GPU_CONTAINERS, **kwargs)


@_gpu_class(gpu=GPU_WAN, **_container("wan22-t2v"))
class WanT2V:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("wan22-t2v", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_WAN, **_container("wan22-i2v"))
class WanI2V:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("wan22-i2v", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# Four CPUs: the official sampling loop does more host-side work per step than diffusers (rope tables, syncs), and
# the wav2vec2 audio encoder runs on the CPU.
@_gpu_class(image=s2v_image, gpu=GPU_WAN, **_container("wan22-s2v"))
class WanS2V:
    @modal.enter(snap=True)
    def imports(self):
        _s2v_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("wan22-s2v", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=animate_image, gpu=ANIMATE_REPLACE_GPUS if len(ANIMATE_REPLACE_GPUS) > 1 else GPU_WAN,
            **_container("wan-animate-replace"))
class WanAnimateReplace:
    @modal.enter(snap=True)
    def imports(self):
        _s2v_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("wan-animate-replace", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# The lip-sync models: one 14–16B DiT in bf16 on an 80 GB card. Four CPUs for their host-side audio work (Whisper /
# wav2vec2 features, loudness) and the clip's re-timing.
@_gpu_class(image=avatar_image, gpu=GPU_AVATAR, **_container("longcat-avatar"))
class LongCatAvatar:
    @modal.enter(snap=True)
    def imports(self):
        _repo_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("longcat-avatar", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# Wan 2.1's fp32 checkpoint (66 GB) is read into host memory and cast to bf16 as it loads: room for that.
@_gpu_class(image=infinitetalk_image, gpu=GPU_AVATAR, **_container("infinitetalk"))
class InfiniteTalk:
    @modal.enter(snap=True)
    def imports(self):
        _repo_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("infinitetalk", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_FLUX, **_container("flux1-dev"))
class Flux:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("flux1-dev", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_QWEN, **_container("qwen-image"))
class QwenImage:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("qwen-image", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=edit_image, gpu=GPU_QWEN, **_container("qwen-image-edit"))
class QwenImageEdit:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("qwen-image-edit", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# MiniMax H3: one class per transformer partition, so each container holds one 61.7 GB transformer with the shared
# 62 GB conditioner and the VAEs (≈ 140 GB in host RAM; the components manager moves each onto the GPU as it runs). On
# the edit image for torchvision, which transformers' Qwen-VL processors need. ``H3_GPUS`` falls back to a B200 when no
# H200 is free.
@_gpu_class(image=edit_image, gpu=H3_GPUS if len(H3_GPUS) > 1 else GPU_H3, **_container("h3-video"))
class H3Video:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("h3-video", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=edit_image, gpu=H3_GPUS if len(H3_GPUS) > 1 else GPU_H3, **_container("h3-references"))
class H3References:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("h3-references", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# Wan-Animate-2 (diffusers 0.42.1's modular pipeline, so the main GPU image): everything resident, the transformer's
# repeated blocks compiled as it loads, so the snapshot holds the imports only.
@_gpu_class(gpu=ANIMATE2_GPUS if len(ANIMATE2_GPUS) > 1 else GPU_ANIMATE2, **_container("wan-animate2"))
class WanAnimate2:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("wan-animate2", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# MiniMax H3 Image: diffusers 0.43.0 (the first with its blocks) on its own image, so the other workers stay on 0.42.1.
h3_image_image = (modal.Image.debian_slim(python_version="3.12")
                  .uv_pip_install(*SERVER_DEPS, *[d for d in TORCH_DEPS if not d.startswith("diffusers")],
                                  "diffusers==0.43.0", TORCHVISION)
                  .env(env).add_local_python_source("aistudio_gpu"))


@_gpu_class(image=h3_image_image, gpu=H3_IMAGE_GPUS if len(H3_IMAGE_GPUS) > 1 else GPU_H3_IMAGE,
            **_container("h3-image"))
class H3Image:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("h3-image", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# MiniMax H3 Image LoRA training: one long job on the same GPU (all parts resident), no memory snapshot.
@_gpu_class(image=h3_image_image, gpu=GPU_H3_IMAGE, timeout=2 * 60 * 60, snapshot=False,
            **_container("h3-image-train"))
class H3ImageTrain:
    @modal.enter()
    def load(self):
        _imports()
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("h3-image-train", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# LTX-2.3: the 49 GB text encoder and the 38 GB transformer wait in host RAM and take turns on the GPU (model offload);
# a text-to-video and an image-to-video pipeline share them. No torchvision needed. PyAV re-encodes an image-to-video start picture through H.264 the way LTX was
# trained (diffusers' `image_crf`), so its image adds `av`.
ltx_image = (modal.Image.debian_slim(python_version="3.12").uv_pip_install(*SERVER_DEPS, *TORCH_DEPS, "av==19.0.2")
             .env(env).add_local_python_source("aistudio_gpu"))


@_gpu_class(image=ltx_image, gpu=LTX_GPUS if len(LTX_GPUS) > 1 else GPU_LTX, **_container("ltx23"))
class LTX23:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("ltx23", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_SD35, **_container("sd35-large"))
class SD35:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("sd35-large", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_SD, **_container("sdxl"))
class SDXL:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("sdxl", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# LoRA training: one long job (up to 2 h), no memory snapshot (the container trains once and goes).
@_gpu_class(gpu=GPU_SD, timeout=2 * 60 * 60, snapshot=False, **_container("sdxl-train"))
class SDXLTrain:
    @modal.enter()
    def load(self):
        _imports()
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("sdxl-train", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=edit_image, gpu=GPU_ANIMA, **_container("anima"))
class Anima:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("anima", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_CHROMA, **_container("chroma"))
class Chroma:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("chroma", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=music_image, gpu=GPU_AUDIO, **_container("music"))
class Music:
    @modal.enter(snap=True)
    def imports(self):
        _music_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("music", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(gpu=GPU_AUDIO, **_container("sound"))
class Sound:
    @modal.enter(snap=True)
    def imports(self):
        _imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("sound", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=speech_image, gpu=GPU_AUDIO, **_container("speech"))
class Speech:
    @modal.enter(snap=True)
    def imports(self):
        _speech_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("speech", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


@_gpu_class(image=breeze_image, gpu=GPU_AUDIO, **_container("breeze"))
class Breeze:
    @modal.enter(snap=True)
    def imports(self):
        _breeze_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("breeze", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# Mesh tools (rotate, resize, pivot, fewer faces): a CPU-only class, no GPU and no memory snapshot (nothing to
# snapshot). Sized by CONTAINERS["mesh-ops"].
@_gpu_class(image=mesh_image, snapshot=False, **_container("mesh-ops"))
class MeshOps:
    @modal.enter()
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("mesh-ops", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# Hunyuan3D 2.1 (picture to 3D): shape and paint models resident on an L40S (an H100 when none is free); four CPUs for the unwrapping, clean-up and
# texture inpainting between the GPU steps.
@_gpu_class(image=hunyuan3d_image, gpu=HUNYUAN3D_GPUS if len(HUNYUAN3D_GPUS) > 1 else GPU_HUNYUAN3D, **_container("hunyuan3d"))
class Hunyuan3D:
    @modal.enter(snap=True)
    def imports(self):
        _repo_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("hunyuan3d", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))

@app.function(image=import_image, cpu=4, memory=(32768, 98304), volumes={MODELS: volume}, timeout=3 * 60 * 60,
              secrets=[modal.Secret.from_name(n) for n in (HF_SECRET, CIVITAI_SECRET) if n])
def import_model(family: str, vid: str, name: str, files: list | None, repo: str | None):
    """Installs a fine-tune from a link onto the models Volume (variants.py), on CPUs: download, convert, commit."""
    import time

    from aistudio_gpu.variants import import_variant

    key = f"{family}/{vid}"
    last = {"t": 0.0, "cancel": False}

    def progress(p: dict):
        imports[key] = {**(imports.get(key) or {}), **p}

    def cancelled() -> bool:  # asked at most every 2 s
        if time.monotonic() - last["t"] > 2:
            last["t"] = time.monotonic()
            last["cancel"] = bool(imports.get(key + ":cancel"))
        return last["cancel"]

    try:
        import_variant(MODELS, family, vid, name, files, repo, progress, cancelled=cancelled)
        volume.commit()
    except BaseException as e:  # noqa: BLE001
        progress({"state": "failed", "error": f"{type(e).__name__}: {e}"})


# MV-Adapter (picture to consistent views): SDXL, the adapter and the fp16 VAE resident on an L40S.
@_gpu_class(image=mv_adapter_image, gpu=GPU_MV_ADAPTER, **_container("mv-adapter"))
class MVAdapter:
    @modal.enter(snap=True)
    def imports(self):
        _repo_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("mv-adapter", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


# SeedVR2 (upscaling a picture or a clip, both tasks): the 3B and 7B DiTs and the VAE resident on an 80 GB card (an H200
# when no H100 is free); four CPUs for ffmpeg's encode and decode of clips.
@_gpu_class(image=seedvr2_image, gpu=SEEDVR2_GPUS if len(SEEDVR2_GPUS) > 1 else GPU_SEEDVR2, **_container("seedvr2"))
class SeedVR2:
    @modal.enter(snap=True)
    def imports(self):
        _repo_imports()

    @modal.enter(snap=False)
    def load(self):
        from aistudio_gpu.modal_runner import WorkerState

        self.state = WorkerState("seedvr2", MODELS)

    @modal.method()
    def run(self, job_id: str, task: str, params: dict, inputs: dict) -> dict:
        from aistudio_gpu.modal_runner import run_job

        return run_job(self.state, events, cancels, job_id, task, params, inputs, uploads=(uploads, UPLOADS),
                       models=(volume, MODELS))


class ModalVariants:
    """The front desk's view of fine-tunes: imports run as `import_model` calls, installed ones are on the Volume."""

    def __init__(self):
        self._reloaded = 0.0

    def start(self, family: str, vid: str, name: str, files, repo) -> dict:
        from aistudio_gpu.variants import variant_dir

        variant_dir(MODELS, family, vid)  # validates
        key = f"{family}/{vid}"
        if (imports.get(key) or {}).get("state") in ("starting", "downloading", "converting"):
            return imports[key]
        imports.pop(key + ":cancel", None)
        imports[key] = {"state": "starting"}
        import_model.spawn(family, vid, name, files, repo)
        return imports[key]

    def listing(self) -> dict:
        import time

        from aistudio_gpu.variants import list_variants

        if time.monotonic() - self._reloaded > 5:
            self._reloaded = time.monotonic()
            try:
                volume.reload()
            except Exception:  # noqa: BLE001
                pass
        running = {}
        for k, v in imports.items():
            if not k.endswith(":cancel") and isinstance(v, dict) and v.get("state") != "done":
                running[k] = v
        return {"families": list_variants(MODELS), "imports": running}

    def remove(self, family: str, vid: str) -> bool:
        from aistudio_gpu.variants import remove

        key = f"{family}/{vid}"
        imports[key + ":cancel"] = True
        imports.pop(key, None)
        try:
            volume.reload()
        except Exception:  # noqa: BLE001
            pass
        removed = remove(MODELS, family, vid)
        if removed:
            volume.commit()
        return removed


# MARK: LLMs

def _llm_boot(self, snapshot: bool = False):
    """Starts the model's engine from its manifest. Its state goes to the ``llm_state`` Dict (phases while starting,
    a heartbeat every 15 s while up) for the front desk, and the boot's timing to ``<id>:coldstarts``. With
    ``snapshot`` (``LLMSnap``'s snapshot phase) the engine is warmed up and put to sleep instead, the heartbeat
    stops just before Modal takes the snapshot, and ``_llm_wake`` does the rest. Stop or a failure during a snapshot
    boot ends the container without a snapshot (``_llm_abandon``)."""
    import time

    from aistudio_gpu.llm import store
    from aistudio_gpu.llm.coldstart import ColdStartClock
    from aistudio_gpu.llm.engine import MEDIA_ENV, EngineProcess
    from aistudio_gpu.llm.service import variant

    self.error = None
    self.alive = True
    self.proc = None
    m = store.read(LLM_ROOT, self.model) or {}
    self.manifest = m
    _llm_clock(self, ColdStartClock)
    # "requested" stays, so the app's "starting for N s" still counts the wait for a GPU.
    # gpu, count, updated, snapshot, engine: which container this is, so requests reach it after the settings change.
    base = {"requested": self.clock.requested, "started": self.clock.started, **variant(m),
            "container": os.environ.get("MODAL_TASK_ID")}
    self.current = {**base, "state": "loading", "phase": "Starting engine", "progress": None}

    def on_status(phase, progress):
        _llm_publish(self, state="ready" if phase == "Ready" else "loading", phase=phase, progress=progress)
        self.clock.phase(phase)

    _llm_publish(self)
    _llm_heartbeat(self)  # in a snapshot boot too, until just before the snapshot (Stop works, the status stays live)
    if not m or not store.installed(LLM_ROOT, self.model):
        self.error = f"{self.model} isn't installed on the server"
        _llm_publish(self, state="failed", error=self.error)
        if snapshot:
            _llm_abandon(self, 1)
        _llm_release_floor(self)
        return
    self.proc = EngineProcess(m, LLM_ROOT, on_status, env={MEDIA_ENV: str(UPLOADS)})
    try:
        self.proc.start()
        self.proc.wait_ready(_llm_boot_timeout(m))
        if snapshot:
            on_status("Warming up", None)
            self.proc.warmup()
            self.proc.sleep()
    except Exception as e:  # noqa: BLE001
        if getattr(self, "stopping", False):  # Stop while it was starting (see _llm_heartbeat): not a failure
            self.alive = False
            _llm_publish(self, state="cold", phase=None, ended=time.time())
        else:
            self.error = str(e)[:4000]
            _llm_publish(self, state="failed", error=self.error)
        self.proc.stop()
        if snapshot:  # no snapshot of a stopped or broken engine
            _llm_abandon(self, 0 if getattr(self, "stopping", False) else 1)
        _llm_release_floor(self)
        modal.experimental.stop_fetching_inputs()
        return
    try:
        llm_volume.commit()  # the compile caches, for the next cold start
    except Exception:  # noqa: BLE001
        pass
    if snapshot:
        if getattr(self, "stopping", False) or \
                (llm_state.get(self.model + ":stop") or 0) > base["started"]:  # Stop pressed during the warmup
            self.proc.stop()
            _llm_publish(self, state="cold", phase=None, ended=time.time())
            _llm_abandon(self)
        _llm_heartbeat_stop(self)
        on_status("Saving a snapshot", None)  # the front desk allows this phase a longer silence
        self.boot_clock = self.clock  # if this same container wakes next, its start is timed from here
        return
    _llm_record(self, "cold")
    _llm_touch(self)  # the floor stays while it's in use: lowering it makes Modal end an idle container at once
    if (llm_state.get(self.model + ":stop") or 0) > base["started"]:
        _llm_stop(self)


def _llm_wake(self):
    """After an ``LLMSnap`` restore (or right after its snapshot was taken): wake the engine, time the start."""
    from aistudio_gpu.llm.coldstart import ColdStartClock

    if self.error or self.proc is None:
        _llm_heartbeat(self)
        return
    _llm_clock(self, ColdStartClock, how="snapshot")
    # A restore comes after the front desk asked again ("requested", from the Dict, is newer than the snapshot's
    # boot). Otherwise this is the container that just took the snapshot: its start (and its cost) began at its
    # boot, so the boot's clock and start time carry on.
    boot = getattr(self, "boot_clock", None)
    restored = boot is None or (self.clock.requested is not None and self.clock.requested > boot.started) \
        or self.clock.started - boot.started > LLM_BOOT_TIMEOUT + 15 * 60  # far longer than a snapshot takes
    if not restored:
        self.clock = boot
    self.current = {**self.current, "started": self.clock.started, "requested": self.clock.requested,
                    "container": os.environ.get("MODAL_TASK_ID"), "state": "loading", "phase": "Waking up",
                    "progress": None}
    self.clock.phase("Waking up")
    self.proc.on_status = lambda phase, progress: (
        _llm_publish(self, state="ready" if phase == "Ready" else "loading", phase=phase, progress=progress),
        self.clock.phase(phase))
    _llm_publish(self)
    _llm_heartbeat(self)
    try:
        self.proc.wake_up()
    except Exception as e:  # noqa: BLE001
        self.error = f"waking the engine after the snapshot failed: {str(e)[:3000]}. Turn GPU snapshots off for it."
        _llm_publish(self, state="failed", error=self.error)
        self.proc.stop()
        _llm_release_floor(self)
        modal.experimental.stop_fetching_inputs()
        return
    _llm_record(self, "snapshot" if restored else "cold")
    _llm_touch(self)  # the floor stays while it's in use (see _llm_heartbeat)


def _llm_clock(self, clock_cls, how: str = "cold"):
    """A new boot clock; the GPU wait counts from when the front desk asked for this container."""
    try:
        prev = llm_state.get(self.model) or {}
    except Exception:  # noqa: BLE001
        prev = {}
    self.clock = clock_cls(requested=prev.get("requested") if prev.get("state") == "starting" else None, how=how)


def _llm_publish(self, **kw):
    import time

    self.current = {**self.current, **kw, "beat": time.time()}
    try:
        llm_state[self.model] = self.current
    except Exception:  # noqa: BLE001
        pass


def _llm_touch(self):
    """A chat or a keepalive ping arrived (or the engine just got ready): the idle clock starts again."""
    import time

    self.last_input = time.time()


def _llm_idle_for(self) -> float:
    """Seconds with no chat in progress and nothing asked (0 while a chat streams)."""
    import time

    if getattr(self, "active", 0) > 0:
        return 0.0
    return time.time() - getattr(self, "last_input", time.time())


def _llm_heartbeat(self):
    """Publishes the state every 15 s until ``_llm_heartbeat_stop`` (or the container stops), and acts on a Stop
    pressed for this container: while starting it ends the engine; once ready it stops the container, so Stop
    works even when the stop request can't reach it (the container takes no new requests after a first Stop)."""
    import threading

    from aistudio_gpu.llm.service import stop_pressed

    self.beat_stop = threading.Event()

    def beat():
        while self.alive and not self.beat_stop.wait(15):
            if not self.alive:
                break
            state = self.current.get("state")
            if state in ("loading", "ready") and getattr(self, "proc", None) is not None:
                try:
                    stop = llm_state.get(self.model + ":stop")
                except Exception:  # noqa: BLE001
                    stop = None
                if stop_pressed(self.current, stop):
                    if state == "loading":
                        # Still starting: end the engine now (the boot then returns and the container stops),
                        # instead of paying for the rest of the start.
                        self.stopping = True
                        self.proc.stop()
                        break
                    _llm_stop(self)
            if state == "ready" and _llm_idle_for(self) >= LLM_IDLE:
                # Nothing asked for LLM_IDLE seconds (no chat, no keepalive ping): let Modal scale it down. With the
                # start's minimum of one lowered, Modal ends an idle container at once, without its scaledown
                # window, so this is the idle timeout.
                _llm_release_floor(self)
            _llm_publish(self)

    self.beat_thread = threading.Thread(target=beat, daemon=True)
    self.beat_thread.start()


def _llm_stop(self):
    """Stop: no new requests, and exit once the ones in progress finish, or after ``STOP_GRACE`` seconds whatever
    is still open (Modal's graceful stop alone waits for every open request, and a chat stream the client stopped
    reading never finishes: the container then ran on, billed, until stopped by hand). Safe to call again."""
    import threading
    import time

    from aistudio_gpu.llm.service import STOP_GRACE

    if getattr(self, "stop_requested", False):
        return
    self.stop_requested = True
    _llm_release_floor(self)
    try:
        modal.experimental.stop_fetching_inputs()
    except Exception as e:  # noqa: BLE001
        print(f"[aistudio] {self.model}: stop_fetching_inputs failed: {e}", flush=True)

    def force():
        time.sleep(STOP_GRACE)
        # Still here: either requests are still open, or the shutdown hook already ran and the container didn't
        # end anyway (seen on B200: engine stopped, container kept its GPU for minutes). Either way, exit.
        print(f"[aistudio] {self.model}: still running {STOP_GRACE:.0f} s after Stop; exiting now", flush=True)
        if getattr(self, "alive", False):
            _llm_shutdown(self)
        os._exit(0)

    threading.Thread(target=force, daemon=True).start()


def _llm_heartbeat_stop(self):
    """Ends the heartbeat (before a memory snapshot: no thread mid-request in it; the wake starts a new one)."""
    if getattr(self, "beat_stop", None) is not None:
        self.beat_stop.set()
        self.beat_thread.join(timeout=30)


LLM_MEMORY = (65536, 524288)  # MiB: the LLM containers' host memory request and limit
# A model whose n-gram tables are this big asks for host memory for them (DeepSeek V4.1-Flash: ≈200 GB), so Modal
# places it on a machine that has the room; smaller ones (Qwen3.8-Flash-Next's 51 GB) fit the default request.
LLM_BIG_TABLES = 100 << 30


def _llm_memory(m: dict) -> tuple[int, int] | None:
    """The host memory (MiB request, limit) the model's container asks for, or None for the class's default."""
    tables = int((m.get("facts") or {}).get("cpu_bytes") or 0)
    if tables < LLM_BIG_TABLES:
        return None
    return min(tables // (1 << 20) + LLM_MEMORY[0], LLM_MEMORY[1]), LLM_MEMORY[1]


def _llm_boot_timeout(m: dict) -> int:
    """How long a start may take: longer for checkpoints over 300 GB (V4.1-Flash's 510 GB load for many minutes)."""
    return max(LLM_BOOT_TIMEOUT, 3600) if int(m.get("weightBytes") or 0) > 300e9 else LLM_BOOT_TIMEOUT


def _llm_obj(m: dict):
    """The container class instance that serves the model ``m``: its engine, GPUs and snapshot setting."""
    n = int(m.get("count") or 1)
    gpu = m["gpu"] if n == 1 else f"{m['gpu']}:{n}"
    if m.get("engine") == "llamacpp":
        return LLMLlamaCpp.with_options(gpu=gpu)(model=m["id"])
    if m.get("engine") == "edge0":
        return LLMEdge0.with_options(gpu=m["gpu"])(model=m["id"])
    from aistudio_gpu.llm.profiles import vllm_image

    if vllm_image(m) == "qwen4":
        return LLMQwen4.with_options(gpu=gpu, **({"memory": mem} if (mem := _llm_memory(m)) else {}))(model=m["id"])
    if m.get("snapshot") and n == 1:
        return LLMSnap.with_options(gpu=gpu)(model=m["id"], rev=str(m.get("updated") or ""))
    if memory := _llm_memory(m):
        return LLM.with_options(gpu=gpu, memory=memory)(model=m["id"])
    return LLM.with_options(gpu=gpu)(model=m["id"])


def _llm_release_floor(self):
    """Lets Modal scale this model down again. A start asks for one container with ``min_containers=1`` (no request:
    a queued request can't be cancelled and is retried on a new container when its container ends), and that floor
    stays until the engine failed or was stopped, or has been idle for ``LLM_IDLE`` seconds (lowering it makes Modal
    end an idle container at once, so it can't be lowered when the engine gets ready): otherwise an idle container
    would stay up, billed, and a stopped or failed one would be started again."""
    from aistudio_gpu.llm.service import live_manifest

    try:
        floor = llm_state.get(self.model + ":floor")
        if floor:
            # On the container the start asked for (the floor records it), even if the settings changed since.
            _llm_obj(live_manifest(self.manifest or {}, floor)).update_autoscaler(min_containers=0)
            llm_state.pop(self.model + ":floor", None)
    except Exception as e:  # noqa: BLE001 — the front desk releases it too when it sees the engine isn't starting
        print(f"[aistudio] {self.model}: releasing the start's container floor failed: {e}", flush=True)


def _llm_abandon(self, code: int = 0):
    """Ends a snapshot boot without a snapshot (Stop pressed, or the engine failed): Modal would otherwise snapshot a
    stopped engine and restore it from then on."""
    _llm_release_floor(self)
    os._exit(code)


def _llm_record(self, how: str):
    from aistudio_gpu.llm.coldstart import remember

    m = self.manifest or {}
    record = self.clock.finish(gpu=m.get("gpu"), count=m.get("count"), updated=m.get("updated"),
                               loadFormat=m.get("loadFormat") or "auto", snapshot=bool(m.get("snapshot")))
    key = self.model + ":coldstarts"
    try:
        llm_state[key] = remember(llm_state.get(key), record)
    except Exception:  # noqa: BLE001
        pass
    print(f"[aistudio] {self.model} ready in {record['seconds']} s ({how}): "
          + ", ".join(f"{p['name']} {p['seconds']} s" for p in record["phases"]), flush=True)


async def _llm_chat(self, body: dict):
    from aistudio_gpu.llm.engine import EngineError

    if self.error or self.proc is None:
        raise EngineError(self.error or "the engine isn't running")
    import asyncio

    _llm_touch(self)
    self.active = getattr(self, "active", 0) + 1
    try:
        await asyncio.to_thread(_llm_media_ready, body)
        async for chunk in self.proc.chat(body):
            yield chunk
    finally:
        self.active -= 1
        _llm_touch(self)


def _llm_media_ready(body: dict) -> None:
    """Chats' uploaded images and videos (``file:///uploads/…``) are on the uploads Volume, committed by the front
    desk when each upload completed: reload it when one isn't here yet (uploads never change, so only then). A
    reload fails while a file on it is open (another chat's video being read), so it's tried a few times."""
    import time

    from aistudio_gpu.llm.service import local_media

    paths = local_media(body.get("messages") or [], UPLOADS)
    for attempt in range(5):
        if all(p.exists() for p in paths):
            return
        try:
            uploads.reload()
        except Exception:  # noqa: BLE001
            time.sleep(1 + attempt)


def _llm_shutdown(self):
    """The container's exit hook (Stop, idle scale-down): ends the engine and publishes "cold". The process is then
    made to end within 10 s: after this hook a container has been seen to keep running, and billing, its GPU."""
    import threading
    import time

    self.alive = False
    _llm_release_floor(self)
    if getattr(self, "proc", None) is not None:
        self.proc.stop()
    try:
        llm_state[self.model] = {**self.current, "state": "cold", "phase": None, "ended": time.time(),
                                 "beat": time.time()}
    except Exception:  # noqa: BLE001
        pass
    exit_timer = threading.Timer(10, lambda: os._exit(0))
    exit_timer.daemon = True  # doesn't hold up a container that ends normally
    exit_timer.start()


LLM_CLS = dict(volumes={**LLM_VOLUMES, UPLOADS: uploads}, scaledown_window=LLM_IDLE, timeout=24 * 60 * 60, max_containers=1,
               memory=LLM_MEMORY, cpu=8)


@app.cls(image=vllm_image, gpu="H100", **LLM_CLS)
@modal.concurrent(max_inputs=64)
class LLM:
    """One language model in safetensors: vLLM's OpenAI server on localhost (GPUs set per model with
    ``LLM.with_options(gpu="H200:2")``)."""

    model: str = modal.parameter()

    @modal.enter()
    def boot(self):
        _llm_boot(self)

    @modal.method()
    async def chat(self, body: dict):
        async for chunk in _llm_chat(self, body):
            yield chunk

    @modal.method()
    def ping(self) -> dict:
        _llm_touch(self)  # the app keeps a model warm while a chat with it is open
        return self.current

    @modal.method()
    def stop(self) -> None:
        _llm_stop(self)

    @modal.exit()
    def shutdown(self):
        _llm_shutdown(self)


@app.cls(image=vllm_snap_image, gpu="H100", enable_memory_snapshot=True,
         experimental_options={"enable_gpu_snapshot": True}, **LLM_CLS)
@modal.concurrent(max_inputs=64)
class LLMSnap:
    """A vLLM model on one GPU with a GPU memory snapshot (experimental, opt in per model): the first start loads,
    warms up and puts the engine to sleep, then Modal snapshots the container; later starts restore it and wake the
    engine. ``rev`` is the manifest's ``updated`` stamp, so changed settings get a new snapshot."""

    model: str = modal.parameter()
    rev: str = modal.parameter(default="")

    @modal.enter(snap=True)
    def boot(self):
        _llm_boot(self, snapshot=True)

    @modal.enter(snap=False)
    def wake(self):
        _llm_wake(self)

    @modal.method()
    async def chat(self, body: dict):
        async for chunk in _llm_chat(self, body):
            yield chunk

    @modal.method()
    def ping(self) -> dict:
        _llm_touch(self)  # the app keeps a model warm while a chat with it is open
        return self.current

    @modal.method()
    def stop(self) -> None:
        _llm_stop(self)

    @modal.exit()
    def shutdown(self):
        _llm_shutdown(self)


@app.cls(image=vllm_qwen4_image, gpu="H100", **LLM_CLS)
@modal.concurrent(max_inputs=64)
class LLMQwen4:
    """A Qwen4 model (qwen4_moe) on vLLM's own Qwen4 image; otherwise the same as ``LLM``."""

    model: str = modal.parameter()

    @modal.enter()
    def boot(self):
        _llm_boot(self)

    @modal.method()
    async def chat(self, body: dict):
        async for chunk in _llm_chat(self, body):
            yield chunk

    @modal.method()
    def ping(self) -> dict:
        _llm_touch(self)  # the app keeps a model warm while a chat with it is open
        return self.current

    @modal.method()
    def stop(self) -> None:
        _llm_stop(self)

    @modal.exit()
    def shutdown(self):
        _llm_shutdown(self)


@app.cls(image=llama_image, gpu="L40S", **LLM_CLS)
@modal.concurrent(max_inputs=16)
class LLMLlamaCpp:
    """One GGUF language model: llama.cpp's server on localhost, layers split across the GPUs."""

    model: str = modal.parameter()

    @modal.enter()
    def boot(self):
        _llm_boot(self)

    @modal.method()
    async def chat(self, body: dict):
        async for chunk in _llm_chat(self, body):
            yield chunk

    @modal.method()
    def ping(self) -> dict:
        _llm_touch(self)  # the app keeps a model warm while a chat with it is open
        return self.current

    @modal.method()
    def stop(self) -> None:
        _llm_stop(self)

    @modal.exit()
    def shutdown(self):
        _llm_shutdown(self)


@app.cls(image=edge0_image, gpu="H100", **{**LLM_CLS, "memory": (98304, 524288), "cpu": 16})
@modal.concurrent(max_inputs=16)
class LLMEdge0:
    """One Edge0 model (a strata pack) on one GPU: edge0-strata's OpenAI server on localhost. The engine keeps the
    n-gram embedding table (about 48 GB for Edge0-145B) in host memory, hence the larger memory request; it serves one
    request at a time and queues the rest."""

    model: str = modal.parameter()

    @modal.enter()
    def boot(self):
        _llm_boot(self)

    @modal.method()
    async def chat(self, body: dict):
        async for chunk in _llm_chat(self, body):
            yield chunk

    @modal.method()
    def ping(self) -> dict:
        _llm_touch(self)  # the app keeps a model warm while a chat with it is open
        return self.current

    @modal.method()
    def stop(self) -> None:
        _llm_stop(self)

    @modal.exit()
    def shutdown(self):
        _llm_shutdown(self)


@app.function(image=llm_import_image, cpu=4, memory=8192, volumes=LLM_VOLUMES, timeout=8 * 60 * 60,
              secrets=[modal.Secret.from_name(n) for n in (HF_SECRET, CIVITAI_SECRET) if n])
def import_llm(manifest: dict, files: list, tokens: dict):
    """Downloads an LLM (Hugging Face or Civitai) onto the models Volume (llm/install.py), on CPUs, then commits it."""
    import time

    from aistudio_gpu.llm.install import install

    key = manifest["id"]
    last = {"t": 0.0, "cancel": False}

    def progress(p: dict):
        llm_installs[key] = {**(llm_installs.get(key) or {}), **p}

    def cancelled() -> bool:
        if time.monotonic() - last["t"] > 2:
            last["t"] = time.monotonic()
            last["cancel"] = bool(llm_installs.get(key + ":cancel"))
        return last["cancel"]

    try:
        tokens = {"huggingface": tokens.get("huggingface") or os.environ.get("HF_TOKEN"),
                  "civitai": tokens.get("civitai") or os.environ.get("CIVITAI_TOKEN")}
        install(LLM_ROOT, manifest, files, tokens, progress, cancelled)
        llm_volume.commit()
    except BaseException as e:  # noqa: BLE001
        progress({"state": "cancelled" if isinstance(e, InterruptedError) else "failed",
                  "error": f"{type(e).__name__}: {e}"})
        try:
            llm_volume.commit()
        except Exception:  # noqa: BLE001
            pass


@app.function(image=gguf_image, cpu=16, memory=65536, ephemeral_disk=600 * 1024, volumes=LLM_VOLUMES,
              timeout=5 * 60 * 60, single_use_containers=True,
              secrets=[modal.Secret.from_name(n) for n in (HF_SECRET,) if n])
def gguf_copy_llm(model: str):
    """Converts an installed LLM to a Q4_K_M GGUF (+ projector) on CPUs (llm/gguf_copy.py) into ``<models>/gguf/<id>``
    on the Volume, then commits it. The app downloads the files through the front desk."""
    import time

    from aistudio_gpu.llm import gguf_copy

    llm_volume.reload()
    started = time.monotonic()
    last = {"t": 0.0, "cancel": False}

    def progress(p: dict):
        llm_ggufs[model] = {**(llm_ggufs.get(model) or {}), **p}

    def cancelled() -> bool:
        if time.monotonic() - last["t"] > 2:
            last["t"] = time.monotonic()
            last["cancel"] = bool(llm_ggufs.get(model + ":cancel"))
        return last["cancel"]

    try:
        llm_ggufs.pop(model + ":cancel", None)
        gguf_copy.run(LLM_ROOT, model, Path("/llama"), Path("/tmp/gguf-work"), progress, cancelled)
        progress({"usd": round(gguf_copy.usd_for(time.monotonic() - started), 4)})
    except BaseException as e:  # noqa: BLE001
        progress({"state": "cancelled" if isinstance(e, InterruptedError) else "failed",
                  "error": f"{type(e).__name__}: {e}"})
    finally:
        try:
            llm_volume.commit()
        except Exception:  # noqa: BLE001
            pass


QUANT_SECRETS = [modal.Secret.from_name(n) for n in (HF_SECRET,) if n]  # the calibration set comes from the Hub


@app.function(image=quant_image, cpu=2, memory=16384, volumes=LLM_VOLUMES, timeout=30 * 60, secrets=QUANT_SECRETS)
def quantize_llm_plan(model: str) -> dict:
    """What ``quantize_llm`` would do for an installed model, checked on CPUs: the recipe, and whether transformers
    builds the model (on the meta device) and which of its layers would go to NVFP4, fp8 or stay in 16-bit."""
    from aistudio_gpu.llm import quantize

    llm_volume.reload()
    return quantize.dry_run(LLM_ROOT, model)


@app.function(image=quant_image, gpu="H100", cpu=8, memory=(131072, 524288), volumes=LLM_VOLUMES,
              timeout=10 * 60 * 60, secrets=QUANT_SECRETS, single_use_containers=True)  # a fresh Volume view each
def quantize_llm(model: str, samples: int = 0, seq_len: int = 0, weights_only: bool = False) -> dict:
    """Makes ``<model>-nvfp4`` on the Volume (llm/quantize.py); the GPU and host memory come from ``with_options``
    (the model in bf16 must fit in host memory; layers are calibrated one at a time on the GPU)."""
    from aistudio_gpu.llm import quantize

    llm_volume.reload()
    try:
        return quantize.run(LLM_ROOT, model, samples=samples or None, seq_len=seq_len or None,
                            weights_only_fp4=weights_only, log=lambda s: print(s, flush=True))
    finally:
        llm_volume.commit()


# Edited copies of installed LLMs (llm/edit.py): a published low-rank weight edit applied on CPUs. torch for the
# fp8 maths, safetensors to rewrite the shards that change.
edit_llm_image = (modal.Image.debian_slim(python_version="3.12")
                  .uv_pip_install(*SERVER_DEPS, "torch==2.15.0", "safetensors")
                  .env(env).add_local_python_source("aistudio_gpu"))
EDIT_SECRETS = [modal.Secret.from_name(n) for n in (HF_SECRET,) if n]


def _edit_file(edit: dict) -> Path:
    """The edit file (``edit``: {"repo", "revision", "file", "sha256"}) fetched from Hugging Face, hash-checked."""
    import tempfile

    from aistudio_gpu.llm.facts import endpoint
    from aistudio_gpu.llm.install import http_fetch

    dest = Path(tempfile.mkdtemp(prefix="edit-")) / edit["file"]
    http_fetch(f"{endpoint()}/{edit['repo']}/resolve/{edit['revision']}/{edit['file']}", dest,
               {"huggingface": os.environ.get("HF_TOKEN")}, edit["sha256"], lambda: False)
    return dest


@app.function(image=edit_llm_image, cpu=2, memory=8192, volumes=LLM_VOLUMES, timeout=30 * 60, secrets=EDIT_SECRETS)
def edit_llm_plan(model: str, edit: dict) -> dict:
    """What ``edit_llm`` would change in an installed model: the edit's tensors found in its checkpoint, the shards."""
    from aistudio_gpu.llm import edit as edits

    llm_volume.reload()
    return edits.plan(LLM_ROOT, model, _edit_file(edit))


@app.function(image=edit_llm_image, cpu=4, memory=(32768, 65536), volumes=LLM_VOLUMES, timeout=3 * 60 * 60,
              secrets=EDIT_SECRETS, single_use_containers=True)
def edit_llm(model: str, edit: dict, new_id: str, name: str = "", compare_layer: int = -1) -> dict:
    """Writes ``new_id`` on the Volume: ``model`` with the edit applied (llm/edit.py). ``compare_layer`` ≥ 0 also
    checks that layer against the edit's own repo (its published edited weights)."""
    from aistudio_gpu.llm import edit as edits

    llm_volume.reload()
    path = _edit_file(edit)
    try:
        out = edits.apply(LLM_ROOT, model, path, new_id, edit, name or None, log=lambda s: print(s, flush=True))
    finally:
        llm_volume.commit()
    if compare_layer >= 0:
        out["compare"] = edits.compare(LLM_ROOT, model, new_id, path, edit, compare_layer, os.environ.get("HF_TOKEN"))
    return out


def _llm_service():
    import time

    from aistudio_gpu.llm.engine import EngineError
    from aistudio_gpu.llm.service import (
        ACTIVE,
        LLMService,
        live_manifest,
        stopping,
        variant,
    )

    class ModalLLMService(LLMService):
        """Each model in its own ``LLM`` container; installs as ``import_llm`` calls; state in Dicts."""

        def __init__(self):
            super().__init__(LLM_ROOT)
            self._reloaded = 0.0
            self._installs_cache: dict = {}
            self._ggufs_cache: dict = {}

        def _obj(self, m: dict):
            return _llm_obj(m)

        def _live(self, m: dict, s: dict):
            """The instance of the container that is up (``s``, its state): with settings saved since it started,
            ``_obj(m)`` names another container, and a request to it would start a second GPU."""
            return _llm_obj(live_manifest(m, s))

        async def _release_floor(self, mid, m):
            """Back to no minimum container (see ``_llm_release_floor``, the container's own release), on the
            container the start asked for."""
            floor = await llm_state.get.aio(mid + ":floor")
            if floor:
                await _llm_obj(live_manifest(m, floor)).update_autoscaler.aio(min_containers=0)
                await llm_state.pop.aio(mid + ":floor", None)

        async def _coldstarts(self, mid):
            try:
                return await llm_state.get.aio(mid + ":coldstarts") or []
            except Exception:  # noqa: BLE001
                return []

        async def _reload(self):
            if time.monotonic() - self._reloaded > 5:
                self._reloaded = time.monotonic()
                try:
                    await llm_volume.reload.aio()
                except Exception:  # noqa: BLE001
                    pass
            try:
                self._installs_cache = {k: v async for k, v in llm_installs.items.aio()}
            except Exception:  # noqa: BLE001
                pass
            try:
                self._ggufs_cache = {k: v async for k, v in llm_ggufs.items.aio()}
            except Exception:  # noqa: BLE001
                pass

        async def _commit(self):
            try:
                await llm_volume.commit.aio()
            except Exception:  # noqa: BLE001
                pass

        async def _engine_state(self, mid, m):
            s = dict(await llm_state.get.aio(mid) or {"state": "cold"})
            now = time.time()
            # No heartbeat for a minute: the container is gone. Except while Modal saves a GPU snapshot, when the
            # container is frozen and can't beat (a large one takes minutes).
            quiet = 10 * 60 if s.get("phase") == "Saving a snapshot" else 60
            if s.get("state") in ("loading", "ready") and now - (s.get("beat") or 0) > quiet:
                s.update(state="cold", ended=s.get("beat"))
            if s.get("state") == "starting" and now - (s.get("requested") or 0) > 20 * 60:
                s.update(state="cold")
            # Stop pressed for this container: "stopping" until it's gone (it finishes open requests first).
            if s.get("state") in ("loading", "ready"):
                s = stopping(s, await llm_state.get.aio(mid + ":stop"))
            # The start's minimum container outlives the container only if it couldn't lift it (it lifts it itself
            # when idle, failed or stopped): lift it here, so nothing is kept up or started again.
            # (Not while it's ready: lowering the minimum makes Modal end an idle container at once; the container
            # lowers it itself once idle for LLM_IDLE seconds.)
            if m and s.get("state") in ("cold", "failed"):
                try:
                    await self._release_floor(mid, m)
                except Exception as e:  # noqa: BLE001
                    print(f"[aistudio] {mid}: releasing the start's container floor failed: {e}", flush=True)
            return s

        async def _engine_warm(self, mid, m):
            s = await self._engine_state(mid, m)
            if s.get("state") in ACTIVE:
                return
            await llm_state.put.aio(mid, {"state": "starting", "phase": "Waiting for a GPU", "requested": time.time(),
                                          **variant(m)})
            # One container without a request (see _llm_release_floor): Stop cancels it by lowering the minimum
            # again, and nothing is left queued to start another one. The floor records which container it's on.
            await llm_state.put.aio(mid + ":floor", variant(m))
            await self._obj(m).update_autoscaler.aio(min_containers=1)

        async def _engine_ping(self, mid, m):
            # Only to a ready container. While it waits for a GPU or loads, a ping waits in Modal's queue, and when
            # that start is stopped the queued pings start a new container (each ping is a request it must answer).
            s = await self._engine_state(mid, m)
            if s.get("state") != "ready":
                return
            await self._live(m, s).ping.spawn.aio()

        async def _engine_stop(self, mid, m):
            s = await self._engine_state(mid, m)
            await llm_state.put.aio(mid + ":stop", time.time())
            # First: with the start's minimum still set, Modal would start a new container for the stopped one.
            await self._release_floor(mid, m)
            if s.get("state") == "ready":
                await self._live(m, s).stop.spawn.aio()
            elif s.get("state") == "starting":  # still waiting for a GPU: with no minimum, none is started
                await llm_state.put.aio(mid, {**s, "state": "cold", "phase": None, "ended": time.time()})
            # While loading, the container's heartbeat sees the stop and ends the engine.

        async def _engine_chat(self, mid, m, body):
            s = await self._engine_state(mid, m)
            if s.get("state") == "failed" and s.get("updated") == m.get("updated") and \
                    time.time() - (s.get("beat") or 0) < 30 * 60:
                raise EngineError(f"the model failed to start: {s.get('error')}. Change its settings or press "
                                  "Start again.")
            if s.get("state") != "ready":
                # Start with the cancellable ping and send the chat only once a container is ready: a chat call
                # queued while no container runs can't be cancelled (Modal can't cancel a generator call), outlives
                # a client that left or pressed Stop, and starts a GPU again each time a container ends without
                # answering it.
                await self._until_ready(mid, m)
                s = await self._engine_state(mid, m)
            # The running container, even with settings saved since it started (they apply from the next start).
            async for chunk in self._live(m, s).chat.remote_gen.aio(body):
                yield chunk

        async def warm(self, mid):
            s = await llm_state.get.aio(mid)
            if s and s.get("state") == "failed":
                await llm_state.put.aio(mid, {"state": "cold"})
            return await super().warm(mid)

        async def _start_install(self, manifest, files, tokens):
            mid = manifest["id"]
            await llm_installs.pop.aio(mid + ":cancel", None)
            state = {"state": "starting", "name": manifest["name"]}
            await llm_installs.put.aio(mid, state)
            self._installs_cache[mid] = state
            await import_llm.spawn.aio(manifest, files, tokens)
            return {"id": mid, **state}

        def _installs(self):
            return {k: v for k, v in self._installs_cache.items() if not k.endswith(":cancel")}

        def _cancel_install(self, mid):
            llm_installs[mid + ":cancel"] = True
            llm_installs.pop(mid, None)
            self._installs_cache.pop(mid, None)

        # Mac copies run in `gguf_copy_llm` (a CPU container); the Dict is the state.

        def _gguf_states(self):
            return {k: v for k, v in self._ggufs_cache.items() if not k.endswith(":cancel")}

        async def _start_gguf(self, mid, manifest):
            await llm_ggufs.pop.aio(mid + ":cancel", None)
            state = {"state": "starting"}
            await llm_ggufs.put.aio(mid, state)
            self._ggufs_cache[mid] = state
            await gguf_copy_llm.spawn.aio(mid)
            return state

        async def _cancel_gguf(self, mid):
            if self._ggufs_cache.get(mid, {}).get("state") in ("starting", "running"):
                await llm_ggufs.put.aio(mid + ":cancel", True)
            else:
                await llm_ggufs.pop.aio(mid, None)
                self._ggufs_cache.pop(mid, None)

    return ModalLLMService()


@app.function(image=front_image, cpu=1, memory=2048, volumes={**LLM_VOLUMES, UPLOADS: uploads}, scaledown_window=300,
              max_containers=1, timeout=60 * 60,
              secrets=[modal.Secret.from_name(n) for n in (HF_SECRET, CIVITAI_SECRET) if n])
@modal.concurrent(max_inputs=100)
@modal.asgi_app(requires_proxy_auth=True)
def api():
    from aistudio_gpu.api import create_app
    from aistudio_gpu.files import FileStore
    from aistudio_gpu.jobs import JobManager
    from aistudio_gpu.modal_runner import ModalRunner

    data = Path("/tmp/aistudio-gpu")
    runner = ModalRunner({"wan22-t2v": WanT2V, "wan22-i2v": WanI2V, "wan22-s2v": WanS2V,
                          "longcat-avatar": LongCatAvatar, "infinitetalk": InfiniteTalk, "flux1-dev": Flux, "qwen-image": QwenImage,
                          "qwen-image-edit": QwenImageEdit, "sd35-large": SD35, "sdxl": SDXL, "sdxl-train": SDXLTrain, "h3-image-train": H3ImageTrain, "anima": Anima, "chroma": Chroma, "music": Music,
                          "sound": Sound, "speech": Speech, "breeze": Breeze,
                          "h3-video": H3Video, "h3-references": H3References, "ltx23": LTX23,
                          "h3-image": H3Image, "wan-animate2": WanAnimate2,
                          "wan-animate-replace": WanAnimateReplace, "hunyuan3d": Hunyuan3D, "mv-adapter": MVAdapter,
                          "seedvr2": SeedVR2,
                          "mesh-ops": MeshOps}, events, cancels, volume, MODELS, uploads_volume=uploads,
                         parallel_jobs=GPU_CONTAINERS)
    # Uploads live on a Volume (kept across sessions, pruned past the cap); committed as each one completes, so the
    # GPU worker sees it.
    files = FileStore(UPLOADS, max_bytes=int(UPLOADS_GB * 1e9), on_stored=uploads.commit)
    files.prune()
    manager = JobManager(runner, files, data / "results", idle_seconds=IDLE)
    # No token check here: Modal's proxy auth rejects requests without a proxy token before they reach us.
    return create_app(manager, token=None, variants=ModalVariants(), llm=_llm_service())
