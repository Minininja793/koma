"""Pluggable RenderBackend abstract interface and LoadedImage container."""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

import numpy as np

from koma.engine.analysis import PhotoAnalysis
from koma.engine.color_space import OutputColorSpace
from koma.models.recipe import EditRecipe


@dataclass(slots=True)
class LoadedImage:
    """Decoded float32 image buffer in Linear Display P3 working color space."""

    pixels: np.ndarray  # shape (H, W, 3), dtype float32, linear Display P3
    source_path: Path
    full_width: int
    full_height: int
    is_proxy: bool = False
    color_space: Literal["linear_display_p3"] = "linear_display_p3"

    @property
    def height(self) -> int:
        return int(self.pixels.shape[0])

    @property
    def width(self) -> int:
        return int(self.pixels.shape[1])


class RenderBackend(ABC):
    """Abstract image rendering backend interface.

    v1 implements `CpuNumpyBackend`. v2 can introduce `WgpuMetalBackend`
    implementing the exact same interface without changing UI, sidecars, or MCP.
    """

    @abstractmethod
    def load_source(
        self,
        path: str | Path,
        proxy_long_edge: int | None = None,
    ) -> LoadedImage:
        """Decode a RAW or raster image into a Linear Display P3 float32 buffer."""

    @abstractmethod
    def render_preview(
        self,
        image: LoadedImage,
        recipe: EditRecipe,
        output_color_space: OutputColorSpace = "display_p3",
    ) -> np.ndarray:
        """Render an 8-bit uint8 HxWx3 display image for interactive preview."""

    @abstractmethod
    def render_full(
        self,
        image: LoadedImage,
        recipe: EditRecipe,
        output_color_space: OutputColorSpace = "srgb",
        bit_depth: Literal[8, 16] = 8,
    ) -> np.ndarray:
        """Render an 8-bit uint8 or 16-bit uint16 HxWx3 image for export."""

    @abstractmethod
    def compute_histogram(self, rendered_rgb_u8: np.ndarray) -> PhotoAnalysis:
        """Compute RGB/luminance histogram, clipping percentages, and tonal statistics."""
