#!/usr/bin/env python3
"""Regression tests for Crisp Local DeepFilterNet3 streaming engine & FIFO latency/safety."""
import sys
import time
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import engine  # noqa: E402


class TestDeepFilterEngine(unittest.TestCase):
    def test_fifo_thread_isolated_copy_and_fast_reprime(self) -> None:
        fifo = engine.AudioFifo(channels=1, max_frames=4800, preroll_frames=1680, reprime_frames=720)
        # Initial preroll requires 1680 frames (35 ms @ 48 kHz)
        buf = np.full((840, 1), 0.5, dtype=np.float32)
        fifo.push(buf)
        # Mutating caller's shared buffer after push must NEVER corrupt queued FIFO samples
        buf.fill(-0.9)
        self.assertTrue(np.allclose(fifo.pop_nowait_padded(480), 0.0))
        self.assertEqual(fifo.underruns, 0)

        fifo.push(np.full((840, 1), 0.25, dtype=np.float32))
        out1 = fifo.pop_nowait_padded(840)
        # First 840 frames were pushed as 0.5 (with 128-sample fade-in)
        self.assertAlmostEqual(float(out1[400, 0]), 0.5, places=5)

        # Drain remaining 840 and trigger 1 underrun -> switches to fast 720-frame reprime!
        _ = fifo.pop_nowait_padded(840)
        _ = fifo.pop_nowait_padded(480)
        self.assertEqual(fifo.underruns, 1)

        # Pushing just 720 frames (15 ms) must immediately re-prime (instead of waiting 35 ms)
        fifo.push(np.full((720, 1), 0.4, dtype=np.float32))
        rec = fifo.pop_nowait_padded(480)
        self.assertAlmostEqual(float(rec[300, 0]), 0.4, places=5)

    def test_df3_steady_latency_and_finite_output(self) -> None:
        rng = np.random.default_rng(7)
        t = np.arange(engine.FRAME_LENGTH, dtype=np.float32) / float(engine.SAMPLE_RATE)
        tone = (0.15 * np.sin(2.0 * np.pi * 220.0 * t)).reshape(-1, 1)
        times_ms = []
        with engine.DeepFilter3Stream(channels=1, focus=True) as df:
            for _ in range(10):
                df.process_interleaved_frame(tone)
            for _ in range(60):
                noisy = tone + rng.normal(0.0, 0.01, size=tone.shape).astype(np.float32)
                t0 = time.perf_counter()
                out, _lsnr = df.process_interleaved_frame(noisy)
                times_ms.append((time.perf_counter() - t0) * 1000.0)
                self.assertEqual(out.shape, (engine.FRAME_LENGTH, 1))
                self.assertTrue(np.all(np.isfinite(out)))
        p95 = float(np.percentile(times_ms, 95))
        self.assertLess(p95, 3.0, f"DF3 p95 frame time too high: {p95:.2f} ms")

    def test_adaptive_agc_c1_soft_limiter_and_gain(self) -> None:
        agc = engine.AdaptiveAGC()
        t = np.arange(engine.FRAME_LENGTH, dtype=np.float32) / float(engine.SAMPLE_RATE)
        quiet = (0.006 * np.sin(2.0 * np.pi * 300.0 * t)).reshape(-1, 1)
        out = quiet
        for _ in range(80):
            out = agc.process(quiet, 10.0)
        self.assertGreater(float(np.sqrt(np.mean(out * out))), 0.04)
        self.assertLessEqual(float(np.max(np.abs(out))), 0.951)

        # Verify C1 continuity across frame boundary crossing 0.85 peak
        agc.reset()
        f1 = np.linspace(0.70, 0.849, engine.FRAME_LENGTH, dtype=np.float32).reshape(-1, 1)
        f2 = np.linspace(0.8495, 0.9995, engine.FRAME_LENGTH, dtype=np.float32).reshape(-1, 1)
        o1 = agc.process(f1, -5.0)
        o2 = agc.process(f2, -5.0)
        self.assertLess(abs(float(o2[0, 0] - o1[-1, 0])), 0.002)
        self.assertLessEqual(float(o2[-1, 0]), 0.951)

    def test_spectrum_meter_detects_1khz_band(self) -> None:
        meter = engine.SpectrumMeter()
        t = np.arange(engine.FRAME_LENGTH, dtype=np.float32) / float(engine.SAMPLE_RATE)
        tone = (0.5 * np.sin(2.0 * np.pi * 1000.0 * t)).reshape(-1, 1)
        bands = meter.bands(tone)
        self.assertEqual(len(bands), 16)
        peak_idx = int(np.argmax(bands))
        self.assertGreaterEqual(peak_idx, 6)
        self.assertLessEqual(peak_idx, 9)
        self.assertGreater(bands[peak_idx], 0.6)


if __name__ == "__main__":
    unittest.main()
