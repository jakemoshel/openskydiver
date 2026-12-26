"""Run the local Parakeet TDT v3 MLX checkpoint on 16 kHz mono speech."""

import base64
import contextlib
import json
import os
from pathlib import Path
import sys


def main() -> None:
    model = Path(sys.argv[1]).resolve(strict=True)
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
    with contextlib.redirect_stdout(sys.stderr):
        import mlx.core as mx
        import numpy as np
        from mlx_audio.stt.utils import load_model

        # Bound reusable buffers left by varying utterance lengths while the worker is idle.
        mx.set_cache_limit(128 * 1024 * 1024)
        engine = load_model(str(model))
        engine.generate(mx.zeros((16000,)), verbose=False)
    print("{}", flush=True)
    for line in sys.stdin:
        request = json.loads(line)
        pcm = base64.b64decode(request["samples"], validate=True)
        audio = np.frombuffer(pcm, dtype="<f4").copy()
        with contextlib.redirect_stdout(sys.stderr):
            result = engine.generate(mx.array(audio), verbose=False, chunk_duration=30.0,
                                     overlap_duration=3.0)
        print(json.dumps({"text": result.text.strip()}), flush=True)


if __name__ == "__main__":
    main()
