"""Reproducible generator for Koma's 7 starter Fujifilm-inspired 33^3 .cube 3D LUTs."""

from __future__ import annotations

import math
from pathlib import Path

import numpy as np

from koma.engine.lut import CubeLUT

LUT_SIZE = 33


def _base_grid(size: int = LUT_SIZE) -> np.ndarray:
    """Return identity 3D grid shaped (N, N, N, 3) indexed [r, g, b]."""
    axis = np.linspace(0.0, 1.0, size, dtype=np.float32)
    r, g, b = np.meshgrid(axis, axis, axis, indexing="ij")
    return np.stack([r, g, b], axis=-1)


def _rgb_to_hsv(rgb: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    r, g, b = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    cmax = np.maximum(np.maximum(r, g), b)
    cmin = np.minimum(np.minimum(r, g), b)
    delta = cmax - cmin

    h = np.zeros_like(cmax)
    nonzero = delta > 1e-6
    rmask = nonzero & (cmax == r)
    gmask = nonzero & (cmax == g) & ~rmask
    bmask = nonzero & ~rmask & ~gmask

    h[rmask] = (60.0 * (((g[rmask] - b[rmask]) / delta[rmask]) % 6.0))
    h[gmask] = (60.0 * (((b[gmask] - r[gmask]) / delta[gmask]) + 2.0))
    h[bmask] = (60.0 * (((r[bmask] - g[bmask]) / delta[bmask]) + 4.0))
    h = np.mod(h, 360.0)

    s = np.where(cmax > 1e-6, delta / np.maximum(cmax, 1e-6), 0.0)
    return h, s, cmax


def _hsv_to_rgb(h: np.ndarray, s: np.ndarray, v: np.ndarray) -> np.ndarray:
    c = v * s
    hp = np.mod(h, 360.0) / 60.0
    x = c * (1.0 - np.abs(np.mod(hp, 2.0) - 1.0))
    m = v - c

    r = np.zeros_like(v)
    g = np.zeros_like(v)
    b = np.zeros_like(v)

    s0 = (hp >= 0) & (hp < 1)
    s1 = (hp >= 1) & (hp < 2)
    s2 = (hp >= 2) & (hp < 3)
    s3 = (hp >= 3) & (hp < 4)
    s4 = (hp >= 4) & (hp < 5)
    s5 = hp >= 5

    r[s0], g[s0], b[s0] = c[s0], x[s0], 0.0
    r[s1], g[s1], b[s1] = x[s1], c[s1], 0.0
    r[s2], g[s2], b[s2] = 0.0, c[s2], x[s2]
    r[s3], g[s3], b[s3] = 0.0, x[s3], c[s3]
    r[s4], g[s4], b[s4] = x[s4], 0.0, c[s4]
    r[s5], g[s5], b[s5] = c[s5], 0.0, x[s5]

    return np.clip(np.stack([r + m, g + m, b + m], axis=-1), 0.0, 1.0).astype(np.float32)


def _hue_weight(hue: np.ndarray, center_deg: float, half_width_deg: float) -> np.ndarray:
    diff = np.abs(((hue - center_deg + 180.0) % 360.0) - 180.0)
    norm = np.clip(diff / half_width_deg, 0.0, 1.0)
    return np.square(np.cos(norm * (math.pi * 0.5))).astype(np.float32)


def _filmic_curve(x: np.ndarray, contrast: float = 1.0, toe: float = 0.0, shoulder: float = 0.0) -> np.ndarray:
    """Smooth filmic S-curve with controllable shadow toe lift and highlight rolloff."""
    # Contrast via smooth sigmoid-blended S-curve around 0.5
    s_curve = np.where(
        x < 0.5,
        0.5 * np.power(np.clip(2.0 * x, 0.0, 1.0), contrast),
        1.0 - 0.5 * np.power(np.clip(2.0 * (1.0 - x), 0.0, 1.0), contrast),
    )
    # Shadow toe (positive lifts deep blacks gently, negative deepens blacks)
    toe_term = toe * np.power(np.clip(1.0 - x, 0.0, 1.0), 3.0)
    # Highlight shoulder rolloff (positive softens pure highlights)
    shoulder_term = -shoulder * np.power(np.clip(x, 0.0, 1.0), 3.0) * (1.0 - 0.5 * x)
    return np.clip(s_curve + toe_term + shoulder_term, 0.0, 1.0).astype(np.float32)


def _split_tone(
    rgb: np.ndarray,
    shadow_tint: tuple[float, float, float],
    highlight_tint: tuple[float, float, float],
) -> np.ndarray:
    luma = rgb[..., 0] * 0.2126 + rgb[..., 1] * 0.7152 + rgb[..., 2] * 0.0722
    w_shad = np.power(np.clip(1.0 - luma, 0.0, 1.0), 2.2) * np.clip(luma * 8.0, 0.0, 1.0)
    w_high = np.power(np.clip(luma, 0.0, 1.0), 1.8) * np.clip((1.0 - luma) * 6.0, 0.0, 1.0)
    st = np.array(shadow_tint, dtype=np.float32)[None, None, None, :]
    ht = np.array(highlight_tint, dtype=np.float32)[None, None, None, :]
    return np.clip(rgb + w_shad[..., None] * st + w_high[..., None] * ht, 0.0, 1.0).astype(np.float32)


def _scale_saturation(rgb: np.ndarray, factor: float) -> np.ndarray:
    luma = (rgb[..., 0] * 0.2126 + rgb[..., 1] * 0.7152 + rgb[..., 2] * 0.0722)[..., None]
    return np.clip(luma + (rgb - luma) * np.float32(factor), 0.0, 1.0).astype(np.float32)


def build_provia(size: int = LUT_SIZE) -> CubeLUT:
    """Standard balanced film look: clean neutrals, gentle S-curve, natural skin & sky."""
    rgb = _base_grid(size)
    rgb = _filmic_curve(rgb, contrast=1.08, toe=0.0, shoulder=0.015)
    h, s, v = _rgb_to_hsv(rgb)
    # Subtle Fuji blue/green freshness, faithful skin tones
    w_blue = _hue_weight(h, 220.0, 50.0)
    w_green = _hue_weight(h, 125.0, 45.0)
    s = np.clip(s * (1.03 + 0.05 * w_blue + 0.04 * w_green), 0.0, 1.0)
    rgb = _hsv_to_rgb(h, s, v)
    return CubeLUT(table=rgb, title="Provia / Standard")


def build_velvia(size: int = LUT_SIZE) -> CubeLUT:
    """Vivid landscape slide film: punchy contrast, deep shadows, rich greens/blues/magentas."""
    rgb = _base_grid(size)
    rgb = _filmic_curve(rgb, contrast=1.24, toe=-0.02, shoulder=0.01)
    h, s, v = _rgb_to_hsv(rgb)
    w_green = _hue_weight(h, 120.0, 50.0)
    w_blue = _hue_weight(h, 225.0, 50.0)
    w_red = _hue_weight(h, 0.0, 35.0)
    w_skin = _hue_weight(h, 28.0, 22.0)
    # Rich vivid boost while tempering skin orange slightly
    s = np.clip(s * (1.28 + 0.14 * w_green + 0.12 * w_blue + 0.10 * w_red - 0.16 * w_skin), 0.0, 1.0)
    # Velvia shifts blues subtly toward cobalt and greens subtly deeper/richer
    h = np.mod(h + 4.0 * w_blue + 3.0 * w_green - 3.0 * w_red, 360.0)
    v = np.clip(v * (1.0 - 0.05 * w_blue * s - 0.04 * w_green * s), 0.0, 1.0)
    rgb = _hsv_to_rgb(h, s, v)
    rgb = _split_tone(rgb, shadow_tint=(0.008, -0.006, 0.014), highlight_tint=(0.006, 0.002, -0.004))
    return CubeLUT(table=rgb, title="Velvia / Vivid")


def build_astia(size: int = LUT_SIZE) -> CubeLUT:
    """Soft portrait slide film: creamy highlights, gentle skin transitions, lifted shadows."""
    rgb = _base_grid(size)
    rgb = _filmic_curve(rgb, contrast=1.03, toe=0.018, shoulder=0.035)
    h, s, v = _rgb_to_hsv(rgb)
    w_skin = _hue_weight(h, 26.0, 32.0)
    w_blue = _hue_weight(h, 215.0, 50.0)
    s = np.clip(s * (1.06 + 0.08 * w_blue - 0.06 * w_skin), 0.0, 1.0)
    v = np.clip(v + 0.02 * w_skin * s * (1.0 - v), 0.0, 1.0)
    rgb = _hsv_to_rgb(h, s, v)
    rgb = _split_tone(rgb, shadow_tint=(0.005, 0.003, 0.008), highlight_tint=(0.010, 0.005, -0.004))
    return CubeLUT(table=rgb, title="Astia / Soft")


def build_classic_chrome(size: int = LUT_SIZE) -> CubeLUT:
    """Documentary magazine look: muted reds/greens, slate-cyan skies, deep shadow contrast."""
    rgb = _base_grid(size)
    rgb = _filmic_curve(rgb, contrast=1.20, toe=-0.015, shoulder=0.035)
    h, s, v = _rgb_to_hsv(rgb)
    w_red = _hue_weight(h, 5.0, 40.0)
    w_green = _hue_weight(h, 120.0, 55.0)
    w_blue = _hue_weight(h, 220.0, 50.0)
    w_yellow = _hue_weight(h, 55.0, 35.0)
    # Desaturate overall, especially reds & foliage greens; shift skies slightly cyan/slate
    s = np.clip(s * (0.82 - 0.16 * w_red - 0.18 * w_green - 0.08 * w_blue + 0.04 * w_yellow), 0.0, 1.0)
    h = np.mod(h - 10.0 * w_blue - 6.0 * w_green + 4.0 * w_red, 360.0)
    v = np.clip(v * (1.0 - 0.06 * w_blue * s), 0.0, 1.0)
    rgb = _hsv_to_rgb(h, s, v)
    rgb = _split_tone(rgb, shadow_tint=(-0.008, 0.004, 0.010), highlight_tint=(0.014, 0.010, -0.010))
    return CubeLUT(table=rgb, title="Classic Chrome")


def build_classic_neg(size: int = LUT_SIZE) -> CubeLUT:
    """Nostalgic consumer color negative (Superia-inspired): punchy contrast, green shadows, salmon reds."""
    rgb = _base_grid(size)
    rgb = _filmic_curve(rgb, contrast=1.26, toe=0.008, shoulder=0.025)
    h, s, v = _rgb_to_hsv(rgb)
    w_red = _hue_weight(h, 0.0, 38.0)
    w_orange = _hue_weight(h, 30.0, 30.0)
    w_green = _hue_weight(h, 125.0, 50.0)
    w_blue = _hue_weight(h, 215.0, 50.0)
    # Classic Neg shifts reds slightly toward warm terracotta/salmon, greens darker/cooler
    h = np.mod(h + 8.0 * w_red - 5.0 * w_orange + 10.0 * w_green - 8.0 * w_blue, 360.0)
    s = np.clip(s * (0.94 + 0.10 * w_red - 0.18 * w_green - 0.10 * w_blue), 0.0, 1.0)
    v = np.clip(v * (1.0 - 0.07 * w_green * s + 0.03 * w_red * s), 0.0, 1.0)
    rgb = _hsv_to_rgb(h, s, v)
    rgb = _split_tone(rgb, shadow_tint=(-0.014, 0.012, 0.004), highlight_tint=(0.018, 0.004, -0.014))
    return CubeLUT(table=rgb, title="Classic Negative")


def build_acros(size: int = LUT_SIZE) -> CubeLUT:
    """Rich orthopanchromatic monochrome: deep blacks, sculpted midtones, luminous highlights."""
    rgb = _base_grid(size)
    # Classic Acros-inspired channel mix (slightly richer red/green separation, darkened blue skies)
    mono = (
        rgb[..., 0] * np.float32(0.32)
        + rgb[..., 1] * np.float32(0.58)
        + rgb[..., 2] * np.float32(0.10)
    )
    mono = _filmic_curve(mono, contrast=1.22, toe=-0.018, shoulder=0.028)
    out = np.stack([mono, mono, mono], axis=-1).astype(np.float32)
    return CubeLUT(table=out, title="Acros Monochrome")


def build_eterna(size: int = LUT_SIZE) -> CubeLUT:
    """Cinema motion-picture stock: gentle contrast, lifted toe, soft highlights, understated palette."""
    rgb = _base_grid(size)
    rgb = _filmic_curve(rgb, contrast=0.88, toe=0.035, shoulder=0.055)
    rgb = _scale_saturation(rgb, 0.74)
    rgb = _split_tone(rgb, shadow_tint=(-0.010, 0.006, 0.012), highlight_tint=(0.010, 0.008, -0.006))
    return CubeLUT(table=rgb, title="Eterna / Cinema")


STARTER_LUT_BUILDERS = {
    "provia": build_provia,
    "velvia": build_velvia,
    "astia": build_astia,
    "classic_chrome": build_classic_chrome,
    "classic_neg": build_classic_neg,
    "acros": build_acros,
    "eterna": build_eterna,
}


def generate_all(output_dir: Path | None = None, size: int = LUT_SIZE) -> list[Path]:
    target_dir = output_dir or (Path(__file__).resolve().parents[1] / "assets" / "luts")
    target_dir.mkdir(parents=True, exist_ok=True)
    written: list[Path] = []
    for profile_id, builder in STARTER_LUT_BUILDERS.items():
        lut = builder(size=size)
        path = target_dir / f"{profile_id}.cube"
        lut.to_file(path)
        written.append(path)
    return written


if __name__ == "__main__":
    paths = generate_all()
    for p in paths:
        print(f"Generated {p.name} ({p.stat().st_size:,} bytes)")
