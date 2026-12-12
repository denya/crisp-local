#!/bin/sh
# Self-contained local setup for Crisp Live English Accent Improvement (Seed-VC on Apple Silicon MPS).
# Installs everything strictly inside audio/live-accent/ (.venv + .vendor/seed-vc + .cache).
# Never modifies system Python or system audio settings.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT"

mkdir -p .vendor .cache references

if [ ! -d .vendor/seed-vc/.git ]; then
  echo "Cloning Plachtaa/seed-vc into $ROOT/.vendor/seed-vc..."
  git clone --depth 1 https://github.com/Plachtaa/seed-vc.git .vendor/seed-vc
fi

if ! command -v uv >/dev/null 2>&1; then
  echo "uv is required (brew install uv)" >&2
  exit 1
fi

if [ ! -x .venv/bin/python ]; then
  echo "Creating isolated Python 3.11 venv with uv..."
  uv venv --python 3.11 .venv
fi

echo "Installing Apple Silicon PyTorch + Seed-VC dependencies..."
export UV_CACHE_DIR="$ROOT/.cache/uv"
uv pip install --python .venv/bin/python \
  torch torchaudio \
  deepfilternet-slim==0.1.0 \
  numpy scipy soundfile librosa \
  transformers==4.46.3 \
  huggingface-hub \
  einops munch pyyaml hydra-core omegaconf \
  descript-audio-codec \
  sounddevice

# Generate a clean neutral American English reference WAV locally if none exists yet.
if [ ! -f references/neutral-en-us.wav ]; then
  echo "Generating neutral General American reference clip (references/neutral-en-us.wav)..."
  /usr/bin/say -v Samantha -r 175 \
    "Good morning everyone. Let's review the project timeline, walk through the main engineering decisions, and make sure every milestone is crystal clear before we wrap up today." \
    -o "$ROOT/.cache/neutral-ref.aiff"
  ffmpeg -nostdin -hide_banner -loglevel error -y \
    -i "$ROOT/.cache/neutral-ref.aiff" \
    -ac 1 -ar 22050 -c:a pcm_s16le "$ROOT/references/neutral-en-us.wav"
  rm -f "$ROOT/.cache/neutral-ref.aiff"
fi

echo "Setup complete. Run audio/live-accent/benchmark to warm models and measure M4 Max MPS latency."
