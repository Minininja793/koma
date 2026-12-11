"""RGB/luminance histogram, clipping stats, dynamic range, and dominant palette analysis."""

from __future__ import annotations

import cv2
import numpy as np
from pydantic import BaseModel, ConfigDict


class DominantColor(BaseModel):
    model_config = ConfigDict(extra="forbid")

    hex: str
    rgb: tuple[int, int, int]
    proportion: float


class PhotoAnalysis(BaseModel):
    """Tonal and color statistics computed on a rendered 8-bit RGB image."""

    model_config = ConfigDict(extra="forbid")

    width: int
    height: int
    histogram_r: list[int]
    histogram_g: list[int]
    histogram_b: list[int]
    histogram_luma: list[int]
    mean_luminance: float
    median_luminance: float
    std_luminance: float
    shadow_clip_pct: float
    highlight_clip_pct: float
    dynamic_range_p01: float
    dynamic_range_p99: float
    dynamic_range_span: float
    mean_saturation: float
    dominant_colors: list[DominantColor]


def _extract_dominant_colors(rgb_u8: np.ndarray, k: int = 5) -> list[DominantColor]:
    """Compute top-k dominant colors on a downsampled thumbnail via deterministic k-means."""
    h, w = rgb_u8.shape[:2]
    scale = min(1.0, 96.0 / max(h, w, 1))
    small = (
        cv2.resize(
            rgb_u8,
            (max(1, int(round(w * scale))), max(1, int(round(h * scale)))),
            interpolation=cv2.INTER_AREA,
        )
        if scale < 1.0
        else rgb_u8
    )
    samples = small.reshape((-1, 3)).astype(np.float32)
    n_samples = samples.shape[0]
    if n_samples == 0:
        return []

    k_eff = min(k, n_samples)
    # Deterministic initialization using evenly spaced sorted luminance samples
    luma = samples[:, 0] * 0.2126 + samples[:, 1] * 0.7152 + samples[:, 2] * 0.0722
    order = np.argsort(luma)
    indices = np.linspace(0, n_samples - 1, k_eff, dtype=np.int32)
    centers = samples[order[indices]].copy()

    labels = np.zeros(n_samples, dtype=np.int32)
    for _ in range(10):
        dists = np.sum((samples[:, None, :] - centers[None, :, :]) ** 2, axis=2)
        new_labels = np.argmin(dists, axis=1).astype(np.int32)
        if np.array_equal(new_labels, labels):
            break
        labels = new_labels
        for ci in range(k_eff):
            mask = labels == ci
            if np.any(mask):
                centers[ci] = samples[mask].mean(axis=0)

    counts = np.bincount(labels, minlength=k_eff)
    sorted_clusters = np.argsort(-counts)
    palette: list[DominantColor] = []
    for ci_idx in sorted_clusters:
        ci = int(ci_idx)
        cnt = int(counts[ci])
        if cnt == 0:
            continue
        r, g, b = (int(np.clip(round(v), 0, 255)) for v in centers[ci])
        palette.append(
            DominantColor(
                hex=f"#{r:02X}{g:02X}{b:02X}",
                rgb=(r, g, b),
                proportion=round(cnt / float(n_samples), 4),
            )
        )
    return palette


def analyze_image(rendered_rgb_u8: np.ndarray) -> PhotoAnalysis:
    """Compute histogram, exposure/clipping statistics, and dominant colors on uint8 RGB."""
    if rendered_rgb_u8.ndim != 3 or rendered_rgb_u8.shape[2] != 3:
        raise ValueError(f"Expected HxWx3 RGB image, got shape {rendered_rgb_u8.shape}.")
    img = np.asarray(rendered_rgb_u8, dtype=np.uint8)
    h, w = int(img.shape[0]), int(img.shape[1])

    hist_r = np.bincount(img[..., 0].ravel(), minlength=256).tolist()
    hist_g = np.bincount(img[..., 1].ravel(), minlength=256).tolist()
    hist_b = np.bincount(img[..., 2].ravel(), minlength=256).tolist()

    luma_f = (
        img[..., 0].astype(np.float32) * 0.2126
        + img[..., 1].astype(np.float32) * 0.7152
        + img[..., 2].astype(np.float32) * 0.0722
    )
    luma_u8 = np.clip(np.rint(luma_f), 0, 255).astype(np.uint8)
    hist_luma = np.bincount(luma_u8.ravel(), minlength=256).tolist()

    luma_norm = luma_f / 255.0
    p01, p50, p99 = (float(v) for v in np.percentile(luma_norm, [1.0, 50.0, 99.0]))

    # Shadow/highlight clipping checks across RGB channels (standard Lightroom-style check)
    shadow_clip = float(np.mean(np.all(img <= 2, axis=-1)) * 100.0)
    highlight_clip = float(np.mean(np.any(img >= 253, axis=-1)) * 100.0)

    # Mean HSV saturation
    rgb_f = img.astype(np.float32) / 255.0
    c_max = np.max(rgb_f, axis=-1)
    c_min = np.min(rgb_f, axis=-1)
    sat = np.where(c_max > 1e-6, (c_max - c_min) / np.maximum(c_max, 1e-6), 0.0)
    mean_sat = float(np.mean(sat))

    return PhotoAnalysis(
        width=w,
        height=h,
        histogram_r=hist_r,
        histogram_g=hist_g,
        histogram_b=hist_b,
        histogram_luma=hist_luma,
        mean_luminance=round(float(np.mean(luma_norm)), 4),
        median_luminance=round(p50, 4),
        std_luminance=round(float(np.std(luma_norm)), 4),
        shadow_clip_pct=round(shadow_clip, 3),
        highlight_clip_pct=round(highlight_clip, 3),
        dynamic_range_p01=round(p01, 4),
        dynamic_range_p99=round(p99, 4),
        dynamic_range_span=round(max(0.0, p99 - p01), 4),
        mean_saturation=round(mean_sat, 4),
        dominant_colors=_extract_dominant_colors(img, k=5),
    )
