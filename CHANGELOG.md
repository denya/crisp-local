# Changelog — `denya/crisp-local` Fork

Technical improvements and architecture upgrades on top of upstream [`sliday/crisp-local`](https://github.com/sliday/crisp-local).

---

## v1.3.0 (2026-12-14) — Clean audio files locally

- Drop a recording into the menu bar panel or choose it in Finder. Crisp processes speech locally and exports a separate 48 kHz mono WAV.
- Reopen the panel to check progress or cancel. The original recording stays untouched.

---

## v1.2.1 (2026-12-13) — Native macOS HIG Popover Polish

- **Cleaner popover header:** removed the redundant live mic preview toggle button; added a live `LIVE` / `BYPASS` status pill next to the title alongside the single `Settings (⌘,)` icon button.
- **Native macOS HIG visual polish:** upgraded `RouteCard`, `StudioCard`, and popover surfaces to adaptive Light/Dark macOS HIG surfaces (`CrispStyle`), tinted route icon tiles, custom spring-animated `CrispSwitch`, status dots (green active / amber bypass / muted idle), live `-XX dB` noise reduction capsule badge, and sleek device pickers — all verified `>= 4.5:1` WCAG contrast in Aqua and Dark Aqua.

---

## v1.2.0 (2026-12-13) — DSP, CoreAudio HAL, Test Mic & Stability Hardening

- **Zero-restart live controls & latency-aligned bypass (`crisp-df-native`):**
  - Noise Reduction (`--atten-lim`), Voice Focus, and Auto Volume (AGC) update live over stdin JSON (`--controls`) without restarting the CoreAudio bridge or dropping calls.
  - Bypass crossfade and `METRIC` telemetry (`inRms`, `inBands`) are aligned to DeepFilterNet3's 30 ms (3-frame) lookahead; re-entering active denoising replays the 3 preceding dry frames and resets `PostProcessor` + AGC cleanly.
  - Automatic CoreAudio watchdog detects disconnected devices, sample-rate/channel changes, or stalled callbacks and reconnects smoothly.
- **DSP & resampling hardening:**
  - Exact integer-tick phase progression in `StreamingResampler` eliminates drift across arbitrary chunk boundaries and extreme ratios (`8 kHz ↔ 48 kHz` Bluetooth HFP and `192 kHz ↔ 48 kHz` Hi-Res DACs).
  - Faster near-field `Voice Focus` adaptation (`~2.5 s` decay constant) and gated AGC tail protection so quiet speech endings after a loud peak never pump upward.
  - Release builds prioritize rustup (`$HOME/.cargo/bin`), set `MACOSX_DEPLOYMENT_TARGET=14.2`, and remap local paths so distributed binaries contain zero `minos 26.0` objects or local `/Users/` path leaks.
- **CoreAudio HAL driver (`CrispVirtualAudio.driver`):**
  - Perceptual `-80..0 dB` volume curve on `Crisp Speaker` published via lock-free atomic `VolumeState { scalar, gain }`, verified with full scalar/dB round-trip tests and ASan + UBSan (`make -C audio/driver test`).
- **Menu bar app (`Crisp.app`) reliability & UX:**
  - **Test Mic playback fix:** replaced `AVAudioPlayer` with `AVAudioEngine` + explicit `AudioDeviceID` binding (rejecting virtual speaker UIDs) so auditioning Original vs Processed never loops through `Crisp Speaker` when it is set as macOS System Output; fixed PCM16 RIFF/WAVE export (`0600` permissions, symlink refusal).
  - **In-app driver installation:** added `kAudioHardwarePropertyServiceRestarted` listener and 5 s HAL reload polling so `Install Crisp Audio Driver…` transitions directly to Connected without getting stuck on "Restart Mac".
  - **Bluetooth HFP & Hi-Res DACs:** enabled `8 kHz` and `192 kHz` device eligibility on both input and output; added `com.apple.avconferenced` (FaceTime), `us.zoom.caphost` (Zoom), Teams, Slack, Safari, Firefox, and Arc call detection.
  - **Off-main-thread HAL polling & sleep/wake recovery:** moved CoreAudio snapshot polling off `@MainActor`, added synchronous stop on `willSleepNotification` and delayed 1.5 s re-enumeration refresh after `didWakeNotification`, and sized the popover to the active cursor screen.
  - **WCAG Light/Dark contrast:** adaptive status green and error red meeting `>= 4.5:1` contrast in both Aqua and Dark Aqua.
  - **Installer & uninstaller hygiene:** added `preinstall` running-app guard, `--pkg-only` packaging option, and `pkgutil --forget` cleanup in `uninstall-crisp.sh`; strictly scoped to `Crisp.app` and `CrispVirtualAudio.driver` so other HAL drivers remain untouched.
  - **Cloned-Voice Accent updates:** switched ASR stage to Crisp's native Swift Core ML Parakeet worker (`asr/worker`) with unit tests (`audio/live-accent/test_clone_accent.py`).

---

## 1. Native Virtual Audio HAL Driver (`CrispVirtualAudio.driver`)

Replaced the dependency on two third-party BlackHole casks (`blackhole-2ch` + `blackhole-16ch`) and both Aggregate Device alias workarounds (`crisp-mic-alias` / `speaker-alias`) with our own zero-dependency, MIT-licensed macOS userspace CoreAudio HAL plug-in ([`audio/driver/`](audio/driver/README.md)):

- **Pure C11 `<CoreAudio/AudioServerPlugIn.h>` universal binary (`arm64` + `x86_64`)** — no kext, no DriverKit entitlements, zero external libraries.
- **Two physically isolated virtual audio buses (`-∞ dB` crosstalk, exact zeros):**
  - Outgoing Mic bus: `Crisp Mic Sink` (output) → 65,536-frame atomic lock-free ring buffer → `Crisp Microphone` (input).
  - Incoming Speaker bus: `Crisp Speaker` (output, with hardware volume & mute controls) → 65,536-frame atomic lock-free ring buffer → `Crisp Speaker Tap` (input).
- **Real-time safety & clock accuracy:**
  - Zero mutexes in `DoIOOperation` / `GetZeroTimeStamp`; atomic per-slot frame tags with automatic stale-buffer silence guard (exact zeros after 120 ms without a writer — never loops stale audio).
  - Supports 5 sample rates (`16, 24, 44.1, 48, 96 kHz`, default `48 kHz`), max clock drift measured at `0.4558` ticks.
  - Verified in-process without root via `audio/driver/test_driver.c` (plus ASan + UBSan): `corr = 1.000000000` over 154,200 frames on both buses, 0 NaNs, 0 wrap-around errors.
- **Automatic BlackHole fallback:** `Crisp.app` prefers `CrispVirtualAudio.driver` when installed and seamlessly falls back to BlackHole 2ch / 16ch if absent.
- **Signing, permissions & reload:**
  - Local source builds (`./audio/driver/build.sh`) use **ad-hoc signing** (`codesign --force --deep --sign -`) — no Apple Developer ID or notarization required for local Apple Silicon installs. (External `.pkg`/`.dmg` distribution requires Developer ID + notarization due to Gatekeeper quarantine.)
  - `Info.plist` sets `AudioServerPlugIn_SandboxSafe = true`. `./audio/driver/install.sh` installs into `/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver` (`root:wheel`, `755`) and restarts CoreAudio via `sudo killall -9 coreaudiod` (**no Mac reboot required**).

---

## 2. Native Rust CoreAudio DeepFilterNet3 Engine (`crisp-df-native`)

Upgraded and compiled the native Rust 48 kHz DeepFilterNet3 binary ([`audio/live-df/native/src/main.rs`](audio/live-df/native/src/main.rs)) with `RUSTFLAGS="-C target-cpu=native"`, LTO, and strip, bringing full feature parity with the Python runtime and making it the default backend in `Crisp.app`:

- **Apple Silicon performance:** `0.666 ms` mean per 10 ms frame (**RTF `0.0666` — 15× faster than real time**), `p95 = 0.692 ms`, `max = 0.796 ms` (~2× tighter tail jitter vs Python's `1.375 ms` max, zero Python GIL / ~250 MB venv overhead, DSP thread promoted to `QOS_CLASS_USER_INTERACTIVE` with lock-free SPSC ring buffers).
- **Adaptive Speech-Gated AGC + Soft Limiter (`--no-agc` to disable):** smoothly lifts quiet microphones and quiet remote callers (e.g. `-46 dBFS → -22 dBFS`) strictly on speech frames (`LSNR >= 1.5 dB`) with a `0.95 * tanh(x / 0.95)` soft brickwall limiter — zero clipping and zero noise pumping.
- **Seamless live Bypass / Pass-through (`--bypass`, `SIGUSR1` / `SIGUSR2`):** toggling Noise Cancellation OFF in `Crisp.app` switches the live bridge to clean pass-through without restarting the process, dropping PID, or breaking an active Meet/Zoom call.
- **20 Hz 16-band Goertzel FFT Spectrum Telemetry:** emits compact `METRIC {...}` JSON lines (`inRms`, `outRms`, `lsnr`, `bypass`, 16 log-spaced `inBands` / `outBands` from 80 Hz → 12 kHz) to drive the live IN/OUT spectrograms in `Crisp.app`.
- **Unit tested:** 10/10 Rust release tests pass (AGC, spectrum meter, resampler, post-processor, output drainer, speaker-route detection, standalone bundle asset resolution, and hidden CoreAudio UID lookup).

---

## 3. Neural Speaker Gate — "My Voice Lock" (Optional Backend)

Added an opt-in hybrid denoiser + speaker verification backend ([`audio/live-df/speaker_gate.py`](audio/live-df/speaker_gate.py), [`audio/live-df/enroll_voice.py`](audio/live-df/enroll_voice.py)) selectable in **Settings → Audio & Quality → Microphone backend**:

- Combines DeepFilterNet3 with an asynchronous 192-d `CAMPPlus` speaker similarity gate over a 1.0 s sliding window (runs off the 10 ms audio loop).
- Enroll your own voice in one command:
  ```bash
  audio/live-accent/.venv/bin/python audio/live-df/enroll_voice.py --input my_voice.wav
  ```
- **Measured isolation (48 kHz, vs DeepFilterNet3 baseline):** preserves enrolled owner speech (`-1.1 dB`, zero spectral artifacts) while ducking nearby female speech by **`-21.9 dB`** and competing deep male speech by **`-14.3 dB`**, reopening immediately when the owner resumes speaking.

---

## 4. Cloned-Voice Accent Pipeline (Optional Experimental Feature)

Replaced the unstable direct speech-to-speech AR accent path (`--convert-style`, removed) with a clean, optional three-stage cloned-voice accent pipeline ([`audio/live-accent/clone_accent.py`](audio/live-accent/clone_accent.py) + [`parakeet_worker.py`](audio/live-accent/parakeet_worker.py)) that works on both **outgoing microphone** and **incoming speaker**:

- **Stage 1 (Local ASR):** Persistent Parakeet TDT 0.6B v3 MLX worker (`~680 ms` per 7.9 s clip on Apple Silicon MLX).
- **Stage 2 (Native Accent TTS):** Clean native-accent synthesis (`gb`, `us`, `au`, `ie`; automatically uses local `kokoro-onnx` if present, with macOS TTS fallback).
- **Stage 3 (Zero-Shot Voice Clone):** Single-pass Seed-VC v2 CFM + BigVGAN (`clone_utterance`) strictly onto your enrolled voice WAV (`918 ms` for 6.4 s of audio — **7× faster than real time**, zero chunk seams, loudness-matched with 0% clipping).
- Supports both offline A/B testing (`--benchmark`) and clause-streaming live mode (`--live` with 380 ms pause VAD + `SIGUSR1`/`SIGUSR2` bypass + 16-band telemetry).

---

## 5. Minimalist `Crisp.app` UI/UX Overhaul

Redesigned the macOS SwiftUI menu bar app ([`apps/CrispMenuBar/`](apps/CrispMenuBar/)):

- **Clean macOS Control Center popover (`326 px`):** removed legacy filter dropdowns (`Werman Room Focus`, `Werman Clean`, `RNNoise`), 3-band EQ, noise gate clutter, `gbrain` toggle, and `Auto-detect` checkbox from the main panel.
- **Live 4-second scrolling IN/OUT spectrograms** on both Microphone and Speaker cards + one-click **Mic Preview** icon in the header to verify live audio without joining a call.
- **Dedicated Settings window (`⌘,`):** four clean tabs (`Audio & Quality`, `Devices & Routing`, `Voice & Accent`, `Models & Storage`) exposing real controls (Noise Reduction dB, Voice Focus, Auto Volume AGC, Native Rust DF3 vs My Voice Lock backend, one-click Crisp Audio Driver installer, experimental accent toggle, and on-demand model downloads/cleanup).
- **Reliable `Test Mic` (Record & Listen):** native AVFoundation microphone capture with live timer, Cancel support, progress/error reporting, and A/B playback (`Play Original` / `Play Processed`) — works even without any virtual driver installed.

---

## 6. Critical Bugfixes & Reliability

- **Quiet-voice dropout fix:** lowered hardcoded `-45 dB` silence gate to `-60 dB` and added automatic RMS leveling (`AdaptiveAGC` + benchmark normalization) so quiet microphones/callers (`-46 dBFS`) are never chopped into silence or clicks.
- **Benchmark exit-code & state fixes:** reset `_caller_style` / `_caller_active_blocks` after MPS kernel warm-up; stopped `--benchmark` from exiting non-zero when `p95` exceeded `block_ms` despite valid audio output.
- **Self-test pipe deadlock fix:** eliminated nested stdout/stderr pipe deadlocks in `audio/test-record.py` and moved capture into native AVFoundation in `Studio.swift`.
- **Speaker route focus detection:** updated both Rust and Python DF3 engines to detect `"Crisp Speaker"` in addition to `"BlackHole 16ch"` so incoming multi-caller speech never gets near-field ducked.

---

## 7. Independent Code Audit Hardening

Follow-up fixes from a full commit-by-commit audit before release:

- **CoreAudio HAL spec compliance (`CrispVirtualAudio.c`, `install.sh`):** raised `kAudioDevicePropertyZeroTimeStampPeriod` to `16384` frames (Apple SDK minimum `>= 10923`), exposed `kAudioDevicePropertySafetyOffset = 64` frames, dynamically scaled the stale-write silence guard for low-rate/large-buffer IO (`16 kHz × 4096`), hardened `install.sh` rollback traps across `EXIT INT TERM HUP`, and fixed bundle permissions (`a+rX,go-w`).
- **Live accent startup & GUI robustness (`live-accent/engine.py`, `clone_accent.py`):** removed stale `args.convert_style` reference, implemented `_resolve_device` directly in `clone_accent.py`, wrapped `ParakeetClient` in `try/finally` with captured startup stderr, replaced bare `ffmpeg` with `/usr/bin/afconvert` (works under macOS GUI `PATH`), moved resampling out of the PortAudio callback thread, and made `HF_HUB_OFFLINE` conditional on local cache presence.
- **Rust & Python DF3 DSP polish (`live-df/native`, `live-df/engine.py`, `speaker_gate.py`, `crisp-df`):** registered `SIGUSR1`/`SIGUSR2` before model warmup, enabled `ctrlc` `termination` feature for clean `SIGTERM` shutdown, replaced discontinuous AGC `tanh` switch with a continuous C¹ soft-knee limiter + silence decay, added 10 ms bypass crossfade, clamped resampler index against IEEE-754 ULP edge cases, locked `NeuralSpeakerGate` shared state, added `deepfilternet-slim==0.1.0` to `live-accent/setup.sh`, and made `crisp-df --speaker-gate` fail explicitly with a setup hint when the gate venv is missing.
- **`Crisp.app` lifecycle & UX polish (`apps/CrispMenuBar/`):** auto-removes stale persistent BlackHole aliases when `CrispVirtualAudio.driver` is installed, debounces `reconcile()` during Noise Reduction slider drags (preventing live process restarts), clears legacy hidden EQ/gate flags on load, terminates child process groups synchronously on Quit, disables irrelevant accent controls in cloned-voice mode, and uses host `uname -m` + `plutil` escaping in `build.sh`.

---

## 8. Standalone `v1.1.0` Distribution, Hidden Helper Endpoints & Direct CoreAudio

- **100% standalone `Crisp.app` (~21 MB, zero Python / zero repo dependency):** embeds `Helpers/crisp-df-native`, `Frameworks/libdeepfilter.dylib`, `Resources/DeepFilterNet3_onnx.tar.gz`, `Resources/CrispVirtualAudio.driver`, standalone `install-driver.sh` / `uninstall-driver.sh`, and `Crisp.icns`. Release builds omit `CrispRepoRoot` from `Info.plist` and run cleanly from `/Applications/Crisp.app` (including native `Test Mic` via bundled Rust DF3).
- **Hidden helper audio endpoints (`kAudioDevicePropertyIsHidden = 1`):** `Crisp Mic Sink` and `Crisp Speaker Tap` are now hidden from macOS System Settings, Google Meet, Zoom, and Slack — users only see **Crisp Microphone** and **Crisp Speaker**. `Crisp.app` and `crisp-df-native` resolve hidden endpoints directly via `kAudioHardwarePropertyTranslateUIDToDevice`.
- **Direct macOS CoreAudio IOProcs in `crisp-df-native`:** replaced `cpal` macOS stream opening with native CoreAudio `AudioDeviceCreateIOProcID` for both input and output, eliminating the upstream `cpal 0.15.3` AUHAL `-10851` bug on pure output-only devices (`Crisp Mic Sink`, `Crisp Speaker`, external DACs) and verifying 0 underruns live against `coreaudiod`.
- **On-demand Models & Storage Manager (`ModelManager.swift`):** optional heavy features (My Voice Lock, Accent models) are never downloaded automatically on install. Settings adds a **Models & Storage** tab with live `URLSession` download progress bars (% + MB + Cancel), per-model delete, test recording cleanup, and Clear All with confirmation.
- **Signed & Apple-notarized `.pkg` and `.dmg` release pipeline (`scripts/package-release.sh`, `packaging/pkg/`):** inside-out Developer ID Application + Hardened Runtime signing (`Crisp.entitlements`), Developer ID Installer `.pkg` installing `/Applications/Crisp.app` + `/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver` with `postinstall` `coreaudiod` reload, plus `asc notarization submit --wait` + `xcrun stapler` + `spctl --assess` verification.
