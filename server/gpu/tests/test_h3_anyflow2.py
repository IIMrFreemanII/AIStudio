"""AnyFlow 2.0 for MiniMax H3 (tasks/h3_anyflow2.py): its schedule, curvature-head coefficients, the released file's
key layout and the merged heads. No models: the port was checked once against NVIDIA's own transformer class on a
tiny random H3 (max relative error 5e-7 in float32, 2026-12-08)."""

import pytest

torch = pytest.importorskip("torch")

from aistudio_gpu.tasks import TASKS, h3_anyflow2 as af  # noqa: E402


def test_four_steps_on_the_released_schedules():
    # H3 model time: 0 = noise … 1 = clean; the last raw step is half (T2VA) or 0.6 (Ref2VA) of the others.
    expected = {(12.0, 0.5): [0.0, 0.0323, 0.1, 0.3333, 1.0], (3.0, 0.5): [0.0, 0.1176, 0.3077, 0.6667, 1.0],
                (12.0, 0.6): [0.0, 0.0311, 0.0943, 0.2941, 1.0]}
    for (shift, scale), want in expected.items():
        s = af.FlowMapScheduler(shift, scale)
        s.set_timesteps(4)
        assert [round(v, 4) for v in s.timesteps.tolist()] == want


def test_coefficients_average_a_partition_of_unity():
    # The triangular bases sum to 1 everywhere, so any weighted average of them does too; a zero-length interval is
    # the bases at that point.
    t = torch.tensor([0.0, 0.1, 0.3333, 0.999, 0.5])
    r = torch.tensor([0.0323, 0.1, 1.0, 0.999, 0.7])
    for shift in (12.0, 3.0):
        c = af.coefficients(t, r, shift)
        assert c.shape == (5, af.NUM_BASIS)
        assert torch.allclose(c.sum(-1), torch.ones(5), atol=1e-5)
        assert (c >= -1e-6).all()
    with pytest.raises(ValueError):
        af.coefficients(torch.tensor([0.5]), torch.tensor([0.2]), 12.0)  # backwards in time


def test_split_lora_routes_the_heads_and_renames_the_rest():
    a, b = torch.ones(2, 4), torch.ones(6, 2)
    state = {"base_model.model.transformer_blocks.0.attn.to_qkv.lora_A.real.weight": a,
             "base_model.model.transformer_blocks.0.attn.to_qkv.lora_B.real.weight": b,
             "base_model.model.proj_out.basis_proj.lora_A.real.weight": a,
             "base_model.model.proj_out.basis_proj.lora_B.real.weight": b,
             "base_model.model.audio_proj_out.basis_proj.lora_A.real.weight": a,
             "base_model.model.audio_proj_out.basis_proj.lora_B.real.weight": b}
    lora, heads = af.split_lora(state)
    assert sorted(lora) == ["transformer.transformer_blocks.0.attn.to_qkv.lora_A.weight",
                            "transformer.transformer_blocks.0.attn.to_qkv.lora_B.weight"]
    assert set(heads) == {"video", "audio"} and heads["video"][0] is a and heads["video"][1] is b
    del state["base_model.model.audio_proj_out.basis_proj.lora_B.real.weight"]
    with pytest.raises(ValueError):
        af.split_lora(state)


def test_head_is_the_projection_repeated_plus_the_lora_averaged_by_the_coefficients():
    torch.manual_seed(0)
    proj = torch.nn.Linear(8, 3)
    rank = 4
    a = torch.randn(rank, 8) * 0.1
    b = torch.randn(af.NUM_BASIS * 3, rank) * 0.1
    head = af.Head.build(proj, a, b, 12.0)
    rows = torch.randn(5, 8)
    coeffs = torch.softmax(torch.randn(5, af.NUM_BASIS), -1)
    # Unmerged: each basis k is proj + its slice of B·A, as PEFT computes it.
    lora = (rows @ a.T @ b.T).unflatten(-1, (af.NUM_BASIS, 3)) * (af.LORA_ALPHA / rank)
    basis = proj(rows)[:, None, :] + lora
    want = torch.einsum("nkd,nk->nd", basis, coeffs)
    assert torch.allclose(head(rows, coeffs), want, atol=1e-4)
    # Without coefficients' spread (one basis), the head is the projection plus that basis's LoRA.
    one_hot = torch.zeros(5, af.NUM_BASIS)
    one_hot[:, 0] = 1
    assert torch.allclose(head(rows, one_hot), basis[:, 0], atol=1e-4)


def test_head_chunks_give_the_same_rows(monkeypatch):
    torch.manual_seed(1)
    head = af.Head.build(torch.nn.Linear(8, 3), None, None, 3.0)
    rows, coeffs = torch.randn(11, 8), torch.rand(11, af.NUM_BASIS)
    whole = head(rows, coeffs)
    monkeypatch.setattr(af, "HEAD_CHUNK", 4)
    assert torch.allclose(head(rows, coeffs), whole)


def test_blocks_swap_only_the_t2va_and_fl2va_loops():
    pytest.importorskip("diffusers")
    blocks = af.blocks({})
    denoise = blocks.sub_blocks["denoise"]
    assert list(denoise.sub_blocks) == ["ref2va", "fl2va", "t2va"]
    for name in ("t2va", "fl2va"):
        steps = denoise.sub_blocks[name].sub_blocks
        assert type(steps["denoise"]).__name__ == "Denoise"
        assert type(steps["set_timesteps"]).__name__ == "SetTimesteps"
    assert type(denoise.sub_blocks["ref2va"].sub_blocks["denoise"]).__name__ != "Denoise"


def test_param_defaults_to_the_turbo_lora():
    p = TASKS["h3-video"].normalize({"prompt": "a lighthouse"})
    assert p["distill"] == "lightx2v"
    assert TASKS["h3-video"].normalize({"prompt": "x", "distill": "anyflow2"})["distill"] == "anyflow2"
    with pytest.raises(ValueError):
        TASKS["h3-video"].normalize({"prompt": "x", "distill": "dmd"})


def test_references_refuse_anyflow2(tmp_path):
    from aistudio_gpu.tasks.minimax_h3 import H3Worker

    w = H3Worker("ref2va")
    w.models_root = tmp_path
    with pytest.raises(ValueError, match="references"):
        w._use_anyflow2(None)
