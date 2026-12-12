#!/usr/bin/env python3
"""
Enroll a 192-d CAMPPlus speaker voiceprint for Neural Speaker Gate ("My Voice Lock").
Usage:
  audio/live-accent/.venv/bin/python audio/live-df/enroll_voice.py --input my_voice.wav
"""
import argparse
import os
import sys
from pathlib import Path

import numpy as np
import soundfile as sf
import torch
import torch.nn.functional as F
import torchaudio

ROOT = Path(__file__).resolve().parents[2]
VENDOR = ROOT / "audio" / "live-accent" / ".vendor" / "seed-vc"
CACHE = ROOT / "audio" / "live-accent" / ".cache" / "hf"
DEFAULT_OUT = Path(__file__).resolve().parent / "voiceprint.npy"


def main() -> int:
    ap = argparse.ArgumentParser(description="Create a CAMPPlus voiceprint for Crisp Neural Speaker Gate")
    ap.add_argument("--input", required=True, help="Clean WAV recording of your voice (15s - 5min)")
    ap.add_argument("--output", default=str(DEFAULT_OUT), help="Output .npy path (default: audio/live-df/voiceprint.npy)")
    args = ap.parse_args()

    os.environ.setdefault("HF_HOME", str(CACHE))
    if str(VENDOR) not in sys.path:
        sys.path.insert(0, str(VENDOR))
    prev = os.getcwd()
    os.chdir(str(VENDOR))
    try:
        from hf_utils import load_custom_model_from_hf
        from modules.campplus.DTDNN import CAMPPlus
        camp_path = os.path.abspath(load_custom_model_from_hf("funasr/campplus", "campplus_cn_common.bin", config_filename=None))
    finally:
        os.chdir(prev)

    camp = CAMPPlus(feat_dim=80, embedding_size=192)
    camp.load_state_dict(torch.load(camp_path, map_location="cpu", weights_only=False))
    camp.eval()

    x, sr = sf.read(args.input, dtype="float32")
    if x.ndim > 1:
        x = x.mean(axis=1)
    t = torch.from_numpy(x).unsqueeze(0)
    t16 = torchaudio.functional.resample(t, sr, 16000).squeeze(0) if sr != 16000 else t.squeeze(0)

    win = 48000  # 3s chunks
    if t16.numel() < win:
        chunks = [t16]
    else:
        step = max(16000, (t16.numel() - win) // 16)
        chunks = [t16[i : i + win] for i in range(0, t16.numel() - win + 1, step)]

    embs = []
    for seg in chunks:
        if float(torch.sqrt(torch.mean(seg * seg))) < 0.002:
            continue
        fb = torchaudio.compliance.kaldi.fbank(seg.unsqueeze(0), num_mel_bins=80, dither=0, sample_frequency=16000)
        fb = fb - fb.mean(dim=0, keepdim=True)
        with torch.no_grad():
            embs.append(F.normalize(camp(fb.unsqueeze(0)), dim=-1).squeeze(0).numpy())
        if len(embs) >= 16:
            break

    if not embs:
        sys.stderr.write("No active speech found in input WAV.\n")
        return 1

    vp = np.mean(np.stack(embs, axis=0), axis=0).astype(np.float32)
    vp /= (np.linalg.norm(vp) + 1e-8)
    out = Path(args.output)
    out.parent.mkdir(parents=True, exist_ok=True)
    np.save(str(out), vp)
    print(f"Saved speaker voiceprint to {out} ({len(embs)} speech windows averaged).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
