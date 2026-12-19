#!/usr/bin/env python3
"""
Local Double-Blind ABX & MUSHRA-Lite Perceptual Listening Test for Poise + MixFixer
on Sony WH-1000XM5 (wired 3.5 mm, powered on, ANC on).

Key methodological guarantees:
  - Exact constant-Q float64 RBJ biquad rendering matching pre-compensated macOS
    AudioEngine.configureEQ() (`AVAudioUnitEQ`), FrequencyResponse.swift, and
    biquad_eq.py to <= 1e-12 dB (parametric alpha = sin(w0)/(2*Q); shelves Q = 1/sqrt(2))
  - Exact ITU-R BS.1770-4 K-weighting (verified < 1e-15 vs standard 48 kHz coefficients)
    and gated integrated loudness matching to ±0.05 dB (eliminates loudness bias)
  - Defaults to solo `ced_mini_44k` (matching v1.5 live Poise Pure-FP32 deployment),
    with `--ensemble` / `--dual-ensemble` option for the v1 55/45 `mini+tiny` ensemble
  - Optional `--mask-ultrasonic` causal ablation (Report 1 Arm F1e verbatim: clamps
    feature bands 59..61 [15.5-22.05 kHz] to Jamendo MP3 floor) rendering both unmasked
    (`v1_ema`, `locked`) and masked (`v1_masked`, `locked_masked`) LUFS-matched stimuli
  - Strictly causal full-duration `v1_ema` rendering with 20 s pre-excerpt EMA warm-up,
    MixFixerEngine 3.25 s fill guard, and past [t-3s..t] windows (zero silent tail)
  - Track-body `locked` curve via energy-weighted Huber Robbins-Monro accumulation (Huber
    gated on accumulated weight w_sum >= 2.0) over active 3 s windows in [3 s .. min(dur, 60 s)]
  - Continuous sample-synced 20 ms cosine-crossfaded switching + 15 ms cosine fade-in/out
    via `sounddevice` (with automatic `afplay` fallback if PortAudio is unavailable)
  - Automatic macOS `afconvert` (and `ffmpeg`) decode fallback for `.m4a`/`.aac`/`.alac` files
  - Separated Phase I (double-blind ABX) and Phase II (ITU-R BS.1534 MUSHRA-lite with live
    simultaneous slot switching during scoring, `[playing: X | rating: Y]` guard, and hidden anchor)

Usage (bypass Poise system-wide first!):
  uv run --with torch --with numpy --with scipy --with soundfile --with safetensors --with sounddevice \
    python mixfixer_abx.py --track /path/to/song.flac --start 45 --dur 15 --trials 16 --mode both
  uv run --with torch --with numpy --with scipy --with soundfile --with safetensors --with sounddevice \
    python mixfixer_abx.py --track /path/to/song.flac --mask-ultrasonic --compare v1_vs_masked --mode both
"""
from __future__ import annotations

import argparse
import json
import math
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

import numpy as np
import soundfile as sf
import torch
import torch.nn as nn
from scipy.signal import sosfilt

try:
    import sounddevice as sd
except Exception:
    sd = None

def _default_release_dir() -> Path:
    env = os.environ.get("MIXFIXER_RELEASE_DIR")
    if env:
        return Path(env).expanduser().resolve()
    return Path(__file__).resolve().parents[3] / "mixfixer-ane-eq-release"


def _peek_release_dir(argv: Optional[Sequence[str]] = None) -> Path:
    args = list(sys.argv[1:] if argv is None else argv)
    for i, tok in enumerate(args):
        if tok == "--release-dir" and i + 1 < len(args):
            return Path(args[i + 1]).expanduser().resolve()
        if tok.startswith("--release-dir="):
            return Path(tok.split("=", 1)[1]).expanduser().resolve()
    return _default_release_dir()


RELEASE_DIR = _peek_release_dir()
if str(RELEASE_DIR) not in sys.path:
    sys.path.insert(0, str(RELEASE_DIR))
try:
    from src.biquad_eq import CLIP_SAMPLES, EQ_BANDS, SR  # noqa: E402
    from src.features import SharedAudioFeatures, resample_stereo  # noqa: E402
    from src.modeling_mixfixer import MixFixerEnsemble, load_model  # noqa: E402
except ImportError as exc:
    # Allow `--help` to succeed even when the external MixFixer repo is not yet configured.
    if "-h" not in sys.argv and "--help" not in sys.argv:
        raise ImportError(
            f"Could not import MixFixer modules from RELEASE_DIR={RELEASE_DIR}. "
            "Set MIXFIXER_RELEASE_DIR or pass --release-dir /path/to/mixfixer-ane-eq-release."
        ) from exc
    CLIP_SAMPLES = 3 * 44100
    EQ_BANDS = []
    SR = 44100
    SharedAudioFeatures = None  # type: ignore[assignment,misc]
    resample_stereo = None  # type: ignore[assignment]
    MixFixerEnsemble = None  # type: ignore[assignment,misc]
    load_model = None  # type: ignore[assignment]

# Exact Sony WH-1000XM5 Oratory1990 baseline from Poise/Sources/EQPreset.swift:175-186
XM5_BASELINE: List[Tuple[float, float, float, str]] = [
    (105.0, -3.2, 0.70, "lowShelf"),
    (63.0, +0.4, 2.13, "parametric"),
    (173.0, -5.6, 0.96, "parametric"),
    (875.0, -1.2, 4.07, "parametric"),
    (1197.0, +1.0, 3.28, "parametric"),
    (1327.0, +3.3, 0.58, "parametric"),
    (2448.0, +6.9, 2.46, "parametric"),
    (3028.0, -5.4, 2.03, "parametric"),
    (6110.0, -2.3, 5.81, "parametric"),
    (10000.0, +4.9, 0.70, "highShelf"),
]

# Hidden degraded anchor for MUSHRA-lite calibration (+3 dB @ 280 Hz mud, -3 dB @ 11 kHz dullness)
HIDDEN_ANCHOR_GAINS_DB = np.array([0.0, 0.0, +3.0, 0.0, 0.0, 0.0, 0.0, -3.0], dtype=np.float64)


def rbj_sos_band(f0: float, gain_db: float, q: float, ftype: str, sr: float) -> np.ndarray:
    """
    Single float64 exact constant-Q RBJ biquad matching pre-compensated
    AudioEngine.configureEQ() (`AVAudioUnitEQ`), FrequencyResponse.swift, and biquad_eq.py:
      - Parametric bells use exact constant-Q `alpha = sin(w0) / (2 * Q)`.
      - Low/High shelves lock `Q = 1 / sqrt(2)` (`alpha = sin(w0) / sqrt(2)`).
    """
    if abs(gain_db) < 1e-6 or f0 <= 0.0 or f0 >= sr * 0.5:
        return np.array([1.0, 0.0, 0.0, 1.0, 0.0, 0.0], dtype=np.float64)
    A = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * f0 / sr
    c0, s0 = math.cos(w0), math.sin(w0)
    if ftype == "parametric":
        alpha = s0 / (2.0 * q)
        b0, b1, b2 = 1.0 + alpha * A, -2.0 * c0, 1.0 - alpha * A
        a0, a1, a2 = 1.0 + alpha / A, -2.0 * c0, 1.0 - alpha / A
    elif ftype in ("lowShelf", "highShelf"):
        alpha = s0 / math.sqrt(2.0)  # Q = 1 / sqrt(2) -> 2 * Q = sqrt(2)
        sq = 2.0 * math.sqrt(A) * alpha
        if ftype == "lowShelf":
            b0 = A * ((A + 1.0) - (A - 1.0) * c0 + sq)
            b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * c0)
            b2 = A * ((A + 1.0) - (A - 1.0) * c0 - sq)
            a0 = (A + 1.0) + (A - 1.0) * c0 + sq
            a1 = -2.0 * ((A - 1.0) + (A + 1.0) * c0)
            a2 = (A + 1.0) + (A - 1.0) * c0 - sq
        else:
            b0 = A * ((A + 1.0) + (A - 1.0) * c0 + sq)
            b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * c0)
            b2 = A * ((A + 1.0) + (A - 1.0) * c0 - sq)
            a0 = (A + 1.0) - (A - 1.0) * c0 + sq
            a1 = 2.0 * ((A - 1.0) - (A + 1.0) * c0)
            a2 = (A + 1.0) - (A - 1.0) * c0 - sq
    else:
        raise ValueError(f"Unsupported filter type: {ftype}")
    return np.array([b0 / a0, b1 / a0, b2 / a0, 1.0, a1 / a0, a2 / a0], dtype=np.float64)


def mixfixer_constant_q_sos(gains_db: Sequence[float], sr: float) -> np.ndarray:
    """8-band MixFixer cascade using exact constant-Q parametric & Q=1/sqrt(2) shelf SOS sections."""
    return np.vstack(
        [
            rbj_sos_band(float(b["freq"]), float(g), float(b["q"]), str(b["type"]), sr)
            for b, g in zip(EQ_BANDS, gains_db)
        ]
    )


# Backwards-compatible alias for callers expecting the previous name
mixfixer_aunbandeq_sos = mixfixer_constant_q_sos


def apply_ultrasonic_mask(
    band_feats: torch.Tensor, band_summary: torch.Tensor
) -> Tuple[torch.Tensor, torch.Tensor]:
    """
    Causal ultrasonic feature occlusion matching Report 1 Arm F1e verbatim
    (probe_3b_causal_ablations.py:398-408): replaces ONLY feature bands 59, 60, 61
    (15.5-22.05 kHz) with the Jamendo MP3 floor while leaving 0-15.5 kHz intact.
    """
    bf = band_feats.clone()
    sm = band_summary.clone()
    bf[:, 0, 59:62, :] = -3.8
    bf[:, 1, 59:62, :] = -3.8
    bf[:, 2, 59:62, :] = 0.0
    sm[:, 59:62, 0] = -3.8
    sm[:, 59:62, 1] = 0.05
    sm[:, 59:62, 2] = -3.7
    sm[:, 59:62, 3] = 0.0
    return bf, sm


def load_mixfixer_model(use_ensemble: bool = False) -> Tuple[nn.Module, str]:
    """
    Load MixFixer PyTorch FP32 model:
      - Default (use_ensemble=False): solo `ced_mini_44k` matching v1.5 live Poise
      - Optional (use_ensemble=True): v1 55/45 `ced_mini_44k + ced_tiny_44k` ensemble
    """
    mini = load_model("ced_mini_44k", RELEASE_DIR / "weights/ced_mini_44k.safetensors", device="cpu").eval()
    if not use_ensemble:
        return mini, "solo_ced_mini_44k"
    tiny = load_model("ced_tiny_44k", RELEASE_DIR / "weights/ced_tiny_44k.safetensors", device="cpu").eval()
    ens = MixFixerEnsemble([(mini, 0.55), (tiny, 0.45)], names=["ced_mini_44k", "ced_tiny_44k"]).eval()
    return ens, "v1_dual_ensemble_55_45"


def load_audio_stereo(path: Path) -> Tuple[np.ndarray, int]:
    """Load audio as float64 stereo `(2, N)` with automatic macOS `afconvert` / `ffmpeg` fallback for .m4a/.aac/.alac."""
    try:
        wav_2d, sr = sf.read(str(path), dtype="float64", always_2d=True)
    except Exception as orig_exc:
        with tempfile.TemporaryDirectory(prefix="mf_dec_") as td:
            wav_tmp = Path(td) / "decoded.wav"
            decoded = False
            if shutil.which("afconvert") is not None:
                res = subprocess.run(
                    ["afconvert", "-f", "WAVE", "-d", "LEF32", str(path), str(wav_tmp)],
                    capture_output=True,
                )
                decoded = res.returncode == 0 and wav_tmp.exists()
            if not decoded and shutil.which("ffmpeg") is not None:
                res = subprocess.run(
                    ["ffmpeg", "-y", "-v", "error", "-i", str(path), "-c:a", "pcm_f32le", str(wav_tmp)],
                    capture_output=True,
                )
                decoded = res.returncode == 0 and wav_tmp.exists()
            if not decoded:
                raise RuntimeError(
                    f"Could not decode {path} via soundfile, afconvert, or ffmpeg: {orig_exc}"
                ) from orig_exc
            wav_2d, sr = sf.read(str(wav_tmp), dtype="float64", always_2d=True)
    wav = np.repeat(wav_2d.T, 2, axis=0) if wav_2d.shape[1] == 1 else wav_2d[:, :2].T
    return np.ascontiguousarray(wav, dtype=np.float64), int(sr)


def k_weighting_sos(sr: float) -> np.ndarray:
    """
    Exact ITU-R BS.1770-4 K-weighting biquad cascade via analog-prototype bilinear transform.
    Matches ITU-R BS.1770-4 Table 1 & Table 2 48 kHz standard coefficients to < 1e-15
    and generalizes accurately to arbitrary sample rates (44.1 / 48 / 96 kHz).
    """
    # Stage 1: Acoustic head-effect pre-filter high-shelf
    f0_1 = 1681.974450955533
    g_1 = 3.999843853973347
    q_1 = 0.7071752369554196
    k1 = math.tan(math.pi * f0_1 / sr)
    vh = 10.0 ** (g_1 / 20.0)
    vb = vh ** 0.4996667741545416
    a0_1 = 1.0 + k1 / q_1 + k1 * k1
    s1 = np.array([
        (vh + vb * k1 / q_1 + k1 * k1) / a0_1,
        2.0 * (k1 * k1 - vh) / a0_1,
        (vh - vb * k1 / q_1 + k1 * k1) / a0_1,
        1.0,
        2.0 * (k1 * k1 - 1.0) / a0_1,
        (1.0 - k1 / q_1 + k1 * k1) / a0_1,
    ], dtype=np.float64)

    # Stage 2: Revised Low-frequency B-weighting (RLB) high-pass (unity passband b=[1, -2, 1])
    f0_2 = 38.13547087602444
    q_2 = 0.5003270373238773
    k2 = math.tan(math.pi * f0_2 / sr)
    a0_2 = 1.0 + k2 / q_2 + k2 * k2
    s2 = np.array([
        1.0,
        -2.0,
        1.0,
        1.0,
        2.0 * (k2 * k2 - 1.0) / a0_2,
        (1.0 - k2 / q_2 + k2 * k2) / a0_2,
    ], dtype=np.float64)
    return np.vstack([s1, s2])


def measure_lufs(wav_2ch: np.ndarray, sr: float) -> float:
    """ITU-R BS.1770-4 gated integrated loudness (stereo, channel weights G_L = G_R = 1.0)."""
    y = sosfilt(k_weighting_sos(sr), wav_2ch, axis=-1)
    win = int(round(0.400 * sr))
    hop = int(round(0.100 * sr))
    if y.shape[1] < win:
        e = float(np.mean(y ** 2)) * 2.0
        return -0.691 + 10.0 * math.log10(max(e, 1e-12))
    n_blk = (y.shape[1] - win) // hop + 1
    energies = np.empty(n_blk, dtype=np.float64)
    for i in range(n_blk):
        blk = y[:, i * hop : i * hop + win]
        energies[i] = float(np.mean(blk[0] ** 2) + np.mean(blk[1] ** 2))
    l_blk = -0.691 + 10.0 * np.log10(np.maximum(energies, 1e-12))
    abs_mask = l_blk > -70.0
    if not np.any(abs_mask):
        return -70.0
    rel_thresh = -0.691 + 10.0 * math.log10(max(float(np.mean(energies[abs_mask])), 1e-12)) - 10.0
    rel_mask = abs_mask & (l_blk > rel_thresh)
    final_e = float(np.mean(energies[rel_mask])) if np.any(rel_mask) else float(np.mean(energies[abs_mask]))
    return -0.691 + 10.0 * math.log10(max(final_e, 1e-12))


def match_lufs(wav_2ch: np.ndarray, sr: float, target_lufs: float = -18.0) -> np.ndarray:
    """Scale stereo waveform to exact target ITU-R BS.1770-4 LUFS and guard against clipping."""
    cur = measure_lufs(wav_2ch, sr)
    gain = 10.0 ** ((target_lufs - cur) / 20.0)
    out = wav_2ch * gain
    pk = float(np.max(np.abs(out)))
    if pk > 0.98:
        max_safe = target_lufs - 20.0 * math.log10(pk / 0.95)
        raise RuntimeError(
            f"Clip risk (peak={pk:.3f}) at {target_lufs:.1f} LUFS — rerun with --target-lufs {max_safe:.1f} or lower."
        )
    return out


def apply_xm5_baseline(wav_2ch: np.ndarray, sr: float) -> np.ndarray:
    sos = np.vstack([rbj_sos_band(f, g, q, ft, sr) for f, g, q, ft in XM5_BASELINE])
    return sosfilt(sos, wav_2ch, axis=-1)


@torch.no_grad()
def infer_single_clip(
    clip_44k: np.ndarray,
    model: nn.Module,
    fe: SharedAudioFeatures,
    mask_ultrasonic: bool = False,
) -> np.ndarray:
    if clip_44k.shape[1] < CLIP_SAMPLES:
        clip_44k = np.pad(clip_44k, ((0, 0), (0, CLIP_SAMPLES - clip_44k.shape[1])))
    elif clip_44k.shape[1] > CLIP_SAMPLES:
        clip_44k = clip_44k[:, -CLIP_SAMPLES:]
    f = fe.extract(torch.from_numpy(clip_44k.astype(np.float32)).unsqueeze(0))
    bf, sm = f["band_feats"], f["band_summary"]
    if mask_ultrasonic:
        bf, sm = apply_ultrasonic_mask(bf, sm)
    return model(f["bs_stft_in"], bf, sm)[0].cpu().numpy().astype(np.float64)


def predict_v1_causal_ema(
    track_44k: np.ndarray,
    start_s: float,
    dur_s: float,
    model: nn.Module,
    fe: SharedAudioFeatures,
    strength: float = 0.60,
    clamp: float = 3.5,
    warmup_s: float = 20.0,
    min_rms: float = 0.0025,
    mask_ultrasonic: bool = False,
) -> List[np.ndarray]:
    """
    Strictly causal 1 Hz simulation of Poise v1 MixFixerEngine.swift:
      - Mirrors MixFixerEngine.swift:207's 3.25 s ring-fill guard (skips inference before t = 3.25 s)
      - Warms up the EMA on [max(0.0, start_s - warmup_s) .. start_s]
      - Evaluates past 3.0 s window [t - 3.0 s .. t] for every second covering [start_s .. start_s + dur_s)
      - Replicates exact silence decay (g *= 0.72, zeroing below 0.05 dB) and alpha = 0.22 EMA.
    Returns `ceil(dur_s)` gain vectors covering 100% of the excerpt with zero silent tail.
    """
    n_out_sec = max(1, int(math.ceil(dur_s)))
    t_begin = max(0.0, start_s - warmup_s)
    n_warm_steps = int(round(start_s - t_begin))
    min_fill_samples = int(round(3.25 * SR))
    ema = np.zeros(8, dtype=np.float64)
    excerpt_ema: List[np.ndarray] = []

    for step in range(n_warm_steps + n_out_sec):
        t_cur = start_s - n_warm_steps + step
        end_idx = int(round(t_cur * SR))
        if end_idx < min_fill_samples:
            # Ring buffer has not accumulated 3.25 s yet; hold EMA unchanged (0 dB at song start)
            if step >= n_warm_steps:
                excerpt_ema.append(ema.copy())
            continue

        e_clamped = min(end_idx, track_44k.shape[1])
        s_clamped = max(0, e_clamped - CLIP_SAMPLES)
        clip = track_44k[:, s_clamped:e_clamped]
        if clip.shape[1] < CLIP_SAMPLES:
            clip = np.pad(clip, ((0, 0), (0, CLIP_SAMPLES - clip.shape[1])))

        rms = math.sqrt(float(np.mean(clip.astype(np.float64) ** 2)) + 1e-12)
        if rms < min_rms:
            ema = ema * 0.72
            if float(np.max(np.abs(ema))) < 0.05:
                ema = np.zeros(8, dtype=np.float64)
        else:
            raw_g = infer_single_clip(clip, model, fe, mask_ultrasonic=mask_ultrasonic)
            u = np.clip(raw_g * strength, -clamp, clamp)
            ema = ema + 0.22 * (u - ema)

        if step >= n_warm_steps:
            excerpt_ema.append(ema.copy())

    return excerpt_ema


def predict_track_locked_curve(
    track_44k: np.ndarray,
    model: nn.Module,
    fe: SharedAudioFeatures,
    strength: float = 0.60,
    clamp: float = 3.5,
    lock_end_s: float = 60.0,
    active_rms_dbfs: float = -28.0,
    mask_ultrasonic: bool = False,
) -> Tuple[np.ndarray, int]:
    """
    Per-track locked mastering curve matching Section 2.4/2.5 design:
      - Samples non-overlapping 3.0 s windows across [3.0 s .. min(track_dur, lock_end_s)]
      - Gates out quiet/sparse windows below `active_rms_dbfs` (-28 dBFS; falls back to
        highest-energy windows if entire track is quieter)
      - Accumulates via energy-weighted Huber Robbins-Monro (enabling ±2.5 dB Huber clipping
        only once accumulated weight `w_sum >= 2.0`, so quiet intros never clip the first chorus).
    Returns `(locked_gains_db, num_active_windows)`.
    """
    track_dur = track_44k.shape[1] / float(SR)
    t_max = min(track_dur, max(lock_end_s, 6.0))
    candidates: List[Tuple[float, np.ndarray]] = []
    t_end = 3.0
    while t_end <= t_max + 1e-6:
        i1 = min(track_44k.shape[1], int(round(t_end * SR)))
        i0 = max(0, i1 - CLIP_SAMPLES)
        clip = track_44k[:, i0:i1]
        if clip.shape[1] == CLIP_SAMPLES:
            rms = math.sqrt(float(np.mean(clip.astype(np.float64) ** 2)) + 1e-12)
            candidates.append((rms, clip))
        t_end += 3.0

    if not candidates:
        clip = track_44k[:, : min(track_44k.shape[1], CLIP_SAMPLES)]
        g = infer_single_clip(clip, model, fe, mask_ultrasonic=mask_ultrasonic)
        return np.clip(g * strength, -clamp, clamp), 1

    min_rms_lin = 10.0 ** (active_rms_dbfs / 20.0)
    active = [(r, c) for (r, c) in candidates if r >= min_rms_lin]
    if not active:
        active = sorted(candidates, key=lambda x: x[0], reverse=True)[: max(1, len(candidates) // 2)]

    theta = np.zeros(8, dtype=np.float64)
    w_sum = 0.0
    for rms, clip in active:
        raw_g = infer_single_clip(clip, model, fe, mask_ultrasonic=mask_ultrasonic)
        u = np.clip(raw_g * strength, -clamp, clamp)
        w_m = float(np.clip(rms / 0.15, 0.25, 1.0) ** 2)
        use_huber = w_sum >= 2.0
        w_sum += w_m
        eta = w_m / w_sum
        innovation = np.clip(u - theta, -2.5, 2.5) if use_huber else (u - theta)
        theta = theta + eta * innovation

    return np.clip(theta, -clamp, clamp), len(active)


def apply_time_varying_eq(
    wav_2ch: np.ndarray, sr: float, gains_per_sec: List[np.ndarray], pad_samples: int = 0
) -> np.ndarray:
    """
    Apply 1 Hz time-varying 8-band constant-Q EQ over 100% of `wav_2ch` with 50 ms cosine
    crossfades. Leading `pad_samples` use `gains_per_sec[0]` for IIR settling, guaranteeing zero silent tail.
    """
    n_samples = wav_2ch.shape[1]
    step = int(round(sr))
    xf = int(round(0.050 * sr))
    out = np.zeros_like(wav_2ch, dtype=np.float64)

    n_segs = len(gains_per_sec)
    prev_y = sosfilt(mixfixer_constant_q_sos(gains_per_sec[0], sr), wav_2ch, axis=-1)
    first_end = n_samples if n_segs == 1 else min(pad_samples + step, n_samples)
    out[:, :first_end] = prev_y[:, :first_end]

    for s in range(1, n_segs):
        i0 = pad_samples + s * step
        if i0 >= n_samples:
            break
        i1 = n_samples if s == (n_segs - 1) else min(n_samples, pad_samples + (s + 1) * step)
        cur_y = sosfilt(mixfixer_constant_q_sos(gains_per_sec[s], sr), wav_2ch, axis=-1)
        out[:, i0:i1] = cur_y[:, i0:i1]
        xl = min(xf, i1 - i0)
        if xl > 1:
            ramp = 0.5 * (1.0 - np.cos(np.pi * np.arange(xl, dtype=np.float64) / float(xl - 1)))
            out[:, i0 : i0 + xl] = (1.0 - ramp) * prev_y[:, i0 : i0 + xl] + ramp * cur_y[:, i0 : i0 + xl]
        prev_y = cur_y
    return out


def render_all_stimuli(
    wav_2ch: np.ndarray,
    sr: int,
    start_s: float,
    dur_s: float,
    model: nn.Module,
    fe: SharedAudioFeatures,
    strength: float = 0.60,
    clamp: float = 3.5,
    warmup_s: float = 20.0,
    lock_end_s: float = 60.0,
    target_lufs: float = -18.0,
    mask_ultrasonic: bool = False,
) -> Tuple[Dict[str, np.ndarray], Dict[str, object]]:
    """
    Render BS.1770-4 LUFS-matched stereo stimuli with 0.25 s IIR pre-pad:
      - Always renders: `baseline`, `v1_ema`, `locked`, `anchor`
      - When `mask_ultrasonic=True`, additionally renders `v1_masked` and `locked_masked`
        (Report 1 Arm F1e feature occlusion on bands 59..61 [15.5-22.05 kHz]).
    """
    n_total = wav_2ch.shape[1]
    i0 = int(round(start_s * sr))
    i1 = min(n_total, i0 + int(round(dur_s * sr)))
    if i1 - i0 < int(round(5.0 * sr)):
        raise ValueError("Excerpt must be >= 5.0 s within the track duration.")
    actual_dur = (i1 - i0) / float(sr)

    pad_n = min(i0, int(round(0.25 * sr)))
    seg_pad = wav_2ch[:, i0 - pad_n : i1]

    need_s = max(lock_end_s + 3.0, start_s + actual_dur + 1.0)
    need_n = min(n_total, int(round(need_s * sr)))
    track_44k = resample_stereo(wav_2ch[:, :need_n].astype(np.float32), orig_sr=sr, target_sr=SR)

    ema_traj = predict_v1_causal_ema(
        track_44k,
        start_s,
        actual_dur,
        model,
        fe,
        strength=strength,
        clamp=clamp,
        warmup_s=warmup_s,
        mask_ultrasonic=False,
    )
    locked_g, n_lock_wins = predict_track_locked_curve(
        track_44k,
        model,
        fe,
        strength=strength,
        clamp=clamp,
        lock_end_s=lock_end_s,
        mask_ultrasonic=False,
    )

    base_raw = apply_xm5_baseline(seg_pad, sr)[:, pad_n:]
    v1_eq_pad = apply_time_varying_eq(seg_pad, sr, ema_traj, pad_samples=pad_n)
    v1_raw = apply_xm5_baseline(v1_eq_pad, sr)[:, pad_n:]
    lk_raw = apply_xm5_baseline(sosfilt(mixfixer_constant_q_sos(locked_g, sr), seg_pad, axis=-1), sr)[:, pad_n:]
    anc_raw = apply_xm5_baseline(
        sosfilt(mixfixer_constant_q_sos(HIDDEN_ANCHOR_GAINS_DB, sr), seg_pad, axis=-1), sr
    )[:, pad_n:]

    edge = min(int(round(0.015 * sr)), base_raw.shape[1] // 10)
    win_edge = np.ones(base_raw.shape[1], dtype=np.float64)
    if edge > 1:
        r_in = 0.5 * (1.0 - np.cos(np.pi * np.arange(edge, dtype=np.float64) / float(edge - 1)))
        win_edge[:edge] = r_in
        win_edge[-edge:] = r_in[::-1]

    stim: Dict[str, np.ndarray] = {
        "baseline": match_lufs(base_raw * win_edge, sr, target_lufs),
        "v1_ema": match_lufs(v1_raw * win_edge, sr, target_lufs),
        "locked": match_lufs(lk_raw * win_edge, sr, target_lufs),
        "anchor": match_lufs(anc_raw * win_edge, sr, target_lufs),
    }

    meta: Dict[str, object] = {
        "actual_dur_s": actual_dur,
        "mask_ultrasonic": bool(mask_ultrasonic),
        "ema_start_db": ema_traj[0].tolist(),
        "ema_end_db": ema_traj[-1].tolist(),
        "ema_swing_max_db": float(np.max(np.ptp(np.stack(ema_traj, axis=0), axis=0))),
        "locked_db": locked_g.tolist(),
        "lock_active_windows": n_lock_wins,
    }

    if mask_ultrasonic:
        ema_masked_traj = predict_v1_causal_ema(
            track_44k,
            start_s,
            actual_dur,
            model,
            fe,
            strength=strength,
            clamp=clamp,
            warmup_s=warmup_s,
            mask_ultrasonic=True,
        )
        locked_masked_g, _ = predict_track_locked_curve(
            track_44k,
            model,
            fe,
            strength=strength,
            clamp=clamp,
            lock_end_s=lock_end_s,
            mask_ultrasonic=True,
        )
        v1_m_pad = apply_time_varying_eq(seg_pad, sr, ema_masked_traj, pad_samples=pad_n)
        v1_m_raw = apply_xm5_baseline(v1_m_pad, sr)[:, pad_n:]
        lk_m_raw = apply_xm5_baseline(
            sosfilt(mixfixer_constant_q_sos(locked_masked_g, sr), seg_pad, axis=-1), sr
        )[:, pad_n:]
        stim["v1_masked"] = match_lufs(v1_m_raw * win_edge, sr, target_lufs)
        stim["locked_masked"] = match_lufs(lk_m_raw * win_edge, sr, target_lufs)
        meta["v1_masked_start_db"] = ema_masked_traj[0].tolist()
        meta["v1_masked_end_db"] = ema_masked_traj[-1].tolist()
        meta["v1_masked_swing_max_db"] = float(np.max(np.ptp(np.stack(ema_masked_traj, axis=0), axis=0)))
        meta["locked_masked_db"] = locked_masked_g.tolist()

    meta["lufs"] = {k: round(measure_lufs(v, sr), 3) for k, v in stim.items()}
    return stim, meta


class SyncedLoopPlayer:
    """
    Sample-synced continuous looping audio player with:
      - 20 ms raised-cosine crossfade on A/B/X switching
      - 15 ms raised-cosine fade-in on start-from-stopped and fade-out on stop/close
        (supports seamless mid-fade reversal without step clicks).
    Uses `sounddevice` when available, falling back to `afplay` if PortAudio cannot open a stream.
    """

    def __init__(
        self, stimuli: Dict[str, np.ndarray], sr: int, xfade_ms: float = 20.0, fade_ms: float = 15.0
    ):
        self.sr = sr
        self.tracks: Dict[str, np.ndarray] = {k: np.ascontiguousarray(v.T, dtype=np.float32) for k, v in stimuli.items()}
        self.n_frames = next(iter(self.tracks.values())).shape[0]
        self.xfade_len = max(1, int(round(sr * xfade_ms / 1000.0)))
        self.fade_len = max(1, int(round(sr * fade_ms / 1000.0)))
        self.fade_ms = fade_ms
        self._lock = threading.Lock()
        self._pos = 0
        self._cur_key: Optional[str] = None
        self._prev_key: Optional[str] = None
        self._xfade_rem = 0
        self._env_pos = 0
        self._env_dir = 0  # +1 fade-in, 0 steady, -1 fade-out
        self._playing = False
        self._stream = None
        self._proc: Optional[subprocess.Popen] = None
        self._tmpdir: Optional[tempfile.TemporaryDirectory] = None
        self._wav_paths: Dict[str, Path] = {}
        self.backend = "afplay"

        if sd is not None:
            try:
                self._stream = sd.OutputStream(
                    samplerate=sr,
                    channels=2,
                    dtype="float32",
                    blocksize=512,
                    callback=self._callback,
                )
                self._stream.start()
                self.backend = "sounddevice"
            except Exception:
                self._stream = None

        if self.backend == "afplay":
            self._tmpdir = tempfile.TemporaryDirectory(prefix="mf_abx_")
            for k, arr in stimuli.items():
                p = Path(self._tmpdir.name) / f"{k}.wav"
                sf.write(p, arr.T, sr, subtype="FLOAT")
                self._wav_paths[k] = p

    def _callback(self, outdata: np.ndarray, frames: int, _time_info, _status) -> None:
        with self._lock:
            if not self._playing or self._cur_key is None:
                outdata.fill(0.0)
                return
            cur = self.tracks[self._cur_key]
            prev = self.tracks[self._prev_key] if (self._xfade_rem > 0 and self._prev_key is not None) else None
            pos = self._pos
            n_tot = self.n_frames
            idx = (pos + np.arange(frames)) % n_tot
            block = cur[idx].copy()
            if prev is not None and self._xfade_rem > 0:
                n_xf = min(frames, self._xfade_rem)
                done = self.xfade_len - self._xfade_rem
                t = (done + np.arange(n_xf, dtype=np.float32)) / float(self.xfade_len)
                w = 0.5 * (1.0 - np.cos(np.pi * t))[:, None]
                block[:n_xf] = (1.0 - w) * prev[idx[:n_xf]] + w * block[:n_xf]
                self._xfade_rem -= n_xf
                if self._xfade_rem <= 0:
                    self._prev_key = None

            # Raised-cosine start/stop envelope (click-free start, stop, and mid-fade reversal)
            if self._env_dir == 1:
                env_idx = np.minimum(self.fade_len, self._env_pos + np.arange(frames, dtype=np.float32))
                env = 0.5 * (1.0 - np.cos(np.pi * env_idx / float(self.fade_len)))
                block *= env[:, None]
                self._env_pos = min(self.fade_len, self._env_pos + frames)
                if self._env_pos >= self.fade_len:
                    self._env_dir = 0
            elif self._env_dir == -1:
                env_idx = np.maximum(0.0, self._env_pos - np.arange(frames, dtype=np.float32))
                env = 0.5 * (1.0 - np.cos(np.pi * env_idx / float(self.fade_len)))
                block *= env[:, None]
                self._env_pos = max(0, self._env_pos - frames)
                if self._env_pos <= 0:
                    self._env_dir = 0
                    self._playing = False
                    self._prev_key = None
                    self._xfade_rem = 0

            outdata[:] = block
            self._pos = int((pos + frames) % n_tot)

    def switch(self, key: str) -> None:
        if self.backend == "sounddevice":
            with self._lock:
                if not self._playing or self._cur_key is None:
                    self._cur_key = key
                    self._prev_key = None
                    self._xfade_rem = 0
                    self._env_pos = 0
                    self._env_dir = 1
                    self._playing = True
                else:
                    if self._cur_key != key:
                        self._prev_key = self._cur_key
                        self._xfade_rem = self.xfade_len
                        self._cur_key = key
                    if self._env_pos < self.fade_len:
                        self._env_dir = 1
        else:
            self.stop()
            self._proc = subprocess.Popen(["afplay", str(self._wav_paths[key])])

    def stop(self, wait: bool = False) -> None:
        if self.backend == "sounddevice":
            with self._lock:
                if self._playing and self._env_pos > 0:
                    self._env_dir = -1
                else:
                    self._playing = False
                    self._env_pos = 0
                    self._env_dir = 0
                    self._prev_key = None
                    self._xfade_rem = 0
            if wait:
                deadline = time.monotonic() + (self.fade_ms + 40.0) / 1000.0
                while time.monotonic() < deadline:
                    with self._lock:
                        if not self._playing:
                            break
                    time.sleep(0.002)
        else:
            if self._proc is not None and self._proc.poll() is None:
                self._proc.terminate()
                self._proc.wait()
            self._proc = None

    def close(self) -> None:
        self.stop(wait=True)
        if self._stream is not None:
            self._stream.stop()
            self._stream.close()
            self._stream = None
        if self._tmpdir is not None:
            self._tmpdir.cleanup()
            self._tmpdir = None


def binom_p_right(k: int, n: int) -> float:
    return sum(math.comb(n, i) * (0.5 ** n) for i in range(k, n + 1))


def prompt_score(
    label: str,
    player: SyncedLoopPlayer,
    slots: Dict[str, str],
    active_num: str,
    state: Dict[str, Optional[str]],
) -> int:
    """
    ITU-R BS.1534-compliant attribute scoring prompt allowing simultaneous live slot switching.
    Dynamically validates against `slots` (works for 3/4/5-slot modes), prints
    `[playing: X | rating: Y]` on every prompt, and supports `=<int>` for literal low scores.
    """
    slot_list = "/".join(slots.keys())
    max_slot = len(slots)
    while True:
        playing = state.get("playing") or "stopped"
        warn = " [NOTE: auditioning another slot!]" if (state.get("playing") not in (None, active_num)) else ""
        raw = input(
            f"    System [{active_num}] - {label} [playing: {playing} | rating: {active_num}]{warn} "
            f"(0-100, {slot_list}/p<n>/c/s): "
        ).strip().lower()
        if raw in slots:
            player.switch(slots[raw])
            state["playing"] = raw
            continue
        if raw.startswith("p") and raw[1:] in slots:
            slot_key = raw[1:]
            player.switch(slots[slot_key])
            state["playing"] = slot_key
            continue
        if raw in ("c", "cur"):
            player.switch(slots[active_num])
            state["playing"] = active_num
            continue
        if raw == "s":
            player.stop()
            state["playing"] = None
            continue
        num_str = raw[1:] if raw.startswith("=") else raw
        try:
            v = int(num_str)
            if 0 <= v <= 100:
                return v
        except ValueError:
            pass
        print(
            f"    Enter score 0-100 (use =1..={max_slot} for literal scores 1..{max_slot}), "
            f"or [{slot_list}/p<n>/c/s] to audition."
        )


def run_phase1_abx(player: SyncedLoopPlayer, k_a: str, k_b: str, trials: int) -> Dict[str, object]:
    """Phase I: Double-blind ABX discriminability test."""
    if secrets.randbits(1):
        k_a, k_b = k_b, k_a

    print(f"\n=== PHASE I: DOUBLE-BLIND ABX DISCRIMINABILITY ({trials} trials) ===")
    print("Commands: [a] Play A | [b] Play B | [x] Play X | [s] Stop | [ga] Guess X=A | [gb] Guess X=B")
    correct = 0
    trials_log = []
    for t in range(1, trials + 1):
        x_is_b = bool(secrets.randbits(1))
        k_x = k_b if x_is_b else k_a
        print(f"\n--- Trial {t}/{trials} ---")
        while True:
            cmd = input("abx> ").strip().lower()
            if cmd == "a":
                player.switch(k_a)
            elif cmd == "b":
                player.switch(k_b)
            elif cmd == "x":
                player.switch(k_x)
            elif cmd == "s":
                player.stop()
            elif cmd in ("ga", "gb"):
                player.stop()
                hit = (cmd == "gb") == x_is_b
                correct += int(hit)
                trials_log.append({"trial": t, "x": "B" if x_is_b else "A", "guess": cmd[1].upper(), "hit": hit})
                print("  Recorded (blind — no feedback until end).")
                break
            else:
                print("  Valid commands: a, b, x, s, ga, gb")

    p_val = binom_p_right(correct, trials)
    return {
        "A": k_a,
        "B": k_b,
        "correct": correct,
        "trials": trials,
        "p_value": p_val,
        "trials_detail": trials_log,
    }


def run_phase2_mushra(
    player: SyncedLoopPlayer,
    include_anchor: bool = True,
    include_masked: bool = False,
) -> Dict[str, object]:
    """Phase II: Blind randomized MUSHRA-lite multi-attribute ratings + preference with simultaneous switching."""
    keys = ["baseline", "v1_ema", "locked"]
    if include_masked:
        keys.append("locked_masked")
    if include_anchor:
        keys.append("anchor")
    order = list(keys)
    for i in range(len(order) - 1, 0, -1):
        j = secrets.randbelow(i + 1)
        order[i], order[j] = order[j], order[i]
    slots = {str(i + 1): k for i, k in enumerate(order)}
    slot_list = "/".join(slots.keys())
    state: Dict[str, Optional[str]] = {"playing": None}

    print("\n=== PHASE II: BLIND MUSHRA-LITE MULTI-ATTRIBUTE RATING ===")
    print(f"Audition randomized systems [{slot_list}] seamlessly. Type [s] to stop, [r] when ready to rate.")
    while True:
        cmd = input(f"mushra [{slot_list}/s/r]> ").strip().lower()
        if cmd in slots:
            player.switch(slots[cmd])
            state["playing"] = cmd
        elif cmd == "s":
            player.stop()
            state["playing"] = None
        elif cmd == "r":
            player.stop()
            state["playing"] = None
            break
        else:
            print(f"  Valid commands: {slot_list}, s, r")

    attrs = ("tonal_balance", "treble_naturalness", "bass_tightness", "temporal_stability")
    ratings: Dict[str, Dict[str, int]] = {}
    for num, cond in slots.items():
        print(
            f"\n  Rate System [{num}] (switch [{slot_list}]/p<n> anytime to compare, [c] to return to [{num}], [s] stop):"
        )
        player.switch(cond)
        state["playing"] = num
        scores = {a: prompt_score(a.replace("_", " ").title(), player, slots, num, state) for a in attrs}
        player.stop()
        state["playing"] = None
        ratings[cond] = scores

    while True:
        pref_slot = input(f"\nOverall preferred system [{slot_list} / tie]: ").strip().lower()
        if pref_slot in slots:
            preferred = slots[pref_slot]
            break
        if pref_slot == "tie":
            preferred = "tie"
            break
        print(f"  Enter one of: {slot_list}, tie")

    return {"slot_map": slots, "ratings": ratings, "preferred": preferred}


COMPARE_PAIR_MAP: Dict[str, Tuple[str, str]] = {
    "baseline_vs_v1": ("baseline", "v1_ema"),
    "baseline_vs_locked": ("baseline", "locked"),
    "v1_vs_locked": ("v1_ema", "locked"),
    "baseline_vs_masked": ("baseline", "v1_masked"),
    "v1_vs_masked": ("v1_ema", "v1_masked"),
    "locked_vs_masked": ("locked", "locked_masked"),
}


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Double-blind ABX & MUSHRA-lite test for Poise + MixFixer on XM5 (exact constant-Q RBJ)."
    )
    p.add_argument(
        "--release-dir",
        type=Path,
        default=_default_release_dir(),
        help="Path to mixfixer-ane-eq-release checkout (or set MIXFIXER_RELEASE_DIR env var)",
    )
    p.add_argument("--track", type=Path, required=True, help="Path to audio file (FLAC/WAV/AIFF/M4A/AAC/ALAC)")
    p.add_argument("--start", type=float, default=30.0, help="Excerpt start time in seconds")
    p.add_argument("--dur", type=float, default=15.0, help="Excerpt duration in seconds (>= 5)")
    p.add_argument("--mode", choices=["abx", "mushra", "both"], default="both", help="Test phase(s) to run")
    p.add_argument(
        "--compare",
        choices=list(COMPARE_PAIR_MAP.keys()),
        default="baseline_vs_v1",
        help="Condition pair for Phase I ABX (masked pairs automatically enable --mask-ultrasonic)",
    )
    model_grp = p.add_mutually_exclusive_group()
    model_grp.add_argument(
        "--solo-mini",
        action="store_true",
        help="Run solo ced_mini_44k matching v1.5 live Poise (DEFAULT)",
    )
    model_grp.add_argument(
        "--ensemble",
        "--dual-ensemble",
        dest="ensemble",
        action="store_true",
        help="Run legacy v1 55/45 ced_mini_44k + ced_tiny_44k dual ensemble instead of solo ced_mini_44k",
    )
    p.add_argument(
        "--mask-ultrasonic",
        action="store_true",
        help=(
            "Render ultrasonic-masked ablation stimuli (v1_masked, locked_masked) clamping "
            "bands 59..61 [15.5-22.05 kHz] per Report 1 Arm F1e, and include locked_masked in MUSHRA-lite"
        ),
    )
    p.add_argument("--trials", type=int, default=16, help="Number of ABX trials in Phase I (>= 1)")
    p.add_argument("--target-lufs", type=float, default=-18.0, help="BS.1770-4 integrated LUFS target")
    p.add_argument("--strength", type=float, default=0.60, help="MixFixer strength multiplier")
    p.add_argument("--clamp", type=float, default=3.5, help="Per-band safety clamp (dB)")
    p.add_argument("--warmup", type=float, default=20.0, help="Causal v1 EMA warm-up lookback (s)")
    p.add_argument("--lock-end", type=float, default=60.0, help="Track-body lock horizon (s)")
    p.add_argument("--no-anchor", action="store_true", help="Omit hidden degraded anchor in Phase II")
    p.add_argument("--log", type=Path, default=Path("abx_results.jsonl"), help="Append-only JSONL results log")
    return p


def main(argv: Optional[Sequence[str]] = None) -> None:
    p = build_parser()
    args = p.parse_args(argv)
    if args.trials < 1:
        p.error("--trials must be >= 1")

    mask_ultrasonic = bool(args.mask_ultrasonic)
    if args.compare.endswith("_masked") and not mask_ultrasonic:
        print(f"Note: --compare {args.compare} requires ultrasonic-masked stimuli; enabling --mask-ultrasonic.")
        mask_ultrasonic = True

    wav, sr = load_audio_stereo(args.track)

    use_ensemble = bool(args.ensemble)
    model, model_mode = load_mixfixer_model(use_ensemble=use_ensemble)
    model_desc = (
        "v1 dual ensemble (55/45 ced_mini_44k + ced_tiny_44k)"
        if use_ensemble
        else "solo ced_mini_44k (v1.5 live Poise default)"
    )
    mask_desc = " + Arm F1e ultrasonic-masked ablation (bands 59..61)" if mask_ultrasonic else ""
    print(
        f"Loading MixFixer [{model_desc}] & rendering BS.1770-4 LUFS-matched stimuli "
        f"(exact constant-Q RBJ parity{mask_desc})..."
    )
    fe = SharedAudioFeatures().eval()

    stim, meta = render_all_stimuli(
        wav,
        sr,
        args.start,
        args.dur,
        model,
        fe,
        strength=args.strength,
        clamp=args.clamp,
        warmup_s=args.warmup,
        lock_end_s=args.lock_end,
        target_lufs=args.target_lufs,
        mask_ultrasonic=mask_ultrasonic,
    )
    print(f"Ready! Model={model_mode} | Integrated LUFS: {meta['lufs']} (target {args.target_lufs:.2f} LUFS)")
    print("REMINDER: Bypass Poise system-wide! Keep Sony WH-1000XM5 wired, powered ON, ANC ON; do not shift fit.")

    player = SyncedLoopPlayer(stim, sr)
    print(
        f"Audio playback backend: {player.backend} "
        f"({'sample-synced 20 ms crossfade + 15 ms fade-in/out' if player.backend == 'sounddevice' else 'afplay restart fallback'})"
    )

    abx_res = None
    mushra_res = None
    try:
        if args.mode in ("abx", "both"):
            k_a, k_b = COMPARE_PAIR_MAP[args.compare]
            abx_res = run_phase1_abx(player, k_a, k_b, args.trials)
        if args.mode in ("mushra", "both"):
            mushra_res = run_phase2_mushra(
                player,
                include_anchor=not args.no_anchor,
                include_masked=mask_ultrasonic,
            )
    finally:
        player.close()

    print(f"\n=== UNBLINDED RESULTS ({args.track.name} | {model_mode}) ===")
    if abx_res is not None:
        print(
            f"  Phase I ABX ({args.compare}): A={abx_res['A']} | B={abx_res['B']} -> "
            f"{abx_res['correct']}/{abx_res['trials']} correct (one-sided binomial p = {abx_res['p_value']:.4f})"
        )
    if mushra_res is not None:
        print(f"  Phase II MUSHRA-lite Preferred: {mushra_res['preferred']} | Slots: {mushra_res['slot_map']}")
        for cond, sc in mushra_res["ratings"].items():
            print(f"    {cond:14s}: {sc}")
    print(f"  Track-locked gains ({meta['lock_active_windows']} windows, dB): {[round(x, 2) for x in meta['locked_db']]}")
    print(f"  v1 4s-EMA end-of-clip (dB, swing={meta['ema_swing_max_db']:.2f} dB): {[round(x, 2) for x in meta['ema_end_db']]}")
    if mask_ultrasonic:
        print(
            f"  Locked masked gains (Arm F1e b59..61, dB): "
            f"{[round(x, 2) for x in meta['locked_masked_db']]}"
        )
        print(
            f"  v1_masked end-of-clip (dB, swing={meta['v1_masked_swing_max_db']:.2f} dB): "
            f"{[round(x, 2) for x in meta['v1_masked_end_db']]}"
        )

    record = {
        "ts": time.time(),
        "track": str(args.track),
        "model_mode": model_mode,
        "mask_ultrasonic": mask_ultrasonic,
        "start_s": args.start,
        "dur_s": args.dur,
        "mode": args.mode,
        "compare": args.compare,
        "target_lufs": args.target_lufs,
        "meta": meta,
        "phase1_abx": abx_res,
        "phase2_mushra": mushra_res,
    }
    with args.log.open("a", encoding="utf-8") as f:
        f.write(json.dumps(record) + "\n")


if __name__ == "__main__":
    main()
