"""Convert the pinned Parakeet v3 MLX checkpoint to affine 8-bit weights."""

import json
from pathlib import Path
import shutil
import sys

import mlx.core as mx


def convert(source: Path, destination: Path) -> None:
    weights = mx.load(str(source / "model.safetensors"))
    total = sum(value.size for value in weights.values())
    converted = {}
    count = 0
    for key, value in weights.items():
        if key.endswith(".weight") and value.ndim == 2 and value.shape[-1] % 64 == 0:
            weight, scales, biases = mx.quantize(value, group_size=64, bits=8, mode="affine")
            prefix = key.removesuffix("weight")
            converted[key] = weight
            converted[prefix + "scales"] = scales
            converted[prefix + "biases"] = biases
            count += value.size
        else:
            converted[key] = value

    if (total, count) != (627052166, 544231808):
        raise ValueError("Unexpected tensor layout for the pinned Parakeet v3 checkpoint")
    config = json.loads((source / "config.json").read_text())
    config["quantization"] = {"group_size": 64, "bits": 8, "mode": "affine"}
    destination.mkdir(parents=True, exist_ok=True)
    for name in ("tokenizer.model", "vocab.txt"):
        shutil.copyfile(source / name, destination / name)
    (destination / "config.json").write_text(json.dumps(config))
    # Keep incomplete weights out of MLX Audio's safetensor file discovery.
    pending = destination.parent / "parakeet-pending.safetensors"
    try:
        mx.save_safetensors(str(pending), converted)
        pending.replace(destination / "model.safetensors")
    finally:
        pending.unlink(missing_ok=True)
    print(f"Converted {count:,} of {total:,} parameters to 8-bit weights.")


if __name__ == "__main__":
    convert(Path(sys.argv[1]), Path(sys.argv[2]))
