"""The front desk's LLM service: inspecting links, installs, warmth, and chats. ``LLMService`` holds what every
deployment shares; ``LocalLLMService`` runs the engine in this machine's processes (a GPU box, the tests), and
``modal_app.ModalLLMService`` runs each model in its own Modal container.

Warmth: an engine stays up while the app sends keepalives (every minute while a chat using the model is open and
in use), and stops ``AISTUDIO_LLM_IDLE`` seconds (default 180) after the last chat or keepalive. Keepalives stop
counting ``AISTUDIO_LLM_LEASE`` seconds (default 1800) after the last chat request, so a forgotten window can't keep
a GPU running for long.
"""

from __future__ import annotations

import asyncio
import os
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from collections.abc import AsyncIterator, Callable
from pathlib import Path

import httpx

from ..tasks import GPU_PRICES
from . import facts as facts_mod
from . import install as install_mod
from . import coldstart, gguf_copy, profiles, proxy, sizing, store
from .engine import EngineError, EngineProcess, FakeEngine, fake_enabled, free_port, llama_video

IDLE = float(os.environ.get("AISTUDIO_LLM_IDLE", "180"))
LEASE = float(os.environ.get("AISTUDIO_LLM_LEASE", "1800"))
ACTIVE = ("starting", "loading", "ready")
# A chat's image or video that was uploaded first (PUT /v1/files/<sha256>.<ext>): {"type": "video_url",
# "video_url": {"url": "upload:<sha256>.mp4"}}. Videos go this way so they aren't sent again with every message.
UPLOAD = "upload:"
MEDIA_PARTS = ("image_url", "video_url")
# After Stop, a container gets this long to finish the requests in progress, then exits whatever is still open (a
# chat stream nobody reads any more would otherwise keep the GPU, and its bill, running).
STOP_GRACE = float(os.environ.get("AISTUDIO_LLM_STOP_GRACE", "20"))


# The settings that name a model's Modal container (its class, GPUs and snapshot revision). Saving any setting gives the
# model a new ``updated``, so a request built from the saved settings while an older container is up names another
# container, and Modal starts a second one for it (a keepalive, a chat, even the Stop meant for the running one).
VARIANT_KEYS = ("gpu", "count", "updated", "snapshot", "engine")


def variant(m: dict) -> dict:
    """The container-naming settings of manifest ``m`` (kept with a start and in the container's state)."""
    return {k: m.get(k) for k in VARIANT_KEYS}


def live_manifest(m: dict, running: object) -> dict:
    """``m`` with the container-naming settings of the container that is up, from its state or its start's floor
    record; ``m`` itself when the record doesn't say (one from before these were kept). A recorded ``None`` counts:
    a model saved without an ``updated`` runs as revision "" until it's restarted with the new one."""
    if not isinstance(running, dict) or "updated" not in running:
        return m
    return {**m, **{k: running[k] for k in VARIANT_KEYS if k in running}}


def stopping(s: dict, stop_at: float | None) -> dict:
    """The state as the app should see it once Stop is pressed: "stopping" until the container is gone (it finishes
    the requests in progress first, up to ``STOP_GRACE`` seconds, then exits), not "ready" right up to "cold"."""
    if s.get("state") in ("loading", "ready") and stop_pressed(s, stop_at):
        return {**s, "state": "stopping", "phase": "Shutting down the GPU", "progress": None}
    return s


def stop_pressed(current: dict, stop_at: float | None) -> bool:
    """Whether Stop was pressed for this container: the front desk's ``<id>:stop`` time is after the container's
    start (an older Stop was for an earlier container). ``current`` is the container's published state."""
    started = current.get("started")
    return bool(stop_at) and started is not None and stop_at > started


def check_window(context, native: int | None) -> None:
    """Raises ``ValueError`` for a context above the model's window or the 1M cap."""
    if not context or int(context) <= 0:
        return
    window = min(native or sizing.MAX_CONTEXT, sizing.MAX_CONTEXT)
    if int(context) > window:
        why = "the 1M cap" if native is None or native > sizing.MAX_CONTEXT else f"this model's window ({native} tokens)"
        raise ValueError(f"{int(context)} tokens is more than {why}")


class LLMService:
    billed = True  # the Modal prices apply (a GPU box is paid for by the hour, not by these)
    allows_local_files = False  # file:// links read this machine's disk: only a server that runs here may

    def __init__(self, models_root: Path, http: Callable[[], httpx.AsyncClient] | None = None,
                 idle: float = IDLE, lease: float = LEASE, sync_http: Callable[[], httpx.Client] | None = None,
                 host: sizing.MacHost | None = None):
        self.models_root, self._http, self.idle, self.lease = models_root, http, idle, lease
        self.host = host  # this Mac (sizing plans for it alone) or None
        self._sync_http = sync_http
        self.last_chat: dict[str, float] = {}
        self.warmed: dict[str, float] = {}
        # The job API's uploads (create_app sets it): where ``upload:`` media are. The engines read the same folder.
        self.files = None
        # The last manifest read for each model, and the models seen fully installed: a read can find nothing for
        # a moment while the Volume reloads (writes from other containers), which answered "no model X" to chats
        # and auto mode's reviewer mid-reply. Removing a model forgets it.
        self._known: dict[str, dict] = {}
        self._seen_installed: set[str] = set()
        # Mac copies (GGUF conversions) running here, for the base class's in-process hooks.
        self._gguf_local: dict[str, dict] = {}
        self._gguf_cancels: dict[str, threading.Event] = {}

    # MARK: hooks a deployment implements

    async def _engine_state(self, mid: str, m: dict) -> dict:
        raise NotImplementedError

    async def _engine_warm(self, mid: str, m: dict) -> None:
        raise NotImplementedError

    async def _engine_ping(self, mid: str, m: dict) -> None:
        raise NotImplementedError

    async def _engine_stop(self, mid: str, m: dict) -> None:
        raise NotImplementedError

    def _engine_chat(self, mid: str, m: dict, body: dict) -> AsyncIterator[bytes]:
        raise NotImplementedError

    async def _until_ready(self, mid: str, m: dict, poll: float = 1.0) -> None:
        """Starts the engine if it isn't running and waits until it's ready. Raises ``EngineError`` when the start
        fails or is stopped. A deployment sends a chat only after this: a chat sent while no engine runs would wait
        in a queue that a client who leaves (or Stop) can't empty. Cancelling the caller just ends the wait."""
        await self._engine_warm(mid, m)
        while True:
            s = await self._engine_state(mid, m)
            state = s.get("state")
            if state == "ready":
                return
            if state == "failed":
                raise EngineError(f"the model failed to start: {s.get('error')}")
            if state not in ACTIVE:
                raise EngineError("the model was stopped before it was ready")
            await asyncio.sleep(poll)

    async def _start_install(self, manifest: dict, files: list[dict], tokens: dict) -> dict:
        raise NotImplementedError

    def _installs(self) -> dict[str, dict]:
        raise NotImplementedError

    def _cancel_install(self, mid: str) -> None:
        raise NotImplementedError

    # Mac copies (llm/gguf_copy.py): a deployment may run the conversion elsewhere (Modal: a CPU container).

    def _gguf_states(self) -> dict[str, dict]:
        return dict(self._gguf_local)

    async def _start_gguf(self, mid: str, manifest: dict) -> dict:
        llama = os.environ.get("AISTUDIO_LLAMA_DIR")
        if not llama or not (Path(llama) / "build" / "bin" / "llama-quantize").exists():
            raise ValueError("this server can't convert to GGUF")
        cancel = threading.Event()
        self._gguf_cancels[mid] = cancel
        self._gguf_local[mid] = {"state": "starting"}
        started = time.monotonic()

        def progress(p: dict) -> None:
            self._gguf_local[mid] = {**self._gguf_local.get(mid, {}), **p}

        def run() -> None:
            work = Path(tempfile.mkdtemp(prefix="gguf-work-"))
            try:
                gguf_copy.run(self.models_root, mid, Path(llama), work, progress, cancel.is_set)
                if self.billed:
                    progress({"usd": round(gguf_copy.usd_for(time.monotonic() - started), 4)})
            except BaseException as e:  # noqa: BLE001
                progress({"state": "cancelled" if isinstance(e, InterruptedError) else "failed",
                          "error": f"{type(e).__name__}: {e}"})
            finally:
                shutil.rmtree(work, ignore_errors=True)

        threading.Thread(target=run, daemon=True, name=f"llm-gguf-{mid}").start()
        return self._gguf_local[mid]

    async def _cancel_gguf(self, mid: str) -> None:
        """Asks a running conversion to stop; with none running, forgets its last state."""
        if self._gguf_local.get(mid, {}).get("state") in ("starting", "running"):
            if (ev := self._gguf_cancels.get(mid)) is not None:
                ev.set()
        else:
            self._gguf_local.pop(mid, None)

    async def gguf_plan(self, mid: str) -> dict:
        await self._reload()
        self.manifest(mid)
        return gguf_copy.plan(self.models_root, mid)

    async def gguf_start(self, mid: str, force: bool = False) -> dict:
        """Starts a Mac copy. A finished copy is returned as it is (converting again costs money) unless ``force``."""
        await self._reload()
        manifest = self.manifest(mid)
        if self._gguf_states().get(mid, {}).get("state") in ("starting", "running"):
            raise FileExistsError(f"{mid} is already being converted")
        if not force and (await self.gguf_state(mid))["state"] == "done":
            return await self.gguf_state(mid)
        p = gguf_copy.plan(self.models_root, mid)
        if not p["possible"]:
            raise ValueError(p["reason"])
        if p["asIs"]:
            return {"state": "done", "asIs": True, "files": gguf_copy.files(self.models_root, mid)}
        return await self._start_gguf(mid, manifest)

    async def gguf_state(self, mid: str) -> dict:
        await self._reload()
        self.manifest(mid)
        s = self._gguf_states().get(mid)
        if s is not None and s.get("state") in ("starting", "running", "failed", "cancelled"):
            return {"phase": None, "progress": None, "error": None, **s}
        listed = gguf_copy.files(self.models_root, mid)
        if listed:
            return {"state": "done", "phase": None, "progress": None, "error": None, "files": listed,
                    **({"usd": s["usd"]} if s and "usd" in s else {})}
        if s is not None and s.get("state") == "done":
            return {"phase": None, "progress": None, "error": None, **s}
        return {"state": "none", "phase": None, "progress": None, "error": None, "files": []}

    async def gguf_cancel(self, mid: str) -> dict:
        await self._reload()
        self.manifest(mid)
        if self._gguf_states().get(mid, {}).get("state") in ("starting", "running"):
            await self._cancel_gguf(mid)
            return {**await self.gguf_state(mid), "cancelling": True}
        await self._cancel_gguf(mid)
        shutil.rmtree(gguf_copy.out_dir(self.models_root, mid), ignore_errors=True)
        await self._commit()
        return {"state": "none", "phase": None, "progress": None, "error": None, "files": []}

    async def gguf_refresh(self) -> None:  # before serving a file: a copy committed by another container shows up
        await self._reload()

    def gguf_file(self, mid: str, name: str) -> Path:
        return gguf_copy.file_path(self.models_root, mid, name)

    async def _coldstarts(self, mid: str) -> list:  # the model's last boots, oldest first (coldstart.py)
        return []

    async def _reload(self) -> None:  # the volume, where writes from other containers show up
        pass

    async def _commit(self) -> None:
        pass

    # MARK: links

    async def _facts(self, link: str, tokens: dict, quant: str | None = None) -> facts_mod.Facts:
        if fake_enabled() and str(link).startswith("fake/"):
            return fake_facts(str(link))
        ref = facts_mod.parse_link(link)
        if isinstance(ref, facts_mod.LocalRef) and not self.allows_local_files:
            raise facts_mod.LinkError("file links work only with a server on this Mac")
        client = self._http() if self._http else None
        try:
            return await facts_mod.inspect(ref, tokens, client, self._sync_http, quant)
        finally:
            if client is not None:
                await client.aclose()

    @staticmethod
    def _tokens(body: dict) -> dict:
        """Logins for this request: the app's (used once, never stored), else the server's own."""
        return {"huggingface": body.get("hfToken") or os.environ.get("HF_TOKEN") or None,
                "civitai": body.get("civitaiToken") or os.environ.get("CIVITAI_TOKEN") or None}

    async def inspect(self, body: dict) -> dict:
        f = await self._facts(str(body["url"]), self._tokens(body), body.get("quant"))
        profile = profiles.guess(f)
        plan = sizing.plan(f, body.get("context"), profiles.kv_dtype_bytes(profile["engineArgs"]), host=self.host)
        await self._reload()
        return {"facts": f.public(), "profile": profile, "plan": plan, "suggestedId": self._free_id(f.repo),
                "name": f.repo.split("/")[-1]}

    def _free_id(self, repo: str) -> str:
        base = store.suggest_id(repo)
        mid, n = base, 2
        while store.read(self.models_root, mid) is not None or mid in self._installs():
            mid, n = f"{base[:60]}-{n}", n + 1
        return mid

    async def install(self, body: dict) -> dict:
        tokens = self._tokens(body)
        f = await self._facts(str(body["url"]), tokens, body.get("quant"))
        await self._reload()
        mid = str(body.get("id") or self._free_id(f.repo))
        store.model_dir(self.models_root, mid)  # validates
        running = self._installs().get(mid, {})
        if store.read(self.models_root, mid) is not None and running.get("state") != "failed":
            raise FileExistsError(f"a model named {mid} already exists")
        profile = profiles.guess(f)
        for k in ("toolParser", "reasoningParser", "engineArgs"):
            if k in body:
                profile[k] = body[k]
        check_window(body.get("context"), f.native_context)
        plan = sizing.plan(f, body.get("context"), profiles.kv_dtype_bytes(profile["engineArgs"]), host=self.host)
        gpu, count = body.get("gpu"), body.get("count")
        option = None
        if gpu:
            count = int(count or 1)
            option = next((o for o in plan["options"] if o["gpu"] == gpu and o["count"] == count), None)
            if option is None or not option["fits"]:
                raise ValueError(f"{f.repo} doesn't fit on {count}× {gpu}"
                                 + (f" ({option['note']})" if option and option["note"] else ""))
        else:
            option = plan["recommended"]
            if option is None:
                raise ValueError(f"{f.repo} doesn't fit on {sizing.max_gpus()} GPUs of any kind")
            gpu, count = option["gpu"], option["count"]
        context = int(body.get("context") or min(plan["context"], option["maxContext"]))
        if option["maxContext"] and context > option["maxContext"]:
            raise ValueError(f"{context} tokens of context don't fit on {count}× {gpu} (at most "
                             f"{option['maxContext']})")
        manifest = store.new_manifest(mid, str(body.get("name") or f.repo.split("/")[-1]), str(body["url"]), f,
                                      profile, gpu, count, context)
        return await self._start_install(manifest, f.download, tokens)

    # MARK: models

    async def listing(self) -> dict:
        await self._reload()
        models = []
        for m in store.listing(self.models_root):
            models.append({**m, "efforts": profiles.efforts(m), "status": await self.status(m["id"], m)})
        out = {"models": models, "installs": {k: v for k, v in self._installs().items() if v.get("state") != "done"}}
        if self.host:
            out["host"] = self.host.public()
        return out

    def manifest(self, mid: str) -> dict:
        m = store.read(self.models_root, mid)
        if m is None:
            if mid in self._known:  # a read during a Volume reload: the model is still there
                return self._known[mid]
            raise LookupError(f"no model {mid}")
        self._known[mid] = m
        return m

    async def plan(self, mid: str, context: int | None = None) -> dict:
        """The GPU options for an installed model (from the facts kept at install), and its current choice."""
        await self._reload()
        m = self.manifest(mid)
        if not m.get("facts"):
            raise ValueError(f"{mid} was installed before GPU plans were kept; remove and add it again to change it")
        f = facts_mod.Facts(**m["facts"])
        p = sizing.plan(f, context or m.get("context"), profiles.kv_dtype_bytes(m.get("engineArgs") or []),
                        host=self.host)
        return {**p, "current": {"gpu": m["gpu"], "count": m["count"], "context": m["context"]}}

    async def update(self, mid: str, changes: dict) -> dict:
        await self._reload()
        before = self.manifest(mid)
        m = store.patch(before, changes)
        if m.get("facts") and {"gpu", "count", "context"} & set(changes):
            if "context" in changes:
                check_window(m["context"], int(m["facts"].get("native_context") or 0) or None)
            p = sizing.plan(facts_mod.Facts(**m["facts"]), m["context"],
                            profiles.kv_dtype_bytes(m.get("engineArgs") or []), host=self.host)
            o = next((o for o in p["options"] if o["gpu"] == m["gpu"] and o["count"] == m["count"]), None)
            if o is None or not o["fits"]:
                raise ValueError(f"{mid} doesn't fit on {m['count']}× {m['gpu']}")
            if m["context"] > o["maxContext"]:
                raise ValueError(f"{m['context']} tokens of context don't fit on {m['count']}× {m['gpu']} "
                                 f"(at most {o['maxContext']})")
        store.write(self.models_root, m)
        self._known[mid] = m
        if before.get("loadFormat") == "processed" and m.get("loadFormat") != "processed":
            # Fast start turned off: its copy of the weights (as big as the checkpoint) goes.
            shutil.rmtree(store.processed_dir(self.models_root, mid), ignore_errors=True)
        await self._commit()
        return {**m, "efforts": profiles.efforts(m)}

    async def remove(self, mid: str) -> bool:
        await self._reload()
        self._cancel_install(mid)
        m = store.read(self.models_root, mid)
        if m is None:
            return False
        if (await self._engine_state(mid, m)).get("state") in ACTIVE:
            await self._engine_stop(mid, m)
        removed = store.remove(self.models_root, mid)
        self._known.pop(mid, None)
        self._seen_installed.discard(mid)
        await self._commit()
        return removed

    # MARK: warmth

    def usd_per_second(self, m: dict) -> float:
        if not self.billed:
            return 0.0
        return (GPU_PRICES.get(m.get("gpu") or "", 0.0) or 0.0) * int(m.get("count") or 1)

    async def status(self, mid: str, m: dict | None = None) -> dict:
        m = m or self.manifest(mid)
        s = await self._engine_state(mid, m)
        kv = {"kvTokens": int(s["kv_tokens"])} if s.get("kv_tokens") else {}
        if s.get("max_concurrency"):
            kv["maxConcurrency"] = float(s["max_concurrency"])
        now = time.time()
        started = s.get("started")
        uptime = max(0.0, (s.get("ended") or now) - started) if started else 0.0
        price = self.usd_per_second({**m, "gpu": s.get("gpu") or m.get("gpu"), "count": s.get("count") or m.get("count")})
        return {**kv, "id": mid, "state": s.get("state", "cold"), "phase": s.get("phase"), "progress": s.get("progress"),
                "error": s.get("error"), "gpu": s.get("gpu") or m.get("gpu"), "count": s.get("count") or m.get("count"),
                "uptime": round(uptime, 1), "usdPerSecond": price, "costUSD": round(uptime * price, 4),
                "idleSeconds": self.idle, "leaseSeconds": self.lease,
                "lastChat": self.last_chat.get(mid),
                # Seconds since the start was asked for, while starting (the app compares it with the typical start).
                "bootSeconds": round(now - (s.get("requested") or started or now), 1)
                if s.get("state") in ("starting", "loading") else None,
                "coldStart": coldstart.summary(await self._coldstarts(mid), m.get("updated"))}

    async def warm(self, mid: str) -> dict:
        m = self._installed(mid)
        self.warmed[mid] = time.time()
        await self._engine_warm(mid, m)
        return await self.status(mid, m)

    async def keepalive(self, mid: str) -> dict:
        m = self._installed(mid)
        last = max(self.last_chat.get(mid, 0.0), self.warmed.get(mid, 0.0))
        s = await self.status(mid, m)
        if time.time() - last > self.lease:
            return {**s, "ignored": True}
        if s["state"] in ACTIVE:
            await self._engine_ping(mid, m)
        return s

    async def stop(self, mid: str) -> dict:
        m = self.manifest(mid)
        self.warmed.pop(mid, None)
        await self._engine_stop(mid, m)
        return await self.status(mid, m)

    def _installed(self, mid: str) -> dict:
        m = self.manifest(mid)
        if store.installed(self.models_root, mid):
            self._seen_installed.add(mid)
        elif mid not in self._seen_installed:  # not a Volume reload hiding a model that was installed
            raise LookupError(f"{mid} is still installing")
        return m

    # MARK: chat

    def chat(self, mid: str, body: dict) -> tuple[bool, AsyncIterator[bytes]]:
        """(streaming?, the bytes to send). Raises before anything is sent when the model or body is wrong."""
        m = self._installed(mid)
        if not isinstance(body.get("messages"), list) or not body["messages"]:
            raise ValueError("expected messages")
        body = {**body, "messages": self.resolve_uploads(m, body["messages"])}
        self.last_chat[mid] = time.time()
        stream = bool(body.get("stream"))
        body = profiles.apply_effort({**body, "model": mid}, m)
        if stream:
            body["stream_options"] = {**(body.get("stream_options") or {}), "include_usage": True}
        if m.get("engine") == "edge0":
            body = edge0_body(m, body)
        upstream = self._engine_chat(mid, m, body)
        if not stream:
            return False, upstream

        async def status():
            s = await self.status(mid, m)
            return {k: s[k] for k in ("state", "phase", "progress", "gpu", "count")}

        return True, proxy.relay(upstream, status, self.usd_per_second(m))


    def resolve_uploads(self, m: dict, messages: list) -> list:
        """The messages with each ``upload:<name>`` image or video URL swapped for the uploaded file's ``file://``
        URL (vLLM reads it from the uploads folder, see ``engine.vllm_command``). Raises ``ValueError`` for media a
        model can't take, ``LookupError`` for an upload the server doesn't have (pruned: upload it again)."""
        out = []
        for msg in messages:
            content = msg.get("content") if isinstance(msg, dict) else None
            if not isinstance(content, list):
                out.append(msg)
                continue
            parts = []
            for part in content:
                kind = part.get("type") if isinstance(part, dict) else None
                if kind in MEDIA_PARTS:
                    llama = m.get("engine") == "llamacpp"
                    if kind == "video_url" and (not m.get("vision") or (llama and not llama_video(m))):
                        why = (" here: install ffmpeg (brew install ffmpeg)" if llama and m.get("mmproj")
                               and m.get("gpu") == sizing.MAC_GPU else "")
                        raise ValueError(f"{m.get('name') or m['id']} can't watch videos{why}")
                    url = (part.get(kind) or {}).get("url") if isinstance(part.get(kind), dict) else None
                    if isinstance(url, str) and url.startswith(UPLOAD):
                        name = url[len(UPLOAD):]
                        resolved = self._upload_url(name)
                        # llama.cpp reads local media only relative to its --media-path (the uploads folder).
                        part = {**part, kind: {**part[kind], "url": f"file://{name}" if llama and llama_video(m) else resolved}}
                parts.append(part)
            out.append({**msg, "content": parts})
        return out

    def _upload_url(self, name: str) -> str:
        from ..files import is_name

        if not is_name(name):
            raise ValueError(f"bad upload name {name!r}")
        if self.files is None or not self.files.exists(name):
            raise LookupError(f"{name} isn't on the server; upload it first")
        self.files.touch(name)
        # Absolute, but not resolved: on Modal /uploads is a link to this container's own mount of the Volume, and
        # the GPU container only knows it as /uploads.
        return self.files.path(name).absolute().as_uri()


# What edge0-strata's chat completions take (it answers 400 to any other field).
EDGE0_FIELDS = {"model", "messages", "stream", "stream_options", "tools", "tool_choice", "parallel_tool_calls",
                "temperature", "top_p", "top_k", "max_tokens", "max_completion_tokens", "seed", "stop",
                "presence_penalty", "frequency_penalty", "chat_template_kwargs", "reasoning_effort"}
EDGE0_MESSAGE_FIELDS = {"role", "content", "tool_calls", "tool_call_id", "reasoning_content"}


def edge0_body(m: dict, body: dict) -> dict:
    """A chat body Edge0's engine accepts: only the fields it knows, text-only messages, thinking set by a
    ``reasoning_effort`` level or switched off by ``enable_thinking`` (not both). Raises ``ValueError`` for images and videos (it can't read them)."""
    out = {k: v for k, v in body.items() if k in EDGE0_FIELDS}
    kwargs = out.pop("chat_template_kwargs", None) or {}
    if "enable_thinking" in kwargs:
        out["chat_template_kwargs"] = {"enable_thinking": bool(kwargs["enable_thinking"])}
        out.pop("reasoning_effort", None)  # both at once is refused
    stream_options = out.get("stream_options")
    if isinstance(stream_options, dict):
        out["stream_options"] = {k: v for k, v in stream_options.items() if k == "include_usage"}
    messages = []
    for msg in out.get("messages") or []:
        if not isinstance(msg, dict):
            messages.append(msg)
            continue
        msg = {k: v for k, v in msg.items() if k in EDGE0_MESSAGE_FIELDS}
        if isinstance(msg.get("content"), list):
            if any(isinstance(p, dict) and p.get("type") in MEDIA_PARTS for p in msg["content"]):
                raise ValueError(f"{m.get('name') or m['id']} can't read images or videos")
        messages.append(msg)
    out["messages"] = messages
    return out


def local_media(messages: list, root: Path) -> list[Path]:
    """The files under ``root`` that messages' ``file://`` image and video URLs point at."""
    out = []
    for msg in messages:
        content = msg.get("content") if isinstance(msg, dict) else None
        for part in content if isinstance(content, list) else []:
            kind = part.get("type") if isinstance(part, dict) else None
            url = part.get(kind, {}).get("url") if kind in MEDIA_PARTS and isinstance(part.get(kind), dict) else None
            if isinstance(url, str) and url.startswith("file://"):
                path = Path(url[len("file://"):])
                if path.is_relative_to(root):
                    out.append(path)
    return out


def fake_facts(link: str) -> facts_mod.Facts:
    """A tiny made-up model for ``fake/<name>`` links (AISTUDIO_FAKE_LLM=1): app tests without Hugging Face."""
    name = link.split("/", 1)[1] or "tiny"
    return facts_mod.Facts(
        repo=f"fake/{name}", revision="main", sha="0" * 40, architecture="FakeForCausalLM", model_type="qwen3",
        weight_bytes=16_000_000_000, files=1, quant={}, dtype="bfloat16", native_context=32768, vision="vl" in name,
        layers=32, attention_layers=32, attention_heads=32, kv_heads=8, head_dim=128, kv_lora_rank=0,
        rope_head_dim=0, sliding_window=0, experts=0, gated=False, chat_template="<think><tool_call>",
        download=[{"name": "config.json", "size": 2}, {"name": "model.safetensors", "size": 8}])


def fake_fetch(repo: str, revision: str, name: str, dest: Path, token: str | None) -> None:
    (dest / name).write_bytes(b"{}" if name.endswith(".json") else b"\0" * 8)


def local_engine(manifest: dict, models_root: Path, on_status) -> EngineProcess:
    """An engine on a free port of this machine (not the fixed 8000)."""
    return EngineProcess(manifest, models_root, on_status, port=free_port())


def _reap_stale(pid_file: Path) -> None:
    """Kills an engine a previous server process left behind (its pid is in ``pid_file``), then deletes the file."""
    try:
        pid = int(pid_file.read_text().split()[0])
        cmd = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout
        if any(k in cmd for k in ("llama-server", "vllm", "strata")):
            os.kill(pid, signal.SIGTERM)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.1)
            else:
                os.kill(pid, signal.SIGKILL)
    except Exception:  # noqa: BLE001
        pass
    pid_file.unlink(missing_ok=True)


class LocalLLMService(LLMService):
    """Engines as processes on this machine, one model at a time (the GPUs are this machine's). Installs run in
    threads. With ``AISTUDIO_FAKE_LLM=1`` the engine is ``FakeEngine`` and ``fake/…`` links install instantly."""

    billed = False
    allows_local_files = True

    def __init__(self, models_root: Path, http=None, fetch: install_mod.FetchFile | None = None,
                 engine_factory=None, idle: float = IDLE, lease: float = LEASE, billed: bool | None = None,
                 sync_http=None, fetch_url: install_mod.FetchURL | None = None,
                 host: sizing.MacHost | None = None, pid_file: Path | None = None):
        super().__init__(models_root, http, idle, lease, sync_http, host)
        self.pid_file = pid_file
        if pid_file is not None:
            _reap_stale(pid_file)
        if billed is not None:
            self.billed = billed
        self.fetch, self.fetch_url = fetch, fetch_url
        self.engine_factory = engine_factory or (FakeEngine if fake_enabled() else local_engine)
        self.states: dict[str, dict] = {}
        self.engine: tuple[str, object] | None = None
        self.activity: dict[str, float] = {}
        self.streams: dict[str, int] = {}
        self.lock = asyncio.Lock()
        self.install_states: dict[str, dict] = {}
        self.install_cancels: dict[str, threading.Event] = {}
        self.reaper: asyncio.Task | None = None
        self.history: dict[str, list] = {}

    async def _coldstarts(self, mid):
        return self.history.get(mid, [])

    # engine pid file: lets the next start kill an engine this process left behind

    def _write_pid(self, proc) -> None:
        pid = getattr(getattr(proc, "proc", None), "pid", None)
        if self.pid_file is not None and pid:
            try:
                self.pid_file.write_text(str(pid))
            except OSError:
                pass

    def _drop_pid(self) -> None:
        if self.pid_file is not None:
            self.pid_file.unlink(missing_ok=True)

    def shutdown(self) -> None:
        """Stops the running engine (if any) and forgets its pid. Sync and idempotent."""
        engine, self.engine = self.engine, None
        if engine is not None:
            try:
                engine[1].stop()
            finally:
                print("[aistudio] stopped the engine", flush=True)
        self._drop_pid()

    # installs

    async def _start_install(self, manifest, files, tokens):
        mid = manifest["id"]
        cancel = threading.Event()
        self.install_cancels[mid] = cancel
        self.install_states[mid] = {"state": "starting", "name": manifest["name"]}
        fetch = self.fetch or (fake_fetch if manifest["repo"].startswith("fake/") else None)

        def progress(p):
            self.install_states[mid] = {**self.install_states.get(mid, {}), **p}

        def run():
            try:
                install_mod.install(self.models_root, manifest, files, tokens, progress, cancel.is_set, fetch,
                                    self.fetch_url)
            except BaseException as e:  # noqa: BLE001
                progress({"state": "cancelled" if isinstance(e, InterruptedError) else "failed",
                          "error": f"{type(e).__name__}: {e}"})

        threading.Thread(target=run, daemon=True, name=f"llm-install-{mid}").start()
        return {"id": mid, **self.install_states[mid]}

    def _installs(self):
        return dict(self.install_states)

    def _cancel_install(self, mid):
        if (ev := self.install_cancels.get(mid)) is not None:
            ev.set()
        self.install_states.pop(mid, None)

    # engines

    async def _engine_state(self, mid, m):
        s = dict(self.states.get(mid) or {"state": "cold"})
        if s.get("state") in ACTIVE and (self.engine is None or self.engine[0] != mid):
            s["state"] = "cold"
        elif s.get("state") == "ready" and (proc := self.engine[1] if self.engine else None) is not None:
            if getattr(proc, "kv_tokens", 0):
                s["kv_tokens"], s["max_concurrency"] = proc.kv_tokens, getattr(proc, "max_concurrency", 0.0)
        return s

    def _set(self, mid, **kw):
        self.states[mid] = {**self.states.get(mid, {}), **kw}

    async def _engine_warm(self, mid, m):
        async with self.lock:
            if self.engine and self.engine[0] == mid and self.states.get(mid, {}).get("state") in ACTIVE:
                self.activity[mid] = time.monotonic()
                return
            if self.engine:
                other, proc = self.engine
                self.engine = None
                await asyncio.to_thread(proc.stop)
                self._drop_pid()
                self._set(other, state="cold", ended=time.time())

            clock = coldstart.ColdStartClock()

            def on_status(phase, progress):
                state = "ready" if phase == "Ready" else ("loading" if phase != "Starting engine" else "starting")
                self._set(mid, state=state, phase=phase, progress=progress)
                clock.phase(phase)

            proc = self.engine_factory(m, self.models_root, on_status)
            self.engine = (mid, proc)
            self.states[mid] = {"state": "starting", "phase": "Starting engine", "progress": None,
                                "started": time.time(), "gpu": m.get("gpu"), "count": m.get("count")}
            self.activity[mid] = time.monotonic()

            def boot():
                try:
                    proc.start()
                    self._write_pid(proc)
                    proc.wait_ready()
                    record = clock.finish(gpu=m.get("gpu"), count=m.get("count"), updated=m.get("updated"),
                                          loadFormat=m.get("loadFormat") or "auto")
                    self.history[mid] = coldstart.remember(self.history.get(mid), record)
                except BaseException as e:  # noqa: BLE001
                    self._set(mid, state="failed", error=str(e)[:4000], ended=time.time())
                    if self.engine and self.engine[1] is proc:
                        self.engine = None
                    proc.stop()
                    self._drop_pid()

            threading.Thread(target=boot, daemon=True, name=f"llm-boot-{mid}").start()
            if self.reaper is None or self.reaper.done():
                self.reaper = asyncio.create_task(self._reap())

    async def _engine_ping(self, mid, m):
        self.activity[mid] = time.monotonic()

    async def _engine_stop(self, mid, m):
        async with self.lock:
            if self.engine and self.engine[0] == mid:
                _, proc = self.engine
                self.engine = None
                await asyncio.to_thread(proc.stop)
                self._drop_pid()
                self._set(mid, state="cold", phase=None, progress=None, ended=time.time())

    async def _reap(self):
        while self.engine is not None:
            await asyncio.sleep(min(1.0, self.idle / 4))
            if self.engine is None:
                break
            mid = self.engine[0]
            if self.streams.get(mid):
                continue
            if time.monotonic() - self.activity.get(mid, 0) > self.idle:
                await self._engine_stop(mid, None)

    async def _engine_chat(self, mid, m, body):
        await self._engine_warm(mid, m)
        self.streams[mid] = self.streams.get(mid, 0) + 1
        try:
            while True:
                s = self.states.get(mid, {})
                if s.get("state") == "ready":
                    break
                if s.get("state") == "failed":
                    raise EngineError(s.get("error") or "the model failed to start")
                if self.engine is None or self.engine[0] != mid:
                    raise EngineError("the model was stopped")
                await asyncio.sleep(0.2)
            proc = self.engine[1]
            async for chunk in proc.chat(body):
                self.activity[mid] = time.monotonic()
                yield chunk
        finally:
            self.streams[mid] -= 1
            self.activity[mid] = time.monotonic()
