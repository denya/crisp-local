<p align="center">
  <img src="docs/hero.png" alt="Crisp Local — 100% On-Device Voice Denoising, Live Accent & Private Meeting Recorder" width="100%" />
</p>

# Crisp Local

**Clean a recording.** Open the menu bar panel and drop one audio file on “Drop audio or choose a file…” or click to browse. Choose a new name for the cleaned copy. Speech is filtered locally and saved as a 48 kHz mono WAV. The original stays untouched. Reopen the panel to cancel a running job.

**100% on-device bidirectional voice denoising, live English accent clarity, and a bot-free private meeting recorder for macOS (Apple Silicon).**

No cloud audio uploads. No meeting bots joining your calls. No subscriptions. Everything runs natively on your Mac via our own CoreAudio HAL driver (`CrispVirtualAudio.driver`), native Rust DeepFilterNet3 (`0.67 ms/frame`), SwiftUI, optional Neural Speaker Gate & cloned-voice accent, local ASR, local Ollama coaching, and an isolated offline `gbrain` archive.

> **Fork highlights (`denya/crisp-local`):** See [`CHANGELOG.md`](CHANGELOG.md) for full technical benchmarks and upgrades over upstream `sliday/crisp-local` (standalone Apple-notarized `.pkg`/`.dmg`, native MIT CoreAudio HAL driver replacing BlackHole, direct CoreAudio Rust DF3 with AGC/bypass/FFT telemetry, Neural Speaker Gate, minimalist UI, and critical audio fixes), and [`audio/driver/README.md`](audio/driver/README.md) for driver signing & installation details.

---

## Download for macOS (Apple Silicon)

**No Terminal, no Python, no Homebrew, no BlackHole required.** Everything for real-time noise cancellation (native Rust DeepFilterNet3 + `CrispVirtualAudio.driver`) is bundled, Developer ID signed, and **Apple-notarized**:

- **[Download Crisp Local Installer (`.pkg`, ~14 MB — Recommended)](https://github.com/denya/crisp-local/releases/download/v1.3.0/Crisp-1.3.0-arm64.pkg)** — installs `/Applications/Crisp.app` + `CrispVirtualAudio.driver` in one click and reloads CoreAudio (no Mac reboot required).
- **[All Releases & Checksums →](https://github.com/denya/crisp-local/releases/latest)**

### Quick Start (30 seconds)
1. Double-click **`Crisp-1.3.0-arm64.pkg`** and complete the macOS installer (macOS 14.2+, Apple Silicon).
2. Open **Crisp** from Applications (menu bar waveform icon) and allow Microphone access when prompted.
3. In **Google Meet / Zoom / Slack**, pick:
   - **Microphone:** `Crisp Microphone`
   - **Speaker:** `Crisp Speaker`
   *(Keep your macOS System Output/Input on your real headphones or MacBook speakers — Crisp tracks AirPods/USB switches automatically.)*

Optional heavy models (My Voice Lock / Accent) are **never** downloaded automatically — manage or clear them anytime in **Settings (`⌘,`) → Models & Storage**.

---

## Install from Source with an AI Coding Agent

Point any coding agent (**Claude Code**, **Codex**, **Antigravity**, **Cursor**, etc.) at this repository with this prompt:

```text
Clone https://github.com/denya/crisp-local into a local folder and install it on this Mac following the "Agent Installation Runbook" in README.md.
Install missing CLI prerequisites (Node 22+, uv, ffmpeg, rust), build all native helpers and Crisp.app, set up DeepFilterNet3 (and optional live accent), register the Chrome/Aside native messaging bridge, run the verification tests, launch Crisp.app, and guide me through driver setup, loading the unpacked extension and selecting Crisp Microphone / Crisp Speaker in my call app.
```

### Agent Installation Runbook (Deterministic Steps)

> **Platform:** macOS 14+ on Apple Silicon (`arm64`), Xcode Command Line Tools (`xcode-select --install`), Homebrew.  
> **Never** change the user's macOS default audio devices, open a live microphone without consent, or write to a cloud-synced brain.

#### 1. Prerequisites
```bash
# Core toolchain (rust compiles the native 0.67 ms/frame Rust DeepFilterNet3 engine)
brew install ffmpeg uv node@22 rust

# Build and test the native driver locally without installing it
make -C audio/driver test

# Optional: local LLM review + offline gbrain archive
brew install ollama oven-sh/bun/bun
ollama pull gemma4:e4b-mlx
```

#### 2. Build Native Audio Helpers, ASR, and Menu Bar App
```bash
# 1. Native CoreAudio virtual mic & speaker helpers + alias tools
make -C audio/live-mic all werman
make -C audio/live-speaker all

# 2. Native DeepFilterNet3 (48 kHz) streaming engine (~250 MB venv, CPU 0.76 ms/10 ms frame)
./audio/live-df/setup.sh

# 3. Optional: Live English Accent clarity engine (Seed-VC on Apple Silicon MPS)
./audio/live-accent/setup.sh

# 4. Local Swift ASR binary (Parakeet CoreML)
./asr/build

# 5. Native SwiftUI Menu Bar App (Crisp.app)
./apps/CrispMenuBar/build.sh
```

#### 3. Register Browser Extension Bridge & Start Local Receiver
```bash
# Generates an install-specific ECDSA verification key (extension/meet-authority.js)
# and registers NativeMessagingHosts for Aside and Google Chrome
node lib/install-bridge.mjs

# Optional: set your display name for personal coaching sections (default: "Me")
export CRISP_SELF_NAME="Your Name"

# Optional: enable automatic ingestion into isolated local Crisp Private Brain
./bin/crisp settings --auto-ingest on
```

#### 4. Verify Installation (Offline & Hardware Checks)
```bash
# Full JS / security / extension / review regression suite (196 tests)
node --test extension/tests/*.test.mjs tests/*.test.mjs tests/browser/broker.test.mjs review/test.mjs
node speakers/test-speakers.mjs
/usr/bin/ruby audio/setup/test.rb

# Check native and fallback helper selection without opening any devices
./apps/CrispMenuBar/Tests/run.sh

# Optional legacy loopback harness for machines with both BlackHole drivers
./bin/crisp-test-audio

# Optional: verify isolated offline gbrain adapter (creates & deletes synthetic temp DB)
./review/smoke

# Check all local binary dependencies
./bin/crisp doctor
```

#### 5. Launch & Final User Steps
```bash
open ./Crisp.app
```
In **Settings → Devices & Routing**, choose **Install Crisp Audio Driver…** outside a call. Terminal asks for administrator approval and restarts Mac audio. See the [driver guide](audio/driver/README.md) for removal and verification. Existing BlackHole 2ch and 16ch installations continue to work when the four native devices are unavailable.

Then complete these steps:
1. **Load the unpacked browser extension:** Open `chrome://extensions` (or `aside://extensions`), enable **Developer mode**, click **Load unpacked**, and select the `extension/` folder inside this repo.
2. **Select virtual devices in your call app** (Google Meet, Zoom, Slack):
   - **Microphone:** `Crisp Microphone`
   - **Speaker:** `Crisp Speaker`
   - Keep **macOS System Output / Input** on your real physical headphones or MacBook speakers — `Crisp.app` tracks macOS default device switches (AirPods, Bluetooth headsets, USB mics) automatically in `Auto` mode.

---

## How It Works

### 1. Two isolated CoreAudio buses
Crisp.app prefers the native driver. `Crisp Mic Sink` and `Crisp Speaker Tap` are hidden internal endpoints (`kAudioDevicePropertyIsHidden = 1`), so call apps only show **Crisp Microphone** and **Crisp Speaker**.

### Building a Signed & Notarized Release (`.pkg` + `.dmg`)
```bash
# Local ad-hoc standalone build + unsigned PKG + DMG
./scripts/package-release.sh --ad-hoc

# Signed & Apple-notarized release (requires Developer ID Application + Installer certs and `asc` auth)
./scripts/package-release.sh --notarize
```
Outputs land in `dist/Crisp-Local-<version>-arm64.pkg` (installs `/Applications/Crisp.app` + `/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver` and reloads `coreaudiod`) and `dist/Crisp-Local-<version>-arm64.dmg`.

```text
OUTGOING (Microphone)
  Physical Mic (Auto: MacBook / AirPods / Bluetooth 8–96 kHz)
    ──▶ DeepFilterNet3 + Near-Field Room Focus (48 kHz, 0.76 ms/frame)
    ──▶ "Crisp Mic Sink" ──▶ "Crisp Microphone" ──▶ Meet / Zoom / Slack

INCOMING (Speaker)
  Meet / Zoom / Slack ──▶ "Crisp Speaker" ──▶ "Crisp Speaker Tap"
    ──▶ DeepFilterNet3 Denoise  OR  Seed-VC Live EN Accent (MPS GPU)
    ──▶ Physical Headphones / Speakers (Auto-follows macOS default)
```

- **Auto-detect live calls (`Crisp.app`):** Sits idle in your menu bar with ~0% CPU. CoreAudio listeners (`kAudioDevicePropertyDeviceIsRunningSomewhere`) wake the audio pipelines the instant a call app opens `Crisp Microphone` or `Crisp Speaker`, and spin them down 4 seconds after the call ends.
- **Multi-rate Bluetooth support:** Built-in windowed-sinc resampler (`8–96 kHz` Float32/Int16/Int32) handles Bluetooth HFP headsets seamlessly without sample-rate dropouts.

### 2. Autoresearch-Tuned Voice Denoising (`audio/live-df/`)
Native arm64 **DeepFilterNet3 (48 kHz)** paired with zero-phase LSNR gating and a smoothed near-field secondary-voice expander (`room-focus`). Optimized across 9 automated benchmark iterations against real public-domain noise clips (ESC-50 / Archive.org):

| Metric | Measured Result |
| --- | --- |
| Real dog bark suppression | **-67.0 dB** |
| Siren suppression | **-70.7 dB** |
| Mechanical keyboard suppression | **-65.4 dB** |
| Distant background speaker suppression | **-24.5 dB** |
| Whisper / quiet-speech continuity loss | **-0.13 dB** |
| Processing cost per 10 ms frame (M4 Max) | **0.76 ms** |
| Dual-bus crosstalk (Mic ↔ Speaker loopback) | **-120 dB** (`corr = 1.0000`) |

### 3. Live English Accent Clarity (`audio/live-accent/`)
Optional real-time English voice/accent conversion on Apple Silicon GPU (`MPS`) using local Seed-VC v1 & v2:

| Preset | End-to-End Latency | RTF (M4 Max) | Intelligibility (WER) |
| --- | --- | --- | --- |
| `fast` (Seed-VC v1) | **~372 ms** | `0.298` | `0.0%` |
| `v2-accent` (Seed-VC v2) | **~635 ms** | `0.596` | `0.0%` |
| `clarity` (Seed-VC v2) | **~674 ms** | `0.62` | `0.0%` |

Also includes training kits for custom **Accent LoRAs** (`tools/training/accent-lora/`) and **Personal-Voice BVC** (`tools/training/personal-voice/`) with zero-overhead weight merging and ONNX opset 17 export.

### 4. Bot-Free Meet Recorder, Local Coaching & Private `gbrain` Archive
- **Consent-first Meet extension (`extension/`):** Captures only real Google Meet WebRTC receivers (authorized via install-specific ECDSA P-256 proofs and strict room/nonce bindings) plus your optional local mic track — never system alerts or other browser tabs.
- **Local post-call pipeline (`lib/pipeline.mjs`):**
  1. Durable chunked upload to `127.0.0.1:47832` (Bearer HMAC pairing via native messaging, `0600` files).
  2. Selectable local ASR (**Parakeet TDT v3 CoreML** or **Whisper `whisper-cli`** `.bin` models) and conservative acoustic speaker clustering (`speakers/`).
  3. Optional local **Ollama transcript cleanup** (`lib/cleanup.mjs`) with selectable installed models and editable prompt/glossary — stores refined `cleanText` alongside immutable verbatim ASR (`text`).
  4. Local Ollama coaching review (`review/process`) anchored verbatim to original ASR timestamps.
  5. Self-contained offline HTML review player (`player.html`) with strict CSP, **`Cleaned | Original`** transcript toggle, inline search, and clickable audio playback.
- **Isolated offline `gbrain` archive (`review/brain.mjs`):**
  - Toggle **Auto-ingest to gbrain** directly from `Crisp.app` or the extension's **Recordings** control panel.
  - Writes transcripts, reviews, and SHA-256-verified original audio into a dedicated local PGLite store at `~/Library/Application Support/Crisp Private Brain` (`--db-only --no-embedding`).
  - Runs inside a macOS `sandbox-exec` profile with `deny network*` and filesystem writes restricted strictly to the private brain directory — guaranteeing zero cloud uploads or accidental sync.

---

## Everyday CLI Commands

```bash
./bin/crisp doctor                        # Check local dependencies
./bin/crisp models                        # List installed Parakeet, Whisper & local Ollama models
./bin/crisp list                          # List recordings & status
./bin/crisp play [ID]                     # Open local HTML review player (Cleaned | Original toggle)
./bin/crisp how [ID]                      # Print local coaching report
./bin/crisp clean ID --model gemma4:e4b-mlx # Re-clean a transcript with a local Ollama model
./bin/crisp settings --auto-ingest on --asr parakeet --cleanup-model gemma4:e4b-mlx
./bin/crisp ingest-all                    # Ingest all reviewed recordings into private gbrain
./bin/crisp voices list                   # Manage consented voice profiles
./bin/crisp import --title NAME --transcript FILE --audio MIXED
./review/search "roadmap"                 # Keyword search in Crisp Private Brain
./bin/crisp-test-audio                    # Run full audio + DSP + loopback test suite
```

---

## Security & Privacy Guarantees

- **100% local trust boundary:** No outbound telemetry, no cloud ASR/LLM fallback, no external API keys required for live audio or recording.
- **Strict filesystem hygiene:** Session folders are `0700`, files are `0600` atomic writes, and all readers use `O_NOFOLLOW` / `lstat` checks to reject symlink redirection.
- **Origin-pinned native bridge:** `lib/install-bridge.mjs` pins `NativeMessagingHosts` to the exact canonical path-derived extension origin and proves receiver identity via HMAC challenge before sending credentials.
- **Network-denied archive sandbox:** `review/brain.mjs` verifies `sandbox-exec` network denial before opening or initializing `Crisp Private Brain` and refuses to proceed if configuration drifts.

---

## Project Map & Further Documentation

| Path | Description |
| --- | --- |
| [`apps/CrispMenuBar/`](apps/CrispMenuBar/) | Native SwiftUI menu bar app (`Crisp.app`) + CoreAudio live call monitor |
| [`audio/live-df/`](audio/live-df/README.md) | DeepFilterNet3 48 kHz + near-field room-focus real-time denoiser |
| [`audio/live-accent/`](audio/live-accent/README.md) | Seed-VC v1/v2 live English accent clarity on Apple Silicon MPS |
| [`audio/live-mic/`](audio/live-mic/README.md) | CoreAudio virtual mic helper (Werman / RNNoise + multi-rate resampler) |
| [`audio/live-speaker/`](audio/live-speaker/README.md) | CoreAudio virtual speaker helper + BlackHole 16ch alias manager |
| [`extension/`](extension/README.md) | Consent-based Chrome/Aside Meet recorder + Recordings dashboard |
| [`asr/`](asr/README.md) | Local Swift/CoreML Parakeet speech-to-text |
| [`speakers/`](speakers/README.md) | Acoustic speaker clustering & optional consented voice matching |
| [`review/`](review/README.md) | Local Ollama coaching + sandboxed offline `gbrain` adapter |
| [`tools/test-harness/`](tools/test-harness/) | 5-stage CoreAudio loopback, DSP & real-noise verification harness |
| [`tools/training/`](tools/training/) | Accent LoRA & Personal-Voice BVC training kits (Colab / RunPod / ONNX) |
| [`LIVE-AUDIO.md`](LIVE-AUDIO.md) | Dual-route setup, live checks, and instant rollback guide |
| [`NOISE.md`](NOISE.md) | Noise suppression behavior, limits, and listening checks |
| [`SPEAKERS.md`](SPEAKERS.md) | Speaker labeling, provenance, and voice enrollment rules |
| [`VALIDATION.md`](VALIDATION.md) | Automated test and verification record |

---

## License & Third-Party Notices

- Project source code: MIT (unless otherwise noted in component subdirectories).
- Bundled Werman RNNoise DSP (`extension/dsp/werman.wasm`, `tools/werman/upstream-source.tar.gz`, `audio/live-mic/werman/`): **GPL-3.0** — see [`tools/werman/COPYING`](tools/werman/COPYING) and [`tools/werman/README.md`](tools/werman/README.md) for reproducible build instructions and corresponding source.
- RNNoise reference sources (`audio/live-mic/vendor/rnnoise/`): BSD-3-Clause — see [`audio/live-mic/vendor/rnnoise/LICENSE`](audio/live-mic/vendor/rnnoise/LICENSE).
