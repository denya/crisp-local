#!/bin/sh
# Installs Kokoro-82M ONNX studio TTS + multi-accent reference clips inside audio/live-accent/
# for the Cloned-Voice Accent pipeline (Core ML Parakeet -> Kokoro-82M -> Seed-VC v2 CFM).
# Everything stays strictly inside audio/live-accent/ (.venv + .cache/kokoro + references).
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT"

if [ ! -x .venv/bin/python ]; then
  echo "Run ./audio/live-accent/setup.sh first to create audio/live-accent/.venv." >&2
  exit 1
fi

if ! command -v uv >/dev/null 2>&1; then
  echo "uv is required (brew install uv)" >&2
  exit 1
fi

mkdir -p .cache/kokoro references

echo "Installing kokoro-onnx into audio/live-accent/.venv..."
export UV_CACHE_DIR="$ROOT/.cache/uv"
uv pip install --python .venv/bin/python kokoro-onnx

BASE_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0"
download_asset() {
  name="$1"
  dest="$ROOT/.cache/kokoro/$name"
  if [ -s "$dest" ]; then
    echo "Already cached: $dest"
    return 0
  fi
  tmp="$dest.part"
  echo "Downloading $name from kokoro-onnx model-files-v1.0..."
  curl -fL --retry 3 -o "$tmp" "$BASE_URL/$name"
  mv "$tmp" "$dest"
}

download_asset "kokoro-v1.0.int8.onnx"
download_asset "voices-v1.0.bin"

# Generate optional British / Australian / Irish reference clips locally via macOS say if absent
gen_ref() {
  file="$1"
  voice="$2"
  dest="$ROOT/references/$file"
  if [ -s "$dest" ]; then return 0; fi
  if /usr/bin/say -v "$voice" "test" -o "$ROOT/.cache/test-voice.aiff" >/dev/null 2>&1; then
    rm -f "$ROOT/.cache/test-voice.aiff"
    echo "Generating reference clip references/$file ($voice)..."
    /usr/bin/say -v "$voice" -r 172 \
      "Good morning everyone. Let's review the project timeline, walk through the main engineering decisions, and make sure every milestone is crystal clear before we wrap up today." \
      -o "$ROOT/.cache/ref.aiff"
    ffmpeg -nostdin -hide_banner -loglevel error -y \
      -i "$ROOT/.cache/ref.aiff" -ac 1 -ar 22050 -c:a pcm_s16le "$dest"
    rm -f "$ROOT/.cache/ref.aiff"
  fi
}

gen_ref "en-gb-daniel.wav" "Daniel"
gen_ref "en-au-karen.wav" "Karen"
gen_ref "en-ie-moira.wav" "Moira"

echo "Checking Cloned-Voice Accent readiness..."
"$ROOT/crisp-clone-accent" --check
