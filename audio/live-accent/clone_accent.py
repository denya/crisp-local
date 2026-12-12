#!/usr/bin/env python3
"""
Crisp Local — Variant A Cloned-Voice Accent Engine
Pipeline: Local Parakeet MLX ASR -> Kokoro-82M Studio Native Accent TTS -> Seed-VC v2 CFM Zero-Shot Clone onto user's voice.

Supports:
  --benchmark --input IN.wav --output OUT.wav --accent gb|us|au|ie --voice-ref MY_VOICE.wav
  --live --in-device MIC --out-device "BlackHole 2ch" --accent gb --voice-ref MY_VOICE.wav
"""
import argparse
import json
import os
import queue
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import librosa
import numpy as np
import soundfile as sf

ROOT = Path(__file__).resolve().parent
REPO = ROOT.parents[1]
KOKORO_DIR = ROOT / ".cache" / "kokoro"
DEFAULT_VOICE_REF = Path(os.environ.get("CRISP_VOICE_REF", str(REPO / "data" / "voices" / "my_voice_ref.wav")))


def resolve_parakeet_python() -> Path:
    env_py = os.environ.get("CRISP_PARAKEET_MLX_PYTHON", "").strip()
    if env_py and Path(env_py).is_file():
        return Path(env_py)
    for cand in [
        ROOT / ".venv-mlx" / "bin" / "python",
        REPO / ".venv-mlx" / "bin" / "python",
        REPO.parent / "parakeet-tdt-0.6b-v3-fastapi-openai" / ".venv-mlx" / "bin" / "python",
    ]:
        if cand.is_file():
            return cand
    return Path(sys.executable)

ACCENT_PRESETS = {
    "gb": {"label": "British (UK)", "kokoro_voice": "bm_george", "kokoro_lang": "en-gb", "say_voice": "Daniel"},
    "us": {"label": "American (US)", "kokoro_voice": "am_michael", "kokoro_lang": "en-us", "say_voice": "Samantha"},
    "gb-f": {"label": "British Female", "kokoro_voice": "bf_emma", "kokoro_lang": "en-gb", "say_voice": "Daniel"},
    "us-f": {"label": "American Female", "kokoro_voice": "af_heart", "kokoro_lang": "en-us", "say_voice": "Samantha"},
    "au": {"label": "Australian (AU)", "kokoro_voice": None, "kokoro_lang": "en-au", "say_voice": "Karen"},
    "ie": {"label": "Irish (IE)", "kokoro_voice": None, "kokoro_lang": "en-ie", "say_voice": "Moira"},
}


def resolve_accent_key(spec: str) -> str:
    s = (spec or "gb").strip().lower()
    if s in ACCENT_PRESETS:
        return s
    # Also accept reference file paths from Crisp.app
    if "gb" in s or "daniel" in s or "brit" in s:
        return "gb"
    if "au" in s or "karen" in s or "aust" in s:
        return "au"
    if "ie" in s or "moira" in s or "irish" in s:
        return "ie"
    return "us"


def _resolve_device(sd_mod, spec: str, is_input: bool) -> tuple[int, dict]:
    devices = list(sd_mod.query_devices())
    if not devices:
        raise RuntimeError("No CoreAudio devices available")
    ch_key = "max_input_channels" if is_input else "max_output_channels"
    role = "input" if is_input else "output"
    if not spec or str(spec).strip().lower() == "auto":
        idx = int(sd_mod.default.device[0 if is_input else 1])
        if 0 <= idx < len(devices) and devices[idx][ch_key] > 0:
            return idx, devices[idx]
        for i, d in enumerate(devices):
            if d[ch_key] > 0:
                return i, d
        raise RuntimeError(f"No default {role} audio device available")
    spec_str = str(spec).strip()
    if spec_str.isdigit():
        idx = int(spec_str)
        if 0 <= idx < len(devices) and devices[idx][ch_key] > 0:
            return idx, devices[idx]
        raise RuntimeError(f"Device index {idx} is not a valid {role} device")
    low = spec_str.lower()
    for i, d in enumerate(devices):
        if d[ch_key] > 0 and d["name"].lower() == low:
            return i, d
    for i, d in enumerate(devices):
        if d[ch_key] > 0 and low in d["name"].lower():
            return i, d
    raise RuntimeError(f"{role.capitalize()} audio device not found: {spec_str}")


class ParakeetClient:
    """Persistent subprocess client for Parakeet MLX ASR."""

    def __init__(self) -> None:
        parakeet_py = resolve_parakeet_python()
        if not parakeet_py.is_file():
            raise RuntimeError("Parakeet MLX Python not found (install parakeet-mlx or set CRISP_PARAKEET_MLX_PYTHON)")
        self.proc = subprocess.Popen(
            [str(parakeet_py), str(ROOT / "parakeet_worker.py")],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert self.proc.stdout is not None and self.proc.stderr is not None
        ready_line = self.proc.stdout.readline()
        if not ready_line:
            err = (self.proc.stderr.read() or "").strip()
            self.close()
            hint = "Install parakeet-mlx or set CRISP_PARAKEET_MLX_PYTHON."
            raise RuntimeError(f"Parakeet MLX worker failed to start ({hint}): {err[-300:]}")
        info = json.loads(ready_line)
        if not info.get("ready"):
            self.close()
            raise RuntimeError(f"Parakeet MLX worker failed: {info}")
        self.load_ms = float(info.get("loadMs", 0.0))

    def transcribe(self, wav_path: str) -> tuple[str, float]:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(json.dumps({"wav": str(wav_path)}) + "\n")
        self.proc.stdin.flush()
        resp = json.loads(self.proc.stdout.readline())
        if not resp.get("ok"):
            raise RuntimeError(resp.get("error", "Parakeet ASR failed"))
        return str(resp.get("text", "")).strip(), float(resp.get("ms", 0.0))

    def close(self) -> None:
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                self.proc.wait(timeout=2)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


class NativeAccentTTS:
    """Studio-quality local TTS using Kokoro-82M ONNX (British/US) with macOS say fallback (AU/IE)."""

    def __init__(self) -> None:
        self.kokoro = None
        onnx_path = KOKORO_DIR / "kokoro-v1.0.int8.onnx"
        voices_path = KOKORO_DIR / "voices-v1.0.bin"
        if onnx_path.is_file() and voices_path.is_file():
            try:
                from kokoro_onnx import Kokoro
                self.kokoro = Kokoro(str(onnx_path), str(voices_path))
            except Exception as exc:
                sys.stderr.write(f"Kokoro init warning (falling back to macOS say): {exc}\n")

    def synthesize_16k(self, text: str, accent_key: str, speed: float = 1.0) -> tuple[np.ndarray, float, str]:
        t0 = time.perf_counter()
        spec = ACCENT_PRESETS[accent_key]
        if self.kokoro is not None and spec["kokoro_voice"]:
            samples, sr = self.kokoro.create(
                text,
                voice=spec["kokoro_voice"],
                speed=speed,
                lang=spec["kokoro_lang"],
            )
            wav = np.asarray(samples, dtype=np.float32)
            if sr != 16000:
                wav = librosa.resample(wav, orig_sr=sr, target_sr=16000).astype(np.float32)
            return wav, round((time.perf_counter() - t0) * 1000.0, 1), f"kokoro:{spec['kokoro_voice']}"

        # Fallback: macOS say + built-in /usr/bin/afconvert (works inside macOS GUI PATH without Homebrew)
        with tempfile.TemporaryDirectory(prefix="crisp-tts-") as td:
            aiff = os.path.join(td, "tts.aiff")
            out_wav = os.path.join(td, "tts.wav")
            rate = str(int(round(165 * speed)))
            subprocess.run(["/usr/bin/say", "-v", spec["say_voice"], "-r", rate, text, "-o", aiff], check=True)
            subprocess.run(
                ["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, out_wav],
                check=True,
            )
            wav, _ = sf.read(out_wav, dtype="float32")
        return wav.astype(np.float32), round((time.perf_counter() - t0) * 1000.0, 1), f"say:{spec['say_voice']}"


def load_voice_cloner(voice_ref: str, steps: int = 12):
    # Only enforce offline mode if Seed-VC v2 checkpoints are already cached locally
    ckpt_dir = ROOT / ".vendor" / "seed-vc" / "checkpoints" / "models--Plachta--Seed-VC"
    if ckpt_dir.is_dir():
        os.environ.setdefault("HF_HUB_OFFLINE", "1")
    if str(ROOT) not in sys.path:
        sys.path.insert(0, str(ROOT))
    import engine as eng_mod

    device = eng_mod.pick_device()
    eng = eng_mod.load_engine("v2-accent", device, fp16=True)
    conv = eng_mod.StreamingAccentConverterV2(
        eng,
        voice_ref,
        diffusion_steps=steps,
        cfg_rate=0.7,
        intelligibility_cfg_rate=0.5,
        voice_preserve=0.0,
        voice_ref_wav_path=voice_ref,
    )
    # Warm-up single short clone so Metal kernels are hot
    warm = np.random.default_rng(0).standard_normal(int(0.4 * 16000)).astype(np.float32) * 0.05
    conv.clone_utterance(warm)
    return conv, eng_mod


def cmd_benchmark(args) -> int:
    accent_key = resolve_accent_key(args.accent or args.ref)
    voice_ref = args.voice_ref if (args.voice_ref and Path(args.voice_ref).is_file()) else str(DEFAULT_VOICE_REF)
    if not Path(voice_ref).is_file():
        voice_ref = args.input

    sys.stderr.write(f"STATE:LOADING_MODEL\n")
    sys.stderr.flush()
    t_load0 = time.perf_counter()
    asr = ParakeetClient()
    tts = NativeAccentTTS()
    cloner, _ = load_voice_cloner(voice_ref, steps=args.steps)
    load_sec = round(time.perf_counter() - t_load0, 2)

    try:
        sys.stderr.write("STATE:PROCESSING\n")
        sys.stderr.flush()
        # Normalize quiet input before ASR
        x, sr = sf.read(args.input, dtype="float32")
        if x.ndim > 1:
            x = x.mean(axis=1)
        rms = float(np.sqrt(np.mean(x * x) + 1e-12))
        peak = float(np.max(np.abs(x)) + 1e-12)
        if rms < 0.05 and peak > 1e-4:
            x = np.clip(x * min(0.08 / rms, 0.85 / peak), -0.95, 0.95).astype(np.float32)

        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
            norm_in = tf.name
        try:
            sf.write(norm_in, x, sr, subtype="PCM_16")
            text, asr_ms = asr.transcribe(norm_in)
        finally:
            try:
                os.remove(norm_in)
            except OSError:
                pass

        if not text:
            print(json.dumps({"ok": False, "error": "No English speech detected"}))
            return 1

        tts_16k, tts_ms, tts_engine = tts.synthesize_16k(text, accent_key, speed=args.speed)
        cloned_22k, clone_stats = cloner.clone_utterance(tts_16k)

        if args.output:
            Path(args.output).parent.mkdir(parents=True, exist_ok=True)
            sf.write(args.output, cloned_22k, cloner.sr, subtype="PCM_16")

        total_ms = round(asr_ms + tts_ms + clone_stats["totalMs"], 1)
        out_dur_ms = round(1000.0 * len(cloned_22k) / cloner.sr, 1)
        print(json.dumps({
            "ok": True,
            "mode": "variant-a-clone-accent",
            "accent": accent_key,
            "ttsEngine": tts_engine,
            "text": text,
            "loadSeconds": load_sec,
            "asrMs": asr_ms,
            "ttsMs": tts_ms,
            "cloneMs": clone_stats["totalMs"],
            "totalInferMs": total_ms,
            "outputDurationMs": out_dur_ms,
            "sampleRate": cloner.sr,
            "outputWav": args.output,
        }, indent=2))
        return 0
    finally:
        asr.close()


def cmd_live(args) -> int:
    import sounddevice as sd

    accent_key = resolve_accent_key(args.accent or args.ref)
    fallback_ref = ROOT / "references" / "neutral-en-us.wav"
    if args.voice_ref and Path(args.voice_ref).is_file():
        voice_ref = args.voice_ref
    elif DEFAULT_VOICE_REF.is_file():
        voice_ref = str(DEFAULT_VOICE_REF)
    elif fallback_ref.is_file():
        voice_ref = str(fallback_ref)
    else:
        sys.stderr.write("Error: No voice reference WAV found. Pass --voice-ref /path/to/voice.wav or run ./audio/live-accent/setup.sh.\n")
        return 1

    stop = threading.Event()
    bypass_flag = [bool(args.bypass)]

    def _on_stop(_s, _f):
        stop.set()

    def _on_bypass_on(_s, _f):
        bypass_flag[0] = True

    def _on_bypass_off(_s, _f):
        bypass_flag[0] = False

    signal.signal(signal.SIGINT, _on_stop)
    signal.signal(signal.SIGTERM, _on_stop)
    if hasattr(signal, "SIGUSR1"):
        signal.signal(signal.SIGUSR1, _on_bypass_on)
    if hasattr(signal, "SIGUSR2"):
        signal.signal(signal.SIGUSR2, _on_bypass_off)

    in_idx, in_info = _resolve_device(sd, args.in_device, is_input=True)
    out_idx, out_info = _resolve_device(sd, args.out_device, is_input=False)
    in_sr = int(round(in_info["default_samplerate"])) or 48000
    out_sr = int(round(out_info["default_samplerate"])) or 48000
    in_ch = min(2, int(in_info["max_input_channels"]))
    out_ch = min(2, int(out_info["max_output_channels"]))

    asr = ParakeetClient()
    try:
        tts = NativeAccentTTS()
        cloner, eng_mod = load_voice_cloner(voice_ref, steps=args.steps)

        clause_q: queue.Queue = queue.Queue(maxsize=4)
        out_lock = threading.Lock()
        out_chunks: list[np.ndarray] = []
        latest_out_rms = [0.0]
        latest_out_bands = [[0.0] * 16]

        def worker():
            while not stop.is_set():
                try:
                    raw_in, src_sr = clause_q.get(timeout=0.1)
                except queue.Empty:
                    continue
                try:
                    x16 = librosa.resample(raw_in, orig_sr=src_sr, target_sr=16000).astype(np.float32) if src_sr != 16000 else raw_in
                    r = float(np.sqrt(np.mean(x16 * x16) + 1e-12))
                    if r > 1e-4 and r < 0.05:
                        x16 = np.clip(x16 * min(0.08 / r, 0.85 / float(np.max(np.abs(x16)))), -0.95, 0.95)
                    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
                        p = tf.name
                    try:
                        sf.write(p, x16, 16000, subtype="PCM_16")
                        text, asr_ms = asr.transcribe(p)
                    finally:
                        try:
                            os.remove(p)
                        except OSError:
                            pass
                    if not text or len(text) < 2:
                        continue
                    tts_16k, tts_ms, _ = tts.synthesize_16k(text, accent_key, speed=args.speed)
                    cloned_22k, cstats = cloner.clone_utterance(tts_16k)
                    play = librosa.resample(cloned_22k, orig_sr=cloner.sr, target_sr=out_sr).astype(np.float32) if out_sr != cloner.sr else cloned_22k
                    with out_lock:
                        out_chunks.append(play)
                    sys.stderr.write(f"CLONE-ACCENT [{accent_key}] asr={asr_ms:.0f}ms tts={tts_ms:.0f}ms clone={cstats['totalMs']:.0f}ms | {text}\n")
                    sys.stderr.flush()
                except Exception as exc:
                    sys.stderr.write(f"CLONE-ACCENT error: {exc}\n")
                    sys.stderr.flush()

        wt = threading.Thread(target=worker, daemon=True)
        wt.start()

        speech_buf: list[np.ndarray] = []
        in_speech = False
        silence_sec = 0.0
        speech_sec = 0.0
        last_metric = [0.0]

        def _flush_clause():
            nonlocal speech_buf, in_speech, silence_sec, speech_sec
            if not speech_buf:
                return
            raw = np.concatenate(speech_buf)
            dur = speech_sec
            speech_buf = []
            in_speech = False
            silence_sec = 0.0
            speech_sec = 0.0
            if dur >= 0.35:
                try:
                    clause_q.put_nowait((raw, in_sr))
                except queue.Full:
                    pass

        def in_cb(indata, frames, _t, _status):
            nonlocal in_speech, silence_sec, speech_sec, speech_buf
            if stop.is_set():
                return
            mono = indata[:, 0].copy() if in_ch == 1 else np.mean(indata, axis=1, dtype=np.float32)
            rms = float(np.sqrt(np.mean(mono * mono) + 1e-12))

            if bypass_flag[0]:
                # Lightweight linear interpolation for bypass (zero FFT/librosa inside audio callback)
                if in_sr == out_sr:
                    play = mono
                else:
                    n_out = max(1, int(round(mono.size * out_sr / float(in_sr))))
                    play = np.interp(np.linspace(0.0, mono.size - 1, n_out), np.arange(mono.size), mono).astype(np.float32)
                with out_lock:
                    out_chunks.append(play)
                speech_buf.clear()
                in_speech = False
                silence_sec = 0.0
                speech_sec = 0.0
            else:
                dt = frames / float(in_sr)
                if rms > 0.004:
                    in_speech = True
                    silence_sec = 0.0
                    speech_sec += dt
                    speech_buf.append(mono)
                    if speech_sec >= 5.0:
                        _flush_clause()
                elif in_speech:
                    silence_sec += dt
                    speech_buf.append(mono)
                    if silence_sec >= 0.38 or speech_sec >= 5.0:
                        _flush_clause()

            now = time.monotonic()
            if now - last_metric[0] >= 0.05:
                in_b = eng_mod._spectrum_bands_16(mono, in_sr)
                out_r = rms if bypass_flag[0] else latest_out_rms[0]
                out_b = in_b if bypass_flag[0] else latest_out_bands[0]
                m = {"inRms": round(rms, 4), "outRms": round(out_r, 4), "lsnr": 0.0, "bypass": bypass_flag[0], "inBands": in_b, "outBands": out_b}
                sys.stderr.write("METRIC " + json.dumps(m, separators=(",", ":")) + "\n")
                sys.stderr.flush()
                last_metric[0] = now

        def out_cb(outdata, frames, _t, _status):
            outdata.fill(0.0)
            if stop.is_set():
                return
            need = frames
            taken = np.zeros(frames, dtype=np.float32)
            pos = 0
            with out_lock:
                while need > 0 and out_chunks:
                    head = out_chunks[0]
                    if head.size <= need:
                        taken[pos : pos + head.size] = head
                        pos += head.size
                        need -= head.size
                        out_chunks.pop(0)
                    else:
                        taken[pos : pos + need] = head[:need]
                        out_chunks[0] = head[need:]
                        pos += need
                        need = 0
            latest_out_rms[0] = float(np.sqrt(np.mean(taken * taken) + 1e-12))
            latest_out_bands[0] = eng_mod._spectrum_bands_16(taken, out_sr) if latest_out_rms[0] > 1e-4 else [0.0] * 16
            for c in range(outdata.shape[1]):
                outdata[:, c] = taken

        sys.stderr.write(
            f"LIVE CLONE-ACCENT [{accent_key}]: {in_info['name']} -> Parakeet MLX -> Native Accent -> Seed-VC Clone -> {out_info['name']}\n"
        )
        sys.stderr.flush()

        with (
            sd.InputStream(device=in_idx, channels=in_ch, samplerate=in_sr, dtype="float32", callback=in_cb),
            sd.OutputStream(device=out_idx, channels=out_ch, samplerate=out_sr, dtype="float32", callback=out_cb),
        ):
            while not stop.is_set():
                time.sleep(0.1)
    finally:
        asr.close()
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Crisp Local Variant A Cloned-Voice Accent Engine")
    ap.add_argument("--accent", default="", help="Target accent: gb, us, gb-f, us-f, au, ie")
    ap.add_argument("--ref", default="", help="Optional reference path (auto-maps to accent key)")
    ap.add_argument("--voice-ref", default=str(DEFAULT_VOICE_REF), help="Speaker voice-cloning reference WAV")
    ap.add_argument("--steps", type=int, default=12, help="Seed-VC v2 CFM diffusion steps (default: 12)")
    ap.add_argument("--speed", type=float, default=1.0, help="TTS speaking speed (default: 1.0)")
    ap.add_argument("--benchmark", action="store_true", help="Convert an input WAV file")
    ap.add_argument("--input", help="Input WAV for --benchmark")
    ap.add_argument("--output", help="Output WAV for --benchmark")
    ap.add_argument("--live", action="store_true", help="Run live clause-streaming CoreAudio loop")
    ap.add_argument("--in-device", default="auto", help="Input CoreAudio device")
    ap.add_argument("--out-device", default="BlackHole 2ch", help="Output CoreAudio device")
    ap.add_argument("--bypass", action="store_true", help="Start in clean pass-through bypass mode")
    args = ap.parse_args()

    if args.benchmark:
        if not args.input:
            ap.error("--benchmark requires --input WAV")
        return cmd_benchmark(args)
    if args.live:
        return cmd_live(args)
    ap.print_help()
    return 64


if __name__ == "__main__":
    sys.exit(main())
