# Local LLMs on this Mac — plan

Goal: chat with models running on this Mac (llama.cpp + Metal) from every place the app picks a model: chats, the
coding agent, the Studio agent, prompt and character chats. They show up in the model menu like Modal and Claude
models do. They cost no money, and Movie Studio skips its cost sheet for them.

Proven by hand on 2026-12-05 (see `build/local-llm/`):
- Uncensored Qwen4-35B-A3B as a 33.7 GiB Q4_K_M runs on the M4 Max (48 GB) with llama.cpp main at 8b8de44.
- Decode 70–80 tok/s; prefill about 1,000 tok/s at 2k.
- Thinking levels, tool calls and images all work. 0 of 6 often-refused prompts were refused.

## Your choices (2026-12-05)

- **Approach:** the app runs our existing Python GPU server (`server/gpu`, `LocalLLMService`) on 127.0.0.1 and
  manages it. It appears as a built-in GPU-server connection, "This Mac". The model menu, installs, Start/Stop and
  cold-start timings work as they do for Modal.
- **Model sources:** all three.
  - Hugging Face GGUF links.
  - "Make Mac copy" of a model installed on Modal (a Modal CPU job converts it, then the Mac downloads it).
  - Importing a local `.gguf` file.
- **llama.cpp:** built from source at a pinned commit, with Metal, by our own script.

## How it fits together

```
AIStudio.app ──(GPU-server API, token)──► python -m aistudio_gpu serve --llm-only   (127.0.0.1, launched by the app)
                                              └─ LocalLLMService ──► llama-server (pinned build, one model at a time)
```

- The app starts the server the first time "This Mac" is needed and stops it when the app quits.
- The server starts llama-server on the first message and stops it after a quiet spell, which frees the memory.
- Requests take one extra local hop: app → Python → llama-server. That costs well under a millisecond per event.

## PRs

### PR 1 — server: Mac local mode (Python)

- **Fit check (`sizing`):** a "This Mac" option, used when the service runs on Darwin.
  - It reads unified memory (`hw.memsize`) and the GPU wired limit (`iogpu.wired_limit_mb`, or 75 % when it's 0).
  - It counts the GGUF's bytes plus the KV cache against the GPU limit.
  - The n-gram/PLE table is counted against CPU memory instead.
  - The price is $0. NVIDIA options are hidden locally.
- **Engine command (`llama_command`):**
  - Finds llama-server through `AISTUDIO_LLAMA_SERVER` or the pinned install's `current` link.
  - Loads everything into memory (`-lm none -lzm off`), per the rule to keep every part of the model loaded.
  - Puts `per_layer_token_embd` on the CPU (`-ot …=CPU`) when the GGUF has that table.
  - Adds `-fa on`.
  - MTP stays off by default on the Mac (measured: faster on code, slower on prose). The model's MTP switch still
    applies.
- **Efforts:** for `engine == "llamacpp"`, `apply_effort` sets `enable_thinking` explicitly (false for "off").
  llama-server sends `true` by default, and Qwen4's template rejects that together with `reasoning_effort=off`.
- **Local file installs:** a `file://` link installs a GGUF from disk. The file is hard-linked into the models folder,
  or copied if it's on another volume. An optional mmproj comes with it. The facts are read from the GGUF header.
- **`serve --llm-only`:** no job runner and no torch imports, so the server starts in about a second. The idle stop
  defaults to 300 s on the Mac.
- **Tests (pytest, `server/gpu/tests`):**
  - the Mac fit option, with fake memory numbers;
  - `llama_command` flags with and without a PLE table;
  - Qwen4 effort mapping for llamacpp;
  - a `file://` install with the fake engine.

### PR 2 — llama.cpp build and the app-managed server

- **`scripts/build-llama.sh`:**
  - Downloads the tarball of a pinned SHA (`git clone` fails in the sandbox).
  - Builds `llama-server` and `llama-quantize` with Metal.
  - Installs to `~/Library/Application Support/AIStudio/llama.cpp/<sha>/` and points `current` at it.
- **App:**
  - "This Mac" is a built-in GPU connection with a fixed id, a random port and a token in `TokenFile`.
  - `LocalServerHost` launches the server with `uv run --no-project --with …` from the server sources.
    `build-app.sh` copies them into the app's Resources.
  - It restarts the server if it dies, logs to Application Support, and stops it on quit.
- **Settings › This Mac:**
  - Server status and the uv check (a warning plus how to install uv, like the Claude CLI check).
  - The llama.cpp commit, with a Build button that runs the script.
  - The models folder, and the memory limit in GB.
- **Smoke test:** `--smoke-local-llm` with the fake engine. The app launches the managed server, lists models, sends a
  chat turn, stops, and quits cleanly with no stray processes.

### PR 3 — model sources in the app: Hugging Face links and local files

- **Hugging Face GGUF links:** the existing Add Model sheet works against "This Mac". It picks the GGUF file (split
  files included) and the mmproj, and shows the fit as "This Mac (48 GB)".
- **"Add GGUF File…":** picks a model file and an optional mmproj, then installs it through `file://`.
- **Real check:** import the Qwen4 file from `build/local-llm/models/`. In the app, run a coding chat: thinking
  off/low/high, a tool call (`write_file` card), an image, Stop, and an idle stop that frees the memory.

### PR 4 — "Make Mac copy" of a Modal model

- **Modal function `gguf_copy(model_id, quant="Q4_K_M")`:** `build/local-llm/modal_gguf_qwen4.py` made general.
  - A pinned llama.cpp image converts to BF16, then quantizes.
  - Per-architecture protections: for `qwen4exp`, `hc_*` at least Q8_0, and `ssm_beta`/`ssm_alpha`/`ple_conv1d`
    kept BF16.
  - The `tokenizer-compat` fix for Qwen4.
  - Writes `/models/gguf/<id>/` and reports progress in a Dict.
  - Source models: FP8/BF16 weights, NVFP4 copies (llama.cpp reads ModelOpt and compressed-tensors NVFP4; quality
    caveat: two quantizations), and models that are already GGUF (copied as is).
- **Download:** the front desk streams the file from the Volume with HTTP ranges, so the download can resume. A
  measured CPU container costs about $0.05–0.10 for a 36 GB pull. The Mac server installs it as `<id>-mac`.
- **App:** "Make Mac Copy…" in a Modal model's menu.
  - Greyed out, with the reason, when the copy wouldn't fit this Mac.
  - A cost sheet first (about 25 min of CPU for a 35B model, under $1), then progress, then the download, then it's
    listed under This Mac.
- **Real run:** a small NVFP4 model (Qwen3-VL 8B, for example) end to end, about $0.30.

## Not in scope (for now)

- MLX as an engine. mlx-lm can't run Qwen4 yet (PR ml-explore/mlx-lm#2140); it could be a second engine later.
- Local image/video/voice models.
- Running two local models at once. There isn't the memory, so helpers such as summaries and the reviewer use the
  chat's own local model.

## Costs

- PRs 1–3: none (local only).
- PR 4: about $1 for checks and the real run.
