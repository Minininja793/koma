"""Color space math for Linear Display P3 working space, sRGB conversions, and ICC profiles."""

from __future__ import annotations

from functools import lru_cache
from pathlib import Path
from typing import Literal

import numpy as np
from PIL import ImageCms

OutputColorSpace = Literal["srgb", "display_p3"]


def _rgb_to_xyz_matrix(
    rx: float,
    ry: float,
    gx: float,
    gy: float,
    bx: float,
    by: float,
    wx: float = 0.3127,
    wy: float = 0.3290,
) -> np.ndarray:
    """Compute exact 3x3 linear RGB -> CIE XYZ matrix from chromaticity coordinates."""
    primaries = np.array(
        [
            [rx / ry, gx / gy, bx / by],
            [1.0, 1.0, 1.0],
            [(1.0 - rx - ry) / ry, (1.0 - gx - gy) / gy, (1.0 - bx - by) / by],
        ],
        dtype=np.float64,
    )
    white_xyz = np.array([wx / wy, 1.0, (1.0 - wx - wy) / wy], dtype=np.float64)
    scales = np.linalg.solve(primaries, white_xyz)
    return primaries * scales[np.newaxis, :]


# CIE XYZ matrices (D65 white point for both sRGB and Display P3)
_SRGB_TO_XYZ_64 = _rgb_to_xyz_matrix(0.64, 0.33, 0.30, 0.60, 0.15, 0.06)
_P3_TO_XYZ_64 = _rgb_to_xyz_matrix(0.68, 0.32, 0.265, 0.69, 0.15, 0.06)
_XYZ_TO_SRGB_64 = np.linalg.inv(_SRGB_TO_XYZ_64)
_XYZ_TO_P3_64 = np.linalg.inv(_P3_TO_XYZ_64)

# Direct D65 Linear Display P3 <-> Linear sRGB matrices
P3_TO_SRGB_MATRIX: np.ndarray = (_XYZ_TO_SRGB_64 @ _P3_TO_XYZ_64).astype(np.float32)
SRGB_TO_P3_MATRIX: np.ndarray = (_XYZ_TO_P3_64 @ _SRGB_TO_XYZ_64).astype(np.float32)
XYZ_TO_P3_MATRIX: np.ndarray = _XYZ_TO_P3_64.astype(np.float32)
P3_TO_XYZ_MATRIX: np.ndarray = _P3_TO_XYZ_64.astype(np.float32)

# Exact luminance weights (row 1 of RGB -> XYZ matrix)
DISPLAY_P3_LUMA_WEIGHTS: np.ndarray = _P3_TO_XYZ_64[1].astype(np.float32)
SRGB_LUMA_WEIGHTS: np.ndarray = _SRGB_TO_XYZ_64[1].astype(np.float32)


def apply_color_matrix(rgb: np.ndarray, matrix: np.ndarray) -> np.ndarray:
    """Apply a 3x3 color matrix to an HxWx3 float32 RGB image."""
    result: np.ndarray = np.einsum("...j,ij->...i", rgb, matrix, optimize=True).astype(
        np.float32, copy=False
    )
    return result


def linear_p3_to_linear_srgb(rgb: np.ndarray) -> np.ndarray:
    """Convert Linear Display P3 float32 RGB to Linear sRGB float32 RGB."""
    return apply_color_matrix(rgb, P3_TO_SRGB_MATRIX)


def linear_srgb_to_linear_p3(rgb: np.ndarray) -> np.ndarray:
    """Convert Linear sRGB float32 RGB to Linear Display P3 float32 RGB."""
    return apply_color_matrix(rgb, SRGB_TO_P3_MATRIX)


def linear_xyz_to_linear_p3(xyz: np.ndarray) -> np.ndarray:
    """Convert CIE XYZ (D65) float32 image to Linear Display P3 float32 RGB."""
    return apply_color_matrix(xyz, XYZ_TO_P3_MATRIX)


def compute_luminance_p3(rgb: np.ndarray) -> np.ndarray:
    """Compute linear luminance Y for a Linear Display P3 HxWx3 image."""
    w = DISPLAY_P3_LUMA_WEIGHTS
    result: np.ndarray = (rgb[..., 0] * w[0] + rgb[..., 1] * w[1] + rgb[..., 2] * w[2]).astype(
        np.float32, copy=False
    )
    return result


def srgb_to_linear(encoded: np.ndarray) -> np.ndarray:
    """Inverse sRGB / Display P3 IEC 61966-2-1 transfer curve (gamma -> linear).

    Both sRGB and Display P3 share the exact same piecewise transfer function.
    """
    x = np.asarray(encoded, dtype=np.float32)
    abs_x = np.abs(x)
    linear = np.where(
        abs_x <= 0.04045,
        abs_x / 12.92,
        np.power((abs_x + 0.055) / 1.055, 2.4, dtype=np.float32),
    )
    return np.copysign(linear, x).astype(np.float32, copy=False)


def linear_to_srgb(linear: np.ndarray) -> np.ndarray:
    """Forward sRGB / Display P3 IEC 61966-2-1 transfer curve (linear -> display-encoded).

    Preserves sign cleanly for out-of-range values before optional clamping.
    """
    x = np.asarray(linear, dtype=np.float32)
    abs_x = np.abs(x)
    encoded = np.where(
        abs_x <= 0.0031308,
        abs_x * 12.92,
        1.055 * np.power(np.maximum(abs_x, 1e-12), 1.0 / 2.4, dtype=np.float32) - 0.055,
    )
    return np.copysign(encoded, x).astype(np.float32, copy=False)


def soft_highlight_rolloff(linear: np.ndarray, knee: float = 0.85) -> np.ndarray:
    """Gentle filmic shoulder compressing linear values above `knee` smoothly toward 1.0.

    Values in [0, knee] pass through untouched so midtones and calibration ramps
    stay exact, while RAW highlight headroom (> 1.0) rolls off naturally instead of
    hard-clipping.
    """
    x = np.maximum(linear, np.float32(0.0))
    headroom = np.float32(1.0 - knee)
    over = np.maximum(x - np.float32(knee), np.float32(0.0))
    compressed = np.float32(knee) + headroom * (over / (over + headroom))
    return np.asarray(np.where(x > knee, compressed, x), dtype=np.float32)


def linear_p3_to_display(
    linear_p3: np.ndarray,
    output_color_space: OutputColorSpace = "srgb",
    apply_rolloff: bool = True,
) -> np.ndarray:
    """Convert Linear Display P3 working buffer to display-encoded [0, 1] float32 RGB."""
    working = linear_p3
    if output_color_space == "srgb":
        working = linear_p3_to_linear_srgb(working)
    if apply_rolloff:
        working = soft_highlight_rolloff(working, knee=0.88)
    clipped = np.clip(working, 0.0, 1.0)
    out: np.ndarray = np.clip(linear_to_srgb(clipped), 0.0, 1.0).astype(np.float32, copy=False)
    return out


def quantize_float_to_uint8(rgb_01: np.ndarray) -> np.ndarray:
    """Quantize display-encoded [0, 1] float32 RGB to uint8."""
    return np.asarray(np.clip(np.rint(rgb_01 * 255.0), 0.0, 255.0), dtype=np.uint8)


def quantize_float_to_uint16(rgb_01: np.ndarray) -> np.ndarray:
    """Quantize display-encoded [0, 1] float32 RGB to uint16."""
    return np.asarray(np.clip(np.rint(rgb_01 * 65535.0), 0.0, 65535.0), dtype=np.uint16)


@lru_cache(maxsize=4)
def get_icc_profile_bytes(color_space: OutputColorSpace) -> bytes | None:
    """Return raw ICC profile bytes for sRGB or Display P3 on macOS (with sRGB fallback)."""
    if color_space == "display_p3":
        candidates = (
            Path("/System/Library/ColorSync/Profiles/Display P3.icc"),
            Path("/Library/ColorSync/Profiles/Display P3.icc"),
        )
        for path in candidates:
            if path.is_file():
                return path.read_bytes()
        return None

    # sRGB
    srgb_candidates = (
        Path("/System/Library/ColorSync/Profiles/sRGB Profile.icc"),
        Path("/Library/ColorSync/Profiles/sRGB Profile.icc"),
    )
    for path in srgb_candidates:
        if path.is_file():
            return path.read_bytes()

    try:
        profile = ImageCms.createProfile("sRGB")
        cms_profile = ImageCms.ImageCmsProfile(profile)
        return bytes(cms_profile.tobytes())
    except Exception:
        return None
