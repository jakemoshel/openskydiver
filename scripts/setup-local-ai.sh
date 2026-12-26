#!/bin/sh
# Download the optional local voice and timing models without bundling weights.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
command -v uv >/dev/null || { echo "Install uv first." >&2; exit 1; }
case "${1:-}" in
  ""|--voice-only) ;;
  *) echo "Usage: scripts/setup-local-ai.sh [--voice-only]" >&2; exit 2 ;;
esac
voice_models="$HOME/Library/Application Support/Skydrift/models"
if [ -L "$voice_models" ] && [ ! -e "$voice_models" ]; then
  rm "$voice_models"
fi
speech="$voice_models/parakeet-mlx"
mkdir -p "$speech"
uv venv --allow-existing --python 3.11 "$speech/.venv"
py="$speech/.venv/bin/python"
uv pip install --python "$py" 'mlx-audio==0.6.13' 'mlx==0.33.0' 'soundfile' 'sentencepiece'
model="$speech/parakeet-tdt-0.6b-v3-8bit"
base=$("$py" - <<'PY'
from huggingface_hub import snapshot_download
print(snapshot_download("mlx-community/parakeet-tdt-0.6b-v3",
    revision="ed2b7e8c15f9aaa0b5772e2efb986255eaef7e15",
    allow_patterns=["config.json","model.safetensors","tokenizer.model","vocab.txt"]))
PY
)
"$py" "$root/scripts/quantize_parakeet.py" "$base" "$model"
cp "$root/src/skydrift/parakeet_worker.py" "$speech/parakeet_worker.py"
"$py" -I -u "$speech/parakeet_worker.py" "$model" </dev/null
"$py" - "$voice_models" "$speech" "$model" <<'PY'
import json, sys
from pathlib import Path

models, speech, model = map(Path, sys.argv[1:])
manifest = models / "parakeet-mlx.json"
pending = manifest.with_suffix(".json.tmp")
pending.write_text(json.dumps({
    "python": str(speech / ".venv/bin/python"),
    "worker": str(speech / "parakeet_worker.py"),
    "model": str(model),
}, indent=2) + "\n")
pending.replace(manifest)
PY
if [ "${1:-}" = "--voice-only" ]; then
  echo "Parakeet v3 (8-bit) ready."
  exit 0
fi

models="$root/.local-models"
export HF_HUB_CACHE="$models/hub"
dive="$models/opendive"
mkdir -p "$models"
if [ ! -d "$dive/.git" ]; then
  git clone https://github.com/sahilmahendrakar/opendive.git "$dive"
  git -C "$dive" checkout --detach e9e71e06c66e8935154cc4015626950b9ede0bd5
fi
uv venv --allow-existing --python 3.12 "$dive/.venv"
uv pip install --python "$dive/.venv/bin/python" -r "$dive/requirements.txt"
uv pip install --python "$dive/.venv/bin/python" -e "$dive"
"$dive/.venv/bin/python" - "$models/timing" <<'PY'
from pathlib import Path
import sys
from fastcu.live import weights
from fastcu.live.pairs import DEFAULT_PAIR, pair
from huggingface_hub import snapshot_download
from opendive.setup import small_backbone

root = Path(sys.argv[1])
small = pair(DEFAULT_PAIR)["small_ckpt"]
for rel, digest in weights.files(DEFAULT_PAIR).items():
    if not rel.startswith(small + "/best/"):
        continue
    path = root / rel
    if not path.is_file() or weights.sha256(str(path)) != digest:
        weights.hf_fetch(weights.KINGLET_REPO, rel, str(root))
    if weights.sha256(str(path)) != digest:
        raise SystemExit(f"Unexpected checksum for {rel}")
repo, revision = small_backbone(str(root / small / "best/config.yaml"))
snapshot_download(repo, revision=revision)
PY
echo "Models ready. Run scripts/run-local-ai.sh in a separate terminal and set the loopback endpoints in docs/decision-models.md."
