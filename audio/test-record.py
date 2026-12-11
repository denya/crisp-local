#!/usr/bin/env python3
"""
Crisp Local — Self-Test Recorder & Processor
Records from a physical microphone (stop early with SIGTERM/SIGINT) and runs
the selected pipeline (DeepFilterNet3 or Seed-VC Accent) so the user can A/B
listen to Original vs Processed directly in Crisp.app.
"""
import argparse
import json
import signal
import subprocess
import sys
from pathlib import Path

import numpy as np
import sounddevice as sd
import soundfile as sf

ROOT = Path(__file__).resolve().parents[1]


def resolve_input_device(name: str):
    if not name or name.lower() == "auto":
        return None
    devs = sd.query_devices()
    # Exact match first, then case-insensitive substring
    for i, d in enumerate(devs):
        if d.get("max_input_channels", 0) > 0 and d.get("name") == name:
            return i
    low = name.lower()
    for i, d in enumerate(devs):
        if d.get("max_input_channels", 0) > 0 and low in str(d.get("name", "")).lower():
            return i
    return None


def main():
    ap = argparse.ArgumentParser(description="Record & process a mic test clip")
    ap.add_argument("--in-device", default="auto", help="Physical mic name or 'auto'")
    ap.add_argument("--seconds", type=float, default=8.0, help="Max recording duration in seconds")
    ap.add_argument("--mode", default="deepfilter3", help="MicMode rawValue (deepfilter3, accent-fast, accent-v2, accent-clarity, etc.)")
    ap.add_argument("--ref", default="", help="Accent reference WAV path")
    ap.add_argument("--voice-preserve", type=float, default=0.70, help="Voice preserve blend 0..1")
    ap.add_argument("--lora", default="", help="Optional LoRA adapter path")
    ap.add_argument("--out-dir", required=True, help="Directory to write original.wav and processed.wav")
    args = ap.parse_args()

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    orig_path = out_dir / "original.wav"
    proc_path = out_dir / "processed.wav"

    dev_idx = resolve_input_device(args.in_device)
    dev_info = sd.query_devices(dev_idx, "input")
    sr = int(round(dev_info.get("default_samplerate", 48000))) or 48000

    chunks = []
    stop_flag = False

    def handle_stop(_sig, _frame):
        nonlocal stop_flag
        stop_flag = True

    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)

    def callback(indata, frames, _time, status):
        if frames > 0:
            chunks.append(indata[:, 0].copy())

    sys.stderr.write(f"STATE:RECORDING:{dev_info['name']}\n")
    sys.stderr.flush()

    max_samples = int(sr * max(1.0, args.seconds))
    collected = 0
    with sd.InputStream(device=dev_idx, channels=1, samplerate=sr, dtype="float32", callback=callback):
        while not stop_flag and collected < max_samples:
            sd.sleep(50)
            collected = sum(c.size for c in chunks)

    if not chunks:
        sys.stderr.write("ERROR:No audio captured\n")
        return 1

    audio = np.concatenate(chunks)
    if audio.size > max_samples:
        audio = audio[:max_samples]
    sf.write(str(orig_path), audio, sr, subtype="PCM_16")

    sys.stderr.write("STATE:PROCESSING\n")
    sys.stderr.flush()

    mode = args.mode
    if mode.startswith("accent-"):
        preset_map = {
            "accent-fast": "fast",
            "accent-v2": "v2-accent",
            "accent-clarity": "clarity",
        }
        preset = preset_map.get(mode, "fast")
        cmd = [
            str(ROOT / "audio" / "live-accent" / "crisp-accent"),
            "--preset", preset,
            "--voice-preserve", f"{args.voice_preserve:.2f}",
            "--benchmark",
            "--input", str(orig_path),
            "--output", str(proc_path),
        ]
        if args.ref and Path(args.ref).is_file():
            cmd.extend(["--ref", args.ref])
        if args.lora and Path(args.lora).is_file():
            cmd.extend(["--lora", args.lora])
    else:
        cmd = [
            str(ROOT / "audio" / "live-df" / "crisp-df"),
            "--benchmark",
            "--input", str(orig_path),
            "--output", str(proc_path),
        ]

    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        err_tail = (res.stderr or res.stdout or "processing failed").strip().splitlines()[-1]
        sys.stderr.write(f"ERROR:{err_tail}\n")
        return res.returncode

    dur = audio.size / float(sr)
    print(json.dumps({
        "ok": True,
        "durationSec": round(dur, 2),
        "sampleRate": sr,
        "mode": mode,
        "original": str(orig_path),
        "processed": str(proc_path),
    }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
