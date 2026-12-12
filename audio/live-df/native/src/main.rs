use std::collections::VecDeque;
use std::env;
use std::ffi::{c_char, c_float, c_void, CString};
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use libloading::{Library, Symbol};
use ringbuf::traits::{Consumer, Observer, Producer, Split};
use ringbuf::HeapRb;
use serde::Serialize;
use sha2::{Digest, Sha256};

const ENGINE_NAME: &str = "deepfilternet3-rust-native";
const MODEL_VERSION: &str = "DeepFilterNet3-v0.5.6";
const MODEL_SHA256: &str = "c94d91f70911001c946e0fabb4aa9adc37045f45a03b56008cb0c8244cb63616";
const SAMPLE_RATE: u32 = 48_000;
const FRAME_LEN: usize = 480; // 10.0 ms hop at 48 kHz
const FRAME_MS: f64 = 10.0;
const ALGO_DELAY_SAMPLES: usize = 1440; // 30.0 ms
const ALGO_DELAY_MS: f64 = 30.0;

#[cfg(target_os = "macos")]
extern "C" {
    fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
}

static BYPASS_FLAG: AtomicBool = AtomicBool::new(false);

#[cfg(target_os = "macos")]
extern "C" fn on_sigusr1(_sig: i32) {
    BYPASS_FLAG.store(true, Ordering::SeqCst);
}

#[cfg(target_os = "macos")]
extern "C" fn on_sigusr2(_sig: i32) {
    BYPASS_FLAG.store(false, Ordering::SeqCst);
}

fn install_bypass_signals(initial_bypass: bool) {
    BYPASS_FLAG.store(initial_bypass, Ordering::SeqCst);
    #[cfg(target_os = "macos")]
    unsafe {
        // SIGUSR1 = 30, SIGUSR2 = 31 on macOS/Darwin
        signal(30, on_sigusr1);
        signal(31, on_sigusr2);
    }
}

// --- Speech-gated Adaptive AGC + Soft Limiter ---

struct AdaptiveAgc {
    target_rms: f32,
    max_gain: f32,
    min_gain: f32,
    gain: f32,
    ramp: [f32; FRAME_LEN],
}

impl AdaptiveAgc {
    fn new() -> Self {
        let mut ramp = [0.0f32; FRAME_LEN];
        let denom = (FRAME_LEN - 1) as f32;
        for (i, v) in ramp.iter_mut().enumerate() {
            *v = (i as f32) / denom;
        }
        Self {
            target_rms: 0.08,
            max_gain: 10.0, // +20 dB
            min_gain: 0.5,  // -6 dB
            gain: 1.0,
            ramp,
        }
    }

    #[inline]
    fn apply(&mut self, buf: &mut [f32; FRAME_LEN], lsnr_db: f32) {
        let rms = PostProcessor::rms(buf);
        let prev = self.gain;
        if lsnr_db >= 1.5 && rms >= 0.0015 {
            let desired = (self.target_rms / rms).clamp(self.min_gain, self.max_gain);
            let coeff = if desired < prev { 0.08 } else { 0.04 };
            self.gain = prev + coeff * (desired - prev);
        } else if lsnr_db < 0.0 || rms < 0.0005 {
            self.gain = prev + 0.005 * (1.0 - prev);
        }
        let delta = self.gain - prev;
        // Continuous C1 soft-knee limiter above 0.85 (zero frame step discontinuity)
        const KNEE: f32 = 0.85;
        const HEADROOM: f32 = 0.13;
        for i in 0..FRAME_LEN {
            let v = buf[i] * (prev + delta * self.ramp[i]);
            let a = v.abs();
            buf[i] = if a > KNEE {
                v.signum() * (KNEE + HEADROOM * ((a - KNEE) / HEADROOM).tanh())
            } else {
                v
            };
        }
    }
}

// --- Fast 16-band Log-Spaced Goertzel Spectrum Meter (80 Hz -> 12 kHz) ---

struct SpectrumMeter16 {
    coeffs: [f32; 16],
    window: [f32; FRAME_LEN],
}

impl SpectrumMeter16 {
    fn new() -> Self {
        let mut coeffs = [0.0f32; 16];
        let f_min = 80.0f64;
        let f_max = 12_000.0f64;
        for i in 0..16 {
            let frac = (i as f64 + 0.5) / 16.0;
            let freq = f_min * (f_max / f_min).powf(frac);
            let omega = 2.0 * std::f64::consts::PI * freq / (SAMPLE_RATE as f64);
            coeffs[i] = (2.0 * omega.cos()) as f32;
        }
        let mut window = [0.0f32; FRAME_LEN];
        let denom = (FRAME_LEN - 1) as f64;
        for (i, w) in window.iter_mut().enumerate() {
            *w = (0.5 * (1.0 - (2.0 * std::f64::consts::PI * (i as f64) / denom).cos())) as f32;
        }
        Self { coeffs, window }
    }

    fn bands(&self, frame: &[f32; FRAME_LEN]) -> [f32; 16] {
        let mut win_frame = [0.0f32; FRAME_LEN];
        for i in 0..FRAME_LEN {
            win_frame[i] = frame[i] * self.window[i];
        }
        let scale = (FRAME_LEN as f32) * 0.25;
        let mut out = [0.0f32; 16];
        for b in 0..16 {
            let c = self.coeffs[b];
            let mut s1 = 0.0f32;
            let mut s2 = 0.0f32;
            for &x in &win_frame {
                let s0 = x + c * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            let power = (s1 * s1 + s2 * s2 - c * s1 * s2).max(0.0);
            let mag = power.sqrt() / scale;
            let db = 20.0 * (mag + 1e-6).log10();
            let norm = ((db + 55.0) / 50.0).clamp(0.0, 1.0);
            out[b] = (norm * 1000.0).round() / 1000.0;
        }
        out
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct MetricLine {
    in_rms: f32,
    out_rms: f32,
    lsnr: f32,
    bypass: bool,
    in_bands: [f32; 16],
    out_bands: [f32; 16],
}

#[inline]
fn promote_dsp_thread_qos() {
    #[cfg(target_os = "macos")]
    unsafe {
        // QOS_CLASS_USER_INTERACTIVE = 0x21 — keeps the live 10 ms DSP loop on M4 Performance cores.
        let _ = pthread_set_qos_class_self_np(0x21, 0);
    }
}

// --- FFI bindings to libdeepfilter.dylib ---

type FnDfCreate = unsafe extern "C" fn(*const c_char, c_float, *const c_char) -> *mut c_void;
type FnDfGetFrameLength = unsafe extern "C" fn(*mut c_void) -> usize;
type FnDfProcessFrame = unsafe extern "C" fn(*mut c_void, *mut c_float, *mut c_float) -> c_float;
type FnDfSetPostFilterBeta = unsafe extern "C" fn(*mut c_void, c_float);
type FnDfFree = unsafe extern "C" fn(*mut c_void);

struct DfLib {
    _lib: Library,
    df_create: FnDfCreate,
    df_get_frame_length: FnDfGetFrameLength,
    df_process_frame: FnDfProcessFrame,
    df_set_post_filter_beta: FnDfSetPostFilterBeta,
    df_free: FnDfFree,
}

impl DfLib {
    unsafe fn load(path: &Path) -> Result<Self, String> {
        let lib = Library::new(path).map_err(|e| format!("Failed to load {}: {e}", path.display()))?;
        let df_create: Symbol<FnDfCreate> = lib.get(b"df_create\0").map_err(|e| e.to_string())?;
        let df_get_frame_length: Symbol<FnDfGetFrameLength> =
            lib.get(b"df_get_frame_length\0").map_err(|e| e.to_string())?;
        let df_process_frame: Symbol<FnDfProcessFrame> =
            lib.get(b"df_process_frame\0").map_err(|e| e.to_string())?;
        let df_set_post_filter_beta: Symbol<FnDfSetPostFilterBeta> =
            lib.get(b"df_set_post_filter_beta\0").map_err(|e| e.to_string())?;
        let df_free: Symbol<FnDfFree> = lib.get(b"df_free\0").map_err(|e| e.to_string())?;
        Ok(Self {
            df_create: *df_create,
            df_get_frame_length: *df_get_frame_length,
            df_process_frame: *df_process_frame,
            df_set_post_filter_beta: *df_set_post_filter_beta,
            df_free: *df_free,
            _lib: lib,
        })
    }
}

// --- Pump-free residual LSNR gate + gentle near-field focus ---

struct PostProcessor {
    focus: bool,
    res_gain: f32,
    res_hold: u32,
    nf_voice_ref: f32,
    nf_env: f32,
    nf_hold: u32,
    in_rms_ring: [f32; 3],
    ring_idx: usize,
    ramp: [f32; FRAME_LEN],
}

impl PostProcessor {
    fn new(focus: bool) -> Self {
        let mut ramp = [0.0f32; FRAME_LEN];
        let denom = (FRAME_LEN - 1) as f32;
        for (i, v) in ramp.iter_mut().enumerate() {
            *v = (i as f32) / denom;
        }
        Self {
            focus,
            res_gain: 1.0,
            res_hold: 0,
            nf_voice_ref: 0.0,
            nf_env: 0.0,
            nf_hold: 0,
            in_rms_ring: [0.0; 3],
            ring_idx: 0,
            ramp,
        }
    }

    #[inline]
    fn rms(buf: &[f32; FRAME_LEN]) -> f32 {
        let mut sum = 0.0f32;
        for &x in buf {
            sum += x * x;
        }
        (sum / (FRAME_LEN as f32)).sqrt()
    }

    #[inline]
    fn apply(&mut self, in_480: &[f32; FRAME_LEN], out_480: &mut [f32; FRAME_LEN], lsnr_db: f32) {
        let in_rms_cur = Self::rms(in_480);
        let in_rms_aligned = self.in_rms_ring[self.ring_idx];
        self.in_rms_ring[self.ring_idx] = in_rms_cur;
        self.ring_idx = (self.ring_idx + 1) % 3;

        let rms = Self::rms(out_480);
        let df_red_db = if in_rms_aligned > 1e-4 {
            20.0 * (in_rms_aligned.max(1e-6) / rms.max(1e-6)).log10()
        } else {
            0.0
        };

        let speech_like = lsnr_db >= 0.0 && df_red_db < 12.0;
        let lsnr_target = if speech_like {
            self.res_hold = 30;
            1.0
        } else if self.res_hold > 0 {
            self.res_hold -= 1;
            1.0
        } else {
            let frac_lsnr = ((lsnr_db + 8.0) / 8.0).clamp(0.0, 1.0);
            let t_lsnr = 0.03 + 0.97 * (frac_lsnr * frac_lsnr);
            let frac_red = ((20.0 - df_red_db) / 8.0).clamp(0.0, 1.0);
            let t_red = 0.03 + 0.97 * (frac_red * frac_red);
            t_lsnr.min(t_red)
        };

        let mut nf_target = 1.0f32;
        if self.focus {
            let alpha = if rms > self.nf_env { 0.35 } else { 0.12 };
            self.nf_env += alpha * (rms - self.nf_env);
            if speech_like && self.nf_env > self.nf_voice_ref {
                self.nf_voice_ref = (self.nf_voice_ref + 0.08 * (self.nf_env - self.nf_voice_ref)).min(0.22);
            } else {
                self.nf_voice_ref *= 0.9988;
            }
            if self.nf_voice_ref > 0.015 {
                let thresh = self.nf_voice_ref * 0.26;
                if self.nf_env >= thresh && lsnr_db >= -1.0 {
                    self.nf_hold = 32;
                    nf_target = 1.0;
                } else if self.nf_hold > 0 {
                    self.nf_hold -= 1;
                    nf_target = 1.0;
                } else {
                    let ratio = self.nf_env / thresh.max(1e-6);
                    nf_target = ratio.powf(2.4).clamp(0.10, 1.0);
                }
            }
        }

        let target = lsnr_target.min(nf_target);
        let prev = self.res_gain;
        let coeff = if target > prev { 0.45 } else { 0.10 };
        let nxt = prev + coeff * (target - prev);
        self.res_gain = nxt;

        if (prev - 1.0).abs() >= 1e-4 || (nxt - 1.0).abs() >= 1e-4 {
            let delta = nxt - prev;
            for i in 0..FRAME_LEN {
                out_480[i] = (out_480[i] * (prev + delta * self.ramp[i])).clamp(-1.0, 1.0);
            }
        } else {
            for x in out_480.iter_mut() {
                *x = x.clamp(-1.0, 1.0);
            }
        }
    }
}

struct DeepFilterStream {
    lib: DfLib,
    states: Vec<*mut c_void>,
    post: Vec<PostProcessor>,
    in_buf: [f32; FRAME_LEN],
    out_buf: [f32; FRAME_LEN],
    init_ms: f64,
}

impl DeepFilterStream {
    fn new(
        lib_path: &Path,
        model_path: &Path,
        channels: usize,
        atten_lim_db: f32,
        post_filter_beta: f32,
        focus: bool,
    ) -> Result<Self, String> {
        let lib = unsafe { DfLib::load(lib_path)? };
        let model_c = CString::new(model_path.to_string_lossy().as_bytes())
            .map_err(|_| "Invalid model path containing NUL".to_string())?;
        let t0 = Instant::now();
        let mut states = Vec::with_capacity(channels);
        for _ in 0..channels {
            let st = unsafe { (lib.df_create)(model_c.as_ptr(), atten_lim_db, std::ptr::null()) };
            if st.is_null() {
                for s in states {
                    unsafe { (lib.df_free)(s) };
                }
                return Err(format!("df_create failed for {}", model_path.display()));
            }
            if post_filter_beta > 0.0 {
                unsafe { (lib.df_set_post_filter_beta)(st, post_filter_beta) };
            }
            states.push(st);
        }
        let init_ms = t0.elapsed().as_secs_f64() * 1000.0;
        let fl = unsafe { (lib.df_get_frame_length)(states[0]) };
        if fl != FRAME_LEN {
            for s in states {
                unsafe { (lib.df_free)(s) };
            }
            return Err(format!("Unexpected frame length {fl}, expected {FRAME_LEN}"));
        }
        let post = (0..channels).map(|_| PostProcessor::new(focus)).collect();
        Ok(Self {
            lib,
            states,
            post,
            in_buf: [0.0; FRAME_LEN],
            out_buf: [0.0; FRAME_LEN],
            init_ms,
        })
    }

    #[inline]
    fn process_mono(&mut self, input: &[f32; FRAME_LEN], output: &mut [f32; FRAME_LEN], ch: usize) -> f32 {
        self.in_buf.copy_from_slice(input);
        let lsnr = unsafe {
            (self.lib.df_process_frame)(
                self.states[ch],
                self.in_buf.as_mut_ptr(),
                self.out_buf.as_mut_ptr(),
            )
        };
        output.copy_from_slice(&self.out_buf);
        self.post[ch].apply(&self.in_buf, output, lsnr);
        lsnr
    }

    fn warmup(&mut self, frames: usize) {
        let zero = [0.0f32; FRAME_LEN];
        let mut out = [0.0f32; FRAME_LEN];
        for _ in 0..frames {
            for ch in 0..self.states.len() {
                self.process_mono(&zero, &mut out, ch);
            }
        }
    }
}

impl Drop for DeepFilterStream {
    fn drop(&mut self) {
        for st in self.states.drain(..) {
            if !st.is_null() {
                unsafe { (self.lib.df_free)(st) };
            }
        }
    }
}

// --- Click-free stateful continuous-phase 1D streaming resampler ---

#[derive(Clone, Copy)]
struct Biquad {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32,
    z2: f32,
}

impl Biquad {
    fn lowpass(norm_cutoff: f64, q: f64) -> Self {
        let w0 = std::f64::consts::PI * norm_cutoff.clamp(0.01, 0.96);
        let cos_w0 = w0.cos();
        let alpha = w0.sin() / (2.0 * q);
        let a0 = 1.0 + alpha;
        let b1 = (1.0 - cos_w0) / a0;
        let b0 = b1 * 0.5;
        Self {
            b0: b0 as f32,
            b1: b1 as f32,
            b2: b0 as f32,
            a1: (-2.0 * cos_w0 / a0) as f32,
            a2: ((1.0 - alpha) / a0) as f32,
            z1: 0.0,
            z2: 0.0,
        }
    }

    #[inline]
    fn tick(&mut self, x: f32) -> f32 {
        let y = self.b0 * x + self.z1;
        self.z1 = self.b1 * x - self.a1 * y + self.z2;
        self.z2 = self.b2 * x - self.a2 * y;
        y
    }
}

struct StreamingResampler {
    passthrough: bool,
    step: f64,
    phase: f64,
    hist: [f32; 3],
    lpf: Option<[Biquad; 2]>, // 4th-order Butterworth cascade when downsampling
    scratch: Vec<f32>,
}

impl StreamingResampler {
    fn new(in_sr: u32, out_sr: u32) -> Self {
        let passthrough = in_sr == out_sr;
        let lpf = if !passthrough && out_sr < in_sr {
            let cutoff = 0.90 * (out_sr as f64) / (in_sr as f64);
            Some([
                Biquad::lowpass(cutoff, 0.5411961),
                Biquad::lowpass(cutoff, 1.3065630),
            ])
        } else {
            None
        };
        Self {
            passthrough,
            step: (in_sr as f64) / (out_sr as f64),
            phase: 0.0,
            hist: [0.0; 3],
            lpf,
            scratch: Vec::with_capacity(2048),
        }
    }

    fn process(&mut self, input: &[f32], out: &mut Vec<f32>) {
        out.clear();
        if input.is_empty() {
            return;
        }
        if self.passthrough {
            out.extend_from_slice(input);
            return;
        }

        self.scratch.clear();
        self.scratch.extend_from_slice(&self.hist);
        if let Some(ref mut stages) = self.lpf {
            for &s in input {
                let s0 = stages[0].tick(s);
                let y = stages[1].tick(s0);
                self.scratch.push(y);
            }
        } else {
            self.scratch.extend_from_slice(input);
        }

        let n_new = input.len();
        let n_new_f = n_new as f64;
        if self.phase >= n_new_f {
            self.phase -= n_new_f;
            let len = self.scratch.len();
            self.hist.copy_from_slice(&self.scratch[len - 3..len]);
            return;
        }

        let mut pos = self.phase;
        while pos < n_new_f {
            let shifted = pos + 1.0;
            let idx = (shifted.floor() as usize).min(n_new);
            let t = ((shifted - (idx as f64)) as f32).clamp(0.0, 1.0);
            let p0 = self.scratch[idx - 1];
            let p1 = self.scratch[idx];
            let p2 = self.scratch[idx + 1];
            let p3 = self.scratch[idx + 2];
            let t2 = t * t;
            let t3 = t2 * t;
            let y = 0.5
                * ((2.0 * p1)
                    + (-p0 + p2) * t
                    + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
                    + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
            out.push(y);
            pos += self.step;
        }
        self.phase = pos - n_new_f;
        let len = self.scratch.len();
        self.hist.copy_from_slice(&self.scratch[len - 3..len]);
    }
}

// --- Lock-free output drain with click-free prime / fast reprime ---

struct OutputDrainer {
    reprime_frames: usize,
    active_preroll: usize,
    primed: bool,
    need_fade_in: bool,
}

impl OutputDrainer {
    fn new(preroll_frames: usize, reprime_frames: usize) -> Self {
        let rep = reprime_frames.min(preroll_frames);
        Self {
            reprime_frames: rep,
            active_preroll: preroll_frames,
            primed: preroll_frames == 0,
            need_fade_in: false,
        }
    }

    #[inline]
    fn drain_mono<C: Consumer<Item = f32>>(
        &mut self,
        cons: &mut C,
        dst: &mut [f32],
        underruns: &AtomicU64,
    ) {
        let len = dst.len();
        let avail = cons.occupied_len();
        if !self.primed {
            if avail >= self.active_preroll {
                self.primed = true;
                self.need_fade_in = true;
            } else {
                dst.fill(0.0);
                return;
            }
        }
        if avail == 0 {
            underruns.fetch_add(1, Ordering::Relaxed);
            if self.reprime_frames > 0 {
                self.active_preroll = self.reprime_frames;
                self.primed = false;
            }
            dst.fill(0.0);
            return;
        }
        let take = len.min(avail);
        let read = cons.pop_slice(&mut dst[..take]);
        if self.need_fade_in {
            let fn_len = read.min(128);
            if fn_len > 1 {
                let d = (fn_len - 1) as f32;
                for (i, s) in dst[..fn_len].iter_mut().enumerate() {
                    *s *= (i as f32) / d;
                }
            }
            self.need_fade_in = false;
        }
        if read < len {
            underruns.fetch_add(1, Ordering::Relaxed);
            let fn_len = read.min(64);
            if fn_len > 1 {
                let d = (fn_len - 1) as f32;
                let start = read - fn_len;
                for i in 0..fn_len {
                    dst[start + i] *= 1.0 - (i as f32) / d;
                }
            }
            dst[read..].fill(0.0);
            if self.reprime_frames > 0 {
                self.active_preroll = self.reprime_frames;
                self.primed = false;
            }
        }
    }
}

// --- Asset discovery & SHA-256 ---

fn find_assets(lib_override: Option<&Path>, model_override: Option<&Path>) -> (Option<PathBuf>, Option<PathBuf>) {
    let exe = env::current_exe().ok();
    let (bundle_lib, bundle_model) = bundle_assets(exe.as_deref());
    let resolve = |explicit: Option<&Path>, key: &str, bundled: Option<PathBuf>| {
        // An explicit CLI path is authoritative, including errors opening it.
        explicit.map(PathBuf::from)
            .or_else(|| env::var_os(key).map(PathBuf::from).filter(|p| p.is_file()))
            .or(bundled)
    };
    let lib = resolve(lib_override, "CRISP_DF_LIB", bundle_lib);
    let model = resolve(model_override, "CRISP_DF_MODEL", bundle_model);
    if lib.is_some() && model.is_some() {
        return (lib, model);
    }

    let mut roots: Vec<PathBuf> = Vec::new();
    if let Some(p) = exe.as_ref().and_then(|e| e.parent()) {
        // Handle native/target/release/crisp-df-native -> audio/live-df/
        roots.push(p.to_path_buf());
        if let Some(p1) = p.parent() {
            roots.push(p1.to_path_buf());
            if let Some(p2) = p1.parent() {
                roots.push(p2.to_path_buf());
                if let Some(p3) = p2.parent() {
                    roots.push(p3.to_path_buf());
                }
            }
        }
    }
    if let Ok(cwd) = env::current_dir() {
        roots.push(cwd.clone());
        roots.push(cwd.join("audio/live-df"));
    }

    let lib = lib.or_else(|| {
        for r in &roots {
            for rel in [
                ".cache/native/libdeepfilter.dylib",
                "libdeepfilter.dylib",
                ".venv/lib/python3.14/site-packages/deepfilternet_slim/_native/libdeepfilter.dylib",
                ".venv/lib/python3.13/site-packages/deepfilternet_slim/_native/libdeepfilter.dylib",
                ".venv/lib/python3.12/site-packages/deepfilternet_slim/_native/libdeepfilter.dylib",
                ".venv/lib/python3.11/site-packages/deepfilternet_slim/_native/libdeepfilter.dylib",
            ] {
                let cand = r.join(rel);
                if cand.is_file() {
                    return Some(cand);
                }
            }
        }
        None
    });

    let model = model.or_else(|| {
        for r in &roots {
            for rel in [
                ".cache/native/DeepFilterNet3_onnx.tar.gz",
                "DeepFilterNet3_onnx.tar.gz",
                ".venv/lib/python3.14/site-packages/deepfilternet_slim/_models/DeepFilterNet3_onnx.tar.gz",
                ".venv/lib/python3.13/site-packages/deepfilternet_slim/_models/DeepFilterNet3_onnx.tar.gz",
                ".venv/lib/python3.12/site-packages/deepfilternet_slim/_models/DeepFilterNet3_onnx.tar.gz",
                ".venv/lib/python3.11/site-packages/deepfilternet_slim/_models/DeepFilterNet3_onnx.tar.gz",
            ] {
                let cand = r.join(rel);
                if cand.is_file() {
                    return Some(cand);
                }
            }
        }
        None
    });

    (lib, model)
}

fn bundle_assets(exe: Option<&Path>) -> (Option<PathBuf>, Option<PathBuf>) {
    let Some(contents) = exe.and_then(Path::parent).and_then(Path::parent) else {
        return (None, None);
    };
    let lib = ["Frameworks/libdeepfilter.dylib", "Resources/libdeepfilter.dylib"]
        .into_iter()
        .map(|rel| contents.join(rel))
        .find(|path| path.is_file());
    let model = contents.join("Resources/DeepFilterNet3_onnx.tar.gz");
    (lib, model.is_file().then_some(model))
}

fn sha256_file(path: &Path) -> Result<String, String> {
    let mut f = File::open(path).map_err(|e| e.to_string())?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 18];
    loop {
        let n = f.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

// --- CLI parsing ---

#[derive(Default)]
struct Args {
    check: bool,
    list_devices: bool,
    benchmark: bool,
    live: bool,
    input: Option<PathBuf>,
    output: Option<PathBuf>,
    in_device: String,
    out_device: String,
    channels: usize,
    frame_ms: f64,
    atten_lim: f32,
    post_filter_beta: f32,
    no_focus: bool,
    no_agc: bool,
    bypass: bool,
    lib_path: Option<PathBuf>,
    model_path: Option<PathBuf>,
}

fn parse_args() -> Result<Args, String> {
    let mut a = Args {
        in_device: "auto".into(),
        out_device: "auto".into(),
        channels: 1,
        frame_ms: 10.0,
        atten_lim: 100.0,
        post_filter_beta: 0.02,
        ..Default::default()
    };
    let raw: Vec<String> = env::args().skip(1).collect();
    let mut i = 0;
    while i < raw.len() {
        let next = |idx: &mut usize, flag: &str| -> Result<String, String> {
            *idx += 1;
            raw.get(*idx)
                .cloned()
                .ok_or_else(|| format!("Missing value for {flag}"))
        };
        match raw[i].as_str() {
            "--check" => a.check = true,
            "--list-devices" => a.list_devices = true,
            "--benchmark" => a.benchmark = true,
            "--live" => a.live = true,
            "--no-focus" => a.no_focus = true,
            "--no-agc" => a.no_agc = true,
            "--bypass" => a.bypass = true,
            "--input" => a.input = Some(PathBuf::from(next(&mut i, "--input")?)),
            "--output" => a.output = Some(PathBuf::from(next(&mut i, "--output")?)),
            "--in-device" => a.in_device = next(&mut i, "--in-device")?,
            "--out-device" => a.out_device = next(&mut i, "--out-device")?,
            "--channels" => {
                a.channels = next(&mut i, "--channels")?
                    .parse()
                    .map_err(|_| "Invalid --channels")?;
            }
            "--frame-ms" => {
                a.frame_ms = next(&mut i, "--frame-ms")?
                    .parse()
                    .map_err(|_| "Invalid --frame-ms")?;
            }
            "--atten-lim" => {
                a.atten_lim = next(&mut i, "--atten-lim")?
                    .parse()
                    .map_err(|_| "Invalid --atten-lim")?;
            }
            "--post-filter-beta" => {
                a.post_filter_beta = next(&mut i, "--post-filter-beta")?
                    .parse()
                    .map_err(|_| "Invalid --post-filter-beta")?;
            }
            "--lib" => a.lib_path = Some(PathBuf::from(next(&mut i, "--lib")?)),
            "--model" => a.model_path = Some(PathBuf::from(next(&mut i, "--model")?)),
            "-h" | "--help" => {
                eprintln!("crisp-df-native [--check|--list-devices|--benchmark --input WAV|--live --in-device NAME_OR_UID --out-device NAME_OR_UID]");
                std::process::exit(0);
            }
            other => return Err(format!("Unknown argument: {other}")),
        }
        i += 1;
    }
    if !(a.check || a.list_devices || a.benchmark || a.live) {
        return Err("Specify one of --check, --list-devices, --benchmark, or --live".into());
    }
    Ok(a)
}

// --- Commands ---

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CheckOut {
    ok: bool,
    engine: &'static str,
    model_version: &'static str,
    model_sha256: String,
    sha256_verified: bool,
    sample_rate: u32,
    frame_length: usize,
    frame_ms: f64,
    algorithmic_delay_ms: f64,
    init_ms: f64,
    smoke_frame_ms: f64,
    offline_ready: bool,
    library_path: String,
    model_path: String,
}

fn cmd_check(args: &Args) -> Result<ExitCode, String> {
    let (Some(lib_path), Some(model_path)) =
        find_assets(args.lib_path.as_deref(), args.model_path.as_deref())
    else {
        return Err("Cached libdeepfilter.dylib or DeepFilterNet3_onnx.tar.gz not found".into());
    };
    let actual_sha = sha256_file(&model_path)?;
    let sha_ok = actual_sha == MODEL_SHA256;
    if !sha_ok {
        return Err(format!("Model SHA-256 mismatch: {actual_sha}"));
    }
    let mut df = DeepFilterStream::new(
        &lib_path,
        &model_path,
        1,
        args.atten_lim,
        args.post_filter_beta,
        !args.no_focus,
    )?;
    df.warmup(5);
    let zero = [0.0f32; FRAME_LEN];
    let mut out = [0.0f32; FRAME_LEN];
    let t0 = Instant::now();
    let _lsnr = df.process_mono(&zero, &mut out, 0);
    let smoke_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let finite = out.iter().all(|x| x.is_finite());
    let report = CheckOut {
        ok: finite && sha_ok,
        engine: ENGINE_NAME,
        model_version: MODEL_VERSION,
        model_sha256: actual_sha,
        sha256_verified: sha_ok,
        sample_rate: SAMPLE_RATE,
        frame_length: FRAME_LEN,
        frame_ms: FRAME_MS,
        algorithmic_delay_ms: ALGO_DELAY_MS,
        init_ms: (df.init_ms * 100.0).round() / 100.0,
        smoke_frame_ms: (smoke_ms * 1000.0).round() / 1000.0,
        offline_ready: true,
        library_path: lib_path.display().to_string(),
        model_path: model_path.display().to_string(),
    };
    println!("{}", serde_json::to_string_pretty(&report).unwrap());
    Ok(if report.ok { ExitCode::SUCCESS } else { ExitCode::FAILURE })
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DevInfo {
    index: usize,
    name: String,
    in_channels: u16,
    out_channels: u16,
    default_rate: u32,
}

fn cmd_list_devices() -> Result<ExitCode, String> {
    let list = platform::list_devices()?;
    println!("{}", serde_json::to_string_pretty(&list).unwrap());
    Ok(ExitCode::SUCCESS)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct BenchOut {
    ok: bool,
    engine: &'static str,
    model_version: &'static str,
    sample_rate: u32,
    input_sample_rate: u32,
    channels: usize,
    duration_sec: f64,
    process_ms: f64,
    rtf: f64,
    mean_frame_ms: f64,
    p50_frame_ms: f64,
    p95_frame_ms: f64,
    p99_frame_ms: f64,
    max_frame_ms: f64,
    frame_ms: f64,
    frame_count: usize,
    algorithmic_delay_ms: f64,
    output_wav: String,
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((p / 100.0) * ((sorted.len() - 1) as f64)).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn cmd_benchmark(args: &Args) -> Result<ExitCode, String> {
    let in_path = args.input.as_ref().ok_or("--benchmark requires --input WAV")?;
    let out_path = args
        .output
        .clone()
        .unwrap_or_else(|| in_path.with_extension("df3.wav"));
    let (Some(lib_path), Some(model_path)) =
        find_assets(args.lib_path.as_deref(), args.model_path.as_deref())
    else {
        return Err("Cached libdeepfilter.dylib or DeepFilterNet3_onnx.tar.gz not found".into());
    };

    let mut reader = hound::WavReader::open(in_path).map_err(|e| format!("Open WAV: {e}"))?;
    let spec = reader.spec();
    let orig_sr = spec.sample_rate;
    let ch = spec.channels as usize;
    let raw: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Float => reader.samples::<f32>().map(|s| s.unwrap_or(0.0)).collect(),
        hound::SampleFormat::Int => {
            let max_v = ((1i64 << (spec.bits_per_sample - 1)) as f32).max(1.0);
            reader
                .samples::<i32>()
                .map(|s| (s.unwrap_or(0) as f32) / max_v)
                .collect()
        }
    };
    let n_orig_frames = raw.len() / ch.max(1);
    let mut mono_orig = Vec::with_capacity(n_orig_frames);
    for i in 0..n_orig_frames {
        let mut sum = 0.0f32;
        for c in 0..ch {
            sum += raw[i * ch + c];
        }
        mono_orig.push(sum / (ch as f32));
    }

    let mut audio_48k = Vec::new();
    let mut res = StreamingResampler::new(orig_sr, SAMPLE_RATE);
    res.process(&mono_orig, &mut audio_48k);
    let n_samples = audio_48k.len();
    let duration_sec = (n_samples as f64) / (SAMPLE_RATE as f64);

    // Warmup disposable stream
    {
        let mut warm = DeepFilterStream::new(
            &lib_path,
            &model_path,
            1,
            args.atten_lim,
            args.post_filter_beta,
            !args.no_focus,
        )?;
        warm.warmup(10);
    }

    let delay_frames = ALGO_DELAY_SAMPLES / FRAME_LEN;
    let input_frames = (n_samples + FRAME_LEN - 1) / FRAME_LEN;
    let total_frames = input_frames + delay_frames;
    let mut padded = vec![0.0f32; total_frames * FRAME_LEN];
    padded[..n_samples].copy_from_slice(&audio_48k);
    let mut enh_padded = vec![0.0f32; total_frames * FRAME_LEN];

    let mut times_ms = Vec::with_capacity(input_frames);
    let mut df = DeepFilterStream::new(
        &lib_path,
        &model_path,
        1,
        args.atten_lim,
        args.post_filter_beta,
        !args.no_focus,
    )?;

    let mut in_f = [0.0f32; FRAME_LEN];
    let mut out_f = [0.0f32; FRAME_LEN];
    let mut agc = if args.no_agc { None } else { Some(AdaptiveAgc::new()) };
    for i in 0..total_frames {
        let s = i * FRAME_LEN;
        in_f.copy_from_slice(&padded[s..s + FRAME_LEN]);
        let t0 = Instant::now();
        let lsnr = df.process_mono(&in_f, &mut out_f, 0);
        if let Some(ref mut a) = agc {
            a.apply(&mut out_f, lsnr);
        }
        let dt = t0.elapsed().as_secs_f64() * 1000.0;
        if i < input_frames {
            times_ms.push(dt);
        }
        enh_padded[s..s + FRAME_LEN].copy_from_slice(&out_f);
    }

    let out_spec = hound::WavSpec {
        channels: 1,
        sample_rate: SAMPLE_RATE,
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    let mut writer = hound::WavWriter::create(&out_path, out_spec).map_err(|e| e.to_string())?;
    for &sample in &enh_padded[ALGO_DELAY_SAMPLES..ALGO_DELAY_SAMPLES + n_samples] {
        let q = (sample.clamp(-1.0, 1.0) * 32767.0).round() as i16;
        writer.write_sample(q).map_err(|e| e.to_string())?;
    }
    writer.finalize().map_err(|e| e.to_string())?;

    let process_ms: f64 = times_ms.iter().sum();
    let mean_ms = if times_ms.is_empty() { 0.0 } else { process_ms / (times_ms.len() as f64) };
    let mut sorted = times_ms.clone();
    sorted.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let report = BenchOut {
        ok: true,
        engine: ENGINE_NAME,
        model_version: MODEL_VERSION,
        sample_rate: SAMPLE_RATE,
        input_sample_rate: orig_sr,
        channels: 1,
        duration_sec: (duration_sec * 10000.0).round() / 10000.0,
        process_ms: (process_ms * 1000.0).round() / 1000.0,
        rtf: ((process_ms / 1000.0) / duration_sec.max(1e-9) * 100000.0).round() / 100000.0,
        mean_frame_ms: (mean_ms * 10000.0).round() / 10000.0,
        p50_frame_ms: (percentile(&sorted, 50.0) * 10000.0).round() / 10000.0,
        p95_frame_ms: (percentile(&sorted, 95.0) * 10000.0).round() / 10000.0,
        p99_frame_ms: (percentile(&sorted, 99.0) * 10000.0).round() / 10000.0,
        max_frame_ms: (sorted.last().copied().unwrap_or(0.0) * 10000.0).round() / 10000.0,
        frame_ms: FRAME_MS,
        frame_count: input_frames,
        algorithmic_delay_ms: ALGO_DELAY_MS,
        output_wav: out_path.display().to_string(),
    };
    println!("{}", serde_json::to_string_pretty(&report).unwrap());
    Ok(ExitCode::SUCCESS)
}

const TAP_UID: &str = "app.crisp-local.driver.speaker-tap";

#[cfg(target_os = "macos")]
fn device_uid(spec: &str) -> &str {
    if spec.eq_ignore_ascii_case("Crisp Mic Sink") {
        "app.crisp-local.driver.mic-sink"
    } else if spec.eq_ignore_ascii_case("Crisp Speaker Tap") {
        TAP_UID
    } else {
        spec
    }
}

// Both backends feed the same interleaved Float32 ring-buffer callbacks.
enum Callback {
    Input(Box<dyn FnMut(&[f32]) + Send>),
    Output(Box<dyn FnMut(&mut [f32]) + Send>),
}

#[cfg(target_os = "macos")]
mod platform {
    use super::{device_uid, Callback, DevInfo};
    use coreaudio_sys::*;
    use std::ffi::{c_void, CStr};
    use std::mem::{offset_of, size_of, size_of_val};
    use std::{ptr, slice};

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {}

    const GLOBAL: u32 = kAudioObjectPropertyScopeGlobal;
    const SYSTEM: u32 = kAudioObjectSystemObject;
    const FRAMES: u32 = 256;

    fn address(selector: u32, scope: u32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress {
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain,
        }
    }

    fn scope(input: bool) -> u32 {
        if input {
            kAudioObjectPropertyScopeInput
        } else {
            kAudioObjectPropertyScopeOutput
        }
    }

    // Only used for fixed-size HAL values with the corresponding SDK type.
    unsafe fn property<T: Default>(id: u32, selector: u32) -> Option<T> {
        let mut value = T::default();
        let mut bytes = size_of::<T>() as u32;
        let status = AudioObjectGetPropertyData(
            id,
            &address(selector, GLOBAL),
            0,
            ptr::null(),
            &mut bytes,
            ptr::from_mut(&mut value).cast(),
        );
        (status == 0 && bytes as usize == size_of::<T>()).then_some(value)
    }

    // Both object IDs and AudioBufferList fit in u64-aligned storage.
    fn array(id: u32, selector: u32, scope: u32) -> Option<(Vec<u64>, usize)> {
        let addr = address(selector, scope);
        let mut bytes = 0;
        unsafe {
            if AudioObjectGetPropertyDataSize(id, &addr, 0, ptr::null(), &mut bytes) != 0
                || bytes == 0
            {
                return None;
            }
            let mut values = vec![0u64; (bytes as usize).div_ceil(size_of::<u64>())];
            let capacity = bytes;
            let status = AudioObjectGetPropertyData(
                id,
                &addr,
                0,
                ptr::null(),
                &mut bytes,
                values.as_mut_ptr().cast(),
            );
            (status == 0 && bytes <= capacity).then_some((values, bytes as usize))
        }
    }

    fn ids(id: u32, selector: u32, scope: u32) -> Option<Vec<u32>> {
        let (values, bytes) = array(id, selector, scope)?;
        if bytes % size_of::<u32>() != 0 {
            return None;
        }
        let ids =
            unsafe { slice::from_raw_parts(values.as_ptr().cast(), bytes / size_of::<u32>()) };
        Some(ids.to_vec())
    }

    fn alive(id: u32) -> bool {
        id != kAudioObjectUnknown
            && unsafe { property::<u32>(id, kAudioDevicePropertyDeviceIsAlive) }.unwrap_or(0) != 0
    }

    pub(super) fn translate_uid_to_device(uid: &str) -> Option<u32> {
        unsafe {
            let string = CFStringCreateWithBytes(
                ptr::null(),
                uid.as_ptr(),
                uid.len() as CFIndex,
                kCFStringEncodingUTF8,
                0,
            );
            if string.is_null() {
                return None;
            }
            let mut id = kAudioObjectUnknown;
            let mut bytes = size_of_val(&id) as u32;
            let status = AudioObjectGetPropertyData(
                SYSTEM,
                &address(kAudioHardwarePropertyTranslateUIDToDevice, GLOBAL),
                size_of_val(&string) as u32,
                ptr::from_ref(&string).cast(),
                &mut bytes,
                ptr::from_mut(&mut id).cast(),
            );
            CFRelease(string.cast());
            (status == 0 && bytes as usize == size_of_val(&id) && alive(id)).then_some(id)
        }
    }

    fn name(id: u32) -> Option<String> {
        unsafe {
            let string: CFStringRef = property(id, kAudioObjectPropertyName)?;
            if string.is_null() {
                return None;
            }
            let size =
                CFStringGetMaximumSizeForEncoding(CFStringGetLength(string), kCFStringEncodingUTF8)
                    + 1;
            let mut buf = vec![0; size as usize];
            let ok = CFStringGetCString(string, buf.as_mut_ptr(), size, kCFStringEncodingUTF8);
            CFRelease(string.cast());
            (ok != 0).then(|| CStr::from_ptr(buf.as_ptr()).to_string_lossy().into_owned())
        }
    }

    fn channels(id: u32, input: bool) -> Option<u16> {
        let (storage, bytes) = array(id, kAudioDevicePropertyStreamConfiguration, scope(input))?;
        let header = offset_of!(AudioBufferList, mBuffers);
        if bytes < header {
            return None;
        }
        let list = storage.as_ptr().cast::<AudioBufferList>();
        let count = unsafe { (*list).mNumberBuffers as usize };
        if count > (bytes - header) / size_of::<AudioBuffer>() {
            return None;
        }
        let buffers = unsafe { buffer_slice(list) };
        buffers.iter().try_fold(0u16, |n, b| {
            n.checked_add(b.mNumberChannels.try_into().ok()?)
        })
    }

    fn rate(id: u32) -> Option<u32> {
        let hz: f64 = unsafe { property(id, kAudioDevicePropertyNominalSampleRate)? };
        (hz.is_finite() && hz >= 1.0 && hz <= u32::MAX as f64).then(|| hz.round() as u32)
    }

    fn visible_devices() -> Result<Vec<u32>, String> {
        ids(SYSTEM, kAudioHardwarePropertyDevices, GLOBAL)
            .ok_or_else(|| "Cannot enumerate CoreAudio devices".into())
    }

    pub(super) fn list_devices() -> Result<Vec<DevInfo>, String> {
        Ok(visible_devices()?
            .into_iter()
            .enumerate()
            .map(|(index, id)| DevInfo {
                index,
                name: name(id).unwrap_or_else(|| format!("Device {index}")),
                in_channels: channels(id, true).unwrap_or(0),
                out_channels: channels(id, false).unwrap_or(0),
                default_rate: rate(id).unwrap_or(0),
            })
            .collect())
    }

    pub(super) struct Device {
        id: u32,
        pub name: String,
        pub channels: usize,
        pub rate: u32,
    }

    fn find_id(spec: &str, input: bool) -> Option<u32> {
        if spec.is_empty() || spec.eq_ignore_ascii_case("auto") {
            let selector = if input {
                kAudioHardwarePropertyDefaultInputDevice
            } else {
                kAudioHardwarePropertyDefaultOutputDevice
            };
            return unsafe { property(SYSTEM, selector) }.filter(|&id| alive(id));
        }
        if let Some(id) = translate_uid_to_device(device_uid(spec)) {
            return Some(id);
        }
        let lower = spec.to_lowercase();
        let mut partial = None;
        for id in visible_devices().ok()? {
            let Some(label) = name(id) else { continue };
            let label = label.to_lowercase();
            if label.contains(&lower) && alive(id) && channels(id, input).unwrap_or(0) > 0 {
                if label == lower {
                    return Some(id);
                }
                partial.get_or_insert(id);
            }
        }
        partial
    }

    pub(super) fn resolve_device(spec: &str, input: bool) -> Result<Device, String> {
        let direction = if input { "Input" } else { "Output" };
        let id = find_id(spec.trim(), input)
            .ok_or_else(|| format!("{direction} audio device not found: {spec}"))?;
        let name = name(id).unwrap_or_else(|| spec.to_owned());
        let rate = rate(id).ok_or_else(|| format!("Cannot read sample rate on {name}"))?;
        let channels = channels(id, input)
            .filter(|&n| n > 0)
            .ok_or_else(|| format!("No {direction} channels on {name}"))?;
        let streams = ids(id, kAudioDevicePropertyStreams, scope(input))
            .filter(|ids| !ids.is_empty())
            .ok_or_else(|| format!("Cannot read streams on {name}"))?;
        for stream in streams {
            let fmt: AudioStreamBasicDescription =
                unsafe { property(stream, kAudioStreamPropertyVirtualFormat) }
                    .ok_or_else(|| format!("Cannot read virtual format on {name}"))?;
            let stride = if fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
                1
            } else {
                fmt.mChannelsPerFrame
            };
            if fmt.mFormatID != kAudioFormatLinearPCM
                || fmt.mBitsPerChannel != 32
                || fmt.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian)
                    != kAudioFormatFlagIsFloat
                || fmt.mBytesPerFrame != stride * 4
            {
                return Err(format!("{name} requires a native Float32 virtual format"));
            }
        }
        Ok(Device {
            id,
            name,
            channels: channels.into(),
            rate,
        })
    }

    // HAL owns the variable-length list and sample memory for this callback only.
    unsafe fn buffer_slice<'a>(list: *const AudioBufferList) -> &'a [AudioBuffer] {
        slice::from_raw_parts(
            ptr::addr_of!((*list).mBuffers).cast(),
            (*list).mNumberBuffers as usize,
        )
    }

    struct Context {
        callback: Callback,
        channels: usize,
        scratch: Vec<f32>,
    }

    impl Context {
        unsafe fn process(&mut self, buffers: &[AudioBuffer]) {
            let mut channels = 0usize;
            let mut frames = None;
            for b in buffers {
                let width = b.mNumberChannels as usize;
                let bytes = b.mDataByteSize as usize;
                if width == 0
                    || b.mData.is_null()
                    || !b.mData.cast::<f32>().is_aligned()
                    || bytes % (4 * width) != 0
                {
                    return;
                }
                let n = bytes / (4 * width);
                if frames.is_some_and(|prev| prev != n) {
                    return;
                }
                frames = Some(n);
                channels += width;
            }
            if channels != self.channels {
                return;
            }
            let frames = frames.unwrap_or(0);
            if let [b] = buffers {
                // Usual case, including both Crisp helpers: no extra copies.
                let samples = b.mData.cast::<f32>();
                let len = frames * channels;
                match &mut self.callback {
                    Callback::Input(push) => push(slice::from_raw_parts(samples, len)),
                    Callback::Output(pull) => pull(slice::from_raw_parts_mut(samples, len)),
                }
                return;
            }

            // Multiple buffers can each contain one or more interleaved channels.
            // Chunk oversized callbacks without allocating on the audio thread.
            for start in (0..frames).step_by(FRAMES as usize) {
                let count = (frames - start).min(FRAMES as usize);
                let block = &mut self.scratch[..count * channels];
                if let Callback::Output(pull) = &mut self.callback {
                    pull(block);
                }
                let mut offset = 0;
                for b in buffers {
                    let width = b.mNumberChannels as usize;
                    let data = b.mData.cast::<f32>().add(start * width);
                    for (i, frame) in block.chunks_exact_mut(channels).enumerate() {
                        let group = &mut frame[offset..offset + width];
                        let ptr = data.add(i * width);
                        match self.callback {
                            Callback::Input(_) => {
                                ptr::copy_nonoverlapping(ptr, group.as_mut_ptr(), width)
                            }
                            Callback::Output(_) => {
                                ptr::copy_nonoverlapping(group.as_ptr(), ptr, width)
                            }
                        }
                    }
                    offset += width;
                }
                if let Callback::Input(push) = &mut self.callback {
                    push(block);
                }
            }
        }
    }

    unsafe extern "C" fn io_proc(
        _: u32,
        _: *const AudioTimeStamp,
        input: *const AudioBufferList,
        _: *const AudioTimeStamp,
        output: *mut AudioBufferList,
        _: *const AudioTimeStamp,
        client: *mut c_void,
    ) -> OSStatus {
        let context = &mut *client.cast::<Context>();
        let list = match context.callback {
            Callback::Input(_) => input,
            Callback::Output(_) => output.cast_const(),
        };
        if !list.is_null() {
            context.process(buffer_slice(list));
        }
        0
    }

    pub(super) struct Stream {
        device: u32,
        proc_id: AudioDeviceIOProcID,
        context: *mut Context,
    }

    impl Device {
        pub(super) fn open(&self, callback: Callback, bluetooth: bool) -> Result<Stream, String> {
            unsafe {
                if !bluetooth || property::<u32>(self.id, kAudioDevicePropertyIsHidden) == Some(1) {
                    // A fixed-size request is optional. Some devices only support their own quantum.
                    AudioObjectSetPropertyData(
                        self.id,
                        &address(kAudioDevicePropertyBufferFrameSize, GLOBAL),
                        0,
                        ptr::null(),
                        size_of::<u32>() as u32,
                        ptr::from_ref(&FRAMES).cast(),
                    );
                }
                let context = Box::into_raw(Box::new(Context {
                    callback,
                    channels: self.channels,
                    scratch: vec![0.0; FRAMES as usize * self.channels],
                }));
                let mut proc_id = None;
                let status =
                    AudioDeviceCreateIOProcID(self.id, Some(io_proc), context.cast(), &mut proc_id);
                if status != 0 || proc_id.is_none() {
                    drop(Box::from_raw(context));
                    return Err(format!(
                        "AudioDeviceCreateIOProcID on {}: {status}",
                        self.name
                    ));
                }
                let stream = Stream {
                    device: self.id,
                    proc_id,
                    context,
                };
                let status = AudioDeviceStart(self.id, proc_id);
                if status != 0 {
                    return Err(format!("AudioDeviceStart on {}: {status}", self.name));
                }
                Ok(stream)
            }
        }
    }

    impl Drop for Stream {
        fn drop(&mut self) {
            unsafe {
                // Stop synchronously before unregistering and reclaiming client data.
                let stop = AudioDeviceStop(self.device, self.proc_id);
                let destroy = AudioDeviceDestroyIOProcID(self.device, self.proc_id);
                if stop != 0 && destroy != 0 {
                    // This is a standalone helper. If HAL cannot confirm either
                    // operation, the callback may still own the context.
                    eprintln!("CoreAudio teardown failed (stop {stop}, destroy {destroy})");
                    std::process::exit(1);
                }
                drop(Box::from_raw(self.context));
            }
        }
    }

    #[test]
    fn interleaved_and_planar_callbacks_preserve_channel_order() {
        use ringbuf::traits::{Consumer, Producer, Split};
        use ringbuf::HeapRb;

        fn buffer(samples: &mut [f32], channels: u32) -> AudioBuffer {
            AudioBuffer {
                mNumberChannels: channels,
                mDataByteSize: size_of_val(samples) as u32,
                mData: samples.as_mut_ptr().cast(),
            }
        }

        // Cross a scratch-block boundary in both directions.
        let n = FRAMES as usize + 7;
        let mut left: Vec<_> = (0..n).map(|i| i as f32).collect();
        let mut right: Vec<_> = left.iter().map(|&v| -v).collect();
        let mut stereo = vec![0.0; 2 * n];
        let (mut prod, mut cons) = HeapRb::<f32>::new(2 * n).split();
        let mut input = Context {
            callback: Callback::Input(Box::new(move |data| {
                assert_eq!(prod.push_slice(data), data.len())
            })),
            channels: 2,
            scratch: vec![0.0; 2 * FRAMES as usize],
        };
        let mut output = Context {
            callback: Callback::Output(Box::new(move |data| {
                assert_eq!(cons.pop_slice(data), data.len())
            })),
            channels: 2,
            scratch: vec![0.0; 2 * FRAMES as usize],
        };
        unsafe {
            input.process(&[buffer(&mut left, 1), buffer(&mut right, 1)]);
            output.process(&[buffer(&mut stereo, 2)]);
        }
        for (i, pair) in stereo.chunks_exact(2).enumerate() {
            assert_eq!(pair, [left[i], right[i]]);
        }
        left.fill(0.0);
        right.fill(0.0);
        unsafe {
            input.process(&[buffer(&mut stereo, 2)]);
            output.process(&[buffer(&mut left, 1), buffer(&mut right, 1)]);
        }
        for i in 0..n {
            assert_eq!([left[i], right[i]], [i as f32, -(i as f32)]);
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::{Callback, DevInfo, SAMPLE_RATE};
    use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
    use cpal::{BufferSize, Device, StreamConfig};
    pub(super) fn list_devices() -> Result<Vec<DevInfo>, String> {
        let host = cpal::default_host();
        let mut list = Vec::new();
        for (idx, d) in host.devices().map_err(|e| e.to_string())?.enumerate() {
            let name = d.name().unwrap_or_else(|_| format!("Device {idx}"));
            let in_cfg = d.default_input_config().ok();
            let out_cfg = d.default_output_config().ok();
            let in_ch = in_cfg.as_ref().map(|c| c.channels()).unwrap_or(0);
            let out_ch = out_cfg.as_ref().map(|c| c.channels()).unwrap_or(0);
            let rate = in_cfg
                .as_ref()
                .map(|c| c.sample_rate().0)
                .or_else(|| out_cfg.as_ref().map(|c| c.sample_rate().0))
                .unwrap_or(SAMPLE_RATE);
            list.push(DevInfo {
                index: idx,
                name,
                in_channels: in_ch,
                out_channels: out_ch,
                default_rate: rate,
            });
        }
        Ok(list)
    }
    fn find_device(spec: &str, is_input: bool) -> Result<Device, String> {
        let host = cpal::default_host();
        let trimmed = spec.trim();
        if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
            return if is_input {
                host.default_input_device()
                    .ok_or_else(|| "No default input device".into())
            } else {
                host.default_output_device()
                    .ok_or_else(|| "No default output device".into())
            };
        }
        let devs: Vec<Device> = if is_input {
            host.input_devices().map_err(|e| e.to_string())?.collect()
        } else {
            host.output_devices().map_err(|e| e.to_string())?.collect()
        };
        let lower = trimmed.to_lowercase();
        for d in &devs {
            if let Ok(n) = d.name() {
                if n.to_lowercase() == lower {
                    return Ok(d.clone());
                }
            }
        }
        for d in &devs {
            if let Ok(n) = d.name() {
                if n.to_lowercase().contains(&lower) {
                    return Ok(d.clone());
                }
            }
        }
        Err(format!(
            "{} audio device not found: {trimmed}",
            if is_input { "Input" } else { "Output" }
        ))
    }

    pub(super) struct Endpoint {
        device: Device,
        config: StreamConfig,
        pub name: String,
        pub rate: u32,
        pub channels: usize,
    }

    pub(super) fn resolve_device(spec: &str, input: bool) -> Result<Endpoint, String> {
        let device = find_device(spec, input)?;
        let name = device.name().unwrap_or_else(|_| spec.into());
        let mut config = if input {
            device.default_input_config()
        } else {
            device.default_output_config()
        }
        .map_err(|e| e.to_string())?
        .config();
        if !input {
            config.channels = config.channels.min(2);
        }
        Ok(Endpoint {
            device,
            name,
            rate: config.sample_rate.0,
            channels: config.channels.into(),
            config,
        })
    }

    impl Endpoint {
        pub(super) fn open(
            &self,
            callback: Callback,
            bluetooth: bool,
        ) -> Result<cpal::Stream, String> {
            let mut config = self.config.clone();
            if !bluetooth {
                config.buffer_size = BufferSize::Fixed(256);
            }
            let stream = match callback {
                Callback::Input(mut push) => self.device.build_input_stream(
                    &config,
                    move |data, _| push(data),
                    |err| eprintln!("Input stream error: {err}"),
                    None,
                ),
                Callback::Output(mut pull) => self.device.build_output_stream(
                    &config,
                    move |data, _| pull(data),
                    |err| eprintln!("Output stream error: {err}"),
                    None,
                ),
            }
            .map_err(|e| e.to_string())?;
            stream.play().map_err(|e| e.to_string())?;
            Ok(stream)
        }
    }
}

fn is_speaker_path(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.contains("blackhole 16ch") || name.contains("crisp speaker") || name == TAP_UID
}

fn cmd_live(args: &Args) -> Result<ExitCode, String> {
    install_bypass_signals(args.bypass);
    let (Some(lib_path), Some(model_path)) =
        find_assets(args.lib_path.as_deref(), args.model_path.as_deref())
    else {
        return Err("Cached libdeepfilter.dylib or DeepFilterNet3_onnx.tar.gz not found".into());
    };

    let in_dev = platform::resolve_device(&args.in_device, true)?;
    let out_dev = platform::resolve_device(&args.out_device, false)?;
    let (in_name, out_name) = (&in_dev.name, &out_dev.name);
    let (in_sr, out_sr) = (in_dev.rate, out_dev.rate);
    let (in_ch, out_ch) = (in_dev.channels, out_dev.channels);
    let is_bt = in_sr < 44_100 || out_sr < 44_100;

    let is_speaker_path = is_speaker_path(in_name);
    let use_focus = !is_speaker_path && !args.no_focus;

    let mut df = DeepFilterStream::new(
        &lib_path,
        &model_path,
        1,
        args.atten_lim,
        args.post_filter_beta,
        use_focus,
    )?;
    df.warmup(10);

    // Wait-free lock-free SPSC ring buffers: zero mutexes in CoreAudio HAL callbacks
    let in_cap = ((in_sr as usize) * if is_bt { 200 } else { 100 } / 1000).max(2048);
    let out_cap = ((out_sr as usize) * if is_bt { 200 } else { 100 } / 1000).max(2048);
    let (mut in_prod, mut in_cons) = HeapRb::<f32>::new(in_cap).split();
    let (mut out_prod, mut out_cons) = HeapRb::<f32>::new(out_cap).split();

    let stop = Arc::new(AtomicBool::new(false));
    let in_overruns = Arc::new(AtomicU64::new(0));
    let out_underruns = Arc::new(AtomicU64::new(0));

    {
        let stop_sig = Arc::clone(&stop);
        let _ = ctrlc::set_handler(move || {
            stop_sig.store(true, Ordering::SeqCst);
        });
    }

    let stop_in = Arc::clone(&stop);
    let over_in = Arc::clone(&in_overruns);
    let speaker_stereo = is_speaker_path && in_ch >= 2;
    let _in_stream = in_dev.open(
        Callback::Input(Box::new(move |data: &[f32]| {
            if stop_in.load(Ordering::Relaxed) {
                return;
            }
            let frames = data.len() / in_ch.max(1);
            if in_prod.vacant_len() < frames {
                over_in.fetch_add(1, Ordering::Relaxed);
            }
            if in_ch == 1 {
                let _ = in_prod.push_slice(data);
            } else if speaker_stereo {
                // Speaker route: mix stereo channels 1+2 only
                for f in 0..frames {
                    let base = f * in_ch;
                    let mono = 0.5 * (data[base] + data[base + 1]);
                    let _ = in_prod.try_push(mono);
                }
            } else {
                let inv = 1.0 / (in_ch as f32);
                for f in 0..frames {
                    let base = f * in_ch;
                    let mut sum = 0.0f32;
                    for c in 0..in_ch {
                        sum += data[base + c];
                    }
                    let _ = in_prod.try_push(sum * inv);
                }
            }
        })),
        is_bt,
    )?;

    // One 10 ms DSP hop (480 samples) cannot cover two 256-frame HAL callbacks.
    // Wait for the second hop before starting or resuming playback.
    let preroll_frames = ((out_sr as usize) * if is_bt { 30 } else { 12 }) / 1000;
    let reprime_frames = (out_sr as usize) * 12 / 1000;
    let mut drainer = OutputDrainer::new(preroll_frames, reprime_frames);
    let mut mono_out_scratch = vec![0.0f32; 4096];

    let stop_out = Arc::clone(&stop);
    let under_out = Arc::clone(&out_underruns);
    let _out_stream = out_dev.open(
        Callback::Output(Box::new(move |data: &mut [f32]| {
            if stop_out.load(Ordering::Relaxed) {
                data.fill(0.0);
                return;
            }
            let frames = data.len() / out_ch.max(1);
            if mono_out_scratch.len() < frames {
                // Guard against unexpectedly huge HAL callback without panicking
                data.fill(0.0);
                return;
            }
            let mono = &mut mono_out_scratch[..frames];
            drainer.drain_mono(&mut out_cons, mono, &under_out);
            if out_ch == 1 {
                data.copy_from_slice(mono);
            } else {
                for f in 0..frames {
                    let v = mono[f];
                    let base = f * out_ch;
                    for c in 0..out_ch {
                        data[base + c] = v;
                    }
                }
            }
        })),
        is_bt,
    )?;

    let _ = writeln!(
        io::stderr(),
        "LIVE DF3 [rust-native]: {in_name} ({in_sr} Hz, {in_ch}ch) -> DeepFilterNet3 48 kHz (10 ms hop, ~30 ms algo, focus={use_focus}) -> {out_name} ({out_sr} Hz, {out_ch}ch). Ctrl-C stops."
    );

    let mut in_resampler = StreamingResampler::new(in_sr, SAMPLE_RATE);
    let mut out_resampler = StreamingResampler::new(SAMPLE_RATE, out_sr);
    let mut raw_buf = vec![0.0f32; 1024];
    let mut resampled_in = Vec::with_capacity(2048);
    let mut resampled_out = Vec::with_capacity(2048);
    let mut pending_48k: VecDeque<f32> = VecDeque::with_capacity(FRAME_LEN * 4);
    let mut frame_in = [0.0f32; FRAME_LEN];
    let mut frame_out = [0.0f32; FRAME_LEN];

    let mut frames_done: u64 = 0;
    let mut total_ms: f64 = 0.0;
    let mut last_status = Instant::now();
    let mut last_metric = Instant::now();
    let use_agc = !args.no_agc;
    let mut agc = if use_agc { Some(AdaptiveAgc::new()) } else { None };
    let meter = SpectrumMeter16::new();
    let mut prev_bypass = args.bypass;
    let min_in_pop = ((in_sr as usize) / 200).max(64); // wake every ~5 ms
    // Active clock-drift caps prevent +100-200 ms latency creep across 60-90 min calls
    let in_trim_high = ((in_sr as usize) * if is_bt { 90 } else { 45 }) / 1000;
    let in_trim_target = ((in_sr as usize) * if is_bt { 35 } else { 15 }) / 1000;
    let out_trim_high = ((out_sr as usize) * if is_bt { 90 } else { 45 }) / 1000;

    promote_dsp_thread_qos();

    while !stop.load(Ordering::Relaxed) {
        let mut avail = in_cons.occupied_len();
        if avail > in_trim_high {
            let drop_n = avail - in_trim_target;
            let _ = in_cons.skip(drop_n);
            in_overruns.fetch_add(1, Ordering::Relaxed);
            avail = in_cons.occupied_len();
        }
        if avail < min_in_pop {
            thread::sleep(Duration::from_micros(600));
            continue;
        }
        let n = avail.min(raw_buf.len());
        let got = in_cons.pop_slice(&mut raw_buf[..n]);
        in_resampler.process(&raw_buf[..got], &mut resampled_in);
        pending_48k.extend(resampled_in.iter().copied());

        while pending_48k.len() >= FRAME_LEN && !stop.load(Ordering::Relaxed) {
            for slot in &mut frame_in {
                *slot = pending_48k.pop_front().unwrap_or(0.0);
            }
            let t0 = Instant::now();
            let is_bypass = BYPASS_FLAG.load(Ordering::Relaxed);
            let lsnr = if is_bypass {
                if !prev_bypass {
                    // 10 ms linear crossfade from DF3 to raw audio (zero click)
                    let mut tmp = [0.0f32; FRAME_LEN];
                    let _ = df.process_mono(&frame_in, &mut tmp, 0);
                    let denom = (FRAME_LEN - 1) as f32;
                    for i in 0..FRAME_LEN {
                        let w = (i as f32) / denom;
                        frame_out[i] = tmp[i] * (1.0 - w) + frame_in[i] * w;
                    }
                } else {
                    frame_out.copy_from_slice(&frame_in);
                }
                0.0
            } else {
                let l = df.process_mono(&frame_in, &mut frame_out, 0);
                if let Some(ref mut a) = agc {
                    a.apply(&mut frame_out, l);
                }
                if prev_bypass {
                    // 10 ms linear crossfade from raw audio into DF3 (zero click)
                    let denom = (FRAME_LEN - 1) as f32;
                    for i in 0..FRAME_LEN {
                        let w = (i as f32) / denom;
                        frame_out[i] = frame_in[i] * (1.0 - w) + frame_out[i] * w;
                    }
                }
                l
            };
            prev_bypass = is_bypass;
            let dt = t0.elapsed().as_secs_f64() * 1000.0;

            out_resampler.process(&frame_out, &mut resampled_out);
            if out_prod.occupied_len() <= out_trim_high {
                let _ = out_prod.push_slice(&resampled_out);
            } else {
                in_overruns.fetch_add(1, Ordering::Relaxed);
            }

            frames_done += 1;
            total_ms += dt;

            if last_metric.elapsed() >= Duration::from_millis(50) {
                let m = MetricLine {
                    in_rms: (PostProcessor::rms(&frame_in) * 10000.0).round() / 10000.0,
                    out_rms: (PostProcessor::rms(&frame_out) * 10000.0).round() / 10000.0,
                    lsnr: (lsnr * 10.0).round() / 10.0,
                    bypass: is_bypass,
                    in_bands: meter.bands(&frame_in),
                    out_bands: meter.bands(&frame_out),
                };
                if let Ok(line) = serde_json::to_string(&m) {
                    let _ = writeln!(io::stderr(), "METRIC {line}");
                    let _ = io::stderr().flush();
                }
                last_metric = Instant::now();
            }

            if last_status.elapsed() >= Duration::from_secs(1) {
                let avg = total_ms / (frames_done.max(1) as f64);
                let _ = writeln!(
                    io::stderr(),
                    "DF3 live | {avg:5.2} ms/10ms | LSNR {lsnr:+5.1} dB | bypass={} agc={} | in_over={} out_under={}",
                    if is_bypass { 1 } else { 0 },
                    if use_agc { 1 } else { 0 },
                    in_overruns.load(Ordering::Relaxed),
                    out_underruns.load(Ordering::Relaxed)
                );
                let _ = io::stderr().flush();
                last_status = Instant::now();
            }
        }
    }

    let avg = total_ms / (frames_done.max(1) as f64);
    let _ = writeln!(
        io::stderr(),
        "\nStopped native Rust DeepFilterNet3 ({frames_done} frames, mean {avg:.2} ms/10ms frame)."
    );
    Ok(ExitCode::SUCCESS)
}

fn main() -> ExitCode {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("Error: {e}");
            return ExitCode::from(64);
        }
    };
    let res = if args.check {
        cmd_check(&args)
    } else if args.list_devices {
        cmd_list_devices()
    } else if args.benchmark {
        cmd_benchmark(&args)
    } else {
        cmd_live(&args)
    };
    match res {
        Ok(code) => code,
        Err(e) => {
            eprintln!("Error: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_helper_prefers_frameworks_and_finds_resource_model() {
        use std::fs;
        let root = env::temp_dir().join(format!("crisp-assets-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let contents = root.join("Crisp.app/Contents");
        let exe = contents.join("Helpers/crisp-df-native");
        let lib = contents.join("Frameworks/libdeepfilter.dylib");
        let fallback = contents.join("Resources/libdeepfilter.dylib");
        let model = contents.join("Resources/DeepFilterNet3_onnx.tar.gz");
        for path in [&exe, &lib, &fallback, &model] {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            File::create(path).unwrap();
        }
        assert_eq!(bundle_assets(Some(&exe)), (Some(lib.clone()), Some(model.clone())));
        fs::remove_file(lib).unwrap();
        assert_eq!(bundle_assets(Some(&exe)), (Some(fallback), Some(model)));
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn helper_names_map_to_uids_and_literal_uids_are_preserved() {
        for name in ["Crisp Mic Sink", "CRISP mic sink"] {
            assert_eq!(device_uid(name), "app.crisp-local.driver.mic-sink");
        }
        for name in ["Crisp Speaker Tap", "crisp SPEAKER tap"] {
            assert_eq!(device_uid(name), "app.crisp-local.driver.speaker-tap");
        }
        assert_eq!(device_uid("USB:MixedCase-42"), "USB:MixedCase-42");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn missing_uid_is_not_a_device() {
        assert_eq!(platform::translate_uid_to_device("app.crisp-local.nonexistent-device"), None);
    }

    #[test]
    fn caller_audio_never_uses_near_field_focus() {
        assert!(is_speaker_path("Crisp SPEAKER Tap"));
        assert!(is_speaker_path("app.crisp-local.driver.speaker-tap"));
        assert!(is_speaker_path("APP.CRISP-LOCAL.DRIVER.SPEAKER-TAP"));
        assert!(is_speaker_path("USB / BlackHole 16CH"));
        assert!(!is_speaker_path("Crisp Microphone"));
        assert!(!is_speaker_path("BlackHole 2ch"));
    }

    #[test]
    fn resampler_roundtrip_zero_click_and_exact_pitch() {
        let mut r_down = StreamingResampler::new(48_000, 16_000);
        let mut r_up = StreamingResampler::new(16_000, 48_000);
        let n = 48_000;
        let sig: Vec<f32> = (0..n)
            .map(|i| 0.5 * (2.0 * std::f32::consts::PI * 440.0 * (i as f32) / 48_000.0).sin())
            .collect();
        let mut mid = Vec::new();
        let mut out = Vec::new();
        let mut all = Vec::with_capacity(n);
        for chunk in sig.chunks(480) {
            r_down.process(chunk, &mut mid);
            r_up.process(&mid, &mut out);
            all.extend_from_slice(&out);
        }
        assert!((all.len() as isize - n as isize).abs() < 64);
        let seg = &all[4800..40_000];
        let max_step = seg
            .windows(2)
            .map(|w| (w[1] - w[0]).abs())
            .fold(0.0f32, f32::max);
        assert!(max_step < 0.045, "Click discontinuity detected: max_step={max_step}");
    }

    #[test]
    fn postprocessor_spares_natural_speech_dips() {
        let mut pp = PostProcessor::new(true);
        let mut loud = [0.0f32; FRAME_LEN];
        let mut dip = [0.0f32; FRAME_LEN];
        for i in 0..FRAME_LEN {
            let s = (2.0 * std::f32::consts::PI * 220.0 * (i as f32) / 48_000.0).sin();
            loud[i] = 0.14 * s;
            dip[i] = 0.045 * s; // ~-10 dB dip
        }
        for _ in 0..30 {
            let mut o = loud;
            pp.apply(&loud, &mut o, 12.0);
        }
        for _ in 0..20 {
            let mut o = dip;
            pp.apply(&dip, &mut o, 6.0);
            assert!(pp.res_gain >= 0.99, "Voice dip pumped: gain={}", pp.res_gain);
        }
    }

    #[test]
    fn output_drainer_primes_and_fast_reprimes() {
        let (mut prod, mut cons) = HeapRb::<f32>::new(4096).split();
        let under = AtomicU64::new(0);
        let mut drainer = OutputDrainer::new(1440, 576);
        let mut out = vec![0.0f32; 480];

        prod.push_slice(&vec![0.5f32; 720]);
        drainer.drain_mono(&mut cons, &mut out, &under);
        assert!(out.iter().all(|&x| x == 0.0));
        assert_eq!(under.load(Ordering::Relaxed), 0);

        prod.push_slice(&vec![0.5f32; 720]);
        drainer.drain_mono(&mut cons, &mut out, &under);
        assert!((out[300] - 0.5).abs() < 1e-5);

        // Drain rest + trigger underrun -> switches to 576-sample fast reprime
        drainer.drain_mono(&mut cons, &mut out, &under);
        drainer.drain_mono(&mut cons, &mut out, &under);
        drainer.drain_mono(&mut cons, &mut out, &under);
        assert!(under.load(Ordering::Relaxed) >= 1);

        prod.push_slice(&vec![0.4f32; 576]);
        drainer.drain_mono(&mut cons, &mut out, &under);
        assert!((out[300] - 0.4).abs() < 1e-5);
    }

    #[test]
    fn agc_lifts_quiet_speech_without_clipping() {
        let mut agc = AdaptiveAgc::new();
        let mut quiet = [0.0f32; FRAME_LEN];
        for i in 0..FRAME_LEN {
            quiet[i] = 0.006 * (2.0 * std::f32::consts::PI * 300.0 * (i as f32) / 48_000.0).sin();
        }
        let mut last = quiet;
        for _ in 0..80 {
            last = quiet;
            agc.apply(&mut last, 10.0);
        }
        let out_rms = PostProcessor::rms(&last);
        let max_abs = last.iter().fold(0.0f32, |m, &x| m.max(x.abs()));
        assert!(out_rms > 0.04, "AGC failed to lift quiet speech: out_rms={out_rms}");
        assert!(max_abs <= 0.96, "AGC clipped: max_abs={max_abs}");
    }

    #[test]
    fn spectrum_meter_detects_tone_band() {
        let meter = SpectrumMeter16::new();
        let mut tone = [0.0f32; FRAME_LEN];
        for i in 0..FRAME_LEN {
            tone[i] = 0.5 * (2.0 * std::f32::consts::PI * 1000.0 * (i as f32) / 48_000.0).sin();
        }
        let bands = meter.bands(&tone);
        let peak_band = bands
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.partial_cmp(b.1).unwrap())
            .unwrap();
        assert!(peak_band.0 >= 6 && peak_band.0 <= 9, "1kHz tone landed in unexpected band {:?}", peak_band);
        assert!(*peak_band.1 > 0.6, "1kHz tone energy too low: {}", peak_band.1);
    }
}
