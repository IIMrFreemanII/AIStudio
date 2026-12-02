"""Qwen-Image-Edit's multi-angle switch: the spec param, the optional download, and the worker's pinned adapter."""

from __future__ import annotations

import pytest

from aistudio_gpu.tasks import TASKS


def test_angles_param_defaults_off():
    spec = TASKS["qwen-image-edit"]
    assert spec.normalize({})["angles"] == 0.0
    assert spec.normalize({"angles": 1.0})["angles"] == 1.0
    with pytest.raises(ValueError):
        spec.normalize({"angles": 3.0})
    assert "qwen-image-edit-angles" not in spec.models  # an optional download, like 2mv


def test_angles_download_is_pinned_and_in_the_group():
    from aistudio_gpu.download import MODELS, expand

    entry = MODELS["qwen-image-edit-angles"]
    assert len(entry["revision"]) == 40 and list(entry["files"]) == ["angles.safetensors"]
    assert "qwen-image-edit-angles" in expand(["qwen-edit"])


def test_pinned_adapters():
    from aistudio_gpu.tasks.qwen_image_edit import pinned_adapters

    assert pinned_adapters(True, 0.0, False) == {"fast": 1.0}
    assert pinned_adapters(False, 0.0, True) is None
    assert pinned_adapters(True, 0.8, True) == {"fast": 1.0, "angles": 0.8}
    assert pinned_adapters(False, 1.0, True) == {"angles": 1.0}
    with pytest.raises(ValueError, match="qwen-image-edit-angles"):
        pinned_adapters(True, 1.0, False)
