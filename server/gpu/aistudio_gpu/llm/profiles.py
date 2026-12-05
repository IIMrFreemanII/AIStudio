"""How vLLM should serve a model: its tool-call parser, its reasoning parser, and extra engine flags.

Parsers are guessed from the chat template first (it shows the tool-call format the model was trained on), then
from the model type. Everything here is a default: the install sheet and ``PATCH /v1/llm/models/{id}`` can change it.
"""

from __future__ import annotations

from .facts import Facts

# model_type prefix → (tool parser, reasoning parser, extra flags). The first match wins.
BY_TYPE: list[tuple[str, str | None, str | None, list[str]]] = [
    # Qwen4 (Qwen4-35B-A3B and its fine-tunes): vLLM's recipe (recipes.vllm.ai/Qwen/Qwen4-35B-A3B), served from the
    # qwen4 vLLM image (``vllm_image``). Its KV cache is trained for NVFP4, the sparse-attention indexer's cache is
    # fp8, the tokenizer is the repo's own code (the pinned copy ``facts.QWEN4_CODE`` installs) and FlashInfer's
    # autotune is skipped (a faster start for slightly slower prefill). Before "qwen4": Flash-Next is qwen4_exp.
    ("qwen4_moe", "qwen4", "qwen4",
     ["--kv-cache-dtype", "nvfp4", "--attention-config", '{"indexer_kv_dtype":"fp8"}', "--trust-remote-code",
      "--disable-flashinfer-autotune"]),
    # Qwen3.8-Flash-Next (Qwen4 preview): vLLM's recipe (recipes.vllm.ai/Qwen/Qwen3.8-Flash-Next).
    ("qwen4", "qwen3_coder", "qwen3", ["--kv-cache-dtype", "fp8"]),
    ("qwen3_5", "qwen3_coder", "qwen3", []),
    ("qwen3_next", "hermes", "qwen3", []),
    ("qwen3", "hermes", "qwen3", []),
    ("qwen2", "hermes", None, []),
    # DeepSeek V4.1 (Flash): vLLM's recipe (recipes.vllm.ai/deepseek-ai/DeepSeek-V4.1-Flash). Its tokenizer mode renders
    # the prompt (thinking and effort included), and the n-gram ("Engram") tables stay in host memory.
    ("deepseek_v41", "deepseek_v41", "deepseek_v41",
     ["--tokenizer-mode", "deepseek_v41", "--kv-cache-dtype", "fp8", "--engram-config", '{"cpu_offload":true}']),
    ("deepseek_v3", "deepseek_v3", "deepseek_r1", []),
    ("deepseek", "deepseek_v3", "deepseek_r1", []),
    ("gpt_oss", "openai", "openai_gptoss", []),
    ("glm4_moe", "glm45", "glm45", []),
    ("llama4", "llama4_pythonic", None, []),
    ("llama", "llama3_json", None, []),
    ("mistral", "mistral", None, []),
    ("gemma3", "pythonic", None, []),
]


# Families whose parsers are known for sure: the chat-template guesses below don't change them (V4.1's template
# describes its own tool-call format in prose, which could read as another's).
FIXED = ("deepseek_v41", "qwen4_moe")

# Reasoning parsers that split on <think>…</think> (gpt-oss marks its reasoning by channels instead).
THINK_TAG_PARSERS = ("qwen3", "deepseek_r1")


def guess(f: Facts) -> dict:
    """{"toolParser", "reasoningParser", "engineArgs"} for a model."""
    if f.engine == "edge0":
        # Edge0's engine renders the chat template, parses tool calls and splits thinking itself; "edge0" marks that.
        return {"toolParser": "edge0", "reasoningParser": "edge0", "engineArgs": []}
    if f.engine == "llamacpp":
        # llama.cpp reads tool calls through the model's own chat template (--jinja); "llama.cpp" marks that its
        # reasoning format splits out <think> blocks.
        qwen4 = "reasoning_effort" in f.chat_template and "xhigh" in f.chat_template  # Qwen4's template
        return {"toolParser": "llama.cpp",
                "reasoningParser": "qwen4" if qwen4 else "llama.cpp" if "<think>" in f.chat_template else None,
                "engineArgs": []}
    mt = f.model_type.lower()
    tool, reasoning, args = None, None, []
    for prefix, t, r, a in BY_TYPE:
        if mt.startswith(prefix):
            tool, reasoning, args = t, r, list(a)
            break
    if mt.startswith(FIXED):
        return {"toolParser": tool, "reasoningParser": reasoning, "engineArgs": args}
    tpl = f.chat_template
    if tpl:
        if "<function=" in tpl and "<tool_call>" in tpl:
            tool = "qwen3_coder"
        elif "<tool_call>" in tpl and tool is None:
            tool = "hermes"
        if "<think>" in tpl and reasoning is None:
            reasoning = "deepseek_r1" if "deepseek" in mt else "qwen3"
        elif "<think>" not in tpl and reasoning in THINK_TAG_PARSERS:
            # A model of a thinking family that never thinks (Qwen3-…-Instruct-2507, DeepSeek-V3-0324): these
            # parsers count everything before a </think> that never comes as thinking, hiding the whole answer.
            reasoning = None
    if tool is None:
        tool = "hermes"
    return {"toolParser": tool, "reasoningParser": reasoning, "engineArgs": args}


# NVFP4 KV: 4-bit values plus an fp8 scale per 16 (4.5 bits).
NVFP4_BYTES = 0.5625


def kv_dtype_bytes(engine_args: list[str]) -> float:
    for i, a in enumerate(engine_args):
        if a.startswith("--kv-cache-dtype"):
            value = a.split("=", 1)[1] if "=" in a else (engine_args[i + 1] if i + 1 < len(engine_args) else "")
            return 1 if value.startswith("fp8") else NVFP4_BYTES if value.startswith("nvfp4") else 2
    return 2


# Model types served from their own vLLM image (modal_app picks the container class by this): types the pinned vLLM
# release doesn't know yet.
VLLM_IMAGES = {"qwen4_moe": "qwen4"}


def vllm_image(m: dict) -> str | None:
    """The vLLM image a manifest's model needs besides the default one ("qwen4"), else None."""
    if m.get("engine", "vllm") != "vllm":
        return None
    mt = str(m.get("modelType") or (m.get("facts") or {}).get("model_type") or "").lower()
    return next((image for prefix, image in VLLM_IMAGES.items() if mt.startswith(prefix)), None)


# MARK: thinking effort

_LEVELS = ["low", "medium", "high"]
_SWITCH = ["off", "on"]
_HYBRID = ("qwen3", "glm45", "llama.cpp")
# Edge0's engine takes a level (its template's low, medium and xhigh, which the engine calls high) or off. "on" is
# what the app sent before it had levels: the template's default.
_EDGE0 = ["off", "low", "medium", "high"]
_EDGE0_ALIASES = {"on": "high"}
# DeepSeek V4.1: off is its chat mode; the levels are its template's efforts (low 50, high 75 = its default, max 100).
_DSV41 = ["off", "low", "medium", "high"]
_DSV41_EFFORT = {"low": "low", "medium": "high", "high": "max", "on": "high"}
# Qwen4: its template's efforts (xhigh, high = its default, low, off), passed as chat_template_kwargs (setting
# enable_thinking as well can conflict with them). With thinking off it wants other sampling (the model card's).
_QWEN4 = ["off", "low", "medium", "high"]
_QWEN4_EFFORT = {"off": "off", "low": "low", "medium": "high", "high": "xhigh", "on": "high"}
QWEN4_NO_THINKING = {"temperature": 0.7, "top_p": 0.8, "top_k": 20, "presence_penalty": 1.5}


def _switch_key(m: dict) -> str | None:
    """The chat-template argument that turns thinking on or off for a hybrid model, else None."""
    parser = m.get("reasoningParser")
    if parser in _HYBRID:
        return "enable_thinking"
    if parser == "deepseek_r1":
        facts = m.get("facts") or {}
        if str(facts.get("model_type") or "").lower().startswith("deepseek_v3"):
            # The manifest keeps no chat template, so also go by the V3.1+ names (R1 shares the model type).
            name = f"{m.get('repo') or ''} {m.get('name') or ''}".lower()
            if "thinking" in str(facts.get("chat_template") or "") or any(v in name for v in ("v3.1", "v3.2", "v3.5")):
                return "thinking"
    return None


def efforts(m: dict) -> list[str]:
    """The thinking levels a model supports, for the app's menu: [] when it can't be controlled."""
    if m.get("reasoningParser") == "openai_gptoss":
        return list(_LEVELS)
    if m.get("engine") == "edge0":
        return list(_EDGE0)
    if m.get("reasoningParser") == "deepseek_v41":
        return list(_DSV41)
    if m.get("reasoningParser") == "qwen4":
        return list(_QWEN4)
    return list(_SWITCH) if _switch_key(m) else []


def apply_effort(body: dict, m: dict) -> dict:
    """Maps body["reasoning_effort"] to the model's own control, in place, and returns body."""
    effort = body.get("reasoning_effort")
    if effort is None:
        return body
    if m.get("reasoningParser") == "openai_gptoss":
        body["reasoning_effort"] = {"off": "low", "on": "medium"}.get(effort, effort)
        return body
    if m.get("engine") == "edge0":  # the engine maps the level onto its template itself
        effort = _EDGE0_ALIASES.get(effort, effort)
        if effort in _EDGE0:
            body["reasoning_effort"] = effort
        else:  # an unknown level would be a 400: the model's default instead
            del body["reasoning_effort"]
        return body
    del body["reasoning_effort"]
    if m.get("reasoningParser") == "qwen4":
        if effort in _QWEN4_EFFORT:  # an unknown level: the model's default
            kwargs = dict(body.get("chat_template_kwargs") or {})
            if m.get("engine") == "llamacpp":  # llama-server sends enable_thinking=true unless told: say it
                kwargs["enable_thinking"] = effort != "off"
            else:
                kwargs.pop("enable_thinking", None)
            kwargs["reasoning_effort"] = _QWEN4_EFFORT[effort]
            body["chat_template_kwargs"] = kwargs
            if effort == "off":
                for k, v in QWEN4_NO_THINKING.items():
                    body.setdefault(k, v)
        return body
    if m.get("reasoningParser") == "deepseek_v41":
        kwargs = dict(body.get("chat_template_kwargs") or {})
        if effort == "off":
            kwargs["thinking"] = False
        elif effort in _DSV41_EFFORT:  # an unknown level: the model's default
            kwargs["thinking"] = True
            kwargs["reasoning_effort"] = _DSV41_EFFORT[effort]
        if kwargs:
            body["chat_template_kwargs"] = kwargs
        return body
    key = _switch_key(m)
    if key:
        kwargs = dict(body.get("chat_template_kwargs") or {})
        kwargs[key] = effort not in ("off", "low")
        body["chat_template_kwargs"] = kwargs
    return body
