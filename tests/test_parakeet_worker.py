"""Tests for the local Parakeet MLX speech worker and its cache-limit persistence."""
from __future__ import annotations

import array
import base64
import io
import json
import struct
import sys
from pathlib import Path
from types import ModuleType, SimpleNamespace

from skydrift import parakeet_worker


REPO_ROOT = Path(__file__).resolve().parents[1]


def test_parakeet_worker_sets_128mib_cache_limit_before_loading_model(monkeypatch, tmp_path):
    model_dir = tmp_path / "model"
    model_dir.mkdir()
    events: list[tuple[str, object]] = []

    class FakeArray(list):
        def copy(self):
            return FakeArray(self)

    class FakeEngine:
        def generate(self, audio, verbose=False, chunk_duration=None, overlap_duration=None):
            events.append(("generate", (len(audio), chunk_duration, overlap_duration)))
            return SimpleNamespace(text="  open safari  ")

    fake_np = ModuleType("numpy")
    fake_np.frombuffer = lambda pcm, dtype="<f4": FakeArray(array.array("f", pcm))

    fake_mx = ModuleType("mlx.core")
    fake_mx.set_cache_limit = lambda limit: events.append(("set_cache_limit", limit))
    fake_mx.zeros = lambda shape: [0.0] * shape[0]
    fake_mx.array = lambda arr: list(arr)

    fake_mlx = ModuleType("mlx")
    fake_mlx.core = fake_mx

    fake_stt_utils = ModuleType("mlx_audio.stt.utils")
    fake_stt_utils.load_model = lambda path: (events.append(("load_model", path)) or FakeEngine())
    fake_stt = ModuleType("mlx_audio.stt")
    fake_stt.utils = fake_stt_utils
    fake_mlx_audio = ModuleType("mlx_audio")
    fake_mlx_audio.stt = fake_stt

    monkeypatch.setitem(sys.modules, "numpy", fake_np)
    monkeypatch.setitem(sys.modules, "mlx", fake_mlx)
    monkeypatch.setitem(sys.modules, "mlx.core", fake_mx)
    monkeypatch.setitem(sys.modules, "mlx_audio", fake_mlx_audio)
    monkeypatch.setitem(sys.modules, "mlx_audio.stt", fake_stt)
    monkeypatch.setitem(sys.modules, "mlx_audio.stt.utils", fake_stt_utils)

    samples = base64.b64encode(struct.pack("<2f", 0.25, -0.25)).decode("ascii")
    stdin = io.StringIO(json.dumps({"utterance": 0, "samples": samples, "final": True}) + "\n")
    stdout = io.StringIO()
    monkeypatch.setattr(sys, "argv", ["parakeet_worker.py", str(model_dir)])
    monkeypatch.setattr(sys, "stdin", stdin)
    monkeypatch.setattr(sys, "stdout", stdout)

    parakeet_worker.main()

    assert events[0] == ("set_cache_limit", 128 * 1024 * 1024)
    assert events[1] == ("load_model", str(model_dir.resolve()))
    assert events[2] == ("generate", (16000, None, None))
    assert events[3] == ("generate", (2, 30.0, 3.0))
    lines = [json.loads(line) for line in stdout.getvalue().splitlines()]
    assert lines == [{}, {"text": "open safari"}]


def test_build_and_install_scripts_preserve_parakeet_worker():
    bundle_sh = (REPO_ROOT / "app/scripts/bundle.sh").read_text()
    install_sh = (REPO_ROOT / "scripts/install.sh").read_text()
    assert "parakeet_worker.py" in bundle_sh
    assert "parakeet_worker.py" in install_sh
