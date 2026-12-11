"""Background QThreadPool workers for thumbnails, proxy decoding, rendering, film strip, and export."""

from __future__ import annotations

import threading
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np
from PIL import Image, ImageOps
from PySide6.QtCore import QObject, QRunnable, Signal
from PySide6.QtGui import QImage

from koma.engine.analysis import PhotoAnalysis
from koma.engine.backend import LoadedImage, RenderBackend
from koma.engine.color_space import OutputColorSpace
from koma.engine.exporter import ExportOptions, ExportResult, export_photo
from koma.engine.fuji_exif import read_photo_metadata
from koma.engine.lut import LutInfo, LutRegistry
from koma.models.metadata import PhotoMetadata
from koma.models.recipe import EditRecipe, FilmSimSettings
from koma.storage.cache import ProxyLRUCache, ThumbnailCache, extract_fast_thumbnail_rgb
from koma.ui.utils import numpy_rgb_to_qimage


def _resize_loaded_image(source: LoadedImage, max_long_edge: int) -> LoadedImage:
    h, w = source.pixels.shape[:2]
    current = max(h, w)
    if current <= max_long_edge:
        return source
    scale = max_long_edge / float(current)
    new_w = max(1, int(round(w * scale)))
    new_h = max(1, int(round(h * scale)))
    resized = cv2.resize(source.pixels, (new_w, new_h), interpolation=cv2.INTER_AREA)
    return LoadedImage(
        pixels=np.ascontiguousarray(resized, dtype=np.float32),
        source_path=source.source_path,
        full_width=source.full_width,
        full_height=source.full_height,
        is_proxy=True,
    )


@dataclass(slots=True)
class LoadedPhotoBundle:
    """Decoded multi-resolution buffers + EXIF/MakerNote metadata for an active photo."""

    photo_path: Path
    proxy_1600: LoadedImage
    drag_800: LoadedImage
    strip_160: LoadedImage
    metadata: PhotoMetadata
    neutral_rgb_1600: np.ndarray


@dataclass(slots=True)
class RenderResultPayload:
    """Output of an interactive or high-res Develop render."""

    generation: int
    photo_path: Path
    is_interactive: bool
    is_full_res: bool
    rgb_u8: np.ndarray
    color_space: OutputColorSpace
    analysis: PhotoAnalysis | None


class _ThumbnailSignals(QObject):
    finished = Signal(str, str, QImage)  # (photo_path, recipe_hash, qimage)
    failed = Signal(str, str)


class ThumbnailTask(QRunnable):
    """Generates or loads a cached Grid/Filmstrip thumbnail in a worker thread."""

    def __init__(
        self,
        photo_path: Path,
        thumb_cache: ThumbnailCache,
        backend: RenderBackend,
        recipe: EditRecipe | None = None,
        long_edge: int = 384,
        color_space: OutputColorSpace = "display_p3",
    ) -> None:
        super().__init__()
        self.signals = _ThumbnailSignals()
        self._photo_path = photo_path.resolve()
        self._thumb_cache = thumb_cache
        self._backend = backend
        self._recipe = recipe
        self._long_edge = long_edge
        self._color_space = color_space

    def run(self) -> None:
        recipe_hash: str | None = None
        if self._recipe is not None and not self._recipe.is_neutral():
            recipe_hash = self._recipe.canonical_hash()
        hash_key = recipe_hash or ""

        try:
            cached = self._thumb_cache.get(
                self._photo_path,
                long_edge=self._long_edge,
                recipe_hash=recipe_hash,
            )
            if cached is not None:
                qimg = QImage(str(cached))
                if not qimg.isNull():
                    self.signals.finished.emit(str(self._photo_path), hash_key, qimg)
                    return

            if recipe_hash is None or self._recipe is None:
                rgb_u8 = extract_fast_thumbnail_rgb(self._photo_path, long_edge=self._long_edge)
                saved = self._thumb_cache.put(
                    self._photo_path,
                    rgb_u8,
                    long_edge=self._long_edge,
                    recipe_hash=None,
                )
            else:
                loaded = self._backend.load_source(
                    self._photo_path,
                    proxy_long_edge=max(self._long_edge, 512),
                )
                rgb_u8 = self._backend.render_preview(
                    loaded,
                    self._recipe,
                    output_color_space=self._color_space,
                )
                saved = self._thumb_cache.put(
                    self._photo_path,
                    rgb_u8,
                    long_edge=self._long_edge,
                    recipe_hash=recipe_hash,
                )

            qimg = QImage(str(saved))
            if qimg.isNull():
                qimg = numpy_rgb_to_qimage(rgb_u8, color_space=self._color_space)
            self.signals.finished.emit(str(self._photo_path), hash_key, qimg)
        except Exception as exc:
            self.signals.failed.emit(str(self._photo_path), str(exc))


class _PhotoLoadSignals(QObject):
    finished = Signal(int, object)  # (generation, LoadedPhotoBundle)
    failed = Signal(int, str, str)  # (generation, photo_path, error)


class PhotoLoadTask(QRunnable):
    """Decodes the 1600px working proxy, derives 800px drag & 160px strip buffers, and reads EXIF."""

    def __init__(
        self,
        generation: int,
        photo_path: Path,
        backend: RenderBackend,
        proxy_cache: ProxyLRUCache,
        cache_lock: threading.Lock,
        color_space: OutputColorSpace = "display_p3",
        is_stale: Callable[[], bool] | None = None,
    ) -> None:
        super().__init__()
        self.signals = _PhotoLoadSignals()
        self._generation = generation
        self._photo_path = photo_path.resolve()
        self._backend = backend
        self._proxy_cache = proxy_cache
        self._cache_lock = cache_lock
        self._color_space = color_space
        self._is_stale = is_stale

    def run(self) -> None:
        if self._is_stale and self._is_stale():
            return
        try:
            with self._cache_lock:
                proxy_1600 = self._proxy_cache.get(self._photo_path, proxy_long_edge=1600)
            if proxy_1600 is None:
                proxy_1600 = self._backend.load_source(self._photo_path, proxy_long_edge=1600)
                with self._cache_lock:
                    self._proxy_cache.put(proxy_1600, proxy_long_edge=1600)

            if self._is_stale and self._is_stale():
                return

            drag_800 = _resize_loaded_image(proxy_1600, 800)
            strip_160 = _resize_loaded_image(proxy_1600, 160)
            metadata = read_photo_metadata(self._photo_path)
            neutral_rgb = self._backend.render_preview(
                proxy_1600,
                EditRecipe(),
                output_color_space=self._color_space,
            )

            if self._is_stale and self._is_stale():
                return

            bundle = LoadedPhotoBundle(
                photo_path=self._photo_path,
                proxy_1600=proxy_1600,
                drag_800=drag_800,
                strip_160=strip_160,
                metadata=metadata,
                neutral_rgb_1600=neutral_rgb,
            )
            self.signals.finished.emit(self._generation, bundle)
        except Exception as exc:
            self.signals.failed.emit(self._generation, str(self._photo_path), str(exc))


class _FullResLoadSignals(QObject):
    finished = Signal(int, object)  # (generation, LoadedImage)
    failed = Signal(int, str, str)


class FullResLoadTask(QRunnable):
    """On-demand full-resolution decode for 100% loupe inspection."""

    def __init__(
        self,
        generation: int,
        photo_path: Path,
        backend: RenderBackend,
        proxy_cache: ProxyLRUCache,
        cache_lock: threading.Lock,
        is_stale: Callable[[], bool] | None = None,
    ) -> None:
        super().__init__()
        self.signals = _FullResLoadSignals()
        self._generation = generation
        self._photo_path = photo_path.resolve()
        self._backend = backend
        self._proxy_cache = proxy_cache
        self._cache_lock = cache_lock
        self._is_stale = is_stale

    def run(self) -> None:
        if self._is_stale and self._is_stale():
            return
        try:
            with self._cache_lock:
                full = self._proxy_cache.get(self._photo_path, proxy_long_edge=None)
            if full is None:
                full = self._backend.load_source(self._photo_path, proxy_long_edge=None)
                with self._cache_lock:
                    self._proxy_cache.put(full, proxy_long_edge=None)
            if self._is_stale and self._is_stale():
                return
            self.signals.finished.emit(self._generation, full)
        except Exception as exc:
            self.signals.failed.emit(self._generation, str(self._photo_path), str(exc))


class _CompanionLoadSignals(QObject):
    finished = Signal(int, str, QImage)  # (generation, companion_path, qimage)
    failed = Signal(int, str)


class CompanionLoadTask(QRunnable):
    """Loads a paired SOOC JPEG companion image for Before/After comparison in Develop View."""

    def __init__(
        self,
        generation: int,
        companion_path: Path,
        max_long_edge: int = 1600,
    ) -> None:
        super().__init__()
        self.signals = _CompanionLoadSignals()
        self._generation = generation
        self._companion_path = companion_path.resolve()
        self._max_long_edge = max_long_edge

    def run(self) -> None:
        try:
            with Image.open(self._companion_path) as pil_img:
                oriented = ImageOps.exif_transpose(pil_img).convert("RGB")
                oriented.thumbnail(
                    (self._max_long_edge, self._max_long_edge),
                    Image.Resampling.LANCZOS,
                )
                rgb_u8 = np.ascontiguousarray(np.asarray(oriented, dtype=np.uint8))
            qimg = numpy_rgb_to_qimage(rgb_u8, color_space="srgb")
            self.signals.finished.emit(self._generation, str(self._companion_path), qimg)
        except Exception as exc:
            self.signals.failed.emit(self._generation, str(exc))


class _RenderSignals(QObject):
    finished = Signal(object)  # RenderResultPayload
    failed = Signal(int, str)


class RenderTask(QRunnable):
    """Renders an interactive 800px, crisp 1600px, or full-res preview and optional histogram."""

    def __init__(
        self,
        generation: int,
        loaded: LoadedImage,
        recipe: EditRecipe,
        backend: RenderBackend,
        color_space: OutputColorSpace,
        is_interactive: bool,
        is_full_res: bool = False,
        compute_histogram: bool = True,
        is_stale: Callable[[], bool] | None = None,
    ) -> None:
        super().__init__()
        self.signals = _RenderSignals()
        self._generation = generation
        self._loaded = loaded
        self._recipe = recipe.model_copy(deep=True)
        self._backend = backend
        self._color_space = color_space
        self._is_interactive = is_interactive
        self._is_full_res = is_full_res
        self._compute_histogram = compute_histogram
        self._is_stale = is_stale

    def run(self) -> None:
        if self._is_stale and self._is_stale():
            return
        try:
            rgb_u8 = self._backend.render_preview(
                self._loaded,
                self._recipe,
                output_color_space=self._color_space,
            )
            if self._is_stale and self._is_stale():
                return
            analysis: PhotoAnalysis | None = None
            if self._compute_histogram:
                analysis = self._backend.compute_histogram(rgb_u8)
            if self._is_stale and self._is_stale():
                return
            payload = RenderResultPayload(
                generation=self._generation,
                photo_path=self._loaded.source_path,
                is_interactive=self._is_interactive,
                is_full_res=self._is_full_res,
                rgb_u8=rgb_u8,
                color_space=self._color_space,
                analysis=analysis,
            )
            self.signals.finished.emit(payload)
        except Exception as exc:
            self.signals.failed.emit(self._generation, str(exc))


class _FilmSimStripSignals(QObject):
    finished = Signal(int, list)  # (generation, list[tuple[str | None, str, QImage]])


class FilmSimStripTask(QRunnable):
    """Renders tiny live Film Simulation preview thumbnails on the active photo."""

    def __init__(
        self,
        generation: int,
        strip_image: LoadedImage,
        backend: RenderBackend,
        profiles: list[LutInfo],
        color_space: OutputColorSpace = "display_p3",
        is_stale: Callable[[], bool] | None = None,
    ) -> None:
        super().__init__()
        self.signals = _FilmSimStripSignals()
        self._generation = generation
        self._strip_image = strip_image
        self._backend = backend
        self._profiles = list(profiles)
        self._color_space = color_space
        self._is_stale = is_stale

    def run(self) -> None:
        if self._is_stale and self._is_stale():
            return
        results: list[tuple[str | None, str, QImage]] = []
        # Neutral baseline first
        try:
            neutral_rgb = self._backend.render_preview(
                self._strip_image,
                EditRecipe(),
                output_color_space=self._color_space,
            )
            results.append(
                (None, "Neutral", numpy_rgb_to_qimage(neutral_rgb, color_space=self._color_space))
            )
        except Exception:
            return

        for info in self._profiles:
            if self._is_stale and self._is_stale():
                return
            try:
                recipe = EditRecipe(
                    film_sim=FilmSimSettings(profile_id=info.profile_id, strength=1.0)
                )
                rgb_u8 = self._backend.render_preview(
                    self._strip_image,
                    recipe,
                    output_color_space=self._color_space,
                )
                results.append(
                    (
                        info.profile_id,
                        info.name,
                        numpy_rgb_to_qimage(rgb_u8, color_space=self._color_space),
                    )
                )
            except Exception:
                continue

        if self._is_stale and self._is_stale():
            return
        self.signals.finished.emit(self._generation, results)


class _ExportSignals(QObject):
    progress = Signal(int, int, str)  # (current_index, total, filename)
    finished = Signal(list)  # list[ExportResult]
    failed = Signal(str)


class ExportTask(QRunnable):
    """Exports one or more photos in the background without blocking the UI."""

    def __init__(
        self,
        items: list[tuple[Path, Path, EditRecipe]],
        options: ExportOptions,
        lut_registry: LutRegistry | None = None,
    ) -> None:
        super().__init__()
        self.signals = _ExportSignals()
        self._items = list(items)
        self._options = options
        self._lut_registry = lut_registry

    def run(self) -> None:
        from koma.engine.cpu_backend import CpuNumpyBackend

        backend = CpuNumpyBackend(lut_registry=self._lut_registry)
        results: list[ExportResult] = []
        total = len(self._items)
        try:
            for idx, (src, dst, recipe) in enumerate(self._items, start=1):
                self.signals.progress.emit(idx, total, src.name)
                res = export_photo(
                    source_path=src,
                    output_path=dst,
                    recipe=recipe,
                    backend=backend,
                    options=self._options,
                )
                results.append(res)
            self.signals.finished.emit(results)
        except Exception as exc:
            self.signals.failed.emit(str(exc))
