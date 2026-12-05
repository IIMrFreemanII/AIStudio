"""`python -m aistudio_gpu serve` — the GPU server without Modal (a GPU box, or CPU-only for the test tasks).

    python -m aistudio_gpu serve [--host 127.0.0.1] [--port 8189] [--data DIR] [--models DIR] [--token-file F]
                                 [--cpu-only] [--llm-only]
    python -m aistudio_gpu download --models wan22-t2v,wan22-i2v,flux1-dev [--models-dir DIR]
"""

from __future__ import annotations

import argparse
import os
import secrets
import sys
from pathlib import Path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="aistudio_gpu")
    sub = parser.add_subparsers(dest="command", required=True)

    serve = sub.add_parser("serve", help="run the job API with an in-process worker")
    serve.add_argument("--host", default="127.0.0.1")
    serve.add_argument("--port", type=int, default=8189)
    serve.add_argument("--data", type=Path, default=Path(os.environ.get("AISTUDIO_GPU_DATA", "data")))
    serve.add_argument("--models", type=Path, default=Path(os.environ.get("AISTUDIO_GPU_MODELS", "models")))
    serve.add_argument("--token-file", type=Path, help="require this bearer token (created if missing)")
    serve.add_argument("--no-auth", action="store_true", help="no token (only behind a gate that checks one)")
    serve.add_argument("--cpu-only", action="store_true", help="only the CPU test tasks (no torch needed)")

    serve.add_argument("--llm-only", action="store_true",
                       help="only the LLM service (llama.cpp on this Mac): the CPU-only runner, no torch needed")

    dl = sub.add_parser("download", help="download and convert models into the models folder")
    dl.add_argument("--models", default="wan22-t2v,wan22-i2v,flux1-dev")
    dl.add_argument("--models-dir", type=Path, default=Path(os.environ.get("AISTUDIO_GPU_MODELS", "models")))

    args = parser.parse_args(argv)
    if args.command == "download":
        from .download import download
        download([m.strip() for m in args.models.split(",") if m.strip()], args.models_dir)
        return 0

    token: str | None = os.environ.get("AISTUDIO_GPU_TOKEN")
    if token is None and args.token_file:
        if not args.token_file.exists():
            args.token_file.parent.mkdir(parents=True, exist_ok=True)
            args.token_file.write_text(secrets.token_hex(32) + "\n")
            args.token_file.chmod(0o600)
            print(f"created token in {args.token_file}", file=sys.stderr)
        token = args.token_file.read_text().split()[0]
    if token is None and not args.no_auth:
        if args.host not in ("127.0.0.1", "localhost", "::1"):
            parser.error("listening beyond this machine needs --token-file (or --no-auth behind a token gate)")

    import uvicorn

    from .api import create_app
    from .files import FileStore
    from .jobs import JobManager
    from .llm.service import LocalLLMService
    from .local import LocalRunner

    runner = LocalRunner(args.models.resolve(), allow_gpu_tasks=not (args.cpu_only or args.llm_only))
    # Uploads are kept across restarts, up to AISTUDIO_UPLOADS_GB (least recently used go first).
    files = FileStore(args.data / "uploads", max_bytes=int(float(os.environ.get("AISTUDIO_UPLOADS_GB", "50")) * 1e9))
    files.prune()
    manager = JobManager(runner, files, args.data / "results")
    # LLMs from links (vLLM on this machine's GPUs, one model at a time; AISTUDIO_FAKE_LLM=1 for a fake engine).
    from .llm import sizing
    from .llm.service import IDLE

    # On a Mac, models are sized for this Mac (llama.cpp, one "Mac" GPU option). AISTUDIO_LLM_SIZING=cloud sizes them as a
    # cloud GPU server does instead: the fake server in the GPU-fallback smokes needs H100/L40S presets to switch between.
    host = None if os.environ.get("AISTUDIO_LLM_SIZING") == "cloud" else sizing.mac_host()
    idle = float(os.environ.get("AISTUDIO_LLM_IDLE", "300" if host else IDLE))
    args.data.mkdir(parents=True, exist_ok=True)
    llm = LocalLLMService(args.models.resolve(), host=host, idle=idle, pid_file=args.data / "llm-engine.pid")
    import atexit
    atexit.register(llm.shutdown)
    # uvicorn shuts down gracefully on SIGTERM/SIGINT, then re-raises the signal with the handlers it found, so
    # `uvicorn.run` never returns and atexit never runs: stop the engine from those handlers.
    import signal

    def stop_engine_and_exit(signum, frame):
        llm.shutdown()
        sys.exit(128 + signum)

    signal.signal(signal.SIGTERM, stop_engine_and_exit)
    signal.signal(signal.SIGINT, stop_engine_and_exit)
    os.environ.setdefault("AISTUDIO_LLM_MEDIA", str(files.directory.resolve()))  # vLLM reads chats' videos there
    uvicorn.run(create_app(manager, token, llm=llm), host=args.host, port=args.port, log_level="info",
                ws_max_size=16 << 20)
    llm.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
