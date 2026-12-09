"""fp4.py (experimental): NVFP4 weights for the big models' transformers."""

import pytest

torch = pytest.importorskip("torch")
pytest.importorskip("safetensors.torch")

from aistudio_gpu.tasks import adapters, fp4, fp8  # noqa: E402

safetensors_torch = pytest.importorskip("safetensors.torch")


class Sink:
    def status(self, s):
        pass


class Block(torch.nn.Module):
    def __init__(self):
        super().__init__()
        self.x_embedder = torch.nn.Linear(512, 512)
        self.ff = torch.nn.Linear(512, 1024)
        self.out = torch.nn.Linear(1024, 512)
        self.tiny = torch.nn.Linear(512, 64)

    def forward(self, x):
        return self.tiny(self.out(torch.relu(self.ff(self.x_embedder(x)))))


def _block():
    torch.manual_seed(0)
    return Block().to(torch.bfloat16).eval()


def test_values_round_trip_and_ties_go_to_even():
    v = torch.tensor([[0, .5, 1, 1.5, 2, 3, 4, 6, -.5, -1, -1.5, -2, -3, -4, -6, 6]], dtype=torch.float32)
    q, bs, ts = fp4.quantize(v)
    assert q.dtype == torch.float4_e2m1fn_x2 and q.shape == (1, 8) and bs.shape == (1, 1)
    assert torch.allclose(fp4.dequantize(q, bs, ts, torch.float32), v, rtol=1e-3, atol=1e-3)
    assert fp4.codes(torch.tensor([0.25, 0.75, 1.25, 1.75, 2.5, 3.5, 5.0])).tolist() == [0, 2, 2, 4, 4, 6, 6]
    assert fp4.codes(torch.tensor([-0.75])).tolist() == [8 | 2]


def test_weight_error_is_about_a_tenth():
    torch.manual_seed(0)
    w = torch.randn(256, 1024) * 0.02
    q, bs, ts = fp4.quantize(w)
    err = ((fp4.dequantize(q, bs, ts, torch.float32) - w).norm() / w.norm()).item()
    assert 0.05 < err < 0.12


def test_blocked_layout_pads_to_whole_tiles():
    s = torch.arange(130 * 6, dtype=torch.float32).view(130, 6)
    b = fp4.blocked(s)
    assert b.numel() == 256 * 8  # 2 row tiles of 128, 2 column tiles of 4
    assert b[0].item() == 0 and b[1].item() == 1 and b[4].item() == 32 * 6  # row 32 sits after row 0's four


def test_convert_keeps_the_steering_and_small_layers_and_runs_dequantized():
    m = _block()
    x = torch.randn(4, 512, dtype=torch.bfloat16)
    ref = m(x).float()
    info = fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4w")
    assert info["layers"] == 2 and type(m.ff).__name__ == "FP4Linear" and type(m.out).__name__ == "FP4Linear"
    assert type(m.x_embedder) is torch.nn.Linear and type(m.tiny) is torch.nn.Linear
    assert m.ff.weight.dtype == torch.float4_e2m1fn_x2 and m.ff.weight.shape == (1024, 256)
    assert m.dtype == torch.bfloat16 and fp4.has_fp4(m)
    err = ((m(x).float() - ref).norm() / ref.norm()).item()
    assert err < 0.2


def test_convert_parts_puts_transformers_in_fp4_and_text_encoders_in_fp8():
    parts = {"transformer": _block(), "text_encoder": _block()}
    fp8.convert_parts(parts, device="cpu", mode="fp4w")
    assert type(parts["transformer"].ff).__name__ == "FP4Linear"
    assert type(parts["text_encoder"].ff).__name__ == "FP8Linear"


def test_precision_setting(monkeypatch):
    for value, want, quantized in [("fp8", "fp8", True), ("bf16", "bf16", False), ("FP4", "fp4", True),
                                   ("fp4w", "fp4w", True), ("nonsense", "fp8", True)]:
        monkeypatch.setenv("AISTUDIO_PRECISION_LONGCAT", value)
        assert fp8.precision("AISTUDIO_PRECISION_LONGCAT") == want
        assert fp8.wanted("AISTUDIO_PRECISION_LONGCAT") is quantized


def test_fp4_is_the_default_for_ltx_and_fp8_for_h3_h3_image_and_longcat(monkeypatch):
    """H3 and H3 Image were fp4 from 2026-11-29 and are fp8 again since 2026-12-09 (fp4 left visible artifacts)."""
    for family, want in (("H3", "fp8"), ("H3_IMAGE", "fp8"), ("LTX", "fp4"), ("LONGCAT", "fp8")):
        monkeypatch.delenv(f"AISTUDIO_PRECISION_{family}", raising=False)
        assert fp8.precision(f"AISTUDIO_PRECISION_{family}") == want
        monkeypatch.setenv(f"AISTUDIO_PRECISION_{family}", "nonsense")
        assert fp8.precision(f"AISTUDIO_PRECISION_{family}") == want


def _tiny_wan():
    diffusers = pytest.importorskip("diffusers")
    torch.manual_seed(0)
    return diffusers.WanTransformer3DModel(
        patch_size=(1, 2, 2), num_attention_heads=2, attention_head_dim=128, in_channels=16, out_channels=16,
        text_dim=256, freq_dim=256, ffn_dim=512, num_layers=1, cross_attn_norm=True,
        qk_norm="rms_norm_across_heads", rope_max_seq_len=32).to(torch.bfloat16).eval()


def _bytes(t):
    return t.view(torch.uint8) if t.element_size() == 1 else t


def test_an_fp4_copy_loads_back_exactly_in_either_mode(tmp_path):
    model = _tiny_wan()
    assert fp4.convert(model, fp8.TRANSFORMER_KEEP, "cpu", "fp4w")["layers"] > 0
    src = tmp_path / "transformer"
    assert not fp8.copy_ready(src, kind="fp4")
    assert fp8.save_copy(model, src) and fp8.copy_ready(src, kind="fp4")
    assert not fp8.copy_ready(src) and not fp8.copy_dir(src).exists()  # its own folder, not the fp8 one
    assert not fp8.save_copy(model, src)  # current: kept
    assert not any("w_blocked" in k for f in fp8.copy_dir(src, "fp4").glob("model-*.safetensors")
                   for k in __import__("safetensors.torch").torch.load_file(str(f)))
    for mode in ("fp4w", "fp4"):
        loaded = fp8.load_copy(src, device="cpu", kind="fp4", mode=mode)
        layer = loaded.blocks[0].attn1.to_q
        assert type(layer).__name__ == "FP4Linear" and layer.fp4_mode == mode and loaded.dtype == torch.bfloat16
        assert layer.weight.dtype == torch.float4_e2m1fn_x2
        a, b = model.state_dict(), loaded.state_dict()
        assert a.keys() == b.keys()
        for k in a:
            assert a[k].dtype == b[k].dtype and torch.equal(_bytes(a[k]), _bytes(b[k])), k
    x = dict(hidden_states=torch.randn(1, 16, 1, 8, 8, dtype=torch.bfloat16), timestep=torch.tensor([500]),
             encoder_hidden_states=torch.randn(1, 8, 256, dtype=torch.bfloat16))
    with torch.no_grad():
        assert torch.equal(model(**x).sample, loaded(**x).sample)  # fp4 falls back to dequantized on the CPU


def test_fp4_modes_read_the_fp4_transformer_copy_and_the_fp8_text_encoder_copy(tmp_path, monkeypatch):
    transformer, text = tmp_path / "transformer", tmp_path / "text_encoder"
    m = _block()
    fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4")
    fp8.save_copy(m, transformer)
    t = _block()
    fp8.convert(t, fp8.TEXT_KEEP, "cpu")
    fp8.save_copy(t, text, text_encoder=True)
    for folder in (transformer, text):  # their bf16 weights are still there: the copies aren't all there is
        folder.mkdir()
        safetensors_torch.save_file({"x": torch.zeros(1)}, str(folder / "model.safetensors"))
    monkeypatch.setattr(torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(torch.cuda, "get_device_properties",
                        lambda i: type("P", (), {"total_memory": 180 * 2**30})())
    sources = {"transformer": transformer, "text_encoder": text}
    assert fp8.copy_kind("transformer", "fp4") == "fp4" and fp8.copy_kind("text_encoder", "fp4w") == "fp8"
    for mode, usable in (("fp4", True), ("fp4w", True), ("fp8", False), ("bf16", False)):
        monkeypatch.setenv("AISTUDIO_PRECISION_LTX", mode)
        assert fp8.copies_usable(sources, "AISTUDIO_PRECISION_LTX") is usable, mode  # fp8 lacks its transformer


def test_a_stale_fp4_copy_is_made_again(tmp_path, monkeypatch):
    m = _block()
    fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4")
    src = tmp_path / "transformer"
    fp8.save_copy(m, src)
    monkeypatch.setattr(fp4, "COPY_FORMAT", fp4.COPY_FORMAT + 1)
    assert not fp8.copy_ready(src, kind="fp4")
    assert fp8.save_copy(m, src) and fp8.copy_ready(src, kind="fp4")


def _random_block(seed):
    torch.manual_seed(seed)
    m = _block()
    for p in m.parameters():
        p.data = torch.randn_like(p.float()).to(torch.bfloat16)
    return m


def _fp4_of(m):
    fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4w")
    return m


def _same_bytes(a, b):
    sa, sb = a.state_dict(), b.state_dict()
    assert sa.keys() == sb.keys()
    for k in sa:
        assert sa[k].dtype == sb[k].dtype and torch.equal(_bytes(sa[k]), _bytes(sb[k])), k


def _folder(state, folder):
    folder.mkdir(parents=True)
    safetensors_torch.save_file({k: v.contiguous() for k, v in state.items()},
                                str(folder / "diffusion_pytorch_model.safetensors"))
    return folder


def test_a_fine_tune_swaps_into_fp4_layers_from_bf16_an_fp8_copy_or_an_fp4_copy(tmp_path):
    tuned = _random_block(1)
    want = _fp4_of(_random_block(1))  # what loading the fine-tune in fp4 gives
    bf16_dir = _folder(tuned.state_dict(), tmp_path / "bf16")

    m = _fp4_of(_random_block(2))
    adapters._copy_weights(m, bf16_dir, "tune")
    _same_bytes(want, m)

    src = tmp_path / "tune" / "transformer"
    src.mkdir(parents=True)
    fp8.save_copy(want, src)  # an fp4 copy: taken as stored
    m = _fp4_of(_random_block(3))
    adapters._copy_weights(m, fp8.copy_dir(src, "fp4"), "tune")
    _same_bytes(want, m)

    as_fp8 = _random_block(1)
    fp8.convert(as_fp8, device="cpu")
    fp8.save_copy(as_fp8, src)  # an fp8 copy: dequantized, then quantized to fp4 as convert does
    from_fp8 = _random_block(1)
    fp8.convert(from_fp8, device="cpu")
    fp4.convert(from_fp8, fp8.TRANSFORMER_KEEP, "cpu", "fp4w")
    m = _fp4_of(_random_block(4))
    adapters._copy_weights(m, fp8.copy_dir(src), "tune")
    _same_bytes(from_fp8, m)
    assert not hasattr(m.ff, "w_scale") and m.ff.weight.dtype == torch.float4_e2m1fn_x2


def test_a_file_that_does_not_fit_leaves_fp4_layers_alone(tmp_path):
    m = _fp4_of(_random_block(2))
    before = {k: _bytes(v).clone() for k, v in m.state_dict().items()}
    state = _random_block(1).state_dict()
    del state["out.weight"]
    with pytest.raises(ValueError, match="missing"):
        adapters._copy_weights(m, _folder(state, tmp_path / "short"), "short")
    with pytest.raises(ValueError, match="unexpected"):
        adapters._copy_weights(m, _folder({**_random_block(1).state_dict(), "nope.weight": torch.zeros(2)},
                                          tmp_path / "extra"), "extra")
    assert all(torch.equal(before[k], _bytes(v)) for k, v in m.state_dict().items())


def test_a_mode_parks_into_fp4_layers_and_swaps_back(tmp_path, monkeypatch):
    monkeypatch.setattr(adapters, "_room_for", lambda params: True)
    m = _fp4_of(_random_block(2))
    base = {k: _bytes(v).clone() for k, v in m.state_dict().items()}
    fast = _fp4_of(_random_block(1))
    src = tmp_path / "fast" / "transformer"
    src.mkdir(parents=True)
    fp8.save_copy(fast, src)
    park = adapters.WeightPark()
    assert park.switch(m, "base", "@fast", fp8.copy_dir(src, "fp4"), Sink())
    _same_bytes(fast, m)
    x = torch.randn(2, 512, dtype=torch.bfloat16)
    assert torch.equal(m(x), fast(x))
    assert park.switch(m, "@fast", "base", tmp_path / "unused", Sink())
    assert all(torch.equal(base[k], _bytes(v)) for k, v in m.state_dict().items())


def test_fp8_layers_convert_to_fp4_from_their_dequantized_weight():
    m = _random_block(1)
    fp8.convert(m, device="cpu")
    w = m.ff.weight.float() * m.ff.w_scale.float()[:, None]
    q, bs, ts = fp4.quantize(w)
    assert fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4")["layers"] > 0
    assert type(m.ff).__name__ == "FP4Linear" and not hasattr(m.ff, "w_scale")
    assert torch.equal(_bytes(m.ff.weight), _bytes(q)) and torch.equal(_bytes(m.ff.w_bs), _bytes(bs))
    assert torch.equal(m.ff.w_blocked, fp4.blocked(bs)) and torch.equal(m.ff.w_ts, ts.reshape(1))
    assert type(m.x_embedder).__name__ == "Linear" and m.x_embedder.weight.dtype == torch.bfloat16  # kept


def test_with_only_an_fp8_copy_left_fp4_loads_it_and_converts(tmp_path, monkeypatch):
    """bf16 deleted, no fp4 copy yet: the fp8 copy is loaded (the worker turns it into fp4 and stores that copy)."""
    t = _random_block(1)
    fp8.convert(t, device="cpu")
    src = tmp_path / "transformer"
    src.mkdir()
    fp8.save_copy(t, src)
    monkeypatch.setattr(torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(torch.cuda, "get_device_properties", lambda i: type("P", (), {"total_memory": 180 * 2**30})())
    assert fp8.load_kind(src, "transformer", "fp4") == "fp8"
    monkeypatch.setenv("AISTUDIO_PRECISION_LTX", "fp4")
    assert fp8.copies_usable({"transformer": src}, "AISTUDIO_PRECISION_LTX")
    assert fp8.weights_dir(src, kind="fp4") == fp8.copy_dir(src)  # no fp4 copy: the fp8 one
    fp4.convert(t, fp8.TRANSFORMER_KEEP, "cpu", "fp4")
    assert fp8.save_copy(t, src) and fp8.copy_ready(src, kind="fp4")
    assert fp8.load_kind(src, "transformer", "fp4") == "fp4" and fp8.weights_dir(src, kind="fp4") == fp8.copy_dir(src, "fp4")
    safetensors_torch.save_file({"x": torch.zeros(1)}, str(src / "model.safetensors"))
    assert fp8.weights_dir(src, kind="fp4") == src  # bf16 there: always first


def test_with_bf16_there_a_missing_fp4_copy_is_not_made_from_fp8(tmp_path):
    t = _random_block(1)
    fp8.convert(t, device="cpu")
    src = tmp_path / "transformer"
    src.mkdir()
    safetensors_torch.save_file({"x": torch.zeros(1)}, str(src / "model.safetensors"))
    fp8.save_copy(t, src)
    assert fp8.load_kind(src, "transformer", "fp4") is None  # the bf16 path converts from bf16 instead


def test_gradients_flow_through_quantized_layers_for_lora_training():
    for convert in (lambda m: fp8.convert(m, device="cpu"), lambda m: fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4")):
        m = _random_block(1)
        convert(m)
        x = torch.randn(2, 512, dtype=torch.bfloat16, requires_grad=True)
        m(x).float().sum().backward()
        assert x.grad is not None and torch.isfinite(x.grad.float()).all()


@pytest.mark.parametrize("kind", ["fp8", "fp4"])
def test_training_weights_unpack_once_and_match_the_per_forward_path(kind, monkeypatch):
    m = _random_block(2)
    if kind == "fp8":
        fp8.convert(m, device="cpu")
    else:
        fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4")
    layers = [x for x in m.modules() if type(x).__name__ in ("FP8Linear", "FP4Linear")]
    assert layers
    x0 = torch.randn(2, 512, dtype=torch.bfloat16)

    def step():
        x = x0.clone().requires_grad_(True)
        y = m(x)
        y.float().sum().backward()
        return y.detach(), x.grad

    y_ref, g_ref = step()
    calls = []
    real = fp4.dequantize
    monkeypatch.setattr(fp4, "dequantize", lambda *a: calls.append(1) or real(*a))
    with fp8.training_weights(m) as kept:
        assert kept == len(layers) and all(x.w_train.dtype == torch.bfloat16 for x in layers)
        unpacked = len(calls)
        y, g = step()
        y2, _ = step()
        assert len(calls) == unpacked  # no unpacking per forward
        state = m.state_dict()
        assert not any("w_train" in k for k in state)  # never saved with the model
    assert not any(hasattr(x, "w_train") for x in layers)
    # fp4: the same bf16 weight as the per-forward unpack. fp8: the fp32 product rounded once, where the per-forward
    # path rounds the scale and the product to bf16 (1–2 bf16 steps on some weights).
    if kind == "fp4":
        assert torch.equal(y, y_ref) and torch.equal(g, g_ref)
    else:
        for a, b in ((y, y_ref), (g, g_ref)):
            assert ((a.float() - b.float()).norm() / b.float().norm()).item() < 1e-2
    assert torch.equal(y2, y)


def test_training_weights_leave_room_on_the_gpu(monkeypatch):
    m = _random_block(3)
    fp4.convert(m, fp8.TRANSFORMER_KEEP, "cpu", "fp4")
    monkeypatch.setattr(type(next(m.parameters())), "is_cuda", property(lambda self: True))
    monkeypatch.setattr(torch.cuda, "mem_get_info", lambda device=None: (fp8.TRAIN_RESERVE_GB * 2**30, 0))
    monkeypatch.setattr(torch.cuda, "is_available", lambda: False)
    with fp8.training_weights(m) as kept:  # nothing fits beside the reserve: every layer unpacks per forward
        assert kept == 0
        x = torch.randn(2, 512, dtype=torch.bfloat16, requires_grad=True)
        m(x).float().sum().backward()
        assert torch.isfinite(x.grad.float()).all()


cuda = pytest.mark.skipif(not torch.cuda.is_available(), reason="the Triton kernel and fp4 matmuls need a CUDA GPU")


@cuda
@pytest.mark.parametrize("m,k", [(3840, 4096), (130, 2048), (1, 4096), (257, 16384), (33, 96)])
def test_triton_kernel_matches_the_reference_bit_for_bit(m, k):
    torch.manual_seed(0)
    a = torch.randn(m, k, device="cuda", dtype=torch.bfloat16)
    a[:, : k // 50] *= 40
    a[: max(1, m // 7), 16:32] = 0
    q1, bs, t1 = fp4.quantize(a)
    q2, s2, t2 = fp4.quantize_rows_fast(a)
    assert torch.equal(q1.view(torch.uint8), q2.view(torch.uint8)) and torch.equal(t1.reshape(1), t2)
    assert torch.equal(fp4.blocked(bs).view(torch.uint8), s2.view(torch.uint8))


@cuda
def test_fp4_layer_on_the_gpu_is_close_to_bf16():
    torch.manual_seed(0)
    lin = torch.nn.Linear(4096, 4096, device="cuda", dtype=torch.bfloat16)
    x = torch.randn(2, 640, 4096, device="cuda", dtype=torch.bfloat16)
    ref = lin(x).float()
    fp4.convert(torch.nn.Sequential(lin), (), "cuda", "fp4")
    err = ((lin(x).float() - ref).norm() / ref.norm()).item()
    assert err < 0.2
