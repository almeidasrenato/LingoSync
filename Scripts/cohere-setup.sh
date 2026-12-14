#!/bin/bash
# Install separately so the app can run offline and share no Python packages with Qwen.
set -euo pipefail
root="$HOME/Library/Application Support/Tradutor/cohere-nano"
command -v uv >/dev/null || { echo "Install uv first (brew install uv)"; exit 1; }
mkdir -p "$root"
if [[ ! -x "$root/venv/bin/python" ]]; then
    uv venv --python 3.13 "$root/venv"
fi
python="$root/venv/bin/python"
uv pip install --python "$python" mlx-audio==0.6.10
if [[ -n "${1:-}" ]]; then
    # Existing snapshot, e.g. the offline benchmark.
    mkdir -p "$root/weights"
    cp -R "$1/." "$root/weights/"
else
    HF_HOME="$root/hf" "$root/venv/bin/hf" download mlx-community/cohere-transcribe-2.0-nano-8bit \
        --revision a672c2ff33b580749bd81473b4526a1a0b021e9f --local-dir "$root/weights"
fi
HF_HUB_OFFLINE=1 "$python" -I -c "import sys; from mlx_audio.stt import load; load(sys.argv[1])" "$root/weights"
install -m 644 "$(dirname "$0")/cohere-worker.py" "$root/worker.py"
"$python" -I "$root/worker.py" --selftest
echo "Cohere Transcribe 2 Nano · $root"
