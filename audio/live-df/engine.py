#!/usr/bin/env python3
"""
Crisp Local — Real-Time 48 kHz DeepFilterNet3 Noise Suppression Engine.

Powered by native Apple Silicon Rust libDF (DeepFilterNet3-v0.5.6 ONNX/tract via
deepfilternet-slim). Runs 100% locally and offline with continuous 10 ms (480-sample)
streaming state (zero chunk-boundary clicks) and zero GPU/ANE contention.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import math
import os
import signal
import sys
import threading
import time
from collections import deque
from pathlib import Path
from typing import Optional

import numpy as np
import soundfile as sf
from scipy import signal as sp_signal

from deepfilternet_slim import MODEL_SHA256, MODEL_VERSION, runtime_assets

ENGINE_NAME = "deepfilternet3-libdf"
SAMPLE_RATE = 48000
FRAME_LENGTH = 480  # 10.0 ms hop at 48 kHz
FRAME_MS = 10.0
ALGORITHMIC_DELAY_SAMPLES = 1440  # (fft_size - hop_size) + df_lookahead * hop_size = 30.0 ms
ALGORITHMIC_DELAY_MS = 30.0


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


class DeepFilter3Stream:
    """Stateful 48 kHz DeepFilterNet3 frame-by-frame streaming processor."""

    def __init__(
        self,
        channels: int = 1,
        atten_lim_db: float = 100.0,
        post_filter_beta: float = 0.02,
        focus: bool = True,
    ) -> None:
        if channels < 1:
            raise ValueError(f"channels must be >= 1, got {channels}")
        self.channels = int(channels)
        self.atten_lim_db = float(atten_lim_db)
        self.post_filter_beta = float(post_filter_beta)
        self.focus = bool(focus)
        self.assets = runtime_assets()
        self._lib = self._load_lib(self.assets.library_path)
        self._states: list[ctypes.c_void_p] = []

        model_bytes = os.fsencode(str(self.assets.model_path))
        t0 = time.perf_counter()
        try:
            for _ in range(self.channels):
                st = self._lib.df_create(model_bytes, ctypes.c_float(self.atten_lim_db), None)
                if not st:
                    raise RuntimeError(f"df_create failed for model {self.assets.model_path}")
                if self.post_filter_beta > 0.0:
                    self._lib.df_set_post_filter_beta(st, ctypes.c_float(self.post_filter_beta))
                self._states.append(st)
        except Exception:
            self.close()
            raise
        self.init_ms = (time.perf_counter() - t0) * 1000.0
        self.frame_length = int(self._lib.df_get_frame_length(self._states[0]))
        if self.frame_length != FRAME_LENGTH:
            self.close()
            raise RuntimeError(f"Unexpected frame length {self.frame_length}, expected {FRAME_LENGTH}")

        # Reusable contiguous C-order buffers for zero-allocation hot path
        self._in_buf = np.zeros(self.frame_length, dtype=np.float32)
        self._out_buf = np.zeros(self.frame_length, dtype=np.float32)
        self._gain_buf = np.empty(self.frame_length, dtype=np.float32)
        self._interleaved_out = np.empty((self.frame_length, self.channels), dtype=np.float32)
        self._inv_frame_len = 1.0 / float(self.frame_length)
        self._in_ptr = self._in_buf.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
        self._out_ptr = self._out_buf.ctypes.data_as(ctypes.POINTER(ctypes.c_float))

        # Pump-free residual noise gate + optional gentle near-field voice focus
        self._res_gain = [1.0 for _ in range(self.channels)]
        self._res_hold = [0 for _ in range(self.channels)]
        self._nf_voice_ref = [0.0 for _ in range(self.channels)]
        self._nf_env = [0.0 for _ in range(self.channels)]
        self._nf_hold = [0 for _ in range(self.channels)]
        # 3-frame input RMS delay ring to align input RMS with DF3's 30 ms (3-frame) algorithmic delay
        self._in_rms_ring = [deque([0.0, 0.0, 0.0], maxlen=3) for _ in range(self.channels)]
        self._ramp = np.linspace(0.0, 1.0, self.frame_length, dtype=np.float32)

    def _postprocess_mono(self, in_480: np.ndarray, out_480: np.ndarray, lsnr_db: float, ch: int) -> np.ndarray:
        in_rms_cur = math.sqrt(float(np.dot(in_480, in_480)) * self._inv_frame_len)
        in_rms_aligned = self._in_rms_ring[ch][0]
        self._in_rms_ring[ch].append(in_rms_cur)
        rms = math.sqrt(float(np.dot(out_480, out_480)) * self._inv_frame_len)

        # Frame energy reduction applied by DF3 (aligned for 30 ms delay):
        # Clean/whisper/Bluetooth speech has ~0-4 dB reduction; noise-only bark/siren has >12 dB reduction.
        df_red_db = 20.0 * math.log10(max(in_rms_aligned, 1e-6) / max(rms, 1e-6)) if in_rms_aligned > 1e-4 else 0.0

        # 1. Conservative neural LSNR + DF3-reduction residual noise gate.
        # Only attenuates confirmed non-speech noise (negative LSNR or heavy DF3 stripping);
        # never pumps normal or narrowband Bluetooth speech.
        speech_like = (lsnr_db >= 0.0) and (df_red_db < 12.0)
        if speech_like:
            self._res_hold[ch] = 30  # 300 ms hang preserves soft syllable tails & inter-word pauses
            lsnr_target = 1.0
        elif self._res_hold[ch] > 0:
            self._res_hold[ch] -= 1
            lsnr_target = 1.0
        else:
            frac_lsnr = max(0.0, min(1.0, (lsnr_db + 8.0) / 8.0))
            t_lsnr = 0.03 + 0.97 * (frac_lsnr ** 2)
            # Only suppress residual murmur when DF3 already stripped >=12 dB (>94% noise energy)
            frac_red = max(0.0, min(1.0, (20.0 - df_red_db) / 8.0))
            t_red = 0.03 + 0.97 * (frac_red ** 2)
            lsnr_target = min(t_lsnr, t_red)

        # 2. Optional gentle near-field focus (microphone path only; disabled for Speaker).
        # Threshold sits ~13 dB below tracked conversational level with 350 ms hang and gentle
        # slope so natural -10 dB voice dips stay at unity gain while distant background voices duck smoothly.
        nf_target = 1.0
        if self.focus:
            env = self._nf_env[ch]
            env = env + (0.35 if rms > env else 0.12) * (rms - env)
            self._nf_env[ch] = env

            vref = self._nf_voice_ref[ch]
            if speech_like and env > vref:
                vref = min(0.22, vref + 0.08 * (env - vref))
            else:
                vref *= 0.9988  # ~8s decay tracks conversational level without locking out soft speech
            self._nf_voice_ref[ch] = vref

            if vref > 0.015:
                thresh = vref * 0.26  # ~11.7 dB below primary speech: spares -10 dB dips, ducks distant voices
                if env >= thresh and lsnr_db >= -1.0:
                    self._nf_hold[ch] = 32  # 320 ms hang keeps conversational cadence smooth
                    nf_target = 1.0
                elif self._nf_hold[ch] > 0:
                    self._nf_hold[ch] -= 1
                    nf_target = 1.0
                else:
                    ratio = env / max(thresh, 1e-6)
                    nf_target = max(0.10, min(1.0, ratio ** 2.4))

        target = min(lsnr_target, nf_target)
        prev = self._res_gain[ch]
        # Fast, smooth attack (~25 ms) and gentle release (~120 ms) eliminate audible pumping
        coeff = 0.45 if target > prev else 0.10
        nxt = prev + coeff * (target - prev)
        self._res_gain[ch] = nxt
        if abs(prev - 1.0) < 1e-4 and abs(nxt - 1.0) < 1e-4:
            return out_480
        np.multiply(self._ramp, nxt - prev, out=self._gain_buf)
        self._gain_buf += prev
        np.multiply(out_480, self._gain_buf, out=out_480)
        return out_480

    @staticmethod
    def _load_lib(path: Path) -> ctypes.CDLL:
        lib = ctypes.CDLL(str(path))
        lib.df_create.argtypes = [ctypes.c_char_p, ctypes.c_float, ctypes.c_char_p]
        lib.df_create.restype = ctypes.c_void_p
        lib.df_get_frame_length.argtypes = [ctypes.c_void_p]
        lib.df_get_frame_length.restype = ctypes.c_size_t
        lib.df_process_frame.argtypes = [
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_float),
            ctypes.POINTER(ctypes.c_float),
        ]
        lib.df_process_frame.restype = ctypes.c_float
        lib.df_set_atten_lim.argtypes = [ctypes.c_void_p, ctypes.c_float]
        lib.df_set_atten_lim.restype = None
        lib.df_set_post_filter_beta.argtypes = [ctypes.c_void_p, ctypes.c_float]
        lib.df_set_post_filter_beta.restype = None
        lib.df_free.argtypes = [ctypes.c_void_p]
        lib.df_free.restype = None
        return lib

    def process_mono_frame(self, frame_480: np.ndarray, ch: int = 0) -> tuple[np.ndarray, float]:
        """Process exactly 480 float32 samples for one channel, preserving streaming state."""
        np.copyto(self._in_buf, frame_480, casting="unsafe")
        lsnr = float(self._lib.df_process_frame(self._states[ch], self._in_ptr, self._out_ptr))
        return self._postprocess_mono(self._in_buf, self._out_buf.copy(), lsnr, ch), lsnr

    def process_interleaved_frame(self, block: np.ndarray) -> tuple[np.ndarray, float]:
        """Process shape (480, channels) float32 block, returning enhanced (480, channels) and mean LSNR."""
        out = self._interleaved_out
        lsnr_sum = 0.0
        for ch in range(self.channels):
            np.copyto(self._in_buf, block[:, ch], casting="unsafe")
            lsnr = float(self._lib.df_process_frame(self._states[ch], self._in_ptr, self._out_ptr))
            lsnr_sum += lsnr
            out[:, ch] = self._postprocess_mono(self._in_buf, self._out_buf, lsnr, ch)
        return out, lsnr_sum / self.channels

    def close(self) -> None:
        states = getattr(self, "_states", None)
        lib = getattr(self, "_lib", None)
        if states and lib:
            for st in states:
                if st:
                    lib.df_free(st)
            states.clear()

    def __enter__(self) -> "DeepFilter3Stream":
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:
            pass


class AdaptiveAGC:
    """Speech-gated smooth RMS automatic gain control with soft tanh limiter.
    Lifts quiet microphones/callers (-46 dBFS) to natural conversational loudness (-22 dBFS)
    without pumping background noise (gain only adapts during positive-LSNR speech frames)."""

    def __init__(self, target_rms: float = 0.08, max_gain_db: float = 20.0, min_gain_db: float = -6.0) -> None:
        self.target_rms = float(target_rms)
        self.max_gain = 10.0 ** (max_gain_db / 20.0)
        self.min_gain = 10.0 ** (min_gain_db / 20.0)
        self.gain = 1.0
        self._ramp = np.linspace(0.0, 1.0, FRAME_LENGTH, dtype=np.float32)[:, np.newaxis]

    def reset(self) -> None:
        self.gain = 1.0

    @staticmethod
    def soft_limit(x: np.ndarray) -> np.ndarray:
        knee = np.float32(0.80)
        headroom = np.float32(0.15)
        ax = np.abs(x)
        over = ax > knee
        if not np.any(over):
            return x
        out = x.copy()
        out[over] = np.sign(x[over]) * (knee + headroom * np.tanh((ax[over] - knee) / headroom))
        return out.astype(np.float32, copy=False)

    def process(self, block: np.ndarray, lsnr_db: float) -> np.ndarray:
        rms = float(np.sqrt(np.mean(block * block) + 1e-12))
        prev = self.gain
        if lsnr_db >= 1.5 and rms >= 0.0015:
            desired = max(self.min_gain, min(self.max_gain, self.target_rms / rms))
            coeff = 0.08 if desired < prev else 0.04
            self.gain = prev + coeff * (desired - prev)
        elif lsnr_db < 0.0 or rms < 0.0005:
            # Gentle decay toward 1.0 during non-speech / silence so noise floor never drifts up
            self.gain = prev + 0.005 * (1.0 - prev)
        g = prev + (self.gain - prev) * self._ramp[: block.shape[0]]
        return self.soft_limit((block * g).astype(np.float32, copy=False))


class SpectrumMeter:
    """Fast 16-band log-spaced FFT spectrum meter (80 Hz -> 12 kHz) for live UI visualization."""

    def __init__(self, sr: int = SAMPLE_RATE, n_fft: int = FRAME_LENGTH, n_bands: int = 16) -> None:
        self.window = np.hanning(n_fft).astype(np.float32)
        freqs = np.fft.rfftfreq(n_fft, d=1.0 / sr)
        edges = np.geomspace(80.0, min(12000.0, sr * 0.48), n_bands + 1)
        self.band_slices: list[tuple[int, int]] = []
        for i in range(n_bands):
            lo = int(np.searchsorted(freqs, edges[i], side="left"))
            hi = int(np.searchsorted(freqs, edges[i + 1], side="right"))
            if hi <= lo:
                hi = min(len(freqs), lo + 1)
            self.band_slices.append((lo, hi))

    def bands(self, block: np.ndarray) -> list[float]:
        mono = block[:, 0] if block.ndim == 2 else block
        if mono.size != self.window.size:
            return [0.0] * len(self.band_slices)
        mag = np.abs(np.fft.rfft(mono * self.window)) / (self.window.size * 0.25)
        out: list[float] = []
        for lo, hi in self.band_slices:
            val = float(np.mean(mag[lo:hi])) if hi > lo else 0.0
            # Log compression: -55 dB -> 0.0, -5 dB -> 1.0
            db = 20.0 * math.log10(val + 1e-6)
            norm = max(0.0, min(1.0, (db + 55.0) / 50.0))
            out.append(round(norm, 3))
        return out


class StreamingResampler:
    """Click-free stateful streaming resampler for mismatched CoreAudio device rates.

    Zero-copy passthrough when in_sr == out_sr. When rates differ (e.g. 48 kHz <-> 44.1 kHz),
    applies a persistent Butterworth low-pass anti-aliasing filter plus continuous-phase
    4-point Catmull-Rom cubic interpolation across block boundaries.
    """

    def __init__(self, in_sr: int, out_sr: int, channels: int) -> None:
        self.in_sr = int(in_sr)
        self.out_sr = int(out_sr)
        self.channels = int(channels)
        self.passthrough = self.in_sr == self.out_sr
        if self.passthrough:
            return

        self.step = float(self.in_sr) / float(self.out_sr)
        self.phase = 0.0
        # 3-sample left history so cubic stencil [i-1, i, i+1, i+2] is continuous across calls
        self.hist = np.zeros((3, self.channels), dtype=np.float32)

        # Anti-aliasing filter when downsampling
        if self.out_sr < self.in_sr:
            cutoff = 0.45 * self.out_sr / (0.5 * self.in_sr)
            self._sos = sp_signal.butter(6, min(cutoff, 0.98), btype="low", output="sos")
            base_zi = sp_signal.sosfilt_zi(self._sos) * 0.0
            self._zi = np.repeat(base_zi[:, :, np.newaxis], self.channels, axis=2)
        else:
            self._sos = None
            self._zi = None

    def process(self, block: np.ndarray) -> np.ndarray:
        """Resample block of shape (N, channels) float32 -> (M, channels) float32."""
        if self.passthrough or block.shape[0] == 0:
            return block

        x = block.astype(np.float32, copy=False)
        if self._sos is not None:
            x, self._zi = sp_signal.sosfilt(self._sos, x, axis=0, zi=self._zi)
            x = x.astype(np.float32, copy=False)

        buf = np.concatenate([self.hist, x], axis=0)
        n_new = x.shape[0]
        # Available valid indices for cubic interpolation: base index i in [1 .. n_new]
        # corresponding to phase in [0 .. n_new) offset by +1 into buf.
        if self.phase >= n_new:
            self.phase -= n_new
            self.hist = buf[-3:].copy()
            return np.zeros((0, self.channels), dtype=np.float32)

        n_out = int(math.floor((n_new - self.phase) / self.step)) + 1
        positions = self.phase + np.arange(n_out, dtype=np.float64) * self.step
        # Keep strictly within [0, n_new) so idx+2 <= n_new + 2 = len(buf) - 1
        positions = positions[positions < n_new]
        if positions.size == 0:
            self.hist = buf[-3:].copy()
            return np.zeros((0, self.channels), dtype=np.float32)

        self.phase = float(positions[-1] + self.step - n_new)

        shifted = positions + 1.0
        idx = np.minimum(np.floor(shifted).astype(np.int64), n_new)
        t = np.clip((shifted - idx).astype(np.float32), 0.0, 1.0)[:, np.newaxis]

        p0 = buf[idx - 1]
        p1 = buf[idx]
        p2 = buf[idx + 1]
        p3 = buf[idx + 2]

        # Catmull-Rom cubic spline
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


class AudioFifo:
    """Thread-safe sample FIFO with preroll priming and click-free underrun/overrun recovery."""

    def __init__(self, channels: int, max_frames: int, preroll_frames: int = 0, reprime_frames: Optional[int] = None) -> None:
        self.channels = int(channels)
        self.max_frames = int(max_frames)
        self.preroll_frames = int(max(0, preroll_frames))
        self._active_preroll = self.preroll_frames
        self.reprime_frames = self.preroll_frames if reprime_frames is None else int(max(0, min(preroll_frames, reprime_frames)))
        self._primed = self.preroll_frames == 0
        self._need_fade_in = False
        self._chunks: deque[np.ndarray] = deque()
        self._total = 0
        self._lock = threading.Lock()
        self._not_empty = threading.Condition(self._lock)
        self.overruns = 0
        self.underruns = 0

    def push(self, block: np.ndarray) -> None:
        if block.shape[0] == 0:
            return
        arr = np.array(block, dtype=np.float32, copy=True, order="C")
        with self._not_empty:
            self._chunks.append(arr)
            self._total += arr.shape[0]
            if not self._primed and self._total >= self._active_preroll:
                self._primed = True
                self._need_fade_in = True
            if self._total > self.max_frames:
                # Trim down to ~half capacity so small bursts don't immediately re-overrun
                target = max(self.preroll_frames, self.max_frames // 2)
                excess = max(0, self._total - target)
                self._drop_locked(excess)
                self.overruns += 1
            self._not_empty.notify()

    def _drop_locked(self, count: int) -> None:
        remaining = count
        while remaining > 0 and self._chunks:
            head = self._chunks[0]
            if head.shape[0] <= remaining:
                self._chunks.popleft()
                self._total -= head.shape[0]
                remaining -= head.shape[0]
            else:
                self._chunks[0] = head[remaining:]
                self._total -= remaining
                remaining = 0

    def pop_wait(self, frames: int, timeout: float = 0.1) -> Optional[np.ndarray]:
        deadline = time.monotonic() + timeout
        with self._not_empty:
            while self._total < frames:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return None
                self._not_empty.wait(timeout=rem)
            return self._take_locked(frames)

    def pop_nowait_padded(self, frames: int) -> np.ndarray:
        with self._lock:
            if not self._primed or self._total == 0:
                if self._primed:
                    self.underruns += 1
                    if self.reprime_frames > 0:
                        self._active_preroll = self.reprime_frames
                        self._primed = False
                return np.zeros((frames, self.channels), dtype=np.float32)
            avail = min(frames, self._total)
            data = self._take_locked(avail)
            if self._need_fade_in:
                fade_n = min(avail, 128)
                if fade_n > 1:
                    ramp = np.linspace(0.0, 1.0, fade_n, dtype=np.float32)[:, np.newaxis]
                    data[:fade_n] *= ramp
                self._need_fade_in = False
            if avail < frames:
                self.underruns += 1
                fade_n = min(avail, 64)
                if fade_n > 1:
                    ramp = np.linspace(1.0, 0.0, fade_n, dtype=np.float32)[:, np.newaxis]
                    data[avail - fade_n : avail] *= ramp
                if self.reprime_frames > 0:
                    self._active_preroll = self.reprime_frames
                    self._primed = False
                pad = np.zeros((frames - avail, self.channels), dtype=np.float32)
                return np.concatenate([data, pad], axis=0)
            return data

    def _take_locked(self, frames: int) -> np.ndarray:
        out = np.empty((frames, self.channels), dtype=np.float32)
        written = 0
        while written < frames:
            head = self._chunks[0]
            need = frames - written
            if head.shape[0] <= need:
                out[written : written + head.shape[0]] = head
                written += head.shape[0]
                self._chunks.popleft()
            else:
                out[written:] = head[:need]
                self._chunks[0] = head[need:]
                written += need
        self._total -= frames
        return out

    def buffered_frames(self) -> int:
        with self._lock:
            return self._total


def _resample_offline(audio: np.ndarray, orig_sr: int, target_sr: int) -> np.ndarray:
    if orig_sr == target_sr:
        return audio
    g = math.gcd(orig_sr, target_sr)
    up = target_sr // g
    down = orig_sr // g
    if audio.ndim == 1:
        return sp_signal.resample_poly(audio, up, down).astype(np.float32)
    chans = [sp_signal.resample_poly(audio[:, c], up, down) for c in range(audio.shape[1])]
    return np.stack(chans, axis=1).astype(np.float32)


def cmd_check(args: argparse.Namespace) -> int:
    assets = runtime_assets()
    lib_exists = assets.library_path.is_file()
    model_exists = assets.model_path.is_file()
    if not lib_exists or not model_exists:
        result = {
            "ok": False,
            "engine": ENGINE_NAME,
            "error": "Cached library or model weights missing",
            "libraryExists": lib_exists,
            "modelExists": model_exists,
        }
        print(json.dumps(result, indent=2))
        return 1

    actual_sha = _sha256_file(assets.model_path)
    sha_ok = actual_sha == MODEL_SHA256
    if not sha_ok:
        result = {
            "ok": False,
            "engine": ENGINE_NAME,
            "error": "Model SHA-256 mismatch",
            "expectedSha256": MODEL_SHA256,
            "actualSha256": actual_sha,
        }
        print(json.dumps(result, indent=2))
        return 1

    with DeepFilter3Stream(
        channels=1,
        atten_lim_db=args.atten_lim,
        post_filter_beta=args.post_filter_beta,
    ) as df:
        zero_frame = np.zeros(FRAME_LENGTH, dtype=np.float32)
        for _ in range(5):
            df.process_mono_frame(zero_frame)
        t0 = time.perf_counter()
        out, _lsnr = df.process_mono_frame(zero_frame)
        smoke_ms = (time.perf_counter() - t0) * 1000.0
        finite_ok = bool(np.all(np.isfinite(out)))

        result = {
            "ok": finite_ok and sha_ok,
            "engine": ENGINE_NAME,
            "modelVersion": MODEL_VERSION,
            "modelSha256": actual_sha,
            "sha256Verified": sha_ok,
            "sampleRate": SAMPLE_RATE,
            "frameLength": df.frame_length,
            "frameMs": FRAME_MS,
            "algorithmicDelayMs": ALGORITHMIC_DELAY_MS,
            "initMs": round(df.init_ms, 2),
            "smokeFrameMs": round(smoke_ms, 3),
            "offlineReady": True,
            "libraryPath": str(assets.library_path),
            "modelPath": str(assets.model_path),
        }
    print(json.dumps(result, indent=2))
    return 0 if result["ok"] else 1


def cmd_benchmark(args: argparse.Namespace) -> int:
    in_path = Path(args.input).expanduser().resolve()
    if not in_path.is_file():
        print(json.dumps({"ok": False, "engine": ENGINE_NAME, "error": f"Input WAV not found: {in_path}"}))
        return 1

    out_path = Path(args.output).expanduser().resolve() if args.output else in_path.with_suffix(".df3.wav")
    out_path.parent.mkdir(parents=True, exist_ok=True)

    audio, orig_sr = sf.read(str(in_path), dtype="float32", always_2d=True)
    if orig_sr != SAMPLE_RATE:
        audio = _resample_offline(audio, orig_sr, SAMPLE_RATE)

    n_samples, channels = audio.shape
    duration_sec = n_samples / float(SAMPLE_RATE)

    # Warm up library/CPU caches with a brief disposable stream so benchmark reflects steady-state streaming
    with DeepFilter3Stream(channels=1, atten_lim_db=args.atten_lim, post_filter_beta=args.post_filter_beta) as warm:
        z = np.zeros(FRAME_LENGTH, dtype=np.float32)
        for _ in range(10):
            warm.process_mono_frame(z)

    # Pad tail by algorithmic delay so final 30 ms of audio is completely flushed without truncation
    delay_frames = ALGORITHMIC_DELAY_SAMPLES // FRAME_LENGTH  # 3 frames = 1440 samples
    input_frames = int(math.ceil(n_samples / float(FRAME_LENGTH)))
    total_frames = input_frames + delay_frames
    padded = np.zeros((total_frames * FRAME_LENGTH, channels), dtype=np.float32)
    padded[:n_samples] = audio
    enhanced_padded = np.zeros_like(padded)

    frame_times_ms = np.empty(total_frames, dtype=np.float64)
    use_focus = not bool(getattr(args, "no_focus", False))
    use_agc = bool(args.agc) if getattr(args, "agc", None) is not None else False
    agc = AdaptiveAGC() if use_agc else None
    speaker_gate = None
    if getattr(args, "speaker_gate", False):
        from speaker_gate import NeuralSpeakerGate
        speaker_gate = NeuralSpeakerGate(voiceprint_path=getattr(args, "voice_profile", None), sample_rate=SAMPLE_RATE)
    with DeepFilter3Stream(
        channels=channels,
        atten_lim_db=args.atten_lim,
        post_filter_beta=args.post_filter_beta,
        focus=use_focus,
    ) as df:
        for i in range(total_frames):
            start = i * FRAME_LENGTH
            block = padded[start : start + FRAME_LENGTH]
            t0 = time.perf_counter()
            out_block, lsnr = df.process_interleaved_frame(block)
            if agc is not None:
                out_block = agc.process(out_block, lsnr)
            if speaker_gate is not None:
                out_block = speaker_gate.process_frame(out_block, lsnr, sync=True)
            frame_times_ms[i] = (time.perf_counter() - t0) * 1000.0
            enhanced_padded[start : start + FRAME_LENGTH] = out_block
    if speaker_gate is not None:
        speaker_gate.close()

    # Compensate exact 30.0 ms (1440-sample) algorithmic delay so output aligns sample-accurately with input
    enhanced = enhanced_padded[ALGORITHMIC_DELAY_SAMPLES : ALGORITHMIC_DELAY_SAMPLES + n_samples]
    enhanced = np.clip(enhanced, -1.0, 1.0)
    if channels == 1:
        sf.write(str(out_path), enhanced[:, 0], SAMPLE_RATE, subtype="PCM_16")
    else:
        sf.write(str(out_path), enhanced, SAMPLE_RATE, subtype="PCM_16")

    # Compute honest streaming latency metrics over the input frames
    active_times = frame_times_ms[:input_frames]
    process_ms = float(np.sum(active_times))
    rtf = (process_ms / 1000.0) / duration_sec if duration_sec > 0 else 0.0
    mean_frame_ms = float(np.mean(active_times)) if active_times.size > 0 else 0.0

    # Also compute exact 20 ms paired-frame timing (pairs of consecutive 10 ms hops)
    n_pairs = active_times.size // 2
    if n_pairs > 0:
        pair_times = active_times[: n_pairs * 2].reshape(n_pairs, 2).sum(axis=1)
        mean_20ms = float(np.mean(pair_times))
        p95_20ms = float(np.percentile(pair_times, 95))
    else:
        mean_20ms = mean_frame_ms * 2.0
        p95_20ms = mean_20ms

    result = {
        "ok": True,
        "engine": ENGINE_NAME,
        "modelVersion": MODEL_VERSION,
        "sampleRate": SAMPLE_RATE,
        "inputSampleRate": int(orig_sr),
        "channels": int(channels),
        "durationSec": round(duration_sec, 4),
        "processMs": round(process_ms, 3),
        "rtf": round(rtf, 5),
        "meanFrameMs": round(mean_frame_ms, 4),
        "mean20msFrameMs": round(mean_20ms, 4),
        "p50FrameMs": round(float(np.percentile(active_times, 50)), 4) if active_times.size else 0.0,
        "p95FrameMs": round(float(np.percentile(active_times, 95)), 4) if active_times.size else 0.0,
        "p99FrameMs": round(float(np.percentile(active_times, 99)), 4) if active_times.size else 0.0,
        "maxFrameMs": round(float(np.max(active_times)), 4) if active_times.size else 0.0,
        "p95_20msFrameMs": round(p95_20ms, 4),
        "frameMs": FRAME_MS,
        "frameCount": int(input_frames),
        "algorithmicDelayMs": ALGORITHMIC_DELAY_MS,
        "attenLimDb": float(args.atten_lim),
        "postFilterBeta": float(args.post_filter_beta),
        "outputWav": str(out_path),
    }
    print(json.dumps(result, indent=2))
    return 0


def cmd_list_devices() -> int:
    import sounddevice as sd

    devices = []
    for idx, d in enumerate(sd.query_devices()):
        devices.append(
            {
                "index": idx,
                "name": d["name"],
                "inChannels": int(d["max_input_channels"]),
                "outChannels": int(d["max_output_channels"]),
                "defaultRate": int(round(d["default_samplerate"])),
            }
        )
    print(json.dumps(devices, indent=2))
    return 0


def _resolve_device(sd_mod, spec: Optional[str], is_input: bool) -> tuple[int, dict]:
    devices = list(sd_mod.query_devices())
    if not devices:
        raise RuntimeError("No CoreAudio devices available via PortAudio")

    ch_key = "max_input_channels" if is_input else "max_output_channels"
    role = "input" if is_input else "output"

    if spec is None or str(spec).strip().lower() == "auto":
        default_pair = sd_mod.default.device
        idx = int(default_pair[0 if is_input else 1])
        if idx < 0 or idx >= len(devices) or devices[idx][ch_key] <= 0:
            # Fallback to first valid device for that direction
            for i, d in enumerate(devices):
                if d[ch_key] > 0:
                    return i, d
            raise RuntimeError(f"No default {role} audio device available")
        return idx, devices[idx]

    spec_str = str(spec).strip()
    if spec_str.isdigit():
        idx = int(spec_str)
        if 0 <= idx < len(devices) and devices[idx][ch_key] > 0:
            return idx, devices[idx]
        raise RuntimeError(f"Device index {idx} is not a valid {role} device")

    # Exact case-insensitive match first, then substring match
    spec_lower = spec_str.lower()
    for i, d in enumerate(devices):
        if d[ch_key] > 0 and d["name"].lower() == spec_lower:
            return i, d
    for i, d in enumerate(devices):
        if d[ch_key] > 0 and spec_lower in d["name"].lower():
            return i, d
    raise RuntimeError(f"{role.capitalize()} audio device not found: {spec_str}")


def _pick_stream_rate(sd_mod, device_idx: int, channels: int, default_sr: int, is_input: bool) -> int:
    check_fn = sd_mod.check_input_settings if is_input else sd_mod.check_output_settings
    # Open Bluetooth/HFP and hardware devices at their native default_sr first to avoid
    # CoreAudio AUHAL software-converter jitter on 16/24 kHz Bluetooth headsets (e.g. AirPods).
    if default_sr >= 8000:
        try:
            check_fn(device=device_idx, channels=channels, samplerate=int(default_sr), dtype="float32")
            return int(default_sr)
        except Exception:
            pass
    try:
        check_fn(device=device_idx, channels=channels, samplerate=SAMPLE_RATE, dtype="float32")
        return SAMPLE_RATE
    except Exception:
        return int(default_sr)


def cmd_live(args: argparse.Namespace) -> int:
    import sounddevice as sd

    try:
        in_idx, in_info = _resolve_device(sd, args.in_device, is_input=True)
        out_idx, out_info = _resolve_device(sd, args.out_device, is_input=False)
    except Exception as exc:
        sys.stderr.write(f"Error: {exc}\n")
        return 1

    in_ch = min(args.channels, int(in_info["max_input_channels"]))
    out_ch = min(2, int(out_info["max_output_channels"]))
    proc_ch = in_ch

    in_sr = _pick_stream_rate(sd, in_idx, in_ch, int(round(in_info["default_samplerate"])), is_input=True)
    out_sr = _pick_stream_rate(sd, out_idx, out_ch, int(round(out_info["default_samplerate"])), is_input=False)

    # Auto-disable near-field voice focus on the incoming speaker path so
    # multiple remote callers at different volumes are never ducked against each other.
    input_name = str(in_info.get("name", "")).lower()
    is_speaker_path = "blackhole 16ch" in input_name or "crisp speaker" in input_name
    use_focus = (not is_speaker_path) and (not getattr(args, "no_focus", False))

    # Bluetooth HFP inputs (<44.1 kHz) deliver irregular 15-30 ms SCO bursts; use native
    # hardware blocksize (0) and larger jitter-absorbing preroll/FIFO to eliminate dropouts.
    is_bt_rate = in_sr < 44100 or out_sr < 44100
    in_block = 0 if is_bt_rate else max(128, int(round(in_sr * (float(args.frame_ms) / 1000.0))))
    out_block = 0 if is_bt_rate else max(128, int(round(out_sr * (float(args.frame_ms) / 1000.0))))
    stream_latency = "high" if is_bt_rate else "low"

    sys.stderr.write(
        f"Loading DeepFilterNet3 ({MODEL_VERSION}, atten_lim={args.atten_lim:.0f} dB, "
        f"pf_beta={args.post_filter_beta:.2f}, focus={use_focus}, ch={proc_ch})...\n"
    )

    stop_event = threading.Event()
    bypass_flag = [bool(getattr(args, "bypass", False))]

    def _handle_signal(_signum: int, _frame: object) -> None:
        stop_event.set()

    def _handle_bypass_on(_signum: int, _frame: object) -> None:
        bypass_flag[0] = True

    def _handle_bypass_off(_signum: int, _frame: object) -> None:
        bypass_flag[0] = False

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)
    if hasattr(signal, "SIGUSR1"):
        signal.signal(signal.SIGUSR1, _handle_bypass_on)
    if hasattr(signal, "SIGUSR2"):
        signal.signal(signal.SIGUSR2, _handle_bypass_off)

    with DeepFilter3Stream(
        channels=proc_ch,
        atten_lim_db=args.atten_lim,
        post_filter_beta=args.post_filter_beta,
        focus=use_focus,
    ) as df:
        # Warm up kernels on silent frames before opening CoreAudio streams
        z = np.zeros((FRAME_LENGTH, proc_ch), dtype=np.float32)
        for _ in range(10):
            df.process_interleaved_frame(z)

        in_resampler = StreamingResampler(in_sr, SAMPLE_RATE, proc_ch)
        out_resampler = StreamingResampler(SAMPLE_RATE, out_sr, proc_ch)

        # Low-latency bounded FIFOs: 10 ms wired / 35 ms BT preroll + 15 ms fast jitter recovery
        preroll_sec = 0.035 if is_bt_rate else 0.010
        reprime_sec = 0.015 if is_bt_rate else 0.010
        fifo_max_sec = 0.200 if is_bt_rate else 0.100
        in_fifo = AudioFifo(channels=proc_ch, max_frames=int(in_sr * fifo_max_sec))
        out_fifo = AudioFifo(
            channels=proc_ch,
            max_frames=int(out_sr * fifo_max_sec),
            preroll_frames=int(out_sr * preroll_sec),
            reprime_frames=int(out_sr * reprime_sec),
        )

        use_agc = True if getattr(args, "agc", None) is None else bool(args.agc)
        agc = AdaptiveAGC() if use_agc else None
        fade = np.linspace(0.0, 1.0, FRAME_LENGTH, dtype=np.float32)[:, np.newaxis]
        was_bypass = bypass_flag[0]
        speaker_gate = None
        if getattr(args, "speaker_gate", False):
            from speaker_gate import NeuralSpeakerGate
            speaker_gate = NeuralSpeakerGate(voiceprint_path=getattr(args, "voice_profile", None), sample_rate=SAMPLE_RATE)
        meter = SpectrumMeter(sr=SAMPLE_RATE, n_fft=FRAME_LENGTH, n_bands=16)

        def in_cb(indata: np.ndarray, _frames: int, _time_info: object, _status: object) -> None:
            if stop_event.is_set():
                return
            if indata.shape[1] == proc_ch:
                chunk = indata
            elif proc_ch == 1:
                chunk = np.mean(indata, axis=1, keepdims=True, dtype=np.float32)
            else:
                chunk = indata[:, :proc_ch]
            in_fifo.push(chunk)

        def out_cb(outdata: np.ndarray, frames: int, _time_info: object, _status: object) -> None:
            if stop_event.is_set():
                outdata.fill(0.0)
                return
            buf = out_fifo.pop_nowait_padded(frames)
            if outdata.shape[1] == proc_ch:
                outdata[:] = buf
            elif proc_ch == 1:
                for c in range(outdata.shape[1]):
                    outdata[:, c] = buf[:, 0]
            else:
                outdata[:, : min(outdata.shape[1], proc_ch)] = buf[:, : min(outdata.shape[1], proc_ch)]

        sys.stderr.write(
            f"LIVE DF3: {in_info['name']} ({in_sr} Hz, {in_ch}ch) -> "
            f"DeepFilterNet3 48 kHz (10 ms hop, ~30 ms algo) -> "
            f"{out_info['name']} ({out_sr} Hz, {out_ch}ch). Press Ctrl-C to stop.\n"
        )
        sys.stderr.flush()

        frames_done = 0
        total_compute_ms = 0.0
        last_status = time.monotonic()
        last_metric = time.monotonic()
        pop_in_frames = max(64, int(round(in_sr * 0.01)))
        pending_48k = np.zeros((0, proc_ch), dtype=np.float32)

        with (
            sd.InputStream(
                device=in_idx,
                channels=in_ch,
                samplerate=in_sr,
                blocksize=in_block,
                dtype="float32",
                latency=stream_latency,
                callback=in_cb,
            ),
            sd.OutputStream(
                device=out_idx,
                channels=out_ch,
                samplerate=out_sr,
                blocksize=out_block,
                dtype="float32",
                latency=stream_latency,
                callback=out_cb,
            ),
        ):
            while not stop_event.is_set():
                raw_in = in_fifo.pop_wait(pop_in_frames, timeout=0.05)
                if raw_in is None:
                    continue
                chunk_48k = in_resampler.process(raw_in)
                if chunk_48k.shape[0] == 0:
                    continue
                if pending_48k.shape[0] == 0:
                    pending_48k = chunk_48k
                else:
                    pending_48k = np.concatenate([pending_48k, chunk_48k], axis=0)

                while pending_48k.shape[0] >= FRAME_LENGTH and not stop_event.is_set():
                    frame_48k = pending_48k[:FRAME_LENGTH]
                    pending_48k = pending_48k[FRAME_LENGTH:]
                    t0 = time.perf_counter()
                    is_bypass = bypass_flag[0]
                    if is_bypass:
                        if not was_bypass:
                            enh_48k, lsnr = df.process_interleaved_frame(frame_48k)
                            if agc is not None:
                                enh_48k = agc.process(enh_48k, lsnr)
                            enh_48k = (enh_48k * (1.0 - fade) + frame_48k * fade).astype(np.float32)
                        else:
                            enh_48k = frame_48k.copy()
                        lsnr = 0.0
                    else:
                        if was_bypass:
                            for _ in range(3):
                                df.process_interleaved_frame(z)
                            if agc is not None:
                                agc.reset()
                        enh_48k, lsnr = df.process_interleaved_frame(frame_48k)
                        if agc is not None:
                            enh_48k = agc.process(enh_48k, lsnr)
                        if speaker_gate is not None:
                            enh_48k = speaker_gate.process_frame(enh_48k, lsnr, sync=False)
                        if was_bypass:
                            enh_48k = (frame_48k * (1.0 - fade) + enh_48k * fade).astype(np.float32)
                    was_bypass = is_bypass
                    dt_ms = (time.perf_counter() - t0) * 1000.0
                    np.clip(enh_48k, -1.0, 1.0, out=enh_48k)
                    out_chunk = out_resampler.process(enh_48k)
                    if out_chunk.shape[0] > 0:
                        out_fifo.push(out_chunk)

                    frames_done += 1
                    total_compute_ms += dt_ms

                    now = time.monotonic()
                    if now - last_metric >= 0.05:
                        in_rms = float(np.sqrt(np.mean(frame_48k * frame_48k) + 1e-12))
                        out_rms = float(np.sqrt(np.mean(enh_48k * enh_48k) + 1e-12))
                        metric = {
                            "inRms": round(in_rms, 4),
                            "outRms": round(out_rms, 4),
                            "lsnr": round(float(lsnr), 1),
                            "bypass": is_bypass,
                            "inBands": meter.bands(frame_48k),
                            "outBands": meter.bands(enh_48k),
                        }
                        sys.stderr.write("METRIC " + json.dumps(metric, separators=(",", ":")) + "\n")
                        sys.stderr.flush()
                        last_metric = now
                    if now - last_status >= 1.0:
                        avg_ms = total_compute_ms / max(frames_done, 1)
                        sys.stderr.write(
                            f"DF3 live | {avg_ms:5.2f} ms/10ms | LSNR {lsnr:+5.1f} dB | "
                            f"bypass={int(is_bypass)} agc={int(use_agc)} | "
                            f"in_over={in_fifo.overruns} out_under={out_fifo.underruns}\n"
                        )
                        sys.stderr.flush()
                        last_status = now

        avg_ms = total_compute_ms / max(frames_done, 1)
        if speaker_gate is not None:
            speaker_gate.close()
        sys.stderr.write(
            f"\nStopped live DeepFilterNet3 ({frames_done} frames, mean {avg_ms:.2f} ms/10ms frame).\n"
        )
        sys.stderr.flush()
    return 0


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="crisp-df",
        description="Crisp Local 48 kHz DeepFilterNet3 real-time noise suppression engine",
    )
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="Verify cached weights & native runtime offline")
    mode.add_argument("--benchmark", action="store_true", help="Denoise a WAV file frame-by-frame and report JSON metrics")
    mode.add_argument("--live", action="store_true", help="Run real-time CoreAudio streaming loop (Ctrl-C exits cleanly)")
    mode.add_argument("--list-devices", action="store_true", help="List CoreAudio devices as JSON")

    ap.add_argument("--input", help="Input WAV path for --benchmark")
    ap.add_argument("--output", help="Output denoised WAV path for --benchmark")
    ap.add_argument("--in-device", default="auto", help="Input CoreAudio device name, index, or 'auto' for --live")
    ap.add_argument("--out-device", default="auto", help="Output CoreAudio device name, index, or 'auto' for --live")
    ap.add_argument("--channels", type=int, default=1, choices=[1, 2], help="Processing channels for --live (default: 1)")
    ap.add_argument("--frame-ms", type=float, default=10.0, help="Audio callback block size in ms for --live (default: 10)")
    ap.add_argument("--atten-lim", type=float, default=100.0, help="Max noise attenuation in dB (default: 100 = full)")
    ap.add_argument("--post-filter-beta", type=float, default=0.02, help="Post-filter strength (0.0 disables, default: 0.02)")
    ap.add_argument("--no-focus", action="store_true", help="Disable near-field voice focus (pure DeepFilterNet3 + residual gate)")
    ap.add_argument("--agc", dest="agc", action="store_true", default=None, help="Enable adaptive speech-gated automatic gain control")
    ap.add_argument("--no-agc", dest="agc", action="store_false", help="Disable adaptive speech-gated automatic gain control")
    ap.add_argument("--bypass", action="store_true", help="Start in clean pass-through bypass mode (toggle live via SIGUSR1/SIGUSR2)")
    ap.add_argument("--speaker-gate", action="store_true", help="Enable Neural Speaker Gate (My Voice Lock via CAMPPlus voiceprint)")
    ap.add_argument("--voice-profile", default=None, help="Path to 192-d speaker voiceprint .npy (default: audio/live-df/voiceprint.npy)")
    return ap


def main() -> int:
    ap = build_parser()
    args = ap.parse_args()

    if args.check:
        return cmd_check(args)
    if args.list_devices:
        return cmd_list_devices()
    if args.benchmark:
        if not args.input:
            ap.error("--benchmark requires --input IN.wav")
        return cmd_benchmark(args)
    if args.live:
        return cmd_live(args)
    ap.print_help()
    return 64


if __name__ == "__main__":
    sys.exit(main())
