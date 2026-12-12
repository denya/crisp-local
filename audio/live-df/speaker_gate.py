#!/usr/bin/env python3
"""
Crisp Local — Neural Speaker Gate ("My Voice Lock")
Hybrid DeepFilterNet3 + CAMPPlus 192-d speaker verification gate.
Zero distortion on the enrolled speaker's voice; smoothly ducks other speakers
(colleagues, TV, partner in same room) by up to -24 dB.
"""
import os
import sys
import threading
import time
from pathlib import Path
from typing import Optional

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
ACCENT_VENDOR = ROOT / "audio" / "live-accent" / ".vendor" / "seed-vc"
ACCENT_CACHE = ROOT / "audio" / "live-accent" / ".cache" / "hf"
DEFAULT_VOICEPRINT = Path(os.environ.get("CRISP_VOICEPRINT", str(Path(__file__).resolve().parent / "voiceprint.npy")))


class NeuralSpeakerGate:
    """Asynchronous CAMPPlus speaker-similarity gate over a 1.0s rolling window.
    Runs speaker embedding in a lightweight worker thread every ~220 ms so the
    10 ms DeepFilterNet3 audio loop never stalls."""

    def __init__(
        self,
        voiceprint_path: Optional[str] = None,
        sample_rate: int = 48000,
        open_threshold: float = 0.48,
        close_threshold: float = 0.42,
        floor_gain: float = 0.08,  # ~-22 dB ducking for foreign voices
    ) -> None:
        vp_path = Path(voiceprint_path) if voiceprint_path else DEFAULT_VOICEPRINT
        if not vp_path.is_file():
            raise FileNotFoundError(f"Voiceprint not found: {vp_path}")
        self.voiceprint = np.load(str(vp_path)).astype(np.float32)
        self.voiceprint /= (np.linalg.norm(self.voiceprint) + 1e-8)

        self.sr = int(sample_rate)
        self.open_threshold = float(open_threshold)
        self.close_threshold = float(close_threshold)
        self.floor_gain = float(floor_gain)

        self._ring = np.zeros(self.sr, dtype=np.float32)  # 1.0s rolling buffer
        self._frames_since_eval = 0
        self._eval_interval_frames = 20  # every 200 ms (20 * 10 ms)
        self._target_gain = 1.0
        self._cur_gain = 1.0
        self._hold_frames = 0
        self.last_similarity = 1.0
        self._ramp = np.linspace(0.0, 1.0, 480, dtype=np.float32)[:, np.newaxis]

        self._lock = threading.Lock()
        self._pending_audio: Optional[np.ndarray] = None
        self._stop = False
        self._camp = None
        self._torch = None
        self._torchaudio = None
        self._load_model()

    def _load_model(self) -> None:
        if not ACCENT_VENDOR.is_dir():
            raise RuntimeError(
                f"Neural Speaker Gate requires Seed-VC CAMPPlus assets at {ACCENT_VENDOR}. Run ./audio/live-accent/setup.sh first."
            )
        os.environ.setdefault("HF_HOME", str(ACCENT_CACHE))
        if (ACCENT_VENDOR / "checkpoints" / "models--funasr--campplus").is_dir():
            os.environ.setdefault("HF_HUB_OFFLINE", "1")
        if str(ACCENT_VENDOR) not in sys.path:
            sys.path.insert(0, str(ACCENT_VENDOR))
        import torch
        import torchaudio
        prev = os.getcwd()
        os.chdir(str(ACCENT_VENDOR))
        try:
            from hf_utils import load_custom_model_from_hf
            from modules.campplus.DTDNN import CAMPPlus
            camp_path = os.path.abspath(load_custom_model_from_hf("funasr/campplus", "campplus_cn_common.bin", config_filename=None))
        finally:
            os.chdir(prev)
        camp = CAMPPlus(feat_dim=80, embedding_size=192)
        camp.load_state_dict(torch.load(camp_path, map_location="cpu", weights_only=False))
        camp.eval()
        self._camp = camp
        self._torch = torch
        self._torchaudio = torchaudio

    def score_window(self, audio_48k: np.ndarray) -> float:
        torch = self._torch
        torchaudio = self._torchaudio
        if self.sr == 48000:
            from scipy import signal as sp_sig
            x16 = sp_sig.resample_poly(audio_48k, 1, 3).astype(np.float32)
        else:
            t = torch.from_numpy(audio_48k).unsqueeze(0)
            x16 = torchaudio.functional.resample(t, self.sr, 16000).squeeze(0).numpy()
        t16 = torch.from_numpy(x16).unsqueeze(0)
        fb = torchaudio.compliance.kaldi.fbank(t16, num_mel_bins=80, dither=0, sample_frequency=16000)
        fb = fb - fb.mean(dim=0, keepdim=True)
        with torch.no_grad():
            emb = self._camp(fb.unsqueeze(0)).squeeze(0).numpy()
        emb /= (np.linalg.norm(emb) + 1e-8)
        return float(np.dot(self.voiceprint, emb))

    def _update_target_from_sim(self, sim: float) -> None:
        with self._lock:
            self.last_similarity = sim
            if sim >= self.open_threshold:
                self._hold_frames = 35  # 350 ms hold keeps owner cadence smooth without bleeding into foreign speaker
                self._target_gain = 1.0
            elif self._hold_frames > 0:
                self._target_gain = 1.0
            elif sim <= self.close_threshold:
                self._target_gain = self.floor_gain
            else:
                frac = (sim - self.close_threshold) / max(1e-4, self.open_threshold - self.close_threshold)
                self._target_gain = self.floor_gain + (1.0 - self.floor_gain) * (frac * frac)

    def process_frame(self, frame_48k: np.ndarray, lsnr_db: float, sync: bool = False) -> np.ndarray:
        """Apply speaker gate to a (480, ch) frame. Use sync=True in offline benchmarks."""
        mono = frame_48k[:, 0] if frame_48k.ndim == 2 else frame_48k
        n = mono.size
        self._ring[:-n] = self._ring[n:]
        self._ring[-n:] = mono

        with self._lock:
            if self._hold_frames > 0:
                self._hold_frames -= 1
            tgt = self._target_gain
            is_closed = tgt < 0.5

        self._frames_since_eval += 1
        rms = float(np.sqrt(np.mean(mono * mono) + 1e-12))
        # When gate is closed, evaluate the most recent 0.55s tail so owner's first words open 2x faster
        eval_slice = self._ring[-int(self.sr * 0.55) :] if is_closed else self._ring
        win_rms = float(np.sqrt(np.mean(eval_slice * eval_slice) + 1e-12))
        if self._frames_since_eval >= self._eval_interval_frames and lsnr_db >= 0.0 and rms >= 0.004 and win_rms >= 0.008:
            self._frames_since_eval = 0
            snap = eval_slice.copy()
            if sync:
                sim = self.score_window(snap)
                self._update_target_from_sim(sim)
                with self._lock:
                    tgt = self._target_gain
            else:
                with self._lock:
                    self._pending_audio = snap
                if not getattr(self, "_worker_started", False):
                    self._worker_started = True
                    t = threading.Thread(target=self._worker_loop, daemon=True)
                    t.start()

        prev = self._cur_gain
        coeff = 0.35 if tgt > prev else 0.12
        nxt = prev + coeff * (tgt - prev)
        self._cur_gain = nxt

        if abs(prev - 1.0) < 1e-4 and abs(nxt - 1.0) < 1e-4:
            return frame_48k
        ramp = self._ramp[:n] if frame_48k.ndim == 2 else self._ramp[:n, 0]
        g = prev + (nxt - prev) * ramp
        return (frame_48k * g).astype(np.float32)

    def _worker_loop(self) -> None:
        while not self._stop:
            snap = None
            with self._lock:
                if self._pending_audio is not None:
                    snap = self._pending_audio
                    self._pending_audio = None
            if snap is None:
                time.sleep(0.02)
                continue
            try:
                sim = self.score_window(snap)
                self._update_target_from_sim(sim)
            except Exception:
                pass

    def close(self) -> None:
        self._stop = True
