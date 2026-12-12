#!/bin/sh
# Builds Crisp.app — native Apple Silicon SwiftUI menu bar app for Crisp Local.
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../.." && pwd)
APP="$ROOT/Crisp.app"
BIN="$APP/Contents/MacOS/Crisp"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# The app adds live controls to the Python DF3 stream locally. The standalone
# engines and CLI are unchanged. Control updates arrive over the child's stdin.
cp "$ROOT/extension/icons/crisp-128.png" "$APP/Contents/Resources/Crisp.png"
# Keep a parse-checked fallback in the signed bundle. A concurrent edit of the
# checkout should not take a working call route down on the next launch.
DF_BACKUP="$APP/Contents/Resources/df_runtime.py"
valid_python() {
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
mkdir -p /tmp/crisp-swift-cache
make -s -C "$ROOT/audio/live-mic" .build/crisp-mic-alias
"$ROOT/audio/live-speaker/speaker-alias" build
swiftc -O -warnings-as-errors -parse-as-library \
  -module-cache-path /tmp/crisp-swift-cache \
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
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Crisp opens Terminal to install the Crisp Audio Driver when you click Install in Settings.</string>
  <key>NSMicrophoneUsageDescription</key><string>Crisp Local processes your selected physical microphone locally on this Mac to remove background noise for your virtual Crisp Microphone.</string>
  <key>CrispRepoRoot</key><string></string>
</dict>
</plist>
EOF

plutil -replace CrispRepoRoot -string "$ROOT" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP successfully."
