import pytest


@pytest.fixture(autouse=True)
def _plain_llama_server(monkeypatch):
    """Engine commands name a plain ``llama-server``, whatever this machine has installed (the app's pinned build in
    Application Support would otherwise leak into them). Tests of the lookup itself set or delete the variable."""
    monkeypatch.setenv("AISTUDIO_LLAMA_SERVER", "llama-server")
