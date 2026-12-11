"""Deterministic CPU NumPy/OpenCV RenderBackend implementing the full Section 4.3 pipeline."""

from __future__ import annotations

import math
from pathlib import Path
from typing import Literal

import cv2
import numpy as np

from koma.engine.analysis import PhotoAnalysis, analyze_image
from koma.engine.backend import LoadedImage, RenderBackend
from koma.engine.color_space import (
    OutputColorSpace,
    compute_luminance_p3,
    linear_p3_to_display,
    linear_p3_to_linear_srgb,
    linear_srgb_to_linear_p3,
    linear_to_srgb,
    quantize_float_to_uint8,
    quantize_float_to_uint16,
    srgb_to_linear,
)
from koma.engine.lut import LutRegistry
from koma.engine.raw_loader import load_image
from koma.models.recipe import (
    ColorSettings,
    CurvePoint,
    DetailSettings,
    EditRecipe,
    GeometrySettings,
    HSLBandAdjustment,
    LightSettings,
    ToneCurveSettings,
    WhiteBalanceSettings,
)

# 8-band HSL hue centers in degrees [0, 360)
_HSL_BAND_CENTERS_DEG: dict[str, float] = {
    "red": 0.0,
    "orange": 30.0,
    "yellow": 60.0,
    "green": 120.0,
    "aqua": 180.0,
    "blue": 235.0,
    "purple": 275.0,
    "magenta": 320.0,
}

# Half-width of smooth cosine window in degrees per band
_HSL_BAND_WIDTH_DEG: dict[str, float] = {
    "red": 35.0,
    "orange": 30.0,
    "yellow": 40.0,
    "green": 55.0,
    "aqua": 50.0,
    "blue": 45.0,
    "purple": 42.0,
    "magenta": 42.0,
}


def _apply_white_balance(rgb: np.ndarray, wb: WhiteBalanceSettings) -> np.ndarray:
    """Stage 1: White Balance (Kelvin shift + Tint + Fujifilm 2D R/B shift) in linear space."""
    if (
        abs(wb.temp_shift) < 1e-6
        and abs(wb.tint) < 1e-6
        and wb.fuji_wb_r == 0
        and wb.fuji_wb_b == 0
    ):
        return rgb

    # Warmth from Kelvin shift (positive = warmer -> more R, less B)
    temp_norm = wb.temp_shift / 4000.0
    # Tint (positive = magenta -> less G, slightly more R/B; negative = green -> more G)
    tint_norm = wb.tint / 100.0
    # Fujifilm 2D WB Shift grid: -9..+9 on Red-Cyan and Blue-Amber axes
    # Each Fujifilm step is ~2.2% channel gain shift, matching real X-series subtle shifts.
    fuji_r = wb.fuji_wb_r * 0.022
    fuji_b = wb.fuji_wb_b * 0.022

    gain_r = math.exp(temp_norm * 0.42 + tint_norm * 0.12 + fuji_r - fuji_b * 0.35)
    gain_g = math.exp(-tint_norm * 0.24 - fuji_r * 0.18 - fuji_b * 0.12)
    gain_b = math.exp(-temp_norm * 0.48 + tint_norm * 0.12 + fuji_b - fuji_r * 0.35)

    # Preserve approximate luminance so WB tweaks do not noticeably darken/brighten the image
    luma_scale = 0.22897 * gain_r + 0.69174 * gain_g + 0.07929 * gain_b
    gains = np.array(
        [gain_r / luma_scale, gain_g / luma_scale, gain_b / luma_scale],
        dtype=np.float32,
    )
    return (rgb * gains[None, None, :]).astype(np.float32, copy=False)


def _apply_light_and_tone(rgb: np.ndarray, light: LightSettings) -> np.ndarray:
    """Stage 2: Exposure (linear EV) + Highlights/Shadows/Whites/Blacks/Contrast."""
    out = rgb

    # 2a. Exposure in linear space (2^EV)
    if abs(light.exposure) > 1e-6:
        ev_mult = np.float32(2.0**light.exposure)
        out = out * ev_mult

    has_tone = (
        abs(light.highlights) > 1e-6
        or abs(light.shadows) > 1e-6
        or abs(light.whites) > 1e-6
        or abs(light.blacks) > 1e-6
        or abs(light.contrast) > 1e-6
    )
    if not has_tone:
        return out

    # Preserve color ratios via luminance-weighted scaling in perceptual (sRGB-gamma) space
    # while keeping linear highlight headroom (> 1.0) recoverable.
    luma = np.maximum(compute_luminance_p3(out), np.float32(0.0))
    # Map linear luminance smoothly to perceptual [0, 1+] using sRGB transfer
    p = linear_to_srgb(np.minimum(luma, np.float32(4.0)))
    p_clamped = np.clip(p, 0.0, 1.0)

    delta = np.zeros_like(p, dtype=np.float32)

    if abs(light.shadows) > 1e-6:
        # Smooth shadow mask peaking in deep shadows and fading out by midtones
        w_shad = np.power(np.clip(1.0 - p_clamped, 0.0, 1.0), 2.2) * (1.0 - np.exp(-p_clamped * 12.0))
        delta += np.float32((light.shadows / 100.0) * 0.42) * w_shad

    if abs(light.highlights) > 1e-6:
        # Smooth highlight mask (also pulls down values > 1.0 for RAW highlight recovery)
        w_high = np.power(np.clip(p, 0.0, 1.8) / 1.0, 1.8) * np.clip(p_clamped, 0.0, 1.0)
        delta += np.float32((light.highlights / 100.0) * 0.36) * w_high

    if abs(light.blacks) > 1e-6:
        w_blk = np.power(np.clip(1.0 - p_clamped, 0.0, 1.0), 3.0)
        delta += np.float32((light.blacks / 100.0) * 0.22) * w_blk

    if abs(light.whites) > 1e-6:
        w_wht = np.power(p_clamped, 2.5)
        delta += np.float32((light.whites / 100.0) * 0.25) * w_wht

    p_new = np.maximum(p + delta, np.float32(0.0))

    if abs(light.contrast) > 1e-6:
        # Pivoted S-curve contrast around perceptual mid-gray (0.46 ~ 18% linear)
        pivot = np.float32(0.46)
        c = np.float32(light.contrast / 100.0)
        # Smooth gain around pivot with gentle shoulder near 0 and 1
        centered = p_new - pivot
        strength = np.float32(1.0 + c * 0.75) if c >= 0 else np.float32(1.0 / (1.0 - c * 0.75))
        taper = np.clip(1.0 - 0.35 * np.square(centered / np.float32(0.55)), 0.35, 1.0)
        p_new = np.maximum(pivot + centered * (1.0 + (strength - 1.0) * taper), np.float32(0.0))

    luma_new = srgb_to_linear(p_new)
    ratio = np.where(luma > 1e-6, luma_new / np.maximum(luma, np.float32(1e-6)), np.float32(1.0))
    # For pure black pixels lifted by blacks/shadows, add neutral pedestal cleanly
    black_lift = np.where(luma <= 1e-6, luma_new, np.float32(0.0))
    out = out * ratio[..., None] + black_lift[..., None]
    return np.asarray(np.maximum(out, np.float32(0.0)), dtype=np.float32)


def _apply_film_sim_lut(
    rgb: np.ndarray,
    profile_id: str | None,
    strength: float,
    lut_registry: LutRegistry,
) -> np.ndarray:
    """Stage 3: Apply 3D .cube LUT with clean Linear P3 <-> sRGB domain conversion."""
    if not profile_id or strength <= 1e-6:
        return rgb

    lut = lut_registry.get(profile_id)
    # Standard .cube LUTs operate in display-encoded sRGB [0, 1].
    # Convert Linear Display P3 -> Linear sRGB, preserve linear excess > 1.0 for highlight headroom.
    lin_srgb = linear_p3_to_linear_srgb(rgb)
    excess = np.maximum(lin_srgb - np.float32(1.0), np.float32(0.0))
    base_lin = np.clip(lin_srgb, 0.0, 1.0)

    enc_srgb = linear_to_srgb(base_lin)
    graded_enc = lut.apply(enc_srgb, strength=strength)
    graded_lin_srgb = srgb_to_linear(np.clip(graded_enc, 0.0, 1.0)) + excess

    return np.asarray(
        np.maximum(linear_srgb_to_linear_p3(graded_lin_srgb), np.float32(0.0)),
        dtype=np.float32,
    )


def _apply_color_chrome_and_global_color(rgb: np.ndarray, color: ColorSettings) -> np.ndarray:
    """Stage 4: Fujifilm Color Chrome Effect + Vibrance (skin-safe) + Saturation."""
    if (
        color.color_chrome == "off"
        and abs(color.vibrance) < 1e-6
        and abs(color.saturation) < 1e-6
    ):
        return rgb

    # Operate in perceptual Display P3 space for smooth saturation & chroma modeling
    excess = np.maximum(rgb - np.float32(1.0), np.float32(0.0))
    enc = linear_to_srgb(np.clip(rgb, 0.0, 1.0))

    luma = (
        enc[..., 0] * np.float32(0.22897)
        + enc[..., 1] * np.float32(0.69174)
        + enc[..., 2] * np.float32(0.07929)
    )
    c_max = np.max(enc, axis=-1)
    c_min = np.min(enc, axis=-1)
    chroma = c_max - c_min
    sat = np.where(c_max > 1e-5, chroma / np.maximum(c_max, np.float32(1e-5)), np.float32(0.0))

    # 4a. Fujifilm Color Chrome Effect: deepens luminance & subtly enriches high-saturation tones
    if color.color_chrome != "off":
        cc_amt = np.float32(0.24 if color.color_chrome == "weak" else 0.45)
        # Targets pixels with high saturation and mid-to-high brightness (e.g. vivid reds/blues/flowers)
        sat_mask = np.clip((sat - np.float32(0.30)) / np.float32(0.70), 0.0, 1.0)
        sat_mask = np.power(sat_mask, np.float32(1.4))
        mid_mask = np.clip(luma * np.float32(2.5), 0.0, 1.0)
        weight = sat_mask * mid_mask
        # Deepen luminance while gently increasing chroma richness
        darken = np.float32(1.0) - cc_amt * np.float32(0.55) * weight
        chroma_boost = np.float32(1.0) + cc_amt * np.float32(0.30) * weight
        enc = (luma * darken)[..., None] + (enc - luma[..., None]) * (darken * chroma_boost)[..., None]
        enc = np.clip(enc, 0.0, 1.0)
        # Recompute luma/sat for subsequent vibrance/saturation
        luma = (
            enc[..., 0] * np.float32(0.22897)
            + enc[..., 1] * np.float32(0.69174)
            + enc[..., 2] * np.float32(0.07929)
        )
        c_max = np.max(enc, axis=-1)
        c_min = np.min(enc, axis=-1)
        sat = np.where(c_max > 1e-5, (c_max - c_min) / np.maximum(c_max, np.float32(1e-5)), np.float32(0.0))

    # 4b. Vibrance: boosts low-saturation colors while protecting skin tones & already-vivid hues
    if abs(color.vibrance) > 1e-6:
        vib = np.float32(color.vibrance / 100.0)
        # Skin tone protection mask (warm orange/peach region where R > G > B)
        r_ch, g_ch, b_ch = enc[..., 0], enc[..., 1], enc[..., 2]
        skin_mask = np.clip((r_ch - g_ch) * 3.0, 0.0, 1.0) * np.clip((g_ch - b_ch) * 3.0, 0.0, 1.0)
        skin_protect = np.float32(1.0) - np.float32(0.55) * skin_mask
        low_sat_weight = (np.float32(1.0) - sat) * skin_protect
        vib_scale = np.float32(1.0) + vib * np.float32(0.95) * low_sat_weight
        enc = luma[..., None] + (enc - luma[..., None]) * vib_scale[..., None]

    # 4c. Global Saturation
    if abs(color.saturation) > 1e-6:
        sat_scale = np.float32(1.0 + color.saturation / 100.0)
        enc = luma[..., None] + (enc - luma[..., None]) * sat_scale

    enc = np.clip(enc, 0.0, 1.0)
    return (srgb_to_linear(enc) + excess).astype(np.float32, copy=False)


def _eval_monotonic_spline_lut(points: list[CurvePoint], size: int = 1024) -> np.ndarray:
    """Evaluate a Fritsch-Carlson monotonic cubic Hermite spline onto a [0, 1] 1D LUT."""
    pts = sorted(points, key=lambda p: p[0])
    xs = np.array([p[0] for p in pts], dtype=np.float64)
    ys = np.array([p[1] for p in pts], dtype=np.float64)
    grid = np.linspace(0.0, 1.0, size, dtype=np.float64)

    n = len(xs)
    if n == 2:
        out = np.interp(grid, xs, ys)
        return np.clip(out, 0.0, 1.0).astype(np.float32)

    h = np.diff(xs)
    delta = np.diff(ys) / np.maximum(h, 1e-12)

    m = np.zeros(n, dtype=np.float64)
    m[0] = delta[0]
    m[-1] = delta[-1]
    for i in range(1, n - 1):
        if delta[i - 1] * delta[i] <= 0.0:
            m[i] = 0.0
        else:
            m[i] = 0.5 * (delta[i - 1] + delta[i])

    # Fritsch-Carlson monotonicity clamping to prevent overshoot
    for i in range(n - 1):
        if abs(delta[i]) < 1e-12:
            m[i] = 0.0
            m[i + 1] = 0.0
        else:
            alpha = m[i] / delta[i]
            beta = m[i + 1] / delta[i]
            hypot = math.hypot(alpha, beta)
            if hypot > 3.0:
                tau = 3.0 / hypot
                m[i] = tau * alpha * delta[i]
                m[i + 1] = tau * beta * delta[i]

    out = np.empty_like(grid)
    out[grid <= xs[0]] = ys[0]
    out[grid >= xs[-1]] = ys[-1]

    inner = (grid > xs[0]) & (grid < xs[-1])
    x_in = grid[inner]
    idx = np.clip(np.searchsorted(xs, x_in, side="right") - 1, 0, n - 2)
    dx = h[idx]
    t = (x_in - xs[idx]) / np.maximum(dx, 1e-12)
    t2 = t * t
    t3 = t2 * t

    h00 = 2.0 * t3 - 3.0 * t2 + 1.0
    h10 = t3 - 2.0 * t2 + t
    h01 = -2.0 * t3 + 3.0 * t2
    h11 = t3 - t2

    out[inner] = h00 * ys[idx] + h10 * dx * m[idx] + h01 * ys[idx + 1] + h11 * dx * m[idx + 1]
    return np.clip(out, 0.0, 1.0).astype(np.float32)


def _apply_1d_lut(channel: np.ndarray, lut: np.ndarray) -> np.ndarray:
    pos = np.clip(channel, 0.0, 1.0) * np.float32(len(lut) - 1)
    idx0 = np.floor(pos).astype(np.int32)
    idx1 = np.minimum(idx0 + 1, len(lut) - 1)
    frac = (pos - idx0).astype(np.float32)
    result: np.ndarray = (
        lut[idx0] * (np.float32(1.0) - frac) + lut[idx1] * frac
    ).astype(np.float32, copy=False)
    return result


def _apply_tone_curve(rgb: np.ndarray, curve: ToneCurveSettings) -> np.ndarray:
    """Stage 5a: Master + R/G/B monotonic cubic Hermite tone curves in perceptual space."""
    if curve.is_identity():
        return rgb

    excess = np.maximum(rgb - np.float32(1.0), np.float32(0.0))
    enc = linear_to_srgb(np.clip(rgb, 0.0, 1.0))

    # Apply per-channel curves first, then Master curve
    channel_specs = (curve.r, curve.g, curve.b)
    for c_idx, pts in enumerate(channel_specs):
        if pts is not None and not all(abs(x - y) < 1e-6 for x, y in pts):
            lut = _eval_monotonic_spline_lut(pts)
            enc[..., c_idx] = _apply_1d_lut(enc[..., c_idx], lut)

    if not all(abs(x - y) < 1e-6 for x, y in curve.master):
        master_lut = _eval_monotonic_spline_lut(curve.master)
        enc = _apply_1d_lut(enc, master_lut)

    return (srgb_to_linear(np.clip(enc, 0.0, 1.0)) + excess).astype(np.float32, copy=False)


def _apply_hsl_mixer(rgb: np.ndarray, hsl: dict[str, HSLBandAdjustment]) -> np.ndarray:
    """Stage 5b: 8-band HSL Color Mixer with smooth cosine-squared hue windows."""
    if not hsl:
        return rgb

    active_bands = [(name, adj) for name, adj in hsl.items() if not adj.is_neutral()]
    if not active_bands:
        return rgb

    excess = np.maximum(rgb - np.float32(1.0), np.float32(0.0))
    enc = linear_to_srgb(np.clip(rgb, 0.0, 1.0))

    # Convert RGB [0, 1] -> HLS (OpenCV expects float32 in [0, 1], H in [0, 360], L in [0, 1], S in [0, 1])
    hls = cv2.cvtColor(enc, cv2.COLOR_RGB2HLS)
    hue = hls[..., 0]  # [0, 360)
    light = hls[..., 1]  # [0, 1]
    sat = hls[..., 2]  # [0, 1]

    # Gate adjustments smoothly by saturation so neutral grays don't pick up color casts
    sat_gate = np.clip(sat / np.float32(0.08), 0.0, 1.0)

    d_hue = np.zeros_like(hue, dtype=np.float32)
    d_sat = np.zeros_like(sat, dtype=np.float32)
    d_lum = np.zeros_like(light, dtype=np.float32)

    for band, adj in active_bands:
        center = _HSL_BAND_CENTERS_DEG[band]
        half_w = _HSL_BAND_WIDTH_DEG[band]
        # Shortest angular distance on the 360-degree hue circle
        ang_diff = np.abs(((hue - center + 180.0) % 360.0) - 180.0)
        norm_d = np.clip(ang_diff / half_w, 0.0, 1.0)
        weight = np.square(np.cos(norm_d * np.float32(math.pi * 0.5))) * sat_gate

        if abs(adj.hue) > 1e-6:
            d_hue += weight * np.float32((adj.hue / 100.0) * 30.0)
        if abs(adj.saturation) > 1e-6:
            d_sat += weight * np.float32(adj.saturation / 100.0)
        if abs(adj.luminance) > 1e-6:
            d_lum += weight * np.float32((adj.luminance / 100.0) * 0.35)

    hls_out = np.empty_like(hls)
    hls_out[..., 0] = (hue + d_hue) % np.float32(360.0)
    # Luminance adjustment scaled gently so pure blacks/whites stay natural
    lum_taper = np.float32(4.0) * light * (np.float32(1.0) - light)
    hls_out[..., 1] = np.clip(light + d_lum * (np.float32(0.35) + np.float32(0.65) * lum_taper), 0.0, 1.0)
    hls_out[..., 2] = np.clip(sat * np.maximum(np.float32(1.0) + d_sat, np.float32(0.0)), 0.0, 1.0)

    rgb_out = cv2.cvtColor(hls_out, cv2.COLOR_HLS2RGB)
    return (srgb_to_linear(np.clip(rgb_out, 0.0, 1.0)) + excess).astype(np.float32, copy=False)


def _apply_detail_and_optics(rgb: np.ndarray, detail: DetailSettings) -> np.ndarray:
    """Stage 6: Clarity, X-Trans-Safe Sharpening, Fujifilm-style Film Grain, and Vignette."""
    if (
        abs(detail.clarity) < 1e-6
        and detail.sharpening <= 1e-6
        and detail.grain_strength <= 1e-6
        and abs(detail.vignette) < 1e-6
    ):
        return rgb

    excess = np.maximum(rgb - np.float32(1.0), np.float32(0.0))
    enc = linear_to_srgb(np.clip(rgb, 0.0, 1.0))
    h, w = enc.shape[:2]

    # Luminance-only detail passes prevent chroma noise & Fujifilm X-Trans color artifacts
    if abs(detail.clarity) > 1e-6 or detail.sharpening > 1e-6:
        luma = (
            enc[..., 0] * np.float32(0.22897)
            + enc[..., 1] * np.float32(0.69174)
            + enc[..., 2] * np.float32(0.07929)
        )
        luma_out = luma.copy()

        # 6a. Clarity / local mid-tone contrast via edge-aware large-radius filter
        if abs(detail.clarity) > 1e-6:
            # Downsample for fast, halo-free bilateral/gaussian mid-tone base layer
            sigma_px = max(3.0, min(h, w) * 0.015)
            small_w = max(16, w // 4)
            small_h = max(16, h // 4)
            luma_small = cv2.resize(luma, (small_w, small_h), interpolation=cv2.INTER_AREA)
            base_small = cv2.bilateralFilter(luma_small, d=7, sigmaColor=0.18, sigmaSpace=sigma_px / 4.0)
            base = cv2.resize(base_small, (w, h), interpolation=cv2.INTER_LINEAR)
            detail_layer = luma - base
            mid_weight = np.float32(4.0) * luma * (np.float32(1.0) - luma)
            clarity_amt = np.float32((detail.clarity / 100.0) * 0.75)
            luma_out = luma_out + detail_layer * clarity_amt * (np.float32(0.25) + np.float32(0.75) * mid_weight)

        # 6b. X-Trans-Safe Sharpening: low-radius luminance unsharp mask with smooth noise threshold
        if detail.sharpening > 1e-6:
            sigma_s = 0.85 if min(h, w) <= 1800 else 1.15
            blurred = cv2.GaussianBlur(luma_out, ksize=(0, 0), sigmaX=sigma_s)
            high_freq = luma_out - blurred
            # Soft edge threshold avoids amplifying flat sky/skin texture (X-Trans worm prevention)
            threshold = np.float32(0.012)
            edge_mask = np.clip((np.abs(high_freq) - threshold) / np.float32(0.025), 0.0, 1.0)
            sharp_amt = np.float32((detail.sharpening / 100.0) * 1.15)
            luma_out = luma_out + high_freq * sharp_amt * edge_mask

        luma_out = np.clip(luma_out, 0.0, 1.0)
        delta_luma = (luma_out - luma)[..., None]
        enc = np.clip(enc + delta_luma, 0.0, 1.0)

    # 6c. Fujifilm-Style Organic Film Grain (deterministic, luminance-weighted)
    if detail.grain_strength > 1e-6:
        # Deterministic seed based on image shape so slider tweaks never strobe randomly
        rng = np.random.default_rng(seed=20261211)
        if detail.grain_size == "coarse":
            gh, gw = max(1, h // 2), max(1, w // 2)
            noise_small = rng.normal(0.0, 1.0, size=(gh, gw)).astype(np.float32)
            noise = cv2.resize(noise_small, (w, h), interpolation=cv2.INTER_LINEAR)
            noise = cv2.GaussianBlur(noise, ksize=(3, 3), sigmaX=0.65)
        else:
            noise = rng.normal(0.0, 1.0, size=(h, w)).astype(np.float32)
            noise = cv2.GaussianBlur(noise, ksize=(3, 3), sigmaX=0.45)

        # Normalize variance after blur
        std = float(np.std(noise))
        if std > 1e-6:
            noise = noise / np.float32(std)

        luma = (
            enc[..., 0] * np.float32(0.22897)
            + enc[..., 1] * np.float32(0.69174)
            + enc[..., 2] * np.float32(0.07929)
        )
        # Organic film grain peaks in shadows/midtones and tapers smoothly in bright highlights
        grain_envelope = np.clip(
            np.power(np.clip(luma, 0.0, 1.0), 0.35) * np.power(np.clip(1.0 - luma, 0.0, 1.0), 0.75) * 2.2,
            0.0,
            1.0,
        )
        amp = np.float32((detail.grain_strength / 100.0) * 0.065)
        enc = np.clip(enc + (noise * grain_envelope * amp)[..., None], 0.0, 1.0)

    # 6d. Radial Vignette around frame center
    if abs(detail.vignette) > 1e-6:
        yy = np.linspace(-1.0, 1.0, h, dtype=np.float32)[:, None]
        xx = np.linspace(-1.0, 1.0, w, dtype=np.float32)[None, :]
        r2 = np.clip((xx * xx + yy * yy) * np.float32(0.5), 0.0, 1.0)
        falloff = np.power(r2, 1.4)
        vig_amt = np.float32((detail.vignette / 100.0) * 0.75)
        gain = np.maximum(np.float32(1.0) + vig_amt * falloff, np.float32(0.05))
        enc = np.clip(enc * gain[..., None], 0.0, 1.0)

    return (srgb_to_linear(enc) + excess).astype(np.float32, copy=False)


def _largest_rotated_rect(w: int, h: int, angle_rad: float) -> tuple[int, int]:
    """Compute dimensions of the largest axis-aligned rectangle inside a rotated WxH image."""
    sin_a = abs(math.sin(angle_rad))
    cos_a = abs(math.cos(angle_rad))
    if sin_a < 1e-6:
        return w, h
    width_is_longer = w >= h
    side_long, side_short = (w, h) if width_is_longer else (h, w)
    if side_short <= 2.0 * sin_a * cos_a * side_long or abs(sin_a - cos_a) < 1e-6:
        x = 0.5 * side_short
        wr, hr = (x / sin_a, x / cos_a) if width_is_longer else (x / cos_a, x / sin_a)
    else:
        cos_2a = cos_a * cos_a - sin_a * sin_a
        wr = (w * cos_a - h * sin_a) / cos_2a
        hr = (h * cos_a - w * sin_a) / cos_2a
    return max(1, int(math.floor(wr))), max(1, int(math.floor(hr)))


def _apply_geometry(rgb: np.ndarray, geom: GeometrySettings) -> np.ndarray:
    """Stage 7: Rotate 90°, Flip H/V, Straighten (with auto-inscribed bounds), and Crop."""
    if geom.is_identity():
        return rgb

    out = rgb

    # 7a. Discrete 90-degree clockwise rotation
    if geom.rotate_90 == 90:
        out = np.rot90(out, k=3)
    elif geom.rotate_90 == 180:
        out = np.rot90(out, k=2)
    elif geom.rotate_90 == 270:
        out = np.rot90(out, k=1)

    # 7b. Horizontal / Vertical flip
    if geom.flip_h:
        out = np.fliplr(out)
    if geom.flip_v:
        out = np.flipud(out)

    # 7c. Straighten (-45..+45 deg) with inscribed crop to eliminate black corners
    if abs(geom.straighten_deg) > 1e-4:
        h, w = out.shape[:2]
        center = (w * 0.5, h * 0.5)
        rot_mat = cv2.getRotationMatrix2D(center, -geom.straighten_deg, 1.0)
        rotated = cv2.warpAffine(
            np.ascontiguousarray(out),
            rot_mat,
            (w, h),
            flags=cv2.INTER_CUBIC,
            borderMode=cv2.BORDER_REFLECT_101,
        )
        rw, rh = _largest_rotated_rect(w, h, math.radians(geom.straighten_deg))
        x0 = max(0, (w - rw) // 2)
        y0 = max(0, (h - rh) // 2)
        out = rotated[y0 : y0 + rh, x0 : x0 + rw]

    # 7d. Normalized Crop [x, y, w, h]
    cx, cy, cw, ch = geom.crop
    if abs(cx) > 1e-6 or abs(cy) > 1e-6 or abs(cw - 1.0) > 1e-6 or abs(ch - 1.0) > 1e-6:
        h, w = out.shape[:2]
        x0 = max(0, min(w - 1, int(round(cx * w))))
        y0 = max(0, min(h - 1, int(round(cy * h))))
        x1 = max(x0 + 1, min(w, int(round((cx + cw) * w))))
        y1 = max(y0 + 1, min(h, int(round((cy + ch) * h))))
        out = out[y0:y1, x0:x1]

    return np.ascontiguousarray(out, dtype=np.float32)


class CpuNumpyBackend(RenderBackend):
    """Vectorized NumPy + OpenCV implementation of Koma's deterministic rendering pipeline."""

    def __init__(self, lut_registry: LutRegistry | None = None) -> None:
        self.lut_registry = lut_registry or LutRegistry()

    def load_source(
        self,
        path: str | Path,
        proxy_long_edge: int | None = None,
    ) -> LoadedImage:
        return load_image(path, proxy_long_edge=proxy_long_edge)

    def evaluate_linear(self, image: LoadedImage, recipe: EditRecipe) -> np.ndarray:
        """Run stages 1–7 on Linear Display P3 float32 pixels without mutating `image.pixels`."""
        buf = image.pixels.astype(np.float32, copy=True)
        buf = _apply_white_balance(buf, recipe.white_balance)
        buf = _apply_light_and_tone(buf, recipe.light)
        buf = _apply_film_sim_lut(
            buf,
            profile_id=recipe.film_sim.profile_id,
            strength=recipe.film_sim.strength,
            lut_registry=self.lut_registry,
        )
        buf = _apply_color_chrome_and_global_color(buf, recipe.color)
        buf = _apply_tone_curve(buf, recipe.tone_curve)
        buf = _apply_hsl_mixer(buf, recipe.hsl)
        buf = _apply_detail_and_optics(buf, recipe.detail)
        buf = _apply_geometry(buf, recipe.geometry)
        return buf

    def render_preview(
        self,
        image: LoadedImage,
        recipe: EditRecipe,
        output_color_space: OutputColorSpace = "display_p3",
    ) -> np.ndarray:
        linear_p3 = self.evaluate_linear(image, recipe)
        display = linear_p3_to_display(
            linear_p3,
            output_color_space=output_color_space,
            apply_rolloff=True,
        )
        return quantize_float_to_uint8(display)

    def render_full(
        self,
        image: LoadedImage,
        recipe: EditRecipe,
        output_color_space: OutputColorSpace = "srgb",
        bit_depth: Literal[8, 16] = 8,
    ) -> np.ndarray:
        linear_p3 = self.evaluate_linear(image, recipe)
        display = linear_p3_to_display(
            linear_p3,
            output_color_space=output_color_space,
            apply_rolloff=True,
        )
        if bit_depth == 16:
            return quantize_float_to_uint16(display)
        return quantize_float_to_uint8(display)

    def compute_histogram(self, rendered_rgb_u8: np.ndarray) -> PhotoAnalysis:
        return analyze_image(rendered_rgb_u8)
