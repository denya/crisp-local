#!/usr/bin/env python3
"""
Crisp Local — Real-Time Streaming English Accent Improvement Engine (Apple Silicon MPS)
Powered by local Plachtaa/seed-vc (v1 XLSR/Whisper DiT + HiFT/BigVGAN, and v2 HuBERT-BSQ + AR/CFM + BigVGAN).
Zero cloud calls after initial model cache. Supports optional zero-overhead merged DiT LoRA adapters (--lora).
"""
import argparse
import contextlib
import json
import os
import signal
import sys
import time
import types
import warnings
from pathlib import Path

os.environ.setdefault("OMP_NUM_THREADS", "4")
os.environ.setdefault("TQDM_DISABLE", "1")
if sys.platform == "darwin":
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")

warnings.simplefilter("ignore")

ROOT = Path(__file__).resolve().parent
VENDOR = ROOT / ".vendor" / "seed-vc"
CACHE = ROOT / ".cache" / "hf"
os.environ.setdefault("HF_HOME", str(CACHE))
os.environ.setdefault("MPLCONFIGDIR", str(ROOT / ".cache" / "mpl"))

if not VENDOR.is_dir():
    sys.stderr.write(f"Missing Seed-VC checkout at {VENDOR}. Run audio/live-accent/setup.sh first.\n")
    sys.exit(1)

# Seed-VC v2 imports pydub only for optional MP3 export; stub if absent so v2 works without pydub/ffmpeg.
if "pydub" not in sys.modules:
    try:
        import pydub  # noqa: F401
    except ImportError:
        _pydub_stub = types.ModuleType("pydub")
        _pydub_stub.AudioSegment = None
        sys.modules["pydub"] = _pydub_stub

sys.path.insert(0, str(VENDOR))

import librosa
import numpy as np
import soundfile as sf
import torch
import torch.nn as nn
import torch.nn.functional as F
import torchaudio
import yaml


PRESETS = {
    "fast": {
        "arch": "v1",
        "repo": "Plachta/Seed-VC",
        "ckpt": "DiT_uvit_tat_xlsr_ema.pth",
        "cfg": "config_dit_mel_seed_uvit_xlsr_tiny.yml",
        "default_block_ms": 180.0,
        "default_steps": 4,
        "default_extra": 0.5,
        "default_extra_ce": 1.0,
    },
    "clarity": {
        "arch": "v1",
        "repo": "Plachta/Seed-VC",
        "ckpt": "DiT_seed_v2_uvit_whisper_small_wavenet_bigvgan_pruned.pth",
        "cfg": "config_dit_mel_seed_uvit_whisper_small_wavenet.yml",
        "default_block_ms": 360.0,
        "default_steps": 4,
        "default_extra": 0.5,
        "default_extra_ce": 1.0,
    },
    "v2-accent": {
        "arch": "v2",
        "cfg_rel": "configs/v2/vc_wrapper.yaml",
        "default_block_ms": 360.0,
        "default_steps": 4,
        "default_extra": 0.5,
        "default_extra_ce": 1.0,
    },
}


def _trim_at_pause(wav: np.ndarray, sr: int, max_sec: float, pad_silence_sec: float = 0.18) -> np.ndarray:
    """Trim a reference clip cleanly at a natural low-energy pause before max_sec
    (never slicing mid-word, which causes AR prefix artifacts) and append a short silence tail."""
    wav = wav.astype(np.float32, copy=False)
    # Trim leading silence
    win = max(1, int(sr * 0.02))
    if wav.size > win * 4:
        rms_all = np.sqrt(np.convolve(wav * wav, np.ones(win, dtype=np.float32) / win, mode="valid") + 1e-12)
        thresh = max(1e-4, float(np.max(rms_all)) * 0.05)
        nz = np.flatnonzero(rms_all > thresh)
        if nz.size > 0:
            start = max(0, int(nz[0]) - int(sr * 0.03))
            wav = wav[start:]
    max_n = int(sr * max_sec)
    if wav.size > max_n:
        # Search backward from max_sec down to 60% of max_sec for the quietest 40ms pause
        search_lo = int(max_n * 0.60)
        seg = wav[search_lo:max_n]
        pwin = max(1, int(sr * 0.04))
        if seg.size > pwin:
            energy = np.convolve(seg * seg, np.ones(pwin, dtype=np.float32) / pwin, mode="valid")
            cut = search_lo + int(np.argmin(energy)) + pwin // 2
            wav = wav[:cut]
        else:
            wav = wav[:max_n]
    # Gentle 15ms fade-out + clean silence tail
    fade = min(int(sr * 0.015), wav.size)
    if fade > 4:
        wav = wav.copy()
        wav[-fade:] *= np.linspace(1.0, 0.0, fade, dtype=np.float32)
    if pad_silence_sec > 0:
        wav = np.concatenate([wav, np.zeros(int(sr * pad_silence_sec), dtype=np.float32)])
    return wav


def _soft_normalize(wav: np.ndarray, target_rms: float = 0.09, max_peak: float = 0.85) -> np.ndarray:
    """Loudness-match output cleanly with a C1-smooth soft limiter (zero clipping)."""
    wav = wav.astype(np.float32, copy=False)
    rms = float(np.sqrt(np.mean(wav * wav) + 1e-12))
    if rms > 1e-5:
        wav = wav * (target_rms / rms)
    knee = np.float32(max_peak * 0.88)
    headroom = np.float32(max(0.05, max_peak - knee))
    ax = np.abs(wav)
    over = ax > knee
    if np.any(over):
        wav = wav.copy()
        wav[over] = np.sign(wav[over]) * (knee + headroom * np.tanh((ax[over] - knee) / headroom))
    return wav.astype(np.float32, copy=False)


def _spectrum_bands_16(x: np.ndarray, sr: int) -> list:
    if x.size < 64:
        return [0.0] * 16
    n = min(x.size, 1024)
    seg = x[-n:] * np.hanning(n).astype(np.float32)
    mag = np.abs(np.fft.rfft(seg)) / (n * 0.25)
    freqs = np.fft.rfftfreq(n, d=1.0 / sr)
    edges = np.geomspace(80.0, min(8000.0, sr * 0.48), 17)
    out = []
    for i in range(16):
        lo = int(np.searchsorted(freqs, edges[i], side="left"))
        hi = int(np.searchsorted(freqs, edges[i + 1], side="right"))
        if hi <= lo:
            hi = min(len(freqs), lo + 1)
        val = float(np.mean(mag[lo:hi])) if hi > lo else 0.0
        db = 20.0 * np.log10(val + 1e-6)
        out.append(round(float(max(0.0, min(1.0, (db + 55.0) / 50.0))), 3))
    return out


def pick_device():
    if torch.backends.mps.is_available():
        return torch.device("mps")
    if torch.cuda.is_available():
        return torch.device("cuda")
    return torch.device("cpu")


def sync_device(dev):
    if dev.type == "mps":
        torch.mps.synchronize()
    elif dev.type == "cuda":
        torch.cuda.synchronize()


def _get_submodule(root: nn.Module, path: str) -> nn.Module:
    cur = root
    for part in path.split("."):
        cur = getattr(cur, part)
    return cur


@torch.no_grad()
def apply_lora_checkpoint(estimator: nn.Module, lora_path: str, scale: float = 1.0) -> dict:
    """
    Load a Crisp Seed-VC DiT LoRA (.pt or .safetensors) and merge W += (alpha/r) * scale * (B @ A)
    directly into nn.Linear weights at startup so per-block runtime overhead is 0.0 ms.
    """
    path = Path(lora_path)
    if not path.is_file():
        raise FileNotFoundError(f"LoRA adapter file not found: {path}")

    if path.suffix.lower() == ".safetensors":
        from safetensors import safe_open

        weights = {}
        with safe_open(str(path), framework="pt", device="cpu") as f:
            st_meta = f.metadata() or {}
            for key in f.keys():
                if key.endswith(".lora_A"):
                    mod_name = key[: -len(".lora_A")]
                    weights.setdefault(mod_name, {})["lora_A"] = f.get_tensor(key)
                elif key.endswith(".lora_B"):
                    mod_name = key[: -len(".lora_B")]
                    weights.setdefault(mod_name, {})["lora_B"] = f.get_tensor(key)
        rank = int(st_meta.get("rank", 16))
        alpha = float(st_meta.get("alpha", 32.0))
        lora_preset = st_meta.get("preset", "")
    else:
        payload = torch.load(str(path), map_location="cpu", weights_only=False)
        if not isinstance(payload, dict) or "weights" not in payload:
            raise ValueError(f"Invalid LoRA checkpoint format: {path}")
        weights = payload["weights"]
        rank = int(payload["rank"])
        alpha = float(payload["alpha"])
        lora_preset = payload.get("preset", "")

    scaling = (alpha / max(1, rank)) * float(scale)
    merged_layers = 0
    for mod_name, pair in weights.items():
        mod = _get_submodule(estimator, mod_name)
        if not isinstance(mod, nn.Linear):
            raise TypeError(f"LoRA target {mod_name} is {type(mod).__name__}, expected nn.Linear")
        lora_a = pair["lora_A"].float()
        lora_b = pair["lora_B"].float()
        delta = (lora_b @ lora_a) * scaling
        if tuple(delta.shape) != tuple(mod.weight.shape):
            raise ValueError(
                f"LoRA shape mismatch at {mod_name}: adapter={tuple(delta.shape)} vs model={tuple(mod.weight.shape)} "
                f"(adapter preset={lora_preset!r})"
            )
        mod.weight.data.add_(delta.to(device=mod.weight.device, dtype=mod.weight.dtype))
        merged_layers += 1

    return {
        "path": str(path),
        "preset": lora_preset,
        "rank": rank,
        "alpha": alpha,
        "scale": float(scale),
        "mergedLayers": merged_layers,
    }


def load_engine(preset_name, device, fp16=True, lora_path=None, lora_scale=1.0, convert_style=False):
    prev_cwd = os.getcwd()
    os.chdir(VENDOR)
    try:
        with contextlib.redirect_stdout(sys.stderr):
            p = PRESETS[preset_name]
            if p["arch"] == "v2":
                eng = _load_engine_v2_impl(preset_name, device, fp16, convert_style=convert_style)
                estimator = eng["vc"].cfm.estimator
            else:
                eng = _load_engine_v1_impl(preset_name, device, fp16)
                estimator = eng["model"].cfm.estimator

            eng["lora"] = None
            if lora_path:
                t_lora = time.perf_counter()
                lora_info = apply_lora_checkpoint(estimator, lora_path, scale=lora_scale)
                lora_info["mergeMs"] = round((time.perf_counter() - t_lora) * 1000.0, 2)
                eng["lora"] = lora_info
            return eng
    finally:
        os.chdir(prev_cwd)


def _load_engine_v1_impl(preset_name, device, fp16=True):
    from hf_utils import load_custom_model_from_hf
    from modules.audio import mel_spectrogram
    from modules.campplus.DTDNN import CAMPPlus
    from modules.commons import build_model, load_checkpoint, recursive_munch

    p = PRESETS[preset_name]
    ckpt_path, cfg_path = load_custom_model_from_hf(p["repo"], p["ckpt"], p["cfg"])
    with open(cfg_path, "r") as f:
        config = yaml.safe_load(f)

    model_params = recursive_munch(config["model_params"])
    model_params.dit_type = "DiT"
    model = build_model(model_params, stage="DiT")
    hop_length = config["preprocess_params"]["spect_params"]["hop_length"]
    sr = config["preprocess_params"]["sr"]

    model, _, _, _ = load_checkpoint(
        model, None, ckpt_path, load_only_params=True, ignore_modules=[], is_distributed=False
    )
    for key in model:
        model[key].eval()
        model[key].to(device)
    model.cfm.estimator.setup_caches(max_batch_size=1, max_seq_length=8192)

    campplus_path = load_custom_model_from_hf("funasr/campplus", "campplus_cn_common.bin", config_filename=None)
    campplus = CAMPPlus(feat_dim=80, embedding_size=192)
    campplus.load_state_dict(torch.load(campplus_path, map_location="cpu"))
    campplus.eval().to(device)

    vocoder_type = model_params.vocoder.type
    if vocoder_type == "hifigan":
        from modules.hifigan.f0_predictor import ConvRNNF0Predictor
        from modules.hifigan.generator import HiFTGenerator

        hift_cfg = yaml.safe_load(open(VENDOR / "configs/hifigan.yml", "r"))
        hift = HiFTGenerator(**hift_cfg["hift"], f0_predictor=ConvRNNF0Predictor(**hift_cfg["f0_predictor"]))
        hift_path = load_custom_model_from_hf("FunAudioLLM/CosyVoice-300M", "hift.pt", None)
        hift.load_state_dict(torch.load(hift_path, map_location="cpu"))
        hift.eval().to(device)
        vocoder_fn = hift
    elif vocoder_type == "bigvgan":
        from modules.bigvgan import bigvgan

        bv = bigvgan.BigVGAN.from_pretrained(model_params.vocoder.name, use_cuda_kernel=False)
        bv.remove_weight_norm()
        vocoder_fn = bv.eval().to(device)
    else:
        raise ValueError(f"Unsupported vocoder: {vocoder_type}")

    tok_type = model_params.speech_tokenizer.type
    if tok_type == "whisper":
        from transformers import AutoFeatureExtractor, WhisperModel

        wname = model_params.speech_tokenizer.name
        wmodel = WhisperModel.from_pretrained(wname, torch_dtype=torch.float16).to(device)
        del wmodel.decoder
        wmodel.eval()
        wfe = AutoFeatureExtractor.from_pretrained(wname)

        @torch.no_grad()
        def semantic_fn(waves_16k):
            inp = wfe([waves_16k.squeeze(0).cpu().numpy()], sampling_rate=16000, return_tensors="pt", return_attention_mask=True)
            feats = wmodel._mask_input_features(inp.input_features, attention_mask=inp.attention_mask).to(device)
            out = wmodel.encoder(feats.to(wmodel.encoder.dtype), return_dict=True)
            s = out.last_hidden_state.to(torch.float32)
            return s[:, : waves_16k.size(-1) // 320 + 1]

    elif tok_type == "xlsr":
        from transformers import Wav2Vec2FeatureExtractor, Wav2Vec2Model

        mname = model_params.speech_tokenizer.name
        out_layer = model_params.speech_tokenizer.output_layer
        fe = Wav2Vec2FeatureExtractor.from_pretrained(mname)
        w2v = Wav2Vec2Model.from_pretrained(mname)
        w2v.encoder.layers = w2v.encoder.layers[:out_layer]
        w2v = w2v.to(device).eval().half()

        @torch.no_grad()
        def semantic_fn(waves_16k):
            # Normalize directly on MPS (matches Wav2Vec2FeatureExtractor zero-mean unit-var)
            # without MPS->CPU->NumPy->MPS round-trips on every streaming block.
            mean = waves_16k.mean(dim=-1, keepdim=True)
            var = waves_16k.var(dim=-1, keepdim=True, unbiased=False)
            normed = ((waves_16k - mean) / torch.sqrt(var + 1e-7)).half()
            out = w2v(normed)
            return out.last_hidden_state.float()

    else:
        raise ValueError(f"Unsupported speech tokenizer: {tok_type}")

    mel_fn_args = {
        "n_fft": config["preprocess_params"]["spect_params"]["n_fft"],
        "win_size": config["preprocess_params"]["spect_params"]["win_length"],
        "hop_size": hop_length,
        "num_mels": config["preprocess_params"]["spect_params"]["n_mels"],
        "sampling_rate": sr,
        "fmin": config["preprocess_params"]["spect_params"].get("fmin", 0),
        "fmax": None if config["preprocess_params"]["spect_params"].get("fmax", "None") == "None" else 8000,
        "center": False,
    }
    to_mel = lambda x: mel_spectrogram(x, **mel_fn_args)
    return {
        "arch": "v1",
        "model": model,
        "semantic_fn": semantic_fn,
        "vocoder_fn": vocoder_fn,
        "campplus": campplus,
        "to_mel": to_mel,
        "sr": sr,
        "hop": hop_length,
        "device": device,
        "fp16": fp16 and device.type in ("mps", "cuda"),
    }


def _load_engine_v2_impl(preset_name, device, fp16=True, convert_style=False):
    from hydra.utils import instantiate
    from omegaconf import DictConfig

    p = PRESETS[preset_name]
    cfg = DictConfig(yaml.safe_load(open(VENDOR / p["cfg_rel"], "r")))
    vc = instantiate(cfg)
    vc.load_checkpoints()
    vc.to(device)
    vc.eval()

    use_fp16 = fp16 and device.type in ("mps", "cuda")
    dtype = torch.float16 if use_fp16 else torch.float32
    if convert_style:
        vc.setup_ar_caches(max_batch_size=1, max_seq_len=4096, dtype=dtype, device=device)

    return {
        "arch": "v2",
        "vc": vc,
        "sr": int(vc.sr),
        "hop": int(vc.hop_size),
        "device": device,
        "fp16": use_fp16,
        "dtype": dtype,
        "convert_style": bool(convert_style),
    }


class StreamingAccentConverter:
    """Real-time SOLA streaming accent converter for Seed-VC v1 presets (fast, clarity)."""

    def __init__(
        self,
        eng,
        ref_wav_path,
        block_time=0.18,
        crossfade_time=0.03,
        extra_time=0.5,
        extra_time_ce=1.0,
        extra_time_right=0.02,
        diffusion_steps=4,
        cfg_rate=0.7,
        max_prompt_sec=3.0,
        silence_db=-60.0,
        voice_preserve=0.80,
    ):
        self.eng = eng
        self.device = eng["device"]
        self.sr = eng["sr"]
        self.hop = eng["hop"]
        self.diffusion_steps = diffusion_steps
        self.cfg_rate = cfg_rate
        self.silence_rms = 10.0 ** (silence_db / 20.0)
        self.voice_preserve = max(0.0, min(1.0, float(voice_preserve)))
        self._caller_style = None
        self._caller_active_blocks = 0

        # Frame geometry aligned to 20ms semantic frames (50 Hz -> 320 samples @ 16kHz)
        self.zc = self.sr // 50
        self.block_frame = int(round(block_time * self.sr / self.zc)) * self.zc
        self.block_frame_16k = 320 * (self.block_frame // self.zc)
        self.crossfade_frame = int(round(crossfade_time * self.sr / self.zc)) * self.zc
        self.sola_buffer_frame = min(self.crossfade_frame, 4 * self.zc)
        self.sola_search_frame = self.zc
        self.extra_frame = int(round(extra_time * self.sr / self.zc)) * self.zc
        self.extra_frame_ce = int(round(extra_time_ce * self.sr / self.zc)) * self.zc
        self.extra_frame_right = int(round(extra_time_right * self.sr / self.zc)) * self.zc

        self.input_len = self.extra_frame_ce + self.crossfade_frame + self.sola_search_frame + self.block_frame + self.extra_frame_right
        self.input_len_16k = 320 * (self.input_len // self.zc)
        self.ce_dit_diff_frames = (self.extra_frame_ce - self.extra_frame) // self.zc
        self.return_frames = (self.block_frame + self.sola_buffer_frame + self.sola_search_frame) // self.zc
        self.skip_head_frames = self.extra_frame_ce // self.zc
        self.skip_tail_frames = self.extra_frame_right // self.zc

        self.ring_16k = torch.zeros(self.input_len_16k, dtype=torch.float32, device=self.device)
        self._ring_shift = torch.empty(self.input_len_16k - self.block_frame_16k, dtype=torch.float32, device=self.device)
        self.sola_buffer = torch.zeros(self.sola_buffer_frame, dtype=torch.float32, device=self.device)
        self._sola_ones = torch.ones(1, 1, self.sola_buffer_frame, device=self.device)
        self._silence_wav = torch.zeros(self.block_frame + self.sola_buffer_frame + self.sola_search_frame, device=self.device)
        self.fade_in = torch.sin(0.5 * np.pi * torch.linspace(0.0, 1.0, self.sola_buffer_frame, device=self.device)) ** 2
        self.fade_out = 1.0 - self.fade_in

        # Precompute target accent reference conditioning + constant sequence lengths once
        ref_np, _ = librosa.load(str(ref_wav_path), sr=self.sr, mono=True)
        ref_np = ref_np[: int(self.sr * max_prompt_sec)].astype(np.float32)
        ref_t = torch.from_numpy(ref_np).to(self.device)
        ref_16k = torchaudio.functional.resample(ref_t, self.sr, 16000)
        with torch.no_grad():
            s_ref = eng["semantic_fn"](ref_16k.unsqueeze(0))
            fbank = torchaudio.compliance.kaldi.fbank(ref_16k.unsqueeze(0), num_mel_bins=80, dither=0, sample_frequency=16000)
            fbank = fbank - fbank.mean(dim=0, keepdim=True)
            self.style2 = eng["campplus"](fbank.unsqueeze(0))
            self._style2_norm = self.style2.norm(dim=-1, keepdim=True)
            self._style2_unit = F.normalize(self.style2, dim=-1)
            # Pre-warm CAMPPlus with the exact live caller tail length (1.0s = 16000 samples)
            # so Metal/MPS kernels never compile mid-call and cause a real-time deadline miss.
            if self.voice_preserve > 0.0:
                warm_tail = torch.zeros(1, min(self.input_len_16k, 16000), dtype=torch.float32, device=self.device)
                warm_fb = torchaudio.compliance.kaldi.fbank(warm_tail, num_mel_bins=80, dither=0, sample_frequency=16000)
                _ = eng["campplus"]((warm_fb - warm_fb.mean(dim=0, keepdim=True)).unsqueeze(0))
            self.mel2 = eng["to_mel"](ref_t.unsqueeze(0))
            t2_len = torch.LongTensor([self.mel2.size(2)]).to(self.device)
            self.prompt_cond = eng["model"].length_regulator(s_ref, ylens=t2_len, n_quantizers=3, f0=None)[0]

        total_frames = self.skip_head_frames + self.return_frames + self.skip_tail_frames - self.ce_dit_diff_frames
        target_mel_frames = int(total_frames / 50.0 * self.sr // self.hop)
        self._target_len = torch.LongTensor([target_mel_frames]).to(self.device)
        self._cat_len = torch.LongTensor([self.prompt_cond.size(1) + target_mel_frames]).to(self.device)
        self.hang_blocks = 0

    @torch.no_grad()
    def set_voice_ref_waveform(self, wav_16k_np, max_sec: float = 6.0):
        """Update the CFM zero-shot speaker prompt dynamically from a 16 kHz mono waveform."""
        voice_16k_np = _trim_at_pause(wav_16k_np, 16000, max_sec=max_sec, pad_silence_sec=0.0)
        voice_16k_np = _soft_normalize(voice_16k_np, target_rms=0.09, max_peak=0.85)
        voice_16k = torch.from_numpy(voice_16k_np).unsqueeze(0).to(self.device)
        voice_sr = torchaudio.functional.resample(voice_16k, 16000, self.sr)
        self.ref_mel = self.vc.mel_fn(voice_sr)
        self.ref_mel_len = self.ref_mel.size(2)
        with torch.autocast(device_type=self.device.type, dtype=self.dtype):
            voice_wide = self.vc._process_content_features(voice_16k, is_narrow=False)
            self.ref_style = self.vc.compute_style(voice_16k)
            ref_f = self.ref_style.float()
            self._ref_style_norm = ref_f.norm(dim=-1, keepdim=True)
            self._ref_style_unit = F.normalize(ref_f, dim=-1)
            self.prompt_cond, _ = self.vc.cfm_length_regulator(
                voice_wide, ylens=torch.LongTensor([self.ref_mel_len]).to(self.device)
            )

    @property
    def block_ms(self):
        return 1000.0 * self.block_frame / self.sr

    @property
    def algorithmic_latency_ms(self):
        return 1000.0 * (self.block_frame + self.sola_buffer_frame + self.extra_frame_right) / self.sr

    @torch.no_grad()
    def process_block(self, block_16k_np):
        """Process exactly self.block_frame_16k samples at 16 kHz -> returns self.block_frame samples at self.sr."""
        t0 = time.perf_counter()
        rms = float(np.sqrt(float(np.dot(block_16k_np, block_16k_np)) / block_16k_np.size)) if block_16k_np.size else 0.0
        chunk_t = torch.from_numpy(block_16k_np.astype(np.float32, copy=False)).to(self.device)
        self._ring_shift.copy_(self.ring_16k[self.block_frame_16k :])
        self.ring_16k[: -self.block_frame_16k].copy_(self._ring_shift)
        self.ring_16k[-self.block_frame_16k :].copy_(chunk_t)

        active = rms >= self.silence_rms
        if active:
            self.hang_blocks = 2
        elif self.hang_blocks > 0:
            self.hang_blocks -= 1
            active = True

        if not active:
            infer_wav = self._silence_wav
        else:
            eng = self.eng
            style_cond = self.style2
            if self.voice_preserve > 0.0:
                self._caller_active_blocks += 1
                # Lock caller timbre quickly on blocks 3/7/12, then refresh sparsely (~every 40 blocks)
                if self._caller_active_blocks in (3, 7, 12) or (self._caller_active_blocks > 12 and self._caller_active_blocks % 40 == 0):
                    try:
                        tail_16k = self.ring_16k[-min(self.ring_16k.numel(), 16000) :]
                        if float(torch.sqrt(torch.mean(tail_16k * tail_16k))) >= self.silence_rms:
                            fb = torchaudio.compliance.kaldi.fbank(tail_16k.unsqueeze(0), num_mel_bins=80, dither=0, sample_frequency=16000)
                            fb = fb - fb.mean(dim=0, keepdim=True)
                            emb = eng["campplus"](fb.unsqueeze(0))
                            if self._caller_style is None:
                                self._caller_style = emb
                            else:
                                self._caller_style = 0.75 * self._caller_style + 0.25 * emb
                    except Exception:
                        pass
                if self._caller_style is not None:
                    w = self.voice_preserve
                    blended = w * F.normalize(self._caller_style, dim=-1) + (1.0 - w) * self._style2_unit
                    style_cond = F.normalize(blended, dim=-1) * self._style2_norm
            s_alt = eng["semantic_fn"](self.ring_16k.unsqueeze(0))
            s_alt = s_alt[:, self.ce_dit_diff_frames :]
            cond = eng["model"].length_regulator(s_alt, ylens=self._target_len, n_quantizers=3, f0=None)[0]
            cat_cond = torch.cat([self.prompt_cond, cond], dim=1)
            cat_len = self._cat_len if cat_cond.size(1) == int(self._cat_len.item()) else torch.LongTensor([cat_cond.size(1)]).to(self.device)
            dtype = torch.float16 if eng["fp16"] else torch.float32
            with torch.autocast(device_type=self.device.type, dtype=dtype):
                vc_mel = eng["model"].cfm.inference(
                    cat_cond,
                    cat_len,
                    self.mel2,
                    style_cond,
                    None,
                    n_timesteps=self.diffusion_steps,
                    inference_cfg_rate=self.cfg_rate,
                )
                vc_mel = vc_mel[:, :, self.mel2.size(-1) :]
                vc_wave = eng["vocoder_fn"](vc_mel).squeeze()
            out_len = self.return_frames * self.sr // 50
            tail_len = self.skip_tail_frames * self.sr // 50
            if tail_len > 0:
                infer_wav = vc_wave[-out_len - tail_len : -tail_len].float()
            else:
                infer_wav = vc_wave[-out_len:].float()
            need = self.block_frame + self.sola_buffer_frame + self.sola_search_frame
            if infer_wav.numel() < need:
                infer_wav = F.pad(infer_wav, (0, need - infer_wav.numel()))

        # SOLA phase-aligned overlap-add crossfade
        conv_in = infer_wav[None, None, : self.sola_buffer_frame + self.sola_search_frame]
        cor_nom = F.conv1d(conv_in, self.sola_buffer[None, None, :])
        cor_den = torch.sqrt(F.conv1d(conv_in * conv_in, self._sola_ones) + 1e-8)
        score = cor_nom[0, 0] / cor_den[0, 0]
        if score.numel() > 1:
            _, idx = torch.max(score, dim=0)
            offset = int(idx.item())
        else:
            offset = 0

        aligned = infer_wav[offset:].clone()
        aligned[: self.sola_buffer_frame] *= self.fade_in
        aligned[: self.sola_buffer_frame] += self.sola_buffer * self.fade_out
        self.sola_buffer.copy_(aligned[self.block_frame : self.block_frame + self.sola_buffer_frame])
        out_np = aligned[: self.block_frame].clamp(-1.0, 1.0).cpu().numpy()
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return out_np, elapsed_ms, active


class StreamingAccentConverterV2:
    """
    Seed-VC v2 Accent Converter (HuBERT-large BSQ-2048/BSQ-32 + v2 CFM DiT + BigVGAN).
    - Default (convert_style=False): real-time SOLA streaming using discrete BSQ-2048 content bottleneck.
    - convert_style=True: AR + CFM prosody/accent conversion (clause/utterance-level, higher latency).
    """

    def __init__(
        self,
        eng,
        ref_wav_path,
        block_time=0.36,
        crossfade_time=0.04,
        extra_time=0.5,
        extra_time_ce=1.0,
        extra_time_right=0.02,
        diffusion_steps=4,
        cfg_rate=0.7,
        intelligibility_cfg_rate=0.0,
        max_prompt_sec=3.0,
        silence_db=-60.0,
        convert_style=False,
        top_p=0.85,
        temperature=0.60,
        repetition_penalty=1.05,
        voice_preserve=0.80,
        voice_ref_wav_path=None,
    ):
        self.eng = eng
        self.vc = eng["vc"]
        self.device = eng["device"]
        self.dtype = eng["dtype"]
        self.sr = eng["sr"]
        self.hop = eng["hop"]
        self.diffusion_steps = diffusion_steps
        self.cfg_rates = [float(intelligibility_cfg_rate), float(cfg_rate)]
        self.convert_style = bool(convert_style)
        self.top_p = float(top_p)
        self.temperature = float(temperature)
        self.repetition_penalty = float(repetition_penalty)
        self.silence_rms = 10.0 ** (silence_db / 20.0)
        self.voice_preserve = max(0.0, min(1.0, float(voice_preserve)))
        self._caller_style = None
        self._caller_active_blocks = 0

        # Frame geometry aligned to 20ms HuBERT-BSQ frames (50 Hz -> 320 samples @ 16kHz)
        self.zc = self.sr // 50
        self.block_frame = int(round(block_time * self.sr / self.zc)) * self.zc
        self.block_frame_16k = 320 * (self.block_frame // self.zc)
        self.crossfade_frame = int(round(crossfade_time * self.sr / self.zc)) * self.zc
        self.sola_buffer_frame = min(self.crossfade_frame, 4 * self.zc)
        self.sola_search_frame = self.zc
        self.extra_frame = int(round(extra_time * self.sr / self.zc)) * self.zc
        self.extra_frame_ce = int(round(extra_time_ce * self.sr / self.zc)) * self.zc
        self.extra_frame_right = int(round(extra_time_right * self.sr / self.zc)) * self.zc

        self.input_len = self.extra_frame_ce + self.crossfade_frame + self.sola_search_frame + self.block_frame + self.extra_frame_right
        self.input_len_16k = 320 * (self.input_len // self.zc)
        self.ce_dit_diff_frames = (self.extra_frame_ce - self.extra_frame) // self.zc
        self.return_frames = (self.block_frame + self.sola_buffer_frame + self.sola_search_frame) // self.zc
        self.skip_head_frames = self.extra_frame_ce // self.zc
        self.skip_tail_frames = self.extra_frame_right // self.zc

        self.ring_16k = torch.zeros(self.input_len_16k, dtype=torch.float32, device=self.device)
        self._ring_shift = torch.empty(self.input_len_16k - self.block_frame_16k, dtype=torch.float32, device=self.device)
        self.sola_buffer = torch.zeros(self.sola_buffer_frame, dtype=torch.float32, device=self.device)
        self._sola_ones = torch.ones(1, 1, self.sola_buffer_frame, device=self.device)
        self._silence_wav = torch.zeros(self.block_frame + self.sola_buffer_frame + self.sola_search_frame, device=self.device)
        self.fade_in = torch.sin(0.5 * np.pi * torch.linspace(0.0, 1.0, self.sola_buffer_frame, device=self.device)) ** 2
        self.fade_out = 1.0 - self.fade_in

        # Precompute target accent prompt (AR) and speaker voice prompt (CFM)
        # When voice_ref_wav_path is provided, AR transfers the accent/prosody from ref_wav_path
        # while CFM clones the speaker timbre strictly from voice_ref_wav_path!
        accent_np, _ = librosa.load(str(ref_wav_path), sr=self.sr, mono=True)
        accent_np = _trim_at_pause(accent_np, self.sr, max_sec=max(max_prompt_sec, 4.5), pad_silence_sec=0.0)
        accent_t = torch.from_numpy(accent_np).unsqueeze(0).to(self.device)
        accent_16k = torchaudio.functional.resample(accent_t, self.sr, 16000)

        vpath = voice_ref_wav_path if (voice_ref_wav_path and Path(voice_ref_wav_path).is_file()) else ref_wav_path
        voice_np, _ = librosa.load(str(vpath), sr=self.sr, mono=True)
        # Give CFM up to 8s of the speaker's own voice for high-fidelity voice cloning
        voice_max = 8.0 if (voice_ref_wav_path and Path(voice_ref_wav_path).is_file()) else max_prompt_sec
        voice_np = _trim_at_pause(voice_np, self.sr, max_sec=voice_max, pad_silence_sec=0.0)
        voice_np = _soft_normalize(voice_np, target_rms=0.09, max_peak=0.85)
        voice_t = torch.from_numpy(voice_np).unsqueeze(0).to(self.device)
        voice_16k = torchaudio.functional.resample(voice_t, self.sr, 16000)

        with torch.no_grad():
            self.ref_mel = self.vc.mel_fn(voice_t)
            self.ref_mel_len = self.ref_mel.size(2)
            with torch.autocast(device_type=self.device.type, dtype=self.dtype):
                voice_wide = self.vc._process_content_features(voice_16k, is_narrow=False)
                self.ref_wide = self.vc._process_content_features(accent_16k, is_narrow=False)
                self.ref_style = self.vc.compute_style(voice_16k)
                ref_f = self.ref_style.float()
                self._ref_style_norm = ref_f.norm(dim=-1, keepdim=True)
                self._ref_style_unit = F.normalize(ref_f, dim=-1)
                if self.voice_preserve > 0.0:
                    warm_tail = torch.zeros(1, min(self.input_len_16k, 16000), dtype=torch.float32, device=self.device)
                    _ = self.vc.compute_style(warm_tail)
                self.prompt_cond, _ = self.vc.cfm_length_regulator(
                    voice_wide, ylens=torch.LongTensor([self.ref_mel_len]).to(self.device)
                )
                if self.convert_style:
                    ref_narrow = self.vc._process_content_features(accent_16k, is_narrow=True)
                    self.tgt_narrow_reduced, _ = self.vc.duration_reduction_func(ref_narrow[0], 1)
                else:
                    self.tgt_narrow_reduced = None

        total_frames = self.skip_head_frames + self.return_frames + self.skip_tail_frames - self.ce_dit_diff_frames
        target_mel_frames = int(total_frames / 50.0 * self.sr // self.hop)
        self._target_len = torch.LongTensor([target_mel_frames]).to(self.device)
        self._cat_len = torch.LongTensor([self.prompt_cond.size(1) + target_mel_frames]).to(self.device)
        self.hang_blocks = 0

    @torch.no_grad()
    def set_voice_ref_waveform(self, wav_16k_np, max_sec: float = 6.0):
        """Update the CFM zero-shot speaker prompt dynamically from a 16 kHz mono waveform."""
        voice_16k_np = _trim_at_pause(wav_16k_np, 16000, max_sec=max_sec, pad_silence_sec=0.0)
        voice_16k_np = _soft_normalize(voice_16k_np, target_rms=0.09, max_peak=0.85)
        voice_16k = torch.from_numpy(voice_16k_np).unsqueeze(0).to(self.device)
        voice_sr = torchaudio.functional.resample(voice_16k, 16000, self.sr)
        self.ref_mel = self.vc.mel_fn(voice_sr)
        self.ref_mel_len = self.ref_mel.size(2)
        with torch.autocast(device_type=self.device.type, dtype=self.dtype):
            voice_wide = self.vc._process_content_features(voice_16k, is_narrow=False)
            self.ref_style = self.vc.compute_style(voice_16k)
            ref_f = self.ref_style.float()
            self._ref_style_norm = ref_f.norm(dim=-1, keepdim=True)
            self._ref_style_unit = F.normalize(ref_f, dim=-1)
            self.prompt_cond, _ = self.vc.cfm_length_regulator(
                voice_wide, ylens=torch.LongTensor([self.ref_mel_len]).to(self.device)
            )

    @property
    def block_ms(self):
        return 1000.0 * self.block_frame / self.sr

    @property
    def algorithmic_latency_ms(self):
        return 1000.0 * (self.block_frame + self.sola_buffer_frame + self.extra_frame_right) / self.sr

    @torch.no_grad()
    def process_block(self, block_16k_np):
        """Real-time SOLA streaming block for v2 CFM-only mode (convert_style=False)."""
        t0 = time.perf_counter()
        rms = float(np.sqrt(float(np.dot(block_16k_np, block_16k_np)) / block_16k_np.size)) if block_16k_np.size else 0.0
        chunk_t = torch.from_numpy(block_16k_np.astype(np.float32, copy=False)).to(self.device)
        self._ring_shift.copy_(self.ring_16k[self.block_frame_16k :])
        self.ring_16k[: -self.block_frame_16k].copy_(self._ring_shift)
        self.ring_16k[-self.block_frame_16k :].copy_(chunk_t)

        active = rms >= self.silence_rms
        if active:
            self.hang_blocks = 2
        elif self.hang_blocks > 0:
            self.hang_blocks -= 1
            active = True

        if not active:
            infer_wav = self._silence_wav
        else:
            style_cond = self.ref_style
            if self.voice_preserve > 0.0:
                self._caller_active_blocks += 1
                if self._caller_active_blocks in (2, 6, 11) or (self._caller_active_blocks > 11 and self._caller_active_blocks % 35 == 0):
                    try:
                        tail_16k = self.ring_16k[-min(self.ring_16k.numel(), 16000) :]
                        if float(torch.sqrt(torch.mean(tail_16k * tail_16k))) >= self.silence_rms:
                            with torch.autocast(device_type=self.device.type, dtype=self.dtype):
                                emb = self.vc.compute_style(tail_16k.unsqueeze(0))
                            if self._caller_style is None:
                                self._caller_style = emb.float()
                            else:
                                self._caller_style = 0.75 * self._caller_style + 0.25 * emb.float()
                    except Exception:
                        pass
                if self._caller_style is not None:
                    w = self.voice_preserve
                    blended = w * F.normalize(self._caller_style, dim=-1) + (1.0 - w) * self._ref_style_unit
                    style_cond = (F.normalize(blended, dim=-1) * self._ref_style_norm).to(self.ref_style.dtype)
            with torch.autocast(device_type=self.device.type, dtype=self.dtype):
                wide = self.vc._process_content_features(self.ring_16k.unsqueeze(0), is_narrow=False)
                wide = wide[:, self.ce_dit_diff_frames :]
                cond, _ = self.vc.cfm_length_regulator(wide, ylens=self._target_len)
                cat_cond = torch.cat([self.prompt_cond, cond], dim=1)
                cat_len = self._cat_len if cat_cond.size(1) == int(self._cat_len.item()) else torch.LongTensor([cat_cond.size(1)]).to(self.device)
                vc_mel = self.vc.cfm.inference(
                    cat_cond,
                    cat_len,
                    self.ref_mel,
                    style_cond,
                    self.diffusion_steps,
                    inference_cfg_rate=self.cfg_rates,
                )
            vc_mel = vc_mel[:, :, self.ref_mel_len :]
            vc_wave = self.vc.vocoder(vc_mel.float()).squeeze()

            out_len = self.return_frames * self.sr // 50
            tail_len = self.skip_tail_frames * self.sr // 50
            if tail_len > 0:
                infer_wav = vc_wave[-out_len - tail_len : -tail_len].float()
            else:
                infer_wav = vc_wave[-out_len:].float()
            need = self.block_frame + self.sola_buffer_frame + self.sola_search_frame
            if infer_wav.numel() < need:
                infer_wav = F.pad(infer_wav, (0, need - infer_wav.numel()))

        conv_in = infer_wav[None, None, : self.sola_buffer_frame + self.sola_search_frame]
        cor_nom = F.conv1d(conv_in, self.sola_buffer[None, None, :])
        cor_den = torch.sqrt(F.conv1d(conv_in * conv_in, self._sola_ones) + 1e-8)
        score = cor_nom[0, 0] / cor_den[0, 0]
        if score.numel() > 1:
            _, idx = torch.max(score, dim=0)
            offset = int(idx.item())
        else:
            offset = 0

        aligned = infer_wav[offset:].clone()
        aligned[: self.sola_buffer_frame] *= self.fade_in
        aligned[: self.sola_buffer_frame] += self.sola_buffer * self.fade_out
        self.sola_buffer.copy_(aligned[self.block_frame : self.block_frame + self.sola_buffer_frame])
        out_np = aligned[: self.block_frame].clamp(-1.0, 1.0).cpu().numpy()
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return out_np, elapsed_ms, active

    @torch.no_grad()
    def clone_utterance(self, wav_16k_np):
        """
        Single-pass Seed-VC v2 CFM + BigVGAN zero-shot voice cloning of a clean
        target-accent speech utterance strictly onto the enrolled speaker voice.
        Zero chunk seams, zero AR hallucinations.
        """
        t0 = time.perf_counter()
        wav_16k_t = torch.from_numpy(wav_16k_np.astype(np.float32, copy=False)).unsqueeze(0).to(self.device)
        src_mel_len = max(1, int(round(len(wav_16k_np) / 16000.0 * self.sr / self.hop)))
        with torch.autocast(device_type=self.device.type, dtype=self.dtype):
            src_wide = self.vc._process_content_features(wav_16k_t, is_narrow=False)
            cond, _ = self.vc.cfm_length_regulator(src_wide, ylens=torch.LongTensor([src_mel_len]).to(self.device))
            cat_cond = torch.cat([self.prompt_cond, cond], dim=1)
            cfg_rates = [max(self.cfg_rates[0], 0.5), self.cfg_rates[1]]
            vc_mel = self.vc.cfm.inference(
                cat_cond,
                torch.LongTensor([cat_cond.size(1)]).to(self.device),
                self.ref_mel,
                self.ref_style,
                self.diffusion_steps,
                inference_cfg_rate=cfg_rates,
            )
        vc_mel = vc_mel[:, :, self.ref_mel_len :]
        vc_wave = self.vc.vocoder(vc_mel.float()).squeeze().clamp(-1.0, 1.0).cpu().numpy()
        vc_wave = _soft_normalize(vc_wave, target_rms=0.09, max_peak=0.85)
        sync_device(self.device)
        total_ms = (time.perf_counter() - t0) * 1000.0
        return vc_wave, {"totalMs": round(total_ms, 1)}


def make_converter(eng, args):
    if eng["arch"] == "v2":
        return StreamingAccentConverterV2(
            eng,
            args.ref,
            block_time=args.block_ms / 1000.0,
            extra_time=args.extra_time,
            extra_time_ce=args.extra_ce,
            diffusion_steps=args.steps,
            cfg_rate=args.cfg,
            intelligibility_cfg_rate=args.intelligibility_cfg,
            voice_preserve=args.voice_preserve,
            voice_ref_wav_path=getattr(args, "voice_ref", None),
        )
    return StreamingAccentConverter(
        eng,
        args.ref,
        block_time=args.block_ms / 1000.0,
        extra_time=args.extra_time,
        extra_time_ce=args.extra_ce,
        diffusion_steps=args.steps,
        cfg_rate=args.cfg,
        voice_preserve=args.voice_preserve,
    )


def cmd_benchmark(args):
    device = pick_device()
    t_load = time.perf_counter()
    eng = load_engine(
        args.preset,
        device,
        fp16=not args.fp32,
        lora_path=args.lora,
        lora_scale=args.lora_scale,
    )
    load_sec = time.perf_counter() - t_load
    conv = make_converter(eng, args)

    wav16, _ = librosa.load(args.input, sr=16000, mono=True)
    if len(wav16) == 0:
        print(json.dumps({"ok": False, "error": "Input WAV is empty"}, indent=2))
        return 1
    # Auto-normalize quiet microphone recordings (e.g. -46 dBFS VoiceInk clips) to -20 dBFS
    # so the silence gate never chops speech into dropouts.
    in_rms = float(np.sqrt(np.mean(wav16 * wav16) + 1e-12))
    in_peak = float(np.max(np.abs(wav16)) + 1e-12)
    if in_rms < 0.05 and in_peak > 1e-4:
        gain = min(0.08 / in_rms, 0.85 / in_peak)
        wav16 = (wav16 * gain).astype(np.float32)

    # Single-pass pure CFM voice-cloning mode (--clone-utterance)
    if eng["arch"] == "v2" and getattr(args, "clone_utterance", False):
        warm_16k = np.random.default_rng(0).standard_normal(int(0.5 * 16000)).astype(np.float32) * 0.05
        conv.clone_utterance(warm_16k)
        full_out, stats = conv.clone_utterance(wav16)
        if args.output:
            sf.write(args.output, full_out, conv.sr, subtype="PCM_16")
        audio_ms = 1000.0 * len(wav16) / 16000.0
        result = {
            "ok": len(full_out) > 0,
            "device": str(device),
            "preset": args.preset,
            "mode": "v2-cfm-clone",
            "sampleRate": conv.sr,
            "loadSeconds": round(load_sec, 2),
            "steps": args.steps,
            "inputDurationMs": round(audio_ms, 1),
            "outputDurationMs": round(1000.0 * len(full_out) / conv.sr, 1),
            "totalInferMs": stats["totalMs"],
            "rtf": round(stats["totalMs"] / max(1.0, audio_ms), 3),
            "outputWav": args.output,
        }
        print(json.dumps(result, indent=2))
        return 0 if result["ok"] else 1

    # Warm-up 2 chunks so Metal/MPS kernels are compiled before timing
    warm = np.random.default_rng(0).standard_normal(conv.block_frame_16k).astype(np.float32) * 0.05
    for _ in range(2):
        conv.process_block(warm)
    conv.ring_16k.zero_()
    conv.sola_buffer.zero_()
    conv.hang_blocks = 0
    conv._caller_style = None
    conv._caller_active_blocks = 0

    b16 = conv.block_frame_16k
    pad = (b16 - (len(wav16) % b16)) % b16
    if pad:
        wav16 = np.pad(wav16, (0, pad))

    outs = []
    active_times = []
    all_times = []
    for pos in range(0, len(wav16), b16):
        out_chunk, ms, active = conv.process_block(wav16[pos : pos + b16])
        outs.append(out_chunk)
        all_times.append(ms)
        if active:
            active_times.append(ms)

    full_out = np.concatenate(outs) if outs else np.zeros(0, dtype=np.float32)
    if full_out.size > 0:
        full_out = _soft_normalize(full_out, target_rms=0.09, max_peak=0.85)
    if args.output:
        sf.write(args.output, full_out, conv.sr, subtype="PCM_16")

    timings = active_times if active_times else all_times
    mean_ms = float(np.mean(timings)) if timings else 0.0
    p95_ms = float(np.percentile(timings, 95)) if timings else 0.0
    max_ms = float(np.max(timings)) if timings else 0.0
    e2e_ms = conv.algorithmic_latency_ms + mean_ms
    result = {
        "ok": len(full_out) > 0,
        "device": str(device),
        "preset": args.preset,
        "sampleRate": conv.sr,
        "loadSeconds": round(load_sec, 2),
        "steps": args.steps,
        "blockMs": round(conv.block_ms, 1),
        "algorithmicLatencyMs": round(conv.algorithmic_latency_ms, 1),
        "activeChunks": len(active_times),
        "totalChunks": len(all_times),
        "meanInferMs": round(mean_ms, 1),
        "p95InferMs": round(p95_ms, 1),
        "maxInferMs": round(max_ms, 1),
        "rtf": round(mean_ms / conv.block_ms, 3),
        "estimatedEndToEndLatencyMs": round(e2e_ms, 1),
        "realtimeSafe": p95_ms < conv.block_ms,
        "lora": eng["lora"],
        "outputWav": args.output,
    }
    print(json.dumps(result, indent=2))
    return 0 if result["ok"] else 1


def cmd_list_devices():
    import sounddevice as sd

    out = []
    for idx, d in enumerate(sd.query_devices()):
        out.append({
            "index": idx,
            "name": d["name"],
            "inChannels": d["max_input_channels"],
            "outChannels": d["max_output_channels"],
            "defaultRate": int(d["default_samplerate"]),
        })
    print(json.dumps(out, indent=2))
    return 0


def cmd_live(args):
    from collections import deque
    import threading
    import sounddevice as sd
    from scipy import signal as sp_signal

    class _SampleFifo:
        """Sample-accurate mono float32 FIFO decoupling CoreAudio HAL callbacks from Seed-VC blocks."""

        def __init__(self, max_samples, preroll_samples=0):
            self.max_samples = int(max_samples)
            self.preroll_samples = int(max(0, preroll_samples))
            self._primed = self.preroll_samples == 0
            self._fade_in = False
            self._chunks = deque()
            self._total = 0
            self._lock = threading.Lock()
            self._cv = threading.Condition(self._lock)

        def push(self, arr):
            if arr.size == 0:
                return
            buf = np.ascontiguousarray(arr, dtype=np.float32)
            with self._cv:
                self._chunks.append(buf)
                self._total += buf.size
                if not self._primed and self._total >= self.preroll_samples:
                    self._primed = True
                    self._fade_in = True
                if self._total > self.max_samples:
                    excess = self._total - max(self.preroll_samples, self.max_samples // 2)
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

        def _take_locked(self, n):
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

        def pop_wait(self, n, timeout=0.15):
            deadline = time.monotonic() + timeout
            with self._cv:
                while self._total < n:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        return None
                    self._cv.wait(timeout=rem)
                return self._take_locked(n)

        def pop_nowait_padded(self, n):
            with self._lock:
                if not self._primed or self._total == 0:
                    if self._primed and self.preroll_samples > 0:
                        self._primed = False
                    return np.zeros(n, dtype=np.float32)
                avail = min(n, self._total)
                data = self._take_locked(avail)
                if self._fade_in:
                    fn = min(avail, 128)
                    if fn > 1:
                        data[:fn] *= np.linspace(0.0, 1.0, fn, dtype=np.float32)
                    self._fade_in = False
                if avail < n:
                    fn = min(avail, 64)
                    if fn > 1:
                        data[avail - fn : avail] *= np.linspace(1.0, 0.0, fn, dtype=np.float32)
                    if self.preroll_samples > 0:
                        self._primed = False
                    return np.pad(data, (0, n - avail))
                return data

    device = pick_device()
    sys.stderr.write(f"Loading Crisp Live Accent ({args.preset}) on {device}...\n")
    eng = load_engine(
        args.preset,
        device,
        fp16=not args.fp32,
        lora_path=args.lora,
        lora_scale=args.lora_scale,
    )
    if eng["lora"]:
        sys.stderr.write(
            f"Merged LoRA adapter ({eng['lora']['mergedLayers']} layers, r={eng['lora']['rank']}, "
            f"scale={eng['lora']['scale']}) in {eng['lora']['mergeMs']} ms (0.0 ms runtime overhead).\n"
        )
    conv = make_converter(eng, args)
    # Warm-up MPS kernels before opening live stream
    warm = np.zeros(conv.block_frame_16k, dtype=np.float32) + 0.02
    for _ in range(2):
        conv.process_block(warm)
    conv.ring_16k.zero_()
    conv.sola_buffer.zero_()
    conv.hang_blocks = 0
    conv._caller_style = None
    conv._caller_active_blocks = 0
    conv._caller_style = None
    conv._caller_active_blocks = 0

    devices = sd.query_devices()

    def resolve_dev(spec, is_in):
        if spec is None or spec == "auto":
            return sd.default.device[0 if is_in else 1]
        if str(spec).isdigit():
            return int(spec)
        for i, d in enumerate(devices):
            if spec.lower() in d["name"].lower() and d["max_input_channels" if is_in else "max_output_channels"] > 0:
                return i
        raise RuntimeError(f"Audio device not found: {spec}")

    in_idx = resolve_dev(args.in_device, True)
    out_idx = resolve_dev(args.out_device, False)
    in_info, out_info = devices[in_idx], devices[out_idx]
    in_sr = int(round(in_info["default_samplerate"]))
    out_sr = int(round(out_info["default_samplerate"]))
    in_ch = min(2, int(in_info["max_input_channels"]))
    out_ch = min(2, int(out_info["max_output_channels"]))

    # Exact sample count per Seed-VC block at each stream's actual sample rate
    in_block = int(round(in_sr * (conv.block_ms / 1000.0)))
    out_block = int(round(out_sr * (conv.block_ms / 1000.0)))
    in_fifo = _SampleFifo(max_samples=max(in_block * 4, int(in_sr * 1.2)))
    out_fifo = _SampleFifo(max_samples=max(out_block * 4, int(out_sr * 1.2)), preroll_samples=int(out_sr * 0.025))
    stop = False

    def halt(_sig, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, halt)
    signal.signal(signal.SIGTERM, halt)

    def in_cb(indata, _frames, _t, _status):
        mono = indata[:, 0] if indata.shape[1] == 1 else (0.5 * (indata[:, 0] + indata[:, 1]))
        in_fifo.push(mono)

    def out_cb(outdata, frames, _t, _status):
        buf = out_fifo.pop_nowait_padded(frames)
        for c in range(outdata.shape[1]):
            outdata[:, c] = buf

    class _StreamingResampler1D:
        """Click-free stateful 1D resampler (continuous Butterworth + Catmull-Rom cubic across blocks)."""

        def __init__(self, in_sr, out_sr):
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

        def process(self, x):
            if self.passthrough or x.size == 0:
                return x.astype(np.float32, copy=False)
            arr = x.astype(np.float32, copy=False)
            if self._sos is not None:
                arr, self._zi = sp_signal.sosfilt(self._sos, arr, zi=self._zi)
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

    # Use native CoreAudio HAL blocksize (0) so Bluetooth/AirPods never clamp/truncate blocks
    with (
        sd.InputStream(device=in_idx, channels=in_ch, samplerate=in_sr, blocksize=0, dtype="float32", callback=in_cb) as in_stream,
        sd.OutputStream(device=out_idx, channels=out_ch, samplerate=out_sr, blocksize=0, dtype="float32", callback=out_cb) as out_stream,
    ):
        actual_in_sr = int(round(in_stream.samplerate))
        actual_out_sr = int(round(out_stream.samplerate))
        in_block = int(round(actual_in_sr * (conv.block_ms / 1000.0)))
        in_resampler = _StreamingResampler1D(actual_in_sr, 16000)
        out_resampler = _StreamingResampler1D(conv.sr, actual_out_sr)
        bypass_resampler = _StreamingResampler1D(16000, actual_out_sr)
        pending_16k = np.zeros(0, dtype=np.float32)
        bypass_flag = [bool(getattr(args, "bypass", False))]
        agc_gain = 1.0

        def _on_bypass_on(_s, _f):
            bypass_flag[0] = True

        def _on_bypass_off(_s, _f):
            bypass_flag[0] = False

        if hasattr(signal, "SIGUSR1"):
            signal.signal(signal.SIGUSR1, _on_bypass_on)
        if hasattr(signal, "SIGUSR2"):
            signal.signal(signal.SIGUSR2, _on_bypass_off)

        sys.stderr.write(
            f"LIVE ACCENT [{args.preset}/{device}]: {in_info['name']} ({actual_in_sr} Hz) -> "
            f"Seed-VC ({conv.sr} Hz, voice_preserve={conv.voice_preserve:.2f}, ~{conv.algorithmic_latency_ms:.0f}ms algo) -> "
            f"{out_info['name']} ({actual_out_sr} Hz). Ctrl-C stops.\n"
        )
        sys.stderr.flush()
        while not stop:
            mono_in = in_fifo.pop_wait(in_block, timeout=0.15)
            if mono_in is None:
                continue
            chunk_16k = in_resampler.process(mono_in)
            if chunk_16k.size == 0:
                continue
            pending_16k = chunk_16k if pending_16k.size == 0 else np.concatenate([pending_16k, chunk_16k])
            while pending_16k.size >= conv.block_frame_16k and not stop:
                blk_16k = pending_16k[: conv.block_frame_16k]
                pending_16k = pending_16k[conv.block_frame_16k :]
                in_rms = float(np.sqrt(np.mean(blk_16k * blk_16k) + 1e-12))
                # Smooth adaptive AGC lifts quiet voices (-46 dBFS) so silence gate never drops quiet speech
                if in_rms > 0.0012:
                    desired_g = max(0.5, min(12.0, 0.08 / in_rms))
                    agc_gain = agc_gain + (0.25 if desired_g < agc_gain else 0.15) * (desired_g - agc_gain)
                blk_agc = np.clip(blk_16k * agc_gain, -0.95, 0.95).astype(np.float32)

                is_bypass = bypass_flag[0]
                if is_bypass:
                    out_play = bypass_resampler.process(blk_16k)
                    out_model = blk_16k
                    ms, active = 0.0, in_rms > 0.002
                else:
                    out_model, ms, active = conv.process_block(blk_agc)
                    out_play = out_resampler.process(out_model)
                if out_play.size > 0:
                    out_fifo.push(out_play)

                out_rms = float(np.sqrt(np.mean(out_model * out_model) + 1e-12))
                metric = {
                    "inRms": round(in_rms, 4),
                    "outRms": round(out_rms, 4),
                    "lsnr": 0.0,
                    "bypass": is_bypass,
                    "inBands": _spectrum_bands_16(blk_16k, 16000),
                    "outBands": _spectrum_bands_16(out_model, 16000 if is_bypass else conv.sr),
                }
                sys.stderr.write("METRIC " + json.dumps(metric, separators=(",", ":")) + "\n")
                tag = "BYPASS" if is_bypass else ("ACCENT-LIVE" if active else "quiet")
                sys.stderr.write(f"ACCENT infer {ms:5.1f} ms / {conv.block_ms:.0f} ms | ~{conv.algorithmic_latency_ms + ms:.0f} ms e2e | {tag}\n")
                sys.stderr.flush()
    sys.stderr.write("\nStopped live accent engine.\n")
    return 0


def main():
    ap = argparse.ArgumentParser(description="Crisp Live English Accent Improvement Engine")
    ap.add_argument(
        "--preset",
        choices=list(PRESETS.keys()),
        default="fast",
        help="fast (XLSR-tiny + HiFT, ~374ms), clarity (Whisper-small + BigVGAN, ~670ms), or v2-accent (HuBERT-BSQ + v2 CFM/AR + BigVGAN)",
    )
    ap.add_argument("--ref", default=str(ROOT / "references/neutral-en-us.wav"), help="Target accent reference WAV")
    ap.add_argument("--voice-ref", default=None, help="Optional separate speaker voice-cloning WAV (for v2-accent --convert-style: accent from --ref, voice timbre cloned from --voice-ref)")
    ap.add_argument("--block-ms", type=float, default=None, help="Streaming chunk size in ms (preset default)")
    ap.add_argument("--steps", type=int, default=None, help="Diffusion/CFM ODE steps (preset default)")
    ap.add_argument("--extra-time", type=float, default=None, help="Past DiT context in seconds")
    ap.add_argument("--extra-ce", type=float, default=None, help="Past content-encoder context in seconds")
    ap.add_argument("--cfg", type=float, default=0.7, help="CFG guidance rate (or similarity CFG for v2-accent)")
    ap.add_argument("--voice-preserve", type=float, default=0.80, help="Caller speaker-timbre preservation blend (0.0=reference voice, 0.80=preserve caller voice while softening accent)")
    ap.add_argument("--intelligibility-cfg", type=float, default=0.0, help="Intelligibility CFG rate for v2-accent (0.0 for fast streaming, 0.5 for single-pass clone)")
    ap.add_argument("--clone-utterance", action="store_true", help="Single-pass CFM zero-shot voice cloning of a clean target-accent WAV onto --voice-ref / --ref")
    ap.add_argument("--lora", default=None, help="Optional LoRA adapter checkpoint (.pt or .safetensors) merged into DiT at load time (0 ms overhead)")
    ap.add_argument("--lora-scale", type=float, default=1.0, help="LoRA merge strength multiplier (default: 1.0)")
    ap.add_argument("--fp32", action="store_true", help="Disable fp16 autocast")
    ap.add_argument("--benchmark", action="store_true", help="Run chunked streaming benchmark on an input WAV")
    ap.add_argument("--input", help="Input WAV for --benchmark")
    ap.add_argument("--output", help="Output converted WAV for --benchmark")
    ap.add_argument("--list-devices", action="store_true", help="List CoreAudio devices")
    ap.add_argument("--live", action="store_true", help="Run real-time CoreAudio streaming")
    ap.add_argument("--in-device", default="BlackHole 16ch", help="Input device name or index for --live")
    ap.add_argument("--out-device", default="auto", help="Output device name or index for --live")
    ap.add_argument("--bypass", action="store_true", help="Start in clean pass-through bypass mode (toggle live via SIGUSR1/SIGUSR2)")
    args = ap.parse_args()

    p = PRESETS[args.preset]
    if args.block_ms is None:
        args.block_ms = p["default_block_ms"]
    if args.steps is None:
        args.steps = 16 if (p["arch"] == "v2" and args.clone_utterance) else p["default_steps"]
    if args.extra_time is None:
        args.extra_time = p["default_extra"]
    if args.extra_ce is None:
        args.extra_ce = p["default_extra_ce"]

    if args.list_devices:
        sys.exit(cmd_list_devices())
    if args.benchmark:
        if not args.input:
            ap.error("--benchmark requires --input WAV")
        sys.exit(cmd_benchmark(args))
    if args.live:
        sys.exit(cmd_live(args))
    ap.print_help()
    sys.exit(64)


if __name__ == "__main__":
    main()
