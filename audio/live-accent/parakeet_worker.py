#!/usr/bin/env python3
"""
Persistent Parakeet TDT 0.6B V3 (MLX) ASR worker.
Loads the model once on Apple Silicon MLX, then accepts JSON lines:
  {"wav": "/abs/path/to/clause.wav"}
and replies with JSON lines:
  {"ok": true, "text": "...", "ms": 84.2}
"""
import json
import sys
import time


def main():
    from parakeet_mlx import from_pretrained

    t0 = time.perf_counter()
    model = from_pretrained("mlx-community/parakeet-tdt-0.6b-v3")
    load_ms = round((time.perf_counter() - t0) * 1000.0, 1)
    sys.stdout.write(json.dumps({"ready": True, "loadMs": load_ms}) + "\n")
    sys.stdout.flush()

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            wav = req["wav"]
            ts = time.perf_counter()
            res = model.transcribe(wav)
            dt = round((time.perf_counter() - ts) * 1000.0, 1)
            text = (getattr(res, "text", None) or "").strip()
            sys.stdout.write(json.dumps({"ok": True, "text": text, "ms": dt}) + "\n")
        except Exception as exc:
            sys.stdout.write(json.dumps({"ok": False, "error": str(exc)}) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
