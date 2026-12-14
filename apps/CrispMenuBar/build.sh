#!/bin/sh
# Builds Crisp.app — native Apple Silicon SwiftUI menu bar app for Crisp Local.
set -eu
DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$DIR/../.." && pwd)
OUT=${CRISP_BUILD_DIR:-$ROOT}
SIGN_ID=${CRISP_SIGN_IDENTITY:--}
RELEASE=${CRISP_RELEASE:-0}
VERSION=1.3.0
usage() {
  echo "Usage: $0 [--release] [--version X.Y.Z] [--sign IDENTITY]" >&2
  exit 64
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --release) RELEASE=1 ;;
    --version) [ -n "${2:-}" ] || usage; VERSION=$2; shift ;;
    --sign) [ -n "${2:-}" ] || usage; SIGN_ID=$2; shift ;;
    *) usage ;;
  esac
  shift
done
printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}$' || usage

# Assemble in a fresh directory, keeping the last working build until verified.
mkdir -p "$OUT"
STAGE=$(mktemp -d "$OUT/.crisp-build.XXXXXXXX")
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Crisp.app"
BIN="$APP/Contents/MacOS/Crisp"
HELPERS="$APP/Contents/Helpers"
RES="$APP/Contents/Resources"
LIB="$APP/Contents/Frameworks/libdeepfilter.dylib"
mkdir -p "$APP/Contents/MacOS" "$RES" "$HELPERS" "$APP/Contents/Frameworks"

DF="$ROOT/audio/live-df"
NATIVE="$DF/native/target/release/crisp-df-native"
if [ "$RELEASE" = 1 ] || [ ! -x "$NATIVE" ] || [ "$DF/native/src/main.rs" -nt "$NATIVE" ] ||
   [ "$DF/native/Cargo.toml" -nt "$NATIVE" ] || [ "$DF/native/Cargo.lock" -nt "$NATIVE" ]; then
  CRISP_RELEASE="$RELEASE" MACOSX_DEPLOYMENT_TARGET=14.2 PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH" "$DF/native/build.sh"
fi
cp "$NATIVE" "$HELPERS/"
copy_asset() {
  for src in "$DF/.cache/native/$1" "$DF"/.venv/lib/python3.*/site-packages/deepfilternet_slim/"$2/$1"; do
    if [ -f "$src" ]; then
      cp "$src" "$3"
      return
    fi
  done
  echo "Missing $1. Restore it in $DF/.cache/native/ or install deepfilternet_slim in $DF/.venv." >&2
  exit 1
}
copy_asset libdeepfilter.dylib _native "$LIB"
copy_asset DeepFilterNet3_onnx.tar.gz _models "$RES/"
install_name_tool -id @rpath/libdeepfilter.dylib "$LIB"

# Compile both BlackHole fallback tools for the app's minimum macOS version.
build_alias() {
  xcrun clang -O2 -mmacosx-version-min=14.2 -fobjc-arc -Wall -Wextra -Werror \
    "$1" -framework Foundation -framework CoreAudio -o "$HELPERS/$2"
}
build_alias "$ROOT/audio/live-mic/src/alias.m" crisp-mic-alias
build_alias "$ROOT/audio/live-speaker/alias.m" crisp-speaker-alias

DRIVER=CrispVirtualAudio.driver
CRISP_DRIVER_VERSION="$VERSION" "$ROOT/audio/driver/build.sh" --sign "$SIGN_ID"
ditto --noextattr --norsrc "$ROOT/audio/driver/.build/$DRIVER" "$RES/$DRIVER"
codesign --verify --strict --deep "$RES/$DRIVER"
for key in CFBundleVersion CFBundleShortVersionString; do
  [ "$(plutil -extract "$key" raw "$RES/$DRIVER/Contents/Info.plist")" = "$VERSION" ] || exit 1
done

cat > "$RES/install-driver.sh" <<'INSTALL'
#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
[ "$(id -u)" -eq 0 ] || { echo "Use Install Crisp Audio Driver in Settings." >&2; exit 1; }
cd "$(dirname "$0")"
bundle=CrispVirtualAudio.driver
hal=/Library/Audio/Plug-Ins/HAL
codesign --verify --strict --deep "$bundle"
echo "Installing the Crisp driver will briefly interrupt audio on this Mac."
mkdir -p "$hal"
stage=$(mktemp -d "$hal/.crisp.XXXXXXXX")
cleanup() {
  if [ ! -e "$hal/$bundle" ] && test -e "$stage/previous"; then
    mv "$stage/previous" "$hal/$bundle" || return 1
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
ditto "$bundle" "$stage/$bundle"
chown -R root:wheel "$stage/$bundle"
chmod -R a+rX,go-w "$stage/$bundle"
codesign --verify --strict --deep "$stage/$bundle"
if [ -e "$hal/$bundle" ]; then
  mv "$hal/$bundle" "$stage/previous"
fi
mv "$stage/$bundle" "$hal/$bundle"
killall -9 coreaudiod || echo "Restart the Mac to finish setup." >&2
echo "Crisp driver installed."
INSTALL
cat > "$RES/uninstall-driver.sh" <<'UNINSTALL'
#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
driver=/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver
if [ -e "$driver" ]; then
  echo "Removing the Crisp driver will briefly interrupt audio on this Mac."
  sudo rm -rf "$driver"
  sudo killall -9 coreaudiod || true
fi
UNINSTALL
chmod 755 "$RES/install-driver.sh" "$RES/uninstall-driver.sh"

# Keep a parse-checked fallback in the signed bundle. A concurrent edit of the
# checkout should not take a working call route down on the next launch.
DF_BACKUP="$APP/Contents/Resources/df_runtime.py"
valid_python() {
  [ "$RELEASE" = 1 ] && return 0
  /usr/bin/python3 -c 'import ast, pathlib, sys; ast.parse(pathlib.Path(sys.argv[1]).read_text())' "$1"
}
cp "$ROOT/audio/live-df/engine.py" "$DF_BACKUP"
if ! valid_python "$DF_BACKUP" 2>/dev/null; then
  echo "DF3 working copy is incomplete. Bundling the last committed DF3 fallback." >&2
  git -C "$ROOT" show HEAD:audio/live-df/engine.py > "$DF_BACKUP"
  valid_python "$DF_BACKUP"
fi

cat > "$APP/Contents/Resources/live_controls.py" <<'PY'
import json
import os
import sys
import math
import numpy as np
from scipy.signal import sosfilt

sys.path.insert(0, sys.argv.pop(1))
try:
    import engine
except SyntaxError as exc:
    from pathlib import Path
    sys.path.insert(0, str(Path(__file__).parent))
    import df_runtime as engine
    print(f"DF3: using the bundled engine ({exc})", file=sys.stderr, flush=True)

initial = json.loads(sys.argv.pop(1))
live = "--live" in sys.argv
if live:
    os.set_blocking(0, False)


class TunedStream(engine.DeepFilter3Stream):
    """Update audio parameters on the DF3 processing thread between 10 ms frames."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.pending = b""
        self.agc = engine.AdaptiveAGC()
        self.gate = 1.0
        self.hold = 0
        self.ramp = np.linspace(0, 1, self.frame_length, dtype=np.float32)[:, None]
        self.zi = np.zeros((3, 2, self.channels), dtype=np.float64)
        self.configure(initial)
        self.current = self.gains
        self.sos = self.coefficients()

    def coefficients(self):
        # RBJ low shelf, bell (Q=0.85) and high shelf. Unity is exact.
        sections = []
        for i, (freq, db) in enumerate(zip((220, 1100, 3600), self.current)):
            a = 10 ** (db / 40)
            w = 2 * math.pi * freq / engine.SAMPLE_RATE
            c, t = math.cos(w), math.sin(w)
            p, m, d = a + 1, a - 1, math.sqrt(2 * a) * t
            if i == 0:
                row = [a*(p-m*c+d), 2*a*(m-p*c), a*(p-m*c-d), p+m*c+d, -2*(m+p*c), p+m*c-d]
            elif i == 1:
                h = t / 1.7
                row = [1+h*a, -2*c, 1-h*a, 1+h/a, -2*c, 1-h/a]
            else:
                row = [a*(p+m*c+d), -2*a*(m+p*c), a*(p+m*c-d), p-m*c+d, 2*(m-p*c), p-m*c-d]
            sections.append([x / row[3] for x in row])
        return np.array(sections)

    def configure(self, config):
        if config["strength"] != self.atten_lim_db:
            self.atten_lim_db = config["strength"]
            for state in self._states:
                self._lib.df_set_atten_lim(state, self.atten_lim_db)
        self.focus = config["focus"]
        self.auto_gain = config["agc"]
        self.threshold = 10 ** (config["threshold"] / 20) if config["gate"] else 0
        self.gains = tuple(config[k] for k in ("bass", "mid", "treble"))

    def read_controls(self):
        try:
            chunk = os.read(0, 32768)
        except BlockingIOError:
            return
        if chunk:
            lines = (self.pending + chunk).split(b"\n")
            self.pending = lines.pop()
            if lines:
                self.configure(json.loads(lines[-1]))

    def shape(self, audio, snr):
        # Detect on the cleaned voice before auto-gain, retain quiet word endings.
        if self.threshold and np.mean(audio * audio) >= self.threshold ** 2:
            self.hold = 18
        opened = not self.threshold or self.hold > 0
        self.hold = max(0, self.hold - 1)
        target = 1.0 if opened else 0.03
        gain = self.gate + (target - self.gate) * (0.95 if opened else 0.12)
        if abs(target - gain) < 0.0001:
            gain = target
        if self.gate != 1 or gain != 1:
            audio = audio * (self.gate + (gain - self.gate) * self.ramp)
        self.gate = gain

        # Smooth edits across frames and carry biquad memory across callbacks.
        if self.current != self.gains:
            self.current = tuple(old + max(-0.5, min(0.5, new - old))
                                 for old, new in zip(self.current, self.gains))
            self.sos = self.coefficients()
        if any(self.current) or self.zi.any():
            audio, self.zi = sosfilt(self.sos, audio, axis=0, zi=self.zi)
            audio = audio.astype(np.float32)
        if self.auto_gain:
            audio = self.agc.process(audio, snr)
        return np.clip(audio, -1, 1)

    def process_interleaved_frame(self, block):
        if live:
            self.read_controls()
        audio, snr = super().process_interleaved_frame(block)
        return self.shape(audio, snr), snr


if __name__ == "__main__":
    engine.DeepFilter3Stream = TunedStream
    sys.exit(engine.main())
PY
valid_python "$APP/Contents/Resources/live_controls.py"

ARCH=$(uname -m)
echo "Compiling Crisp.app (${ARCH} SwiftUI + CoreAudio)..."
SWIFT_CACHE="$DIR/.build/swift-cache"
mkdir -p "$SWIFT_CACHE"
# Checkout-based builds also use these tools from their original locations.
if [ "$RELEASE" != 1 ]; then
  make -s -C "$ROOT/audio/live-mic" .build/crisp-mic-alias
  "$ROOT/audio/live-speaker/speaker-alias" build
fi
SWIFT_PREFIX_FLAGS=
if [ "$RELEASE" = 1 ]; then
  SWIFT_PREFIX_FLAGS="-file-prefix-map $ROOT=/crisp"
fi
# shellcheck disable=SC2086
swiftc -O -warnings-as-errors -parse-as-library \
  -module-cache-path "$SWIFT_CACHE" \
  $SWIFT_PREFIX_FLAGS \
  -target "${ARCH}-apple-macosx14.2" \
  -framework AppKit \
  -framework SwiftUI \
  -framework CoreAudio \
  -framework Combine \
  -framework AVFoundation \
  -framework AudioToolbox \
  -framework Accelerate \
  "$DIR"/Sources/*.swift \
  -o "$BIN"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>Crisp</string>
  <key>CFBundleIdentifier</key><string>app.crisp-local.menubar</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Crisp Local</string>
  <key>CFBundleDisplayName</key><string>Crisp Local</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Crisp Local opens an administrator prompt to install the Crisp Audio Driver when you click Install in Settings.</string>
  <key>NSMicrophoneUsageDescription</key><string>Crisp Local processes your selected physical microphone locally on this Mac to remove background noise for your virtual Crisp Microphone.</string>
</dict>
</plist>
EOF

PLIST="$APP/Contents/Info.plist"
plutil -insert CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -insert CFBundleVersion -string "$VERSION" "$PLIST"
if [ "$RELEASE" != 1 ]; then
  plutil -insert CrispRepoRoot -string "$ROOT" "$PLIST"
fi
plutil -lint "$PLIST"
sign() {
  if [ "$SIGN_ID" != - ]; then
    set -- --options runtime --timestamp "$@"
  fi
  codesign --force --sign "$SIGN_ID" "$@"
}
sign "$LIB"
sign "$HELPERS/crisp-mic-alias"
sign "$HELPERS/crisp-speaker-alias"
sign --entitlements "$DIR/Crisp.entitlements" "$HELPERS/crisp-df-native"
sign --entitlements "$DIR/Crisp.entitlements" "$APP"
codesign --verify --deep --strict "$APP"
if [ -e "$OUT/Crisp.app" ]; then
  mv "$OUT/Crisp.app" "$STAGE/previous.app"
fi
if ! mv "$APP" "$OUT/Crisp.app"; then
  trap - EXIT
  echo "Could not publish build. Preserved staging files in $STAGE." >&2
  exit 1
fi
APP="$OUT/Crisp.app"
touch "$APP"
echo "Built $APP successfully."
