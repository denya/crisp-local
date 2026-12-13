#!/bin/sh
# Build the native Rust DeepFilterNet3 CoreAudio engine.
# Also stages libdeepfilter.dylib + DeepFilterNet3_onnx.tar.gz into ../.cache/native/ so
# the binary runs standalone with zero Python runtime dependency.
set -eu
DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
DF_ROOT=$(CDPATH='' cd -- "$DIR/.." && pwd)
ROOT=$(CDPATH='' cd -- "$DIR/../../.." && pwd)

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.2}"

mkdir -p "$DF_ROOT/.cache/native"

# Stage dylib + model from .venv if present and not yet staged
if [ ! -f "$DF_ROOT/.cache/native/libdeepfilter.dylib" ] || [ ! -f "$DF_ROOT/.cache/native/DeepFilterNet3_onnx.tar.gz" ]; then
  LIB=$(find "$DF_ROOT/.venv" -name "libdeepfilter.dylib" -type f 2>/dev/null | head -n 1 || true)
  MOD=$(find "$DF_ROOT/.venv" -name "DeepFilterNet3_onnx.tar.gz" -type f 2>/dev/null | head -n 1 || true)
  if [ -n "$LIB" ] && [ -f "$LIB" ]; then
    cp -f "$LIB" "$DF_ROOT/.cache/native/libdeepfilter.dylib"
  fi
  if [ -n "$MOD" ] && [ -f "$MOD" ]; then
    cp -f "$MOD" "$DF_ROOT/.cache/native/DeepFilterNet3_onnx.tar.gz"
  fi
fi

cd "$DIR"
if [ "${CRISP_RELEASE:-0}" = 1 ]; then
  SYSROOT=$(rustc --print sysroot)
  # Use the baseline Apple Silicon target and avoid embedding local panic paths.
  export CARGO_ENCODED_RUSTFLAGS
  CARGO_ENCODED_RUSTFLAGS=$(printf '%s\037%s\037%s' \
    "--remap-path-prefix=$ROOT=/crisp" \
    "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo" \
    "--remap-path-prefix=$SYSROOT=/rustc")
else
  export RUSTFLAGS="-C target-cpu=native"
fi
cargo build --locked --release
echo "Built $DIR/target/release/crisp-df-native"
