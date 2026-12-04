"""Qwen4 (qwen4_moe: Qwen4-35B-A3B and fine-tunes such as OpenUncensored's) on its own vLLM image, and edited
copies of installed models (llm/edit.py)."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from aistudio_gpu.llm import sizing, store
from aistudio_gpu.llm.engine import vllm_command
from aistudio_gpu.llm.facts import QWEN4_CODE, ModelRef, facts_from_config, with_qwen4_code
from aistudio_gpu.llm.profiles import apply_effort, efforts, guess, kv_dtype_bytes, vllm_image

# Qwen/Qwen4-35B-A3B-FP8's config.json (2026-12-04), the parts that matter here.
QWEN4 = {
    "architectures": ["Qwen4MoeForConditionalGeneration"], "model_type": "qwen4_moe", "image_token_id": 248056,
    "language_model_only": False,
    "text_config": {
        "model_type": "qwen4_moe_text", "num_hidden_layers": 40, "hidden_size": 2048, "num_attention_heads": 16,
        "num_key_value_heads": 2, "head_dim": 256, "full_attention_interval": 4,
        "layer_types": (["linear_attention"] * 3 + ["full_attention"]) * 10, "num_experts": 256,
        "num_experts_per_tok": 8, "max_position_embeddings": 1048576, "mtp_num_hidden_layers": 1,
        "ngram_vocab_size_base": 10000000, "ple_embed_dim": 2048, "indexer_head_dim": 128,
    },
    "vision_config": {"model_type": "qwen4_moe_vision", "depth": 27},
    "quantization_config": {"quant_method": "fp8", "activation_scheme": "dynamic", "weight_block_size": [128, 128]},
}
FP8_BYTES = 57_000_000_000
FP8_TABLES = 20_500_000_000


def qwen4_facts(weight_bytes=FP8_BYTES, cpu_bytes=FP8_TABLES, quantized=True):
    config = json.loads(json.dumps(QWEN4))
    if not quantized:
        config.pop("quantization_config")
    f = facts_from_config(ModelRef("Qwen/Qwen4-35B-A3B-FP8"), {"sha": "a" * 40}, config,
                          {"model.safetensors": weight_bytes}, "")
    f.cpu_bytes = cpu_bytes
    return f


def qwen4_manifest(**kw):
    f = qwen4_facts()
    profile = guess(f)
    m = store.new_manifest("qwen4-35b-a3b-fp8", "Qwen4", "Qwen/Qwen4-35B-A3B-FP8", f, profile, "H100", 1, 131072)
    m["mtpLayers"] = 1
    return {**m, **kw}


# MARK: serving


def test_qwen4_gets_its_own_parsers_and_flags():
    f = qwen4_facts()
    assert f.model_type == "qwen4_moe" and f.vision and f.experts == 256 and f.attention_layers == 10
    profile = guess(f)
    assert profile["toolParser"] == "qwen4" and profile["reasoningParser"] == "qwen4"
    args = profile["engineArgs"]
    assert args[args.index("--kv-cache-dtype") + 1] == "nvfp4"
    assert json.loads(args[args.index("--attention-config") + 1]) == {"indexer_kv_dtype": "fp8"}
    assert "--trust-remote-code" in args
    # a chat template that looks like Qwen3's doesn't change them (they are fixed for the family)
    f.chat_template = "<tool_call><function=x></function></tool_call><think>"
    assert guess(f)["toolParser"] == "qwen4"


def test_flash_next_keeps_its_parsers():
    f = qwen4_facts()
    f.model_type = "qwen4_exp"
    assert guess(f)["toolParser"] == "qwen3_coder"


def test_nvfp4_kv_cache_size():
    assert kv_dtype_bytes(["--kv-cache-dtype", "nvfp4"]) == pytest.approx(0.5625)
    assert kv_dtype_bytes(["--kv-cache-dtype=fp8"]) == 1
    assert kv_dtype_bytes([]) == 2


def test_qwen4_fp8_fits_one_h100_with_the_full_window():
    f = qwen4_facts()
    plan = sizing.plan(f, 1_048_576, kv_dtype_bytes(guess(f)["engineArgs"]))
    best = plan["recommended"]
    assert (best["gpu"], best["count"]) == ("H100", 1)
    assert best["maxContext"] == 1_048_576
    assert best["weightsPerGPUGB"] == pytest.approx(36.5, abs=0.1)
    # 10 attention layers × (K and V × 2 heads × 256 × 4.5 bits + the indexer's 132 bytes)
    assert best["kvPerTokenKB"] == pytest.approx(10 * (2 * 2 * 256 * 0.5625 + 132) / 1024, abs=0.1)
    l40s = next(o for o in plan["options"] if o["gpu"] == "L40S" and o["count"] == 1)
    assert not l40s["fits"] and "H100 or newer" in l40s["note"]


def test_qwen4_bf16_needs_more_than_an_h100():
    f = qwen4_facts(113_600_000_000, 41_000_000_000, quantized=False)
    plan = sizing.plan(f, 131072, 0.5625)
    h100 = next(o for o in plan["options"] if o["gpu"] == "H100" and o["count"] == 1)
    assert not h100["fits"]
    assert (plan["recommended"]["gpu"], plan["recommended"]["count"]) == ("H200", 1)


def test_qwen4_thinking_levels():
    m = {"reasoningParser": "qwen4"}
    assert efforts(m) == ["off", "low", "medium", "high"]
    body = apply_effort({"reasoning_effort": "high", "chat_template_kwargs": {"enable_thinking": True}}, m)
    assert body == {"chat_template_kwargs": {"reasoning_effort": "xhigh"}}
    assert apply_effort({"reasoning_effort": "medium"}, m)["chat_template_kwargs"] == {"reasoning_effort": "high"}
    assert apply_effort({"reasoning_effort": "low"}, m)["chat_template_kwargs"] == {"reasoning_effort": "low"}
    off = apply_effort({"reasoning_effort": "off", "temperature": 0.2}, m)
    assert off["chat_template_kwargs"] == {"reasoning_effort": "off"}
    # the model card's sampling for thinking off, unless the request sets its own
    assert off["temperature"] == 0.2 and off["top_p"] == 0.8 and off["presence_penalty"] == 1.5
    assert "chat_template_kwargs" not in apply_effort({"reasoning_effort": "max"}, m)


def test_qwen4_runs_on_its_own_vllm_image():
    assert vllm_image(qwen4_manifest()) == "qwen4"
    assert vllm_image({"modelType": "qwen4_exp"}) is None
    assert vllm_image({"modelType": "qwen4_moe", "engine": "llamacpp"}) is None


def test_qwen4_command_drafts_three_tokens_sharing_the_indexer(tmp_path):
    cmd = vllm_command(qwen4_manifest(), tmp_path, 8000)
    spec = json.loads(cmd[cmd.index("--speculative-config") + 1])
    assert spec == {"method": "mtp", "num_speculative_tokens": 3, "index_share_for_mtp_iteration": True}
    assert cmd[cmd.index("--tool-call-parser") + 1] == "qwen4"
    assert cmd[cmd.index("--kv-cache-dtype") + 1] == "nvfp4"


def test_qwen4_refuses_fast_start_and_snapshots():
    m = qwen4_manifest()
    with pytest.raises(ValueError, match="own vLLM image"):
        store.patch(m, {"snapshot": True})
    with pytest.raises(ValueError, match="own vLLM image"):
        store.patch(m, {"loadFormat": "processed"})
    assert store.patch(m, {"context": 262144})["context"] == 262144


def test_qwen4_installs_qwens_own_tokenizer_code():
    repo_files = [{"name": "config.json", "size": 1}, {"name": "encoding_qwen4.py", "size": 5},
                  {"name": "evil.py", "size": 1}, {"name": "tiktoken.model", "size": 9}]
    out = with_qwen4_code(repo_files)
    names = [d["name"] for d in out]
    assert "evil.py" not in names and "tiktoken.model" in names and "config.json" in names
    code = [d for d in out if d["name"].endswith(".py")]
    assert {d["name"] for d in code} == set(QWEN4_CODE)
    for d in code:
        assert d["url"].startswith("https://huggingface.co/Qwen/Qwen4-35B-A3B/resolve/849378c")
        assert d["sha256"] == QWEN4_CODE[d["name"]][1] and len(d["sha256"]) == 64


# MARK: edited copies


@pytest.fixture
def torch():
    return pytest.importorskip("torch")


def _install(models_root: Path, mid: str, shards: dict, config: dict):
    from safetensors.torch import save_file

    weights = store.weights_dir(models_root, mid)
    weights.mkdir(parents=True)
    index = {}
    for fname, tensors in shards.items():
        save_file(tensors, str(weights / fname), metadata={"format": "pt"})
        index.update({k: fname for k in tensors})
    (weights / "model.safetensors.index.json").write_text(json.dumps({"metadata": {}, "weight_map": index}))
    (weights / "config.json").write_text(json.dumps(config))
    (weights / "tokenizer_config.json").write_text("{}")
    (weights / ".complete").write_text("1")
    store.write(models_root, {"id": mid, "name": "Tiny", "engine": "vllm", "gpu": "H100", "count": 1,
                              "context": 4096, "engineArgs": [], "loadFormat": "auto"})
    return weights


def _fp8(torch, w, block=4):
    rows, cols = w.shape
    amax = w.abs().reshape(rows // block, block, cols // block, block).amax(dim=(1, 3))
    scale = amax / 448
    q = (w / scale.repeat_interleave(block, 0).repeat_interleave(block, 1)).to(torch.float8_e4m3fn)
    return q, scale


def test_edit_targets_map_fused_experts_onto_each_expert():
    from aistudio_gpu.llm.edit import targets

    names = ["m.layers.1.mlp.experts.0.down_proj.weight", "m.layers.1.mlp.experts.0.down_proj.weight_scale_inv",
             "m.layers.1.mlp.experts.10.down_proj.weight", "m.layers.1.mlp.experts.2.down_proj.weight",
             "m.layers.1.self_attn.o_proj.weight"]
    t = targets(["m.layers.1.mlp.experts.down_proj", "m.layers.1.self_attn.o_proj.weight"], names)
    assert t["m.layers.1.mlp.experts.down_proj"] == ["m.layers.1.mlp.experts.0.down_proj.weight",
                                                     "m.layers.1.mlp.experts.2.down_proj.weight",
                                                     "m.layers.1.mlp.experts.10.down_proj.weight"]
    assert t["m.layers.1.self_attn.o_proj.weight"] == ["m.layers.1.self_attn.o_proj.weight"]
    with pytest.raises(ValueError, match="no tensor"):
        targets(["m.layers.2.self_attn.o_proj.weight"], names)


def test_fp8_codes_the_edit_leaves_alone_stay_the_same(torch):
    from aistudio_gpu.llm.edit import decode_fp8, encode_fp8

    torch.manual_seed(0)
    q, scale = _fp8(torch, torch.randn(8, 8))
    again, scale2 = encode_fp8(decode_fp8(q, scale, (4, 4)), scale, (4, 4))
    assert torch.equal(again.view(torch.uint8), q.view(torch.uint8)) and torch.equal(scale2, scale)
    # a value that no longer fits its block raises that block's scale only
    w = decode_fp8(q, scale, (4, 4))
    w[0, 0] = float(scale[0, 0]) * 448 * 2
    _, scale3 = encode_fp8(w, scale, (4, 4))
    assert scale3[0, 0] == pytest.approx(float(scale[0, 0]) * 2) and torch.equal(scale3[1:], scale[1:])


def test_edit_apply_writes_an_edited_copy(tmp_path, torch):
    from safetensors import safe_open
    from safetensors.torch import save_file

    from aistudio_gpu.llm import edit as edits

    torch.manual_seed(1)
    o_proj = torch.randn(8, 6).to(torch.bfloat16)
    e0, s0 = _fp8(torch, torch.randn(8, 8))
    e1, s1 = _fp8(torch, torch.randn(8, 8))
    other = {"m.layers.0.self_attn.o_proj.weight": torch.randn(8, 6).to(torch.bfloat16)}
    config = {"model_type": "tiny", "quantization_config": {"quant_method": "fp8", "weight_block_size": [4, 4]}}
    weights = _install(tmp_path, "tiny-fp8", {
        "a.safetensors": {"m.layers.1.self_attn.o_proj.weight": o_proj,
                          "m.layers.1.mlp.experts.0.down_proj.weight": e0,
                          "m.layers.1.mlp.experts.0.down_proj.weight_scale_inv": s0,
                          "m.layers.1.mlp.experts.1.down_proj.weight": e1,
                          "m.layers.1.mlp.experts.1.down_proj.weight_scale_inv": s1},
        "b.safetensors": other}, config)
    b = torch.zeros(8, 1)
    b[3, 0] = 1.0  # the edit removes row 3's component and flips half of it: row 3 becomes -0.5×
    edit_path = tmp_path / "edit.safetensors"
    save_file({"m.layers.1.self_attn.o_proj.weight.B": b, "m.layers.1.self_attn.o_proj.weight.s": torch.tensor([1.5]),
               "m.layers.1.mlp.experts.down_proj.B": b.clone(), "m.layers.1.mlp.experts.down_proj.s": torch.tensor([1.5])},
              str(edit_path))

    assert edits.plan(tmp_path, "tiny-fp8", edit_path)["tensors"] == 3
    out = edits.apply(tmp_path, "tiny-fp8", edit_path, "tiny-edited", {"repo": "o/e"}, "Tiny edited")
    assert out["tensors"] == 3 and out["worst"]["expected"] == 0.5
    assert out["worst"]["kept"] == pytest.approx(0.5, abs=0.07)  # fp8 rounding of the flipped rows

    new = store.weights_dir(tmp_path, "tiny-edited")
    assert (new / "b.safetensors").read_bytes() == (weights / "b.safetensors").read_bytes()
    assert (new / "tokenizer_config.json").exists() and store.installed(tmp_path, "tiny-edited")
    with safe_open(str(new / "a.safetensors"), framework="pt") as f:
        o2 = f.get_tensor("m.layers.1.self_attn.o_proj.weight").float()
        q0 = f.get_tensor("m.layers.1.mlp.experts.0.down_proj.weight")
        sc0 = f.get_tensor("m.layers.1.mlp.experts.0.down_proj.weight_scale_inv")
    assert torch.allclose(o2[3], -0.5 * o_proj.float()[3], atol=0.02)
    assert torch.equal(o2[[0, 1, 2, 4, 5, 6, 7]], o_proj.float()[[0, 1, 2, 4, 5, 6, 7]])
    before = edits.decode_fp8(e0, s0, (4, 4))
    after = edits.decode_fp8(q0, sc0, (4, 4))
    untouched = [0, 1, 2, 4, 5, 6, 7]
    assert torch.equal(q0.view(torch.uint8)[untouched], e0.view(torch.uint8)[untouched])
    assert torch.allclose(after[3], -0.5 * before[3], rtol=0.15, atol=0.05 * float(before.abs().max()))
    m = store.read(tmp_path, "tiny-edited")
    assert m["derivedFrom"] == "tiny-fp8" and m["name"] == "Tiny edited" and m["edit"] == {"repo": "o/e"}
    with pytest.raises(FileExistsError):
        edits.apply(tmp_path, "tiny-fp8", edit_path, "tiny-edited", {}, None)


def test_edit_refuses_a_basis_that_isnt_orthonormal(tmp_path, torch):
    from safetensors.torch import save_file

    from aistudio_gpu.llm.edit import load_edit

    path = tmp_path / "edit.safetensors"
    save_file({"x.weight.B": torch.ones(4, 1), "x.weight.s": torch.tensor([1.0])}, str(path))
    with pytest.raises(ValueError, match="orthonormal"):
        load_edit(path)
