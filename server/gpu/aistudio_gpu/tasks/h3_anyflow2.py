"""AnyFlow 2.0 (NVIDIA, arXiv 2612.05524) for MiniMax H3: a 4-step flow-map distillation, a rank-256 LoRA on the
transformer's attention and feed-forward layers plus a "curvature head" that replaces the two output projections.

The head turns each output row into 128 triangular basis functions of raw time, ``proj_out`` repeated 128 times plus
the LoRA's delta, and averages them over the step's interval [t, r]: a step jumps from t straight to r instead of
following the velocity at t. The sampler takes 4 such jumps on the checkpoint's own shifts (12 video, 3 audio), with
the last raw step scaled by ``FINAL_STEP_SCALE``. One forward per step, no guidance.

Ported from github.com/NVlabs/AnyFlow (AnyFlow2.0/anyflow, Apache License 2.0, Copyright 2026 NVIDIA CORPORATION &
AFFILIATES): ``Anyflow2CurvatureHead`` (models/transformer_minimax_h3_anyflow2_model.py), the T2VA/FL2VA blocks
(pipelines/pipeline_minimax_h3_anyflow2.py), the Ref2VA blocks (pipelines/pipeline_minimax_h3_ref2va_anyflow2.py) and
``H3FlowMapDiscreteScheduler.set_timesteps`` (schedulers/scheduling_h3_flowmap_euler_discrete.py). What differs:

- The transformer is diffusers' own class, unchanged, so the worker's Turbo and full modes and its fine-tunes keep
  working on the same module. A forward hook on ``norm_out`` catches the rows the heads read; the heads run after the
  forward, only on the video and audio rows (the original projects every row of the packed sequence, text included,
  ≈ 6 GB more at 768p), in chunks.
- The head's LoRA is merged into its basis weight (it's only used in this mode), so the head is a plain matrix kept
  beside the transformer, not a module in it: fine-tune copies and fp8/fp4 copies see the transformer they know.
- Coefficients are computed once per distinct (t, r) pair of the step, not per row.
- Conditioning anchors (keyframes and references) are noised in H3's own time, as the original's Ref2VA scheduler
  does (``MiniMaxH3Scheduler.scale_noise``); its T2VA file reads the anchors' t = 0.999 as a noise level, which would
  hand FL2VA almost pure noise for its keyframes.
"""

from __future__ import annotations

import inspect
from pathlib import Path

NUM_BASIS = 128
VIDEO_SHIFT, AUDIO_SHIFT = 12.0, 3.0
FINAL_STEP_SCALE = {"t2va": 0.5, "ref2va": 0.6}  # the released inference.yml files (video and audio alike)
REFERENCE_SHORT_EDGE = 768  # the original Ref2VA pipeline's reference pictures (diffusers' default is 2048)
STEPS = 4
LORA_RANK = LORA_ALPHA = 256
HEAD_CHUNK = 16384  # rows per basis projection: 16k × 128 × out × 2 bytes (≈ 0.8 GB for H3's video head)
FILES = {"t2va": "t2va.pt", "ref2va": "ref2va.pt"}  # under models/minimax-h3-anyflow2 (download.py)


# MARK: time


def raw_timesteps(steps: int, final_step_scale: float):
    """The raw times (1 → 0, ``steps + 1`` nodes): equal steps, the last one ``final_step_scale`` of the others."""
    import torch

    t = torch.linspace(1.0, 0.0, steps + 1, dtype=torch.float64)
    if final_step_scale != 1.0:
        t[:-1] = 1.0 - torch.arange(steps, dtype=torch.float64) / (steps - 1 + final_step_scale)
    return t.float()


def shift(sigmas, s: float):
    return sigmas if s == 1.0 else s * sigmas / (1 + (s - 1) * sigmas)


class FlowMapScheduler:
    """Just what the blocks read from a scheduler: ``set_timesteps`` (H3 model time, 0 = noise … 1 = clean, so
    ``1 - shift(raw)``), ``timesteps`` and ``scale_noise`` (the keyframe and reference anchors)."""

    def __init__(self, shift: float, final_step_scale: float):
        self.shift, self.final_step_scale = float(shift), float(final_step_scale)
        self.config = {"shift": self.shift, "final_step_size_scale": self.final_step_scale}
        self.timesteps = None

    def set_timesteps(self, num_inference_steps: int, device=None):
        self.timesteps = (1.0 - shift(raw_timesteps(num_inference_steps, self.final_step_scale), self.shift)).to(device)

    def scale_noise(self, sample, timestep, noise):
        """H3's forward process, ``t·sample + (1 - t)·noise`` (t = 1 is clean): the anchors sit at t = 0.999."""
        import torch

        timestep = torch.as_tensor(timestep, dtype=torch.float32, device=noise.device)
        timestep = timestep.view(*timestep.shape, *([1] * (noise.ndim - timestep.ndim)))
        return (timestep * sample + (1.0 - timestep) * noise).to(noise.dtype)


def coefficients(t, r, shift: float, num_basis: int = NUM_BASIS):
    """[P, K] float32: the K triangular bases of raw time averaged over each interval [t, r] (H3 model times, t ≤ r),
    weighted by d(model time)/d(raw time) — the original's ``Anyflow2CurvatureHead._coefficients`` for P pairs."""
    import torch

    def raw(model_time):  # H3 model time is 1 - sigma(raw time)
        model_time = model_time.double()
        return (1 - model_time) / (1 + (shift - 1) * model_time)

    start, end = 1 - raw(t), 1 - raw(r)
    eps = 1e-5
    if not torch.all((start >= -eps) & (start <= 1 + eps) & (end >= -eps) & (end <= 1 + eps) & (start <= end + eps)):
        raise ValueError("AnyFlow2 intervals must run forward in time within [0, 1]")
    start, end = start.clamp(0, 1), end.clamp(0, 1)
    centers = torch.linspace(0, 1, num_basis, dtype=torch.float64, device=start.device)
    point = (1.0 - (start[:, None] - centers).abs() * (num_basis - 1)).clamp_min(0.0)
    if num_basis == 1:
        return point.float()
    spacing = 1.0 / (num_basis - 1)
    k = shift - 1

    def segment(left, right, slope, value_at_left):
        length = (right - left).clamp_min(0)
        z_left = 1 + k * (1 - left)
        z_right = z_left - k * length
        mass = shift * length / (z_left * z_right)
        beta = k * length / z_left
        # The weighted mean position inside the segment; its series near beta = 0 avoids cancellation.
        small = beta.abs() < 1e-3
        safe = torch.where(small, torch.full_like(beta, 0.5), beta)
        fraction = (safe + (1 - safe) * torch.log1p(-safe)) / safe.square()
        fraction = torch.where(small, 0.5 + beta / 6 + beta.square() / 12 + beta.pow(3) / 20, fraction)
        return mass * (value_at_left + slope * length * fraction)

    left = torch.maximum(start[:, None], centers - spacing)
    right = torch.minimum(end[:, None], centers)
    rising = segment(left, right, 1 / spacing, 1 + (left - centers) / spacing)
    left = torch.maximum(start[:, None], centers)
    right = torch.minimum(end[:, None], centers + spacing)
    falling = segment(left, right, -1 / spacing, 1 - (left - centers) / spacing)
    interval = end - start
    delta = shift * interval / ((1 + k * (1 - start)) * (1 + k * (1 - end)))
    safe_delta = torch.where(delta == 0, torch.ones_like(delta), delta)
    average = (rising + falling) / safe_delta[:, None]
    return torch.where((interval < 1e-6)[:, None], point, average).float()


# MARK: heads


class Head:
    """One output projection's basis matrix [K·out, in] (and bias), on the transformer's device and dtype."""

    def __init__(self, weight, bias, shift: float):
        self.weight, self.bias, self.shift = weight, bias, shift
        self.out_features = weight.shape[0] // NUM_BASIS

    @classmethod
    def build(cls, proj, lora_a, lora_b, shift: float) -> "Head":
        """``proj``'s weight repeated K times plus the LoRA's ``B @ A`` (alpha = rank: scale 1), in float32, then the
        projection's dtype. ``proj`` may be wrapped by PEFT (the Turbo LoRA): its base layer is read."""
        import torch

        base = getattr(proj, "base_layer", proj)
        w = base.weight.detach()
        with torch.no_grad():
            merged = w.float().repeat(NUM_BASIS, 1)
            if lora_a is not None:
                a = lora_a.to(w.device, torch.float32)
                b = lora_b.to(w.device, torch.float32)
                merged += (b @ a) * (LORA_ALPHA / a.shape[0])
            bias = None if base.bias is None else base.bias.detach().repeat(NUM_BASIS).to(w.dtype)
        return cls(merged.to(w.dtype), bias, shift)

    def __call__(self, rows, coeffs):
        """rows [N, in], coeffs [N, K] → [N, out]: Σ_k basis_k(rows) · coeff_k, ``HEAD_CHUNK`` rows at a time."""
        import torch

        out = rows.new_empty((rows.shape[0], self.out_features))
        for i in range(0, rows.shape[0], HEAD_CHUNK):
            x = rows[i:i + HEAD_CHUNK].to(self.weight.dtype)
            basis = torch.nn.functional.linear(x, self.weight, self.bias).unflatten(-1, (NUM_BASIS, self.out_features))
            c = coeffs[i:i + HEAD_CHUNK].to(basis.dtype)
            out[i:i + HEAD_CHUNK] = torch.einsum("nkd,nk->nd", basis, c)
        return out


def split_lora(state: dict) -> tuple[dict, dict]:
    """The released ``.pt``'s ``ema`` state (PEFT names, adapter "real") as (transformer LoRA for diffusers'
    ``load_lora_weights``, the heads' factors {"video"|"audio": (A, B)})."""
    lora, heads = {}, {}
    for key, value in state.items():
        name = key.removeprefix("base_model.model.").replace(".real.", ".")
        for head, prefix in (("video", "proj_out.basis_proj."), ("audio", "audio_proj_out.basis_proj.")):
            if name.startswith(prefix):
                a, b = heads.get(head, (None, None))
                if ".lora_A." in name:
                    a = value
                elif ".lora_B." in name:
                    b = value
                heads[head] = (a, b)
                break
        else:
            lora[f"transformer.{name}"] = value
    for head, (a, b) in heads.items():
        if a is None or b is None:
            raise ValueError(f"the AnyFlow2 file has half of the {head} head's LoRA")
    return lora, heads


def load_state(path: Path) -> dict:
    import torch

    state = torch.load(str(path), map_location="cpu", weights_only=True, mmap=True)
    return state.get("ema", state)


# MARK: blocks


def blocks(heads: dict):
    """The AnyFlow2 MiniMax H3 blocks (T2VA, FL2VA and Ref2VA denoise with flow-map steps, Ref2VA on
    ``transformer_ref``), built lazily so importing this module needs no diffusers. ``heads`` ({"video", "audio"}: ``Head``) is read at
    each step, so the worker can rebuild them (a fine-tune swapped in) without new blocks."""
    import torch
    from diffusers.modular_pipelines.minimax_h3.before_denoise import (
        MiniMaxH3FL2VAPrepareLatentsStep,
        MiniMaxH3NoKeyframeAnchorsStep,
        MiniMaxH3PrepareConditionLatentsStep,
        MiniMaxH3PrepareLatentsStep,
        MiniMaxH3PrepareLayoutStep,
        MiniMaxH3Ref2VAPrepareLatentsStep,
        MiniMaxH3Ref2VAPrepareLayoutStep,
        MiniMaxH3SetTimestepsStep,
    )
    from diffusers.modular_pipelines.minimax_h3.decoders import MiniMaxH3AfterDenoiseStep
    from diffusers.modular_pipelines.minimax_h3.denoise import (
        MiniMaxH3DenoiseLoopWrapper,
        MiniMaxH3LoopDenoiser,
        MiniMaxH3LoopSchedulerStep,
    )
    from diffusers.modular_pipelines.minimax_h3.modular_blocks_minimax_h3 import (
        MiniMaxH3AutoBeforeEncodeStep,
        MiniMaxH3AutoDenoiseStep,
        MiniMaxH3AutoTextEncoderStep,
        MiniMaxH3AutoVaeEncoderStep,
        MiniMaxH3Blocks,
        MiniMaxH3CoreDenoiseStep,
        MiniMaxH3DecodeStep,
        MiniMaxH3FL2VACoreDenoiseStep,
        MiniMaxH3Ref2VACoreDenoiseStep,
    )

    def row_pairs(state, video_t, video_r, audio_t, audio_r, keyframe_t):
        """Every row's (t, r) as distinct pairs and each row's pair index: video rows (conditioning ones held at
        the keyframe time, with r = t), audio rows (reference ones at 1), text rows with the video's."""
        video_indices, audio_indices = state.video_indices, state.audio_indices
        cv, ca = state.num_condition_video_rows, state.num_condition_audio_rows
        n = int(video_indices.numel() + audio_indices.numel() + state.text_indices.numel())
        ts = torch.full((n,), video_t, dtype=torch.float32)
        rs = torch.full((n,), video_r, dtype=torch.float32)
        ts[video_indices[:cv].cpu()] = keyframe_t
        rs[video_indices[:cv].cpu()] = keyframe_t
        ts[audio_indices[ca:].cpu()] = audio_t
        rs[audio_indices[ca:].cpu()] = audio_r
        ts[audio_indices[:ca].cpu()] = 1.0
        rs[audio_indices[:ca].cpu()] = 1.0
        pairs, index = torch.unique(torch.stack((ts, rs), dim=-1), sorted=True, return_inverse=True, dim=0)
        return pairs[:, 0], pairs[:, 1], index

    class SetTimesteps(MiniMaxH3SetTimestepsStep):
        @torch.no_grad()
        def __call__(self, components, state):
            s = self.get_block_state(state)
            device = components._execution_device
            components.scheduler.set_timesteps(s.num_inference_steps, device=device)
            components.audio_scheduler.set_timesteps(s.num_inference_steps, device=device)
            video, audio = components.scheduler.timesteps, components.audio_scheduler.timesteps
            s.timesteps, s.audio_timesteps = video[:-1], audio[:-1]
            s.row_timestep_plan = [  # the stock loop's input; the flow-map loop builds its own per step
                tuple(x.to(device) for x in row_pairs(s, float(vt), float(vr), float(at), float(ar),
                                                      max(float(vt), components.keyframe_noise_aug)))
                for vt, vr, at, ar in zip(s.timesteps, video[1:], s.audio_timesteps, audio[1:])]
            self.set_block_state(state, s)
            return components, state

    class Denoiser(MiniMaxH3LoopDenoiser):
        """One forward of diffusers' transformer at each row's t, then the AnyFlow2 heads over [t, r] on the rows
        ``norm_out`` produced."""

        def __call__(self, components, s, i, t):
            transformer = getattr(components, self.transformer_name)
            unique_t, unique_r, index = s.current_row_timestep_plan
            fields = {k: v for k, v in s.denoiser_input_fields.items()
                      if k in inspect.signature(transformer.forward).parameters}
            caught = {}
            hook = transformer.norm_out.register_forward_hook(lambda m, a, out: caught.__setitem__("rows", out))
            try:
                transformer(hidden_states=s.latents[None], audio_hidden_states=s.audio_latents[None],
                            encoder_hidden_states=s.prompt_embeds, timestep=unique_t, timestep_indices=index,
                            attention_kwargs=s.attention_kwargs, return_dict=False, **fields)
            finally:
                hook.remove()
            rows = caught["rows"][0]
            preds = []
            for head, rows_of in ((heads["video"], fields["video_indices"]), (heads["audio"], fields["audio_indices"])):
                coeffs = coefficients(unique_t, unique_r, head.shift).to(rows.device)
                preds.append(head(rows.index_select(0, rows_of), coeffs.index_select(0, index.index_select(0, rows_of)))[None])
            s.noise_pred, s.audio_noise_pred = preds
            return components, s

    class RefDenoiser(Denoiser):
        def __init__(self):
            super().__init__(transformer_name="transformer_ref")

    class Update(MiniMaxH3LoopSchedulerStep):
        """x ← x + (r - t)·v on the generated rows (conditioning and reference rows stay)."""

        def __call__(self, components, s, i, t):
            cv, ca = s.num_condition_video_rows, s.num_condition_audio_rows
            video_step = (s.current_video_r - s.current_video_t).to(s.latents.device, torch.float32)
            audio_step = (s.current_audio_r - s.current_audio_t).to(s.audio_latents.device, torch.float32)
            s.latents[cv:] = (s.latents[cv:].float() + video_step * s.noise_pred[0, cv:].float()).to(s.latents.dtype)
            s.audio_latents[ca:] = (s.audio_latents[ca:].float()
                                    + audio_step * s.audio_noise_pred[0, ca:].float()).to(s.audio_latents.dtype)
            return components, s

    class Denoise(MiniMaxH3DenoiseLoopWrapper):
        block_classes = [Denoiser, Update]
        block_names = ["denoiser", "update"]

        def __call__(self, components, state):
            s = self.get_block_state(state)
            device = components._execution_device
            video = torch.cat([s.timesteps, s.timesteps.new_tensor([1.0])])
            audio = torch.cat([s.audio_timesteps, s.audio_timesteps.new_tensor([1.0])])
            steps = s.timesteps.shape[0]
            with self.progress_bar(total=steps) as bar:
                for i in range(steps):
                    vt, vr, at, ar = video[i], video[i + 1], audio[i], audio[i + 1]
                    if not (vt == vr and at == ar):
                        s.current_video_t, s.current_video_r, s.current_audio_t, s.current_audio_r = vt, vr, at, ar
                        s.current_row_timestep_plan = tuple(
                            x.to(device) for x in row_pairs(s, float(vt), float(vr), float(at), float(ar),
                                                            max(float(vt), components.keyframe_noise_aug)))
                        components, s = self.loop_step(components, s, i=i, t=vt)
                    bar.update()
            self.set_block_state(state, s)
            return components, state

    class RefDenoise(Denoise):
        block_classes = [RefDenoiser, Update]

    class CoreDenoise(MiniMaxH3CoreDenoiseStep):
        block_classes = [MiniMaxH3NoKeyframeAnchorsStep, MiniMaxH3PrepareLayoutStep, MiniMaxH3PrepareLatentsStep,
                         SetTimesteps, Denoise, MiniMaxH3AfterDenoiseStep]
        block_names = ["no_keyframe_anchors", "prepare_layout", "prepare_latents", "set_timesteps", "denoise",
                       "after_denoise"]

    class FL2VACoreDenoise(MiniMaxH3FL2VACoreDenoiseStep):
        block_classes = [MiniMaxH3PrepareLayoutStep, MiniMaxH3PrepareConditionLatentsStep, MiniMaxH3PrepareLatentsStep,
                         MiniMaxH3FL2VAPrepareLatentsStep, SetTimesteps, Denoise, MiniMaxH3AfterDenoiseStep]
        block_names = ["prepare_layout", "prepare_condition_latents", "prepare_latents", "prepare_latents_fl2va",
                       "set_timesteps", "denoise", "after_denoise"]

    class Ref2VACoreDenoise(MiniMaxH3Ref2VACoreDenoiseStep):
        block_classes = [MiniMaxH3Ref2VAPrepareLayoutStep, MiniMaxH3PrepareConditionLatentsStep,
                         MiniMaxH3PrepareLatentsStep, MiniMaxH3Ref2VAPrepareLatentsStep, SetTimesteps, RefDenoise,
                         MiniMaxH3AfterDenoiseStep]
        block_names = ["prepare_layout", "prepare_condition_latents", "prepare_latents", "prepare_latents_ref2va",
                       "set_timesteps", "denoise", "after_denoise"]

    class AutoDenoise(MiniMaxH3AutoDenoiseStep):
        block_classes = [Ref2VACoreDenoise, FL2VACoreDenoise, CoreDenoise]
        block_names = ["ref2va", "fl2va", "t2va"]

    class Blocks(MiniMaxH3Blocks):
        block_classes = [MiniMaxH3AutoBeforeEncodeStep, MiniMaxH3AutoTextEncoderStep, MiniMaxH3AutoVaeEncoderStep,
                         AutoDenoise, MiniMaxH3DecodeStep]
        block_names = ["before_encode", "text_encoder", "vae_encoder", "denoise", "decode"]

    return Blocks()
