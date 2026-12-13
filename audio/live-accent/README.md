# Crisp Live English Accent Improvement (Local Apple Silicon MPS)

Real-time, 100% local streaming English accent neutralization powered by **Seed-VC** (v1 `XLSR-tiny` / `Whisper-small` + CFM DiT + `HiFTNet` / `BigVGAN`, and v2 `HuBERT-large BSQ-2048/BSQ-32` + AR/CFM DiT + `BigVGAN`) on Apple Silicon MPS.

- **Zero cloud calls** after one-time model download (`HF_HUB_OFFLINE=1` supported).
- **Zero-overhead LoRA adapters**: `--lora <path.pt|path.safetensors>` merges directly into DiT `nn.Linear` weights at startup (**0.0 ms** per-block overhead). See `tools/training/accent-lora/`.
- **Drop-in target voice**: replace `references/neutral-en-us.wav` with any clean 3–5 second neutral English voice sample.

## Measured Benchmarks (Apple M4 Max MPS, `test-accented-en-in.wav`, 24 words)

| Preset | Architecture | Block / Steps | Mean Infer | p95 Infer | RTF | Est. E2E Latency | Realtime Safe | ASR WER (`./asr/transcribe`) |
|---|---|---:|---:|---:|---:|---:|---|---:|
| `fast` | v1 XLSR-tiny + DiT + HiFT | 240 ms / 4 | **71.6 ms** | **73.0 ms** | **0.298** | **371.6 ms** | Yes | **0.0%** (24/24) |
| `fast` + `--block-ms 200` | v1 XLSR-tiny + DiT + HiFT | 200 ms / 4 | **75.9 ms** | **79.1 ms** | **0.380** | **335.9 ms** | Yes | **0.0%** (24/24) |
| `v2-accent` | v2 HuBERT-BSQ2048 + CFM + BigVGAN | 360 ms / 4 | **214.6 ms** | **222.1 ms** | **0.596** | **634.6 ms** | Yes | **0.0%** (24/24) |
| `clarity` | v1 Whisper-small + DiT + BigVGAN | 360 ms / 4 | **253.5 ms** | **259.0 ms** | **0.704** | **673.5 ms** | Yes | **0.0%** (24/24) |
| `v2-accent --convert-style` | v2 BSQ32 + 12L AR + CFM + BigVGAN | Utterance / 10 | 5093.9 ms / 9.17s | — | 0.556 | ~1.3s+ / clause | Offline / Clause | 4.2% (23/24; 0.0% in deterministic run) |
| `clone-accent` (`crisp-clone-accent`) | Core ML Parakeet → Kokoro-82M → Seed-VC v2 CFM | Clause / 10 | 117.5 ms ASR + Kokoro + CFM | — | 0.727 | ~0.9–1.5s post-clause | Clause Streaming | **0.0%** (24/24) |

> **Cloned-Voice Accent (`crisp-clone-accent`)**: For genuine native English phonology (`us`, `gb`, `au`, `ie`) rendered in the speaker's own voice without AR hallucinations, run `./audio/live-accent/setup-clone-accent.sh` (installs `kokoro-onnx` + Kokoro-82M v1.0 int8 locally) alongside our native Swift Core ML Parakeet worker (`./asr/worker`). On the Speaker route, `--preserve-caller-voice` dynamically locks onto the remote caller's own voice timbre instead of cloning callers into your voice.

> **Seed-VC v2 `convert_style` Note**: Seed-VC v2 runs cleanly on Apple Silicon MPS without crashes. Its streaming **CFM + BSQ-2048** path (`--preset v2-accent`) is real-time safe at **214.6 ms/block (RTF 0.596, 634.6 ms e2e, 0.0% WER)** — faster than `clarity` while using a tighter discrete content bottleneck. Its autoregressive **AR+CFM** path (`--preset v2-accent --convert-style`) decodes ~150–178 tok/s on MPS (~906 ms AR alone on a 1.5s window, ~3.39s AR on 9.17s audio), so it is exposed for utterance/offline `--benchmark` use rather than sub-700 ms chunk streaming.

## Commands

```sh
# 1. One-time isolated setup inside audio/live-accent/.venv
./audio/live-accent/setup.sh

# 1b. Optional: install Kokoro-82M studio TTS + UK/AU/IE references for Cloned-Voice Accent
./audio/live-accent/setup-clone-accent.sh

# 2. Benchmark streaming presets (fast / clarity / v2-accent) or Cloned-Voice Accent
./audio/live-accent/crisp-accent --preset fast --benchmark --input audio/live-accent/.cache/test-accented-en-in.wav
./audio/live-accent/crisp-accent --preset v2-accent --benchmark --input audio/live-accent/.cache/test-accented-en-in.wav
./audio/live-accent/crisp-clone-accent --accent us --benchmark --input audio/live-accent/.cache/test-accented-en-in.wav --output audio/live-accent/.cache/out-clone-us.wav

# 3. Load an accent LoRA adapter (0.0 ms runtime overhead)
./audio/live-accent/crisp-accent --preset fast --lora path/to/accent_lora.safetensors --benchmark --input audio/live-accent/.cache/test-accented-en-in.wav

# 4. Run live on Crisp Speaker (requires BlackHole 16ch installed)
./audio/live-accent/crisp-accent --live --preset v2-accent --in-device "BlackHole 16ch" --out-device auto
```
