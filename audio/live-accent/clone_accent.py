#!/usr/bin/env python3
"""
Crisp Local — Cloned-Voice Accent Engine (100% On-Device, Apple Silicon)

Three-stage cascade delivering genuine native English phonology in the speaker's own voice:
  1. Local Core ML Parakeet TDT 0.6B v3 persistent worker (./asr/worker)
  2. Native Accent TTS: local Kokoro-82M ONNX (studio US/UK) or safe macOS say (-f) fallback
  3. Single-pass Seed-VC v2 CFM + BigVGAN zero-shot voice cloning (clone_utterance)

Supports:
  --benchmark --input IN.wav --output OUT.wav --accent us|gb|au|ie [--voice-ref MY_VOICE.wav | --direct-tts]
  --live --in-device MIC --out-device "Crisp Mic Sink" --accent us [--voice-ref WAV | --preserve-caller-voice | --direct-tts]
"""
import argparse
import collections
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
from typing import Optional

import librosa
import numpy as np
import soundfile as sf

ROOT = Path(__file__).resolve().parent
REPO = ROOT.parents[1]
KOKORO_DIR = ROOT / ".cache" / "kokoro"
DEFAULT_ASR_WORKER = REPO / "asr" / "worker"
DEFAULT_VOICE_REF = Path(
    os.environ.get("CRISP_VOICE_REF")
    or str(Path.home() / "Library" / "Application Support" / "CrispLocal" / "my_voice_ref.wav")
)

ACCENT_PRESETS = {
    "us": {"label": "American (US)", "kokoro_voice": "am_michael", "kokoro_lang": "en-us", "say_voice": "Samantha"},
    "us-f": {"label": "American Female", "kokoro_voice": "af_heart", "kokoro_lang": "en-us", "say_voice": "Samantha"},
    "gb": {"label": "British (UK)", "kokoro_voice": "bm_george", "kokoro_lang": "en-gb", "say_voice": "Daniel"},
    "gb-f": {"label": "British Female", "kokoro_voice": "bf_emma", "kokoro_lang": "en-gb", "say_voice": "Daniel"},
    "au": {"label": "Australian (AU)", "kokoro_voice": None, "kokoro_lang": "en-au", "say_voice": "Karen"},
    "ie": {"label": "Irish (IE)", "kokoro_voice": None, "kokoro_lang": "en-ie", "say_voice": "Moira"},
}


def resolve_accent_key(spec: str) -> str:
    s = (spec or "us").strip().lower()
    if s in ACCENT_PRESETS:
        return s
    if "gb" in s or "daniel" in s or "brit" in s or "uk" in s:
        return "gb"
    if "au" in s or "karen" in s or "aust" in s:
        return "au"
    if "ie" in s or "moira" in s or "irish" in s:
        return "ie"
    return "us"


def _write_private_wav(path: str, wav: np.ndarray, sr: int) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.close(fd)
    sf.write(path, wav, sr, subtype="PCM_16")
    os.chmod(path, 0o600)


def resolve_device(sd_mod, spec: Optional[str], is_input: bool) -> tuple[int, dict]:
    devices = list(sd_mod.query_devices())
    if not devices:
        raise RuntimeError("No CoreAudio devices available via PortAudio")
    ch_key = "max_input_channels" if is_input else "max_output_channels"
    role = "input" if is_input else "output"
    if spec is None or str(spec).strip().lower() == "auto":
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
    spec_lower = spec_str.lower()
    for i, d in enumerate(devices):
        if d[ch_key] > 0 and d["name"].lower() == spec_lower:
            return i, d
    for i, d in enumerate(devices):
        if d[ch_key] > 0 and spec_lower in d["name"].lower():
            return i, d
    raise RuntimeError(f"{role.capitalize()} audio device not found: {spec_str}")


class SampleFifo:
    """Thread-safe bounded mono float32 FIFO decoupling PortAudio RT callbacks from DSP/ML threads."""

    def __init__(self, max_samples: int) -> None:
        self.max_samples = int(max(1, max_samples))
        self._chunks: collections.deque[np.ndarray] = collections.deque()
        self._total = 0
        self._lock = threading.Lock()
        self._cv = threading.Condition(self._lock)

    def available(self) -> int:
        with self._lock:
            return self._total

    def push(self, arr: np.ndarray) -> None:
        if arr.size == 0:
            return
        buf = np.ascontiguousarray(arr, dtype=np.float32)
        with self._cv:
            self._chunks.append(buf)
            self._total += buf.size
            if self._total > self.max_samples:
                excess = self._total - (self.max_samples // 2)
                while excess > 0 and self._chunks:
                    head = self._chunks[0]
                    if head.size <= excess:
                        self._chunks.popleft()
                        self._total -= head.size
                        excess -= head.size
                    else:
                        self._chunks[0] = head[excess:]
                        self._total -= excess
                        excess = 0
            self._cv.notify()

    def _take_locked(self, n: int) -> np.ndarray:
        out = np.empty(n, dtype=np.float32)
        pos = 0
        while pos < n:
            head = self._chunks[0]
            need = n - pos
            if head.size <= need:
                out[pos : pos + head.size] = head
                pos += head.size
                self._chunks.popleft()
            else:
                out[pos:] = head[:need]
                self._chunks[0] = head[need:]
                pos += need
        self._total -= n
        return out

    def pop_wait(self, n: int, timeout: float = 0.05) -> Optional[np.ndarray]:
        deadline = time.monotonic() + timeout
        with self._cv:
            while self._total < n:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return None
                self._cv.wait(timeout=rem)
            return self._take_locked(n)

    def pop_nowait_padded(self, n: int) -> np.ndarray:
        with self._lock:
            if self._total == 0:
                return np.zeros(n, dtype=np.float32)
            avail = min(n, self._total)
            data = self._take_locked(avail)
            if avail < n:
                return np.pad(data, (0, n - avail))
            return data


class StreamingResampler1D:
    """Click-free stateful 1D resampler (continuous Butterworth anti-aliasing + Catmull-Rom cubic)."""

    def __init__(self, in_sr: int, out_sr: int) -> None:
        from scipy import signal as sp_signal

        self._sp_signal = sp_signal
        self.in_sr = int(in_sr)
        self.out_sr = int(out_sr)
        self.passthrough = self.in_sr == self.out_sr
        if self.passthrough:
            return
        self.step = float(self.in_sr) / float(self.out_sr)
        self.phase = 0.0
        self.hist = np.zeros(3, dtype=np.float32)
        if self.out_sr < self.in_sr:
            cutoff = 0.45 * self.out_sr / (0.5 * self.in_sr)
            self._sos = sp_signal.butter(6, min(cutoff, 0.98), btype="low", output="sos")
            self._zi = sp_signal.sosfilt_zi(self._sos) * 0.0
        else:
            self._sos = None
            self._zi = None

    def process(self, x: np.ndarray) -> np.ndarray:
        if self.passthrough or x.size == 0:
            return x.astype(np.float32, copy=False)
        arr = x.astype(np.float32, copy=False)
        if self._sos is not None:
            arr, self._zi = self._sp_signal.sosfilt(self._sos, arr, zi=self._zi)
            arr = arr.astype(np.float32, copy=False)
        buf = np.concatenate([self.hist, arr])
        n_new = arr.size
        if self.phase >= n_new:
            self.phase -= n_new
            self.hist = buf[-3:].copy()
            return np.zeros(0, dtype=np.float32)
        n_out = int(np.floor((n_new - self.phase) / self.step)) + 1
        pos = self.phase + np.arange(n_out, dtype=np.float64) * self.step
        pos = pos[pos < n_new]
        if pos.size == 0:
            self.hist = buf[-3:].copy()
            return np.zeros(0, dtype=np.float32)
        self.phase = float(pos[-1] + self.step - n_new)
        shifted = pos + 1.0
        idx = np.minimum(np.floor(shifted).astype(np.int64), n_new)
        t = np.clip((shifted - idx).astype(np.float32), 0.0, 1.0)
        p0, p1, p2, p3 = buf[idx - 1], buf[idx], buf[idx + 1], buf[idx + 2]
        t2 = t * t
        t3 = t2 * t
        out = 0.5 * (
            (2.0 * p1)
            + (-p0 + p2) * t
            + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
            + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3
        )
        self.hist = buf[-3:].copy()
        return out.astype(np.float32, copy=False)


class ClauseVAD:
    """Adaptive noise-floor clause segmenter with pre-roll and strict max-duration cap.

    - Tracks a slow EMA noise floor so steady fan/AC hum never holds speech open.
    - Prepends 120 ms pre-roll so initial plosives (/p/, /t/, /k/) are not clipped.
    - Enforces max_clause_sec unconditionally during continuous speech (never grows unbounded).
    """

    def __init__(
        self,
        sr: int = 16000,
        min_speech_rms: float = 0.005,
        snr_mult: float = 3.0,
        pause_sec: float = 0.35,
        min_clause_sec: float = 0.35,
        max_clause_sec: float = 4.5,
        preroll_sec: float = 0.12,
    ) -> None:
        self.sr = int(sr)
        self.min_speech_rms = float(min_speech_rms)
        self.snr_mult = float(snr_mult)
        self.pause_sec = float(pause_sec)
        self.min_clause_sec = float(min_clause_sec)
        self.max_clause_sec = float(max_clause_sec)
        self.preroll_samples = max(0, int(round(sr * preroll_sec)))

        self.noise_floor = min_speech_rms * 0.4
        self._preroll: collections.deque[np.ndarray] = collections.deque()
        self._preroll_len = 0
        self._speech_buf: list[np.ndarray] = []
        self._in_speech = False
        self._speech_sec = 0.0
        self._silence_sec = 0.0

    def reset(self) -> None:
        self._preroll.clear()
        self._preroll_len = 0
        self._speech_buf.clear()
        self._in_speech = False
        self._speech_sec = 0.0
        self._silence_sec = 0.0

    def _emit_clause(self) -> Optional[np.ndarray]:
        if not self._speech_buf:
            self._in_speech = False
            self._speech_sec = 0.0
            self._silence_sec = 0.0
            return None
        dur = self._speech_sec
        raw = np.concatenate(self._speech_buf) if dur >= self.min_clause_sec else None
        self._speech_buf.clear()
        self._in_speech = False
        self._speech_sec = 0.0
        self._silence_sec = 0.0
        return raw

    def push(self, chunk_16k: np.ndarray) -> Optional[np.ndarray]:
        if chunk_16k.size == 0:
            return None
        rms = float(np.sqrt(np.mean(chunk_16k * chunk_16k) + 1e-12))
        dt = chunk_16k.size / float(self.sr)
        thresh = max(self.min_speech_rms, self.noise_floor * self.snr_mult)

        if not self._in_speech:
            # Update noise floor EMA slowly on non-speech frames
            if rms < thresh:
                alpha = 0.05 if rms < self.noise_floor else 0.015
                self.noise_floor = self.noise_floor + alpha * (rms - self.noise_floor)
                self._preroll.append(chunk_16k)
                self._preroll_len += chunk_16k.size
                while self._preroll_len > self.preroll_samples and len(self._preroll) > 1:
                    popped = self._preroll.popleft()
                    self._preroll_len -= popped.size
                return None
            # Speech onset: seed clause with pre-roll
            self._in_speech = True
            self._speech_buf.extend(self._preroll)
            self._preroll.clear()
            self._preroll_len = 0
            self._speech_buf.append(chunk_16k)
            self._speech_sec = dt
            self._silence_sec = 0.0
            return None

        # Currently inside active speech
        self._speech_buf.append(chunk_16k)
        if rms >= thresh * 0.72:
            self._speech_sec += dt
            self._silence_sec = 0.0
        else:
            self._silence_sec += dt

        # Unconditional max-clause cap prevents unbounded growth on continuous speech or noise
        if self._silence_sec >= self.pause_sec or (self._speech_sec + self._silence_sec) >= self.max_clause_sec:
            return self._emit_clause()
        return None


class ParakeetCoreMLClient:
    """Persistent subprocess client for Crisp Local's native Swift Core ML Parakeet TDT v3 worker."""

    def __init__(self, worker_cmd: Optional[list[str]] = None) -> None:
        if worker_cmd is None:
            override = (os.environ.get("CRISP_ASR_WORKER") or "").strip()
            worker = Path(override) if override else DEFAULT_ASR_WORKER
            if not worker.is_file() or not os.access(str(worker), os.X_OK):
                raise RuntimeError(f"Native Parakeet Core ML worker missing: {worker} (run ./asr/build)")
            worker_cmd = [str(worker)]

        self.proc = subprocess.Popen(
            worker_cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert self.proc.stdout is not None
        ready_line = self.proc.stdout.readline()
        if not ready_line:
            err = (self.proc.stderr.read() if self.proc.stderr else "").strip()
            raise RuntimeError(f"Parakeet Core ML worker exited before ready: {err or 'no output'}")
        info = json.loads(ready_line)
        if not info.get("ready"):
            raise RuntimeError(f"Parakeet Core ML worker failed: {info}")
        self.load_ms = float(info.get("loadMs", 0.0))

    def transcribe(self, wav_path: str) -> tuple[str, float]:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(json.dumps({"wav": str(wav_path)}) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError("Parakeet Core ML worker closed unexpectedly")
        resp = json.loads(line)
        if not resp.get("ok"):
            raise RuntimeError(resp.get("error", "Parakeet ASR failed"))
        return str(resp.get("text", "")).strip(), float(resp.get("ms", 0.0))

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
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
    """Studio-quality local TTS using Kokoro-82M ONNX (US/UK) with safe macOS say -f fallback."""

    def __init__(self, use_kokoro: bool = True) -> None:
        self.kokoro = None
        onnx_path = KOKORO_DIR / "kokoro-v1.0.int8.onnx"
        voices_path = KOKORO_DIR / "voices-v1.0.bin"
        if use_kokoro and onnx_path.is_file() and voices_path.is_file():
            try:
                from kokoro_onnx import Kokoro

                self.kokoro = Kokoro(str(onnx_path), str(voices_path))
                # Pre-warm ONNX session & phonemizer so the first live clause has zero cold-start spike
                self.kokoro.create("Hi.", voice="am_michael", speed=1.0, lang="en-us")
            except Exception as exc:
                sys.stderr.write(f"Kokoro init warning (falling back to macOS say): {exc}\n")

    @property
    def engine_name(self) -> str:
        return "kokoro-82m-onnx" if self.kokoro is not None else "macos-say"

    def synthesize_16k(self, text: str, accent_key: str, speed: float = 1.0) -> tuple[np.ndarray, float, str]:
        t0 = time.perf_counter()
        spec = ACCENT_PRESETS[accent_key]
        if self.kokoro is not None and spec["kokoro_voice"]:
            samples, sr = self.kokoro.create(
                text,
                voice=spec["kokoro_voice"],
                speed=float(speed),
                lang=spec["kokoro_lang"],
            )
            wav = np.asarray(samples, dtype=np.float32)
            if sr != 16000:
                wav = librosa.resample(wav, orig_sr=sr, target_sr=16000).astype(np.float32)
            return wav, round((time.perf_counter() - t0) * 1000.0, 1), f"kokoro:{spec['kokoro_voice']}"

        # Safe fallback: pass text via 0600 temp file (-f) so leading dashes or special chars can never inject flags
        with tempfile.TemporaryDirectory(prefix="crisp-tts-") as td:
            os.chmod(td, 0o700)
            txt_path = os.path.join(td, "in.txt")
            aiff = os.path.join(td, "tts.aiff")
            out_wav = os.path.join(td, "tts.wav")
            fd = os.open(txt_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(text)
            rate = str(int(round(170 * float(speed))))
            subprocess.run(
                ["/usr/bin/say", "-v", spec["say_voice"], "-r", rate, "-f", txt_path, "-o", aiff],
                check=True,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            subprocess.run(
                [
                    "ffmpeg",
                    "-nostdin",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-y",
                    "-i",
                    aiff,
                    "-ac",
                    "1",
                    "-ar",
                    "16000",
                    "-c:a",
                    "pcm_s16le",
                    out_wav,
                ],
                check=True,
                stdin=subprocess.DEVNULL,
            )
            wav, _ = sf.read(out_wav, dtype="float32")
        return wav.astype(np.float32), round((time.perf_counter() - t0) * 1000.0, 1), f"say:{spec['say_voice']}"


def _apply_edge_fade(wav: np.ndarray, sr: int, fade_ms: float = 12.0) -> np.ndarray:
    n = min(int(round(sr * fade_ms / 1000.0)), wav.size // 2)
    if n < 4:
        return wav
    out = wav.copy()
    ramp = np.linspace(0.0, 1.0, n, dtype=np.float32)
    out[:n] *= ramp
    out[-n:] *= ramp[::-1]
    return out


def load_voice_cloner(voice_ref: str, steps: int = 12):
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
    warm = np.random.default_rng(0).standard_normal(int(0.4 * 16000)).astype(np.float32) * 0.05
    conv.clone_utterance(warm)
    return conv, eng_mod


def _import_engine_mod():
    if str(ROOT) not in sys.path:
        sys.path.insert(0, str(ROOT))
    import engine as eng_mod

    return eng_mod


def cmd_check(_args: argparse.Namespace) -> int:
    asr_ok = DEFAULT_ASR_WORKER.is_file() and os.access(str(DEFAULT_ASR_WORKER), os.X_OK)
    kokoro_onnx = KOKORO_DIR / "kokoro-v1.0.int8.onnx"
    kokoro_voices = KOKORO_DIR / "voices-v1.0.bin"
    tts = NativeAccentTTS()
    seed_vc_ok = (ROOT / ".vendor" / "seed-vc").is_dir()
    report = {
        "ok": asr_ok and seed_vc_ok,
        "asrWorker": str(DEFAULT_ASR_WORKER),
        "asrReady": asr_ok,
        "ttsEngine": tts.engine_name,
        "kokoroReady": tts.kokoro is not None,
        "kokoroModelPresent": kokoro_onnx.is_file() and kokoro_voices.is_file(),
        "seedVcReady": seed_vc_ok,
        "defaultVoiceRef": str(DEFAULT_VOICE_REF),
        "voiceRefPresent": DEFAULT_VOICE_REF.is_file(),
    }
    print(json.dumps(report, indent=2))
    return 0 if report["ok"] else 1


def cmd_benchmark(args: argparse.Namespace) -> int:
    accent_key = resolve_accent_key(args.accent or args.ref)
    direct_tts = bool(getattr(args, "direct_tts", False))
    voice_ref = args.voice_ref if (args.voice_ref and Path(args.voice_ref).is_file()) else str(DEFAULT_VOICE_REF)
    if not Path(voice_ref).is_file():
        voice_ref = args.input

    sys.stderr.write("STATE:LOADING_MODEL\n")
    sys.stderr.flush()
    t_load0 = time.perf_counter()
    asr = ParakeetCoreMLClient()
    tts = NativeAccentTTS()
    cloner = None
    eng_mod = _import_engine_mod()
    if not direct_tts:
        cloner, eng_mod = load_voice_cloner(voice_ref, steps=args.steps)
    load_sec = round(time.perf_counter() - t_load0, 2)

    try:
        sys.stderr.write("STATE:PROCESSING\n")
        sys.stderr.flush()
        x, sr = sf.read(args.input, dtype="float32")
        if x.ndim > 1:
            x = x.mean(axis=1)
        if sr != 16000:
            x = librosa.resample(x, orig_sr=sr, target_sr=16000).astype(np.float32)
            sr = 16000
        rms = float(np.sqrt(np.mean(x * x) + 1e-12))
        peak = float(np.max(np.abs(x)) + 1e-12)
        if rms < 0.05 and peak > 1e-4:
            x = np.clip(x * min(0.08 / rms, 0.85 / peak), -0.95, 0.95).astype(np.float32)

        with tempfile.TemporaryDirectory(prefix="crisp-clone-") as td:
            os.chmod(td, 0o700)
            norm_in = os.path.join(td, "in.wav")
            _write_private_wav(norm_in, x, 16000)
            text, asr_ms = asr.transcribe(norm_in)

        if not text:
            print(json.dumps({"ok": False, "error": "No English speech detected"}))
            return 1

        tts_16k, tts_ms, tts_engine = tts.synthesize_16k(text, accent_key, speed=args.speed)
        if cloner is not None:
            out_wav, clone_stats = cloner.clone_utterance(tts_16k)
            out_sr = cloner.sr
            clone_ms = clone_stats["totalMs"]
        else:
            out_wav = eng_mod._soft_normalize(tts_16k, target_rms=0.09, max_peak=0.85)
            out_sr = 16000
            clone_ms = 0.0

        if args.output:
            Path(args.output).parent.mkdir(parents=True, exist_ok=True)
            _write_private_wav(args.output, out_wav, out_sr)

        total_ms = round(asr_ms + tts_ms + clone_ms, 1)
        out_dur_ms = round(1000.0 * len(out_wav) / out_sr, 1)
        print(
            json.dumps(
                {
                    "ok": True,
                    "mode": "direct-accent-tts" if direct_tts else "clone-accent-coreml",
                    "accent": accent_key,
                    "asrEngine": "parakeet-tdt-0.6b-v3-coreml",
                    "ttsEngine": tts_engine,
                    "voiceRef": None if direct_tts else voice_ref,
                    "text": text,
                    "loadSeconds": load_sec,
                    "asrMs": asr_ms,
                    "ttsMs": tts_ms,
                    "cloneMs": clone_ms,
                    "totalInferMs": total_ms,
                    "outputDurationMs": out_dur_ms,
                    "sampleRate": out_sr,
                    "outputWav": args.output,
                },
                indent=2,
            )
        )
        return 0
    finally:
        asr.close()


def cmd_live(args: argparse.Namespace) -> int:
    import sounddevice as sd

    accent_key = resolve_accent_key(args.accent or args.ref)
    direct_tts = bool(getattr(args, "direct_tts", False))
    preserve_caller = bool(getattr(args, "preserve_caller_voice", False))
    explicit_voice = args.voice_ref if (args.voice_ref and Path(args.voice_ref).is_file()) else ""
    fallback_ref = str(ROOT / "references" / "neutral-en-us.wav")
    initial_voice_ref = explicit_voice or (str(DEFAULT_VOICE_REF) if (not preserve_caller and DEFAULT_VOICE_REF.is_file()) else fallback_ref)
    needs_dynamic_enroll = (not direct_tts) and (preserve_caller or not (explicit_voice or DEFAULT_VOICE_REF.is_file()))

    asr = ParakeetCoreMLClient()
    tts = NativeAccentTTS()
    eng_mod = _import_engine_mod()
    cloner = None
    if not direct_tts:
        cloner, eng_mod = load_voice_cloner(initial_voice_ref, steps=args.steps)

    in_idx, in_info = resolve_device(sd, args.in_device, is_input=True)
    out_idx, out_info = resolve_device(sd, args.out_device, is_input=False)
    in_sr = int(round(in_info["default_samplerate"])) or 48000
    out_sr = int(round(out_info["default_samplerate"])) or 48000
    in_ch = min(2, int(in_info["max_input_channels"]))
    out_ch = min(2, int(out_info["max_output_channels"]))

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

    # Lock-safe bounded FIFOs keep PortAudio RT callbacks completely allocation/DSP-free
    in_fifo = SampleFifo(max_samples=in_sr * 2)
    out_fifo = SampleFifo(max_samples=out_sr * 12)
    clause_q: queue.Queue = queue.Queue(maxsize=4)
    latest_out_rms = [0.0]
    latest_out_bands = [[0.0] * 16]
    enrolled_dynamic = [False]

    scratch_dir = tempfile.TemporaryDirectory(prefix="crisp-clone-live-")
    os.chmod(scratch_dir.name, 0o700)

    def worker() -> None:
        clause_idx = 0
        while not stop.is_set():
            try:
                audio_16k = clause_q.get(timeout=0.1)
            except queue.Empty:
                continue
            try:
                clause_idx += 1
                wav_path = os.path.join(scratch_dir.name, f"c{clause_idx % 4}.wav")
                r = float(np.sqrt(np.mean(audio_16k * audio_16k) + 1e-12))
                norm_16k = audio_16k
                if 1e-4 < r < 0.05:
                    pk = float(np.max(np.abs(audio_16k)) + 1e-12)
                    norm_16k = np.clip(audio_16k * min(0.08 / r, 0.85 / pk), -0.95, 0.95).astype(np.float32)
                _write_private_wav(wav_path, norm_16k, 16000)

                text, asr_ms = asr.transcribe(wav_path)
                if not text or len(text) < 2:
                    continue

                if cloner is not None and needs_dynamic_enroll and not enrolled_dynamic[0] and norm_16k.size >= 24000:
                    cloner.set_voice_ref_waveform(norm_16k, max_sec=5.5)
                    enrolled_dynamic[0] = True
                    sys.stderr.write("CLONE-ACCENT locked dynamic speaker voice reference from clean utterance\n")

                tts_16k, tts_ms, _ = tts.synthesize_16k(text, accent_key, speed=args.speed)
                if cloner is not None:
                    synth, cstats = cloner.clone_utterance(tts_16k)
                    synth_sr = cloner.sr
                    clone_ms = cstats["totalMs"]
                else:
                    synth = eng_mod._soft_normalize(tts_16k, target_rms=0.09, max_peak=0.85)
                    synth_sr = 16000
                    clone_ms = 0.0

                play = (
                    librosa.resample(synth, orig_sr=synth_sr, target_sr=out_sr).astype(np.float32)
                    if out_sr != synth_sr
                    else synth
                )
                play = _apply_edge_fade(play, out_sr, fade_ms=12.0)
                if not bypass_flag[0]:
                    out_fifo.push(play)
                    latest_out_rms[0] = float(np.sqrt(np.mean(play * play) + 1e-12))
                    latest_out_bands[0] = eng_mod._spectrum_bands_16(play, out_sr)
                sys.stderr.write(
                    f"CLONE-ACCENT [{accent_key}] asr={asr_ms:.0f}ms tts={tts_ms:.0f}ms clone={clone_ms:.0f}ms | {text}\n"
                )
                sys.stderr.flush()
            except Exception as exc:
                sys.stderr.write(f"CLONE-ACCENT error: {exc}\n")
                sys.stderr.flush()

    wt = threading.Thread(target=worker, daemon=True)
    wt.start()

    def in_cb(indata, frames, _t, _status):
        if stop.is_set() or frames <= 0:
            return
        mono = indata[:, 0] if in_ch == 1 else np.mean(indata, axis=1, dtype=np.float32)
        in_fifo.push(mono)

    def out_cb(outdata, frames, _t, _status):
        if stop.is_set() or frames <= 0:
            outdata.fill(0.0)
            return
        taken = out_fifo.pop_nowait_padded(frames)
        for c in range(outdata.shape[1]):
            outdata[:, c] = taken

    sys.stderr.write(
        f"LIVE CLONE-ACCENT [{accent_key}]: {in_info['name']} -> Parakeet CoreML -> {tts.engine_name} -> "
        f"{'Direct TTS' if direct_tts else 'Seed-VC v2 Clone'} -> {out_info['name']}\n"
    )
    sys.stderr.flush()

    vad = ClauseVAD(sr=16000, pause_sec=args.pause_sec, max_clause_sec=args.max_clause_sec)
    last_metric = time.monotonic()

    try:
        with (
            sd.InputStream(device=in_idx, channels=in_ch, samplerate=in_sr, blocksize=0, dtype="float32", callback=in_cb) as in_stream,
            sd.OutputStream(device=out_idx, channels=out_ch, samplerate=out_sr, blocksize=0, dtype="float32", callback=out_cb) as out_stream,
        ):
            actual_in_sr = int(round(in_stream.samplerate))
            actual_out_sr = int(round(out_stream.samplerate))
            pop_n = max(128, int(round(actual_in_sr * 0.02)))
            in_resampler = StreamingResampler1D(actual_in_sr, 16000)
            bypass_resampler = StreamingResampler1D(actual_in_sr, actual_out_sr)

            while not stop.is_set():
                mono = in_fifo.pop_wait(pop_n, timeout=0.05)
                if mono is None:
                    continue
                rms = float(np.sqrt(np.mean(mono * mono) + 1e-12))
                is_bypass = bypass_flag[0]
                if is_bypass:
                    vad.reset()
                    play = bypass_resampler.process(mono)
                    if play.size > 0:
                        out_fifo.push(play)
                else:
                    chunk_16k = in_resampler.process(mono)
                    clause = vad.push(chunk_16k)
                    if clause is not None:
                        try:
                            clause_q.put_nowait(clause)
                        except queue.Full:
                            pass

                now = time.monotonic()
                if now - last_metric >= 0.05:
                    in_b = eng_mod._spectrum_bands_16(mono, actual_in_sr)
                    has_out = out_fifo.available() > 0
                    out_r = rms if is_bypass else (latest_out_rms[0] if has_out else 0.0)
                    out_b = in_b if is_bypass else (latest_out_bands[0] if has_out else [0.0] * 16)
                    m = {
                        "inRms": round(rms, 4),
                        "outRms": round(out_r, 4),
                        "lsnr": 0.0,
                        "bypass": is_bypass,
                        "inBands": in_b,
                        "outBands": out_b,
                    }
                    sys.stderr.write("METRIC " + json.dumps(m, separators=(",", ":")) + "\n")
                    sys.stderr.flush()
                    last_metric = now
    finally:
        stop.set()
        asr.close()
        scratch_dir.cleanup()
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Crisp Local Cloned-Voice Accent Engine (Core ML Parakeet + Kokoro + Seed-VC v2)")
    ap.add_argument("--check", action="store_true", help="Report local readiness of Parakeet Core ML, Kokoro, and Seed-VC")
    ap.add_argument("--accent", default="", help="Target accent: us, us-f, gb, gb-f, au, ie")
    ap.add_argument("--ref", default="", help="Optional reference WAV path (auto-maps to accent key)")
    ap.add_argument("--voice-ref", default="", help="Speaker voice-cloning reference WAV")
    ap.add_argument("--preserve-caller-voice", action="store_true", help="Dynamically lock voice clone onto first clean utterance")
    ap.add_argument("--direct-tts", action="store_true", help="Output native-accent TTS directly without Seed-VC cloning (lowest latency)")
    ap.add_argument("--steps", type=int, default=10, help="Seed-VC v2 CFM diffusion steps (default: 10)")
    ap.add_argument("--speed", type=float, default=1.0, help="TTS speaking speed (default: 1.0)")
    ap.add_argument("--pause-sec", type=float, default=0.35, help="VAD silence pause before flushing clause (default: 0.35s)")
    ap.add_argument("--max-clause-sec", type=float, default=4.5, help="Hard max clause duration before flush (default: 4.5s)")
    ap.add_argument("--benchmark", action="store_true", help="Convert an input WAV file offline")
    ap.add_argument("--input", help="Input WAV for --benchmark")
    ap.add_argument("--output", help="Output WAV for --benchmark")
    ap.add_argument("--live", action="store_true", help="Run live clause-streaming CoreAudio loop")
    ap.add_argument("--in-device", default="auto", help="Input CoreAudio device")
    ap.add_argument("--out-device", default="Crisp Mic Sink", help="Output CoreAudio device")
    ap.add_argument("--bypass", action="store_true", help="Start in clean pass-through bypass mode (toggle via SIGUSR1/SIGUSR2)")
    args = ap.parse_args()

    if args.check:
        return cmd_check(args)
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
