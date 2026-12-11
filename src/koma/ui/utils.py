"""Qt image conversion, color management, clipping overlay, and selective recipe copy helpers."""

from __future__ import annotations

from collections.abc import Iterable
from pathlib import Path

import numpy as np
from PySide6.QtGui import QColorSpace, QImage

from koma.engine.color_space import OutputColorSpace
from koma.models.recipe import EditRecipe

# Ordered category definitions for Copy/Paste & Batch Sync checklists
RECIPE_CATEGORIES: tuple[tuple[str, str, bool], ...] = (
    ("film_sim", "Film Simulation & Strength", True),
    ("white_balance", "White Balance & Fuji R/B Shift", True),
    ("light", "Light & Tone (Exposure, Highlights, Shadows...)", True),
    ("color", "Color (Vibrance, Saturation, Color Chrome)", True),
    ("tone_curve", "Tone Curve (Master / R / G / B)", True),
    ("hsl", "HSL Color Mixer (8 Bands)", True),
    ("detail", "Detail, Grain & Vignette", True),
    ("geometry", "Crop, Straighten, Rotate & Flip", False),
)

DEFAULT_COPY_CATEGORIES: frozenset[str] = frozenset(
    key for key, _label, default_checked in RECIPE_CATEGORIES if default_checked
)


def default_stylesheet_path() -> Path:
    """Locate the project's dark studio QSS stylesheet."""
    project_root = Path(__file__).resolve().parents[3]
    return project_root / "assets" / "styles" / "dark_studio.qss"


def load_dark_studio_qss() -> str:
    path = default_stylesheet_path()
    if path.is_file():
        return path.read_text(encoding="utf-8")
    return ""


def numpy_rgb_to_qimage(
    rgb_u8: np.ndarray,
    color_space: OutputColorSpace = "display_p3",
) -> QImage:
    """Convert an HxWx3 uint8 RGB NumPy array into a color-managed QImage copy."""
    arr = np.ascontiguousarray(rgb_u8, dtype=np.uint8)
    h, w, _ = arr.shape
    bytes_per_line = w * 3
    qimg = QImage(arr.data, w, h, bytes_per_line, QImage.Format.Format_RGB888).copy()
    if color_space == "display_p3":
        qimg.setColorSpace(QColorSpace(QColorSpace.NamedColorSpace.DisplayP3))
    else:
        qimg.setColorSpace(QColorSpace(QColorSpace.NamedColorSpace.SRgb))
    return qimg


def apply_clipping_overlay(rgb_u8: np.ndarray) -> np.ndarray:
    """Highlight shadow clipping (<=2 all channels -> blue) and highlight clipping (>=253 any -> red)."""
    out = np.array(rgb_u8, dtype=np.uint8, copy=True)
    shadow_mask = np.all(out <= 2, axis=-1)
    highlight_mask = np.any(out >= 253, axis=-1)
    out[shadow_mask] = (20, 115, 255)
    out[highlight_mask] = (255, 48, 48)
    return out


def merge_recipe_categories(
    target: EditRecipe,
    source: EditRecipe,
    categories: Iterable[str],
) -> EditRecipe:
    """Copy only the selected top-level recipe categories from `source` onto `target`."""
    valid_keys = {key for key, _label, _default in RECIPE_CATEGORIES}
    selected = [cat for cat in categories if cat in valid_keys]
    if not selected:
        return target.model_copy(deep=True)
    updates = {
        cat: getattr(source, cat).model_copy(deep=True)
        if hasattr(getattr(source, cat), "model_copy")
        else {k: v.model_copy(deep=True) for k, v in getattr(source, cat).items()}
        for cat in selected
    }
    return target.model_copy(update=updates, deep=True)
