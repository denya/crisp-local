#!/usr/bin/env python3
"""
Crisp Local — Self-Test Recorder & Processor
Records from a physical microphone (stop early with SIGTERM/SIGINT) and runs
the selected pipeline (DeepFilterNet3 or Seed-VC Accent with optional cloned voice-ref)
with real-time stderr progress events so Crisp.app can never hang silently.
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
import sounddevice as sd
import soundfile as sf

ROOT = Path(__file__).resolve().parents[1]


def resolve_input_device(name: str):
    if not name or name.lower() == "auto":
        return None
    devs = sd.query_devices()
    for i, d in enumerate(devs):
        if d.get("max_input_channels", 0) > 0 and d.get("name") == name:
            return i
    low = name.lower()
    for i, d in enumerate(devs):
        if d.get("max_input_channels", 0) > 0 and low in str(d.get("name", "")).lower():
            return i
    return None


def emit(line: str):
    sys.stderr.write(line + "\n")
    sys.stderr.flush()


def main():
    ap = argparse.ArgumentParser(description="Record & process a mic test clip")
    ap.add_argument("--in-device", default="auto", help="Physical mic name or 'auto'")
    ap.add_argument("--seconds", type=float, default=8.0, help="Max recording duration in seconds")
    ap.add_argument("--mode", default="deepfilter3", help="Pipeline mode (deepfilter3, accent-fast, accent-v2, accent-v2-cloned, accent-clarity)")
    ap.add_argument("--ref", default="", help="Accent reference WAV path")
    ap.add_argument("--voice-ref", default="", help="Optional speaker voice-cloning reference WAV")
    ap.add_argument("--voice-preserve", type=float, default=0.70, help="Voice preserve blend 0..1")
    ap.add_argument("--lora", default="", help="Optional LoRA adapter path")
    ap.add_argument("--atten-lim", type=float, default=100.0, help="DF3 max attenuation in dB")
    ap.add_argument("--no-focus", action="store_true", help="Disable DF3 near-field focus")
    ap.add_argument("--no-agc", action="store_true", help="Disable adaptive AGC")
    ap.add_argument("--speaker-gate", action="store_true", help="Enable Neural Speaker Gate")
    ap.add_argument("--voice-profile", default="", help="Optional speaker voiceprint .npy path")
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
    stop_recording = False
    cancel_all = False
    child_proc = [None]

    def handle_stop(_sig, _frame):
        nonlocal stop_recording, cancel_all
        if child_proc[0] is not None:
            cancel_all = True
            try:
                child_proc[0].terminate()
            except Exception:
                pass
        else:
            stop_recording = True

    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)

    last_level_emit = [0.0]

    def callback(indata, frames, _time, status):
        if frames > 0:
            mono = indata[:, 0].copy()
            chunks.append(mono)
            now = time.monotonic()
            if now - last_level_emit[0] >= 0.06:
                rms = float(np.sqrt(np.mean(mono * mono) + 1e-12))
                emit("METRIC " + json.dumps({"inRms": round(rms, 4), "outRms": 0.0, "lsnr": 0.0, "bypass": False}))
                last_level_emit[0] = now

    emit(f"STATE:RECORDING:{dev_info['name']}")

    max_samples = int(sr * max(1.0, args.seconds))
    collected = 0
    with sd.InputStream(device=dev_idx, channels=1, samplerate=sr, dtype="float32", callback=callback):
        while not stop_recording and collected < max_samples:
            sd.sleep(50)
            collected = sum(c.size for c in chunks)

    if not chunks:
        emit("ERROR:No audio captured — check macOS Microphone permission")
        return 1

    audio = np.concatenate(chunks)
    if audio.size > max_samples:
        audio = audio[:max_samples]
    sf.write(str(orig_path), audio, sr, subtype="PCM_16")

    mode = args.mode
    env = dict(os.environ)

    if mode in ("clone-accent", "accent-v2-cloned"):
        emit("STATE:LOADING_MODEL")
        vref = args.voice_ref if (args.voice_ref and Path(args.voice_ref).is_file()) else str(orig_path)
        cmd = [
            str(ROOT / "audio" / "live-accent" / ".venv" / "bin" / "python"),
            str(ROOT / "audio" / "live-accent" / "clone_accent.py"),
            "--benchmark",
            "--input", str(orig_path),
            "--output", str(proc_path),
            "--voice-ref", vref,
        ]
        if args.ref and Path(args.ref).is_file():
            cmd.extend(["--ref", args.ref])
    elif mode.startswith("accent-"):
        emit("STATE:LOADING_MODEL")
        preset_map = {
            "accent-fast": "fast",
            "accent-v2": "v2-accent",
            "accent-clarity": "clarity",
        }
        preset = preset_map.get(mode, "fast")
        ckpt_dir = ROOT / "audio" / "live-accent" / ".vendor" / "seed-vc" / "checkpoints" / "models--Plachta--Seed-VC"
        if ckpt_dir.is_dir() and preset in ("fast", "v2-accent"):
            env.setdefault("HF_HUB_OFFLINE", "1")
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
        emit("STATE:PROCESSING")
        cmd = [
            str(ROOT / "audio" / "live-df" / "crisp-df"),
            "--benchmark",
            "--atten-lim", f"{args.atten_lim:.0f}",
            "--input", str(orig_path),
            "--output", str(proc_path),
        ]
        if args.no_focus:
            cmd.append("--no-focus")
        if args.no_agc:
            cmd.append("--no-agc")
        if args.speaker_gate:
            cmd.append("--speaker-gate")
            if args.voice_profile and Path(args.voice_profile).is_file():
                cmd.extend(["--voice-profile", args.voice_profile])

    import tempfile
    stdout_tmp = tempfile.TemporaryFile(mode="w+")
    p = subprocess.Popen(cmd, stdout=stdout_tmp, stderr=subprocess.PIPE, text=True, env=env)
    child_proc[0] = p
    last_err = ""
    t_start = time.monotonic()
    timeout_sec = 90.0

    # Stream stderr lines while enforcing timeout (stdout goes to temp file so pipes never deadlock)
    assert p.stderr is not None
    while True:
        if cancel_all:
            p.kill()
            stdout_tmp.close()
            emit("ERROR:Cancelled")
            return 130
        if time.monotonic() - t_start > timeout_sec:
            p.kill()
            stdout_tmp.close()
            emit(f"ERROR:Timed out after {int(timeout_sec)}s (model download or slow GPU?)")
            return 124
        line = p.stderr.readline()
        if line:
            s = line.strip()
            if s:
                last_err = s
                if "%" in s or "Downloading" in s:
                    emit(f"PROGRESS:Downloading weights… {s[-60:]}")
                elif "Loading" in s or "cfm" in s:
                    emit("STATE:PROCESSING")
        elif p.poll() is not None:
            break
        else:
            time.sleep(0.05)

    rc = p.wait()
    stdout_tmp.seek(0)
    out_text = stdout_tmp.read()
    stdout_tmp.close()
    child_proc[0] = None

    if rc != 0 or not proc_path.is_file():
        msg = last_err or (out_text.strip().splitlines()[-1] if out_text.strip() else "processing failed")
        emit(f"ERROR:{msg[:180]}")
        return rc or 1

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
