"""RAM LRU proxy cache and disk thumbnail cache (~/Library/Caches/koma/thumbnails/)."""

from __future__ import annotations

import hashlib
import io
from collections import OrderedDict
from pathlib import Path

import numpy as np
import rawpy
from PIL import Image, ImageOps

from koma.engine.backend import LoadedImage
from koma.engine.color_space import linear_to_srgb, soft_highlight_rolloff
from koma.engine.fuji_exif import extract_raf_embedded_jpeg
from koma.engine.raw_loader import is_raw_file, load_image

_HEIF_REGISTERED = False


def _ensure_heif_registered() -> None:
    global _HEIF_REGISTERED
    if not _HEIF_REGISTERED:
        import pillow_heif

        pillow_heif.register_heif_opener()
        _HEIF_REGISTERED = True


def _file_cache_key(path: Path, long_edge: int | None) -> tuple[str, int, int, int | None]:
    resolved = path.resolve()
    stat = resolved.stat()
    return (str(resolved), int(stat.st_mtime_ns), int(stat.st_size), long_edge)


def _pil_to_thumbnail_rgb(img: Image.Image, long_edge: int) -> np.ndarray:
    oriented = ImageOps.exif_transpose(img)
    rgb = oriented.convert("RGB")
    rgb.thumbnail((long_edge, long_edge), Image.Resampling.LANCZOS)
    return np.ascontiguousarray(np.asarray(rgb, dtype=np.uint8))


def extract_fast_thumbnail_rgb(photo_path: str | Path, long_edge: int = 512) -> np.ndarray:
    """Fast RGB uint8 thumbnail extraction (~5ms for .RAF via embedded JPEG preview).

    Used for unedited Grid/Filmstrip thumbnails. Edited photos render through
    `CpuNumpyBackend` and cache under their recipe hash instead.
    """
    path = Path(photo_path).resolve()
    ext = path.suffix.lower()

    if ext == ".raf":
        embedded = extract_raf_embedded_jpeg(path)
        if embedded:
            try:
                with Image.open(io.BytesIO(embedded)) as pil_img:
                    return _pil_to_thumbnail_rgb(pil_img, long_edge)
            except Exception:
                pass

    if is_raw_file(path):
        try:
            with rawpy.imread(str(path)) as raw:
                thumb = raw.extract_thumb()
                if thumb.format == rawpy.ThumbFormat.JPEG:
                    with Image.open(io.BytesIO(thumb.data)) as pil_img:
                        return _pil_to_thumbnail_rgb(pil_img, long_edge)
                if thumb.format == rawpy.ThumbFormat.BITMAP and isinstance(thumb.data, np.ndarray):
                    with Image.fromarray(thumb.data) as pil_img:
                        return _pil_to_thumbnail_rgb(pil_img, long_edge)
        except Exception:
            pass
        # Final fallback: half-size LibRaw decode
        loaded = load_image(path, proxy_long_edge=long_edge)
        out = np.clip(linear_to_srgb(soft_highlight_rolloff(loaded.pixels)), 0.0, 1.0)
        return np.ascontiguousarray(np.clip(np.rint(out * 255.0), 0, 255).astype(np.uint8))

    if ext in {".heic", ".heif"}:
        _ensure_heif_registered()

    with Image.open(path) as pil_img:
        return _pil_to_thumbnail_rgb(pil_img, long_edge)


class ProxyLRUCache:
    """In-memory LRU cache of decoded float32 LoadedImage proxies (default capacity: 5)."""

    def __init__(self, max_items: int = 5) -> None:
        if max_items < 1:
            raise ValueError("max_items must be >= 1")
        self._max_items = max_items
        self._items: OrderedDict[tuple[str, int, int, int | None], LoadedImage] = OrderedDict()

    def get(self, path: str | Path, proxy_long_edge: int | None) -> LoadedImage | None:
        key = _file_cache_key(Path(path), proxy_long_edge)
        val = self._items.get(key)
        if val is not None:
            self._items.move_to_end(key)
        return val

    def put(self, image: LoadedImage, proxy_long_edge: int | None) -> None:
        key = _file_cache_key(image.source_path, proxy_long_edge)
        self._items[key] = image
        self._items.move_to_end(key)
        while len(self._items) > self._max_items:
            self._items.popitem(last=False)

    def clear(self) -> None:
        self._items.clear()

    def __len__(self) -> int:
        return len(self._items)


class ThumbnailCache:
    """Disk thumbnail cache stored outside photo folders in ~/Library/Caches/koma/thumbnails/."""

    def __init__(self, cache_dir: Path | None = None) -> None:
        self.cache_dir = (
            cache_dir.resolve()
            if cache_dir is not None
            else (Path.home() / "Library" / "Caches" / "koma" / "thumbnails")
        )

    def thumbnail_path(
        self,
        photo_path: str | Path,
        long_edge: int = 512,
        recipe_hash: str | None = None,
    ) -> Path:
        resolved = Path(photo_path).resolve()
        stat = resolved.stat()
        key = f"{resolved}|{stat.st_mtime_ns}|{stat.st_size}|{long_edge}"
        if recipe_hash:
            key = f"{key}|{recipe_hash}"
        digest = hashlib.sha256(key.encode()).hexdigest()
        return self.cache_dir / f"{digest}.jpg"

    def get(
        self,
        photo_path: str | Path,
        long_edge: int = 512,
        recipe_hash: str | None = None,
    ) -> Path | None:
        thumb = self.thumbnail_path(photo_path, long_edge=long_edge, recipe_hash=recipe_hash)
        return thumb if thumb.is_file() else None

    def put(
        self,
        photo_path: str | Path,
        rgb_u8: np.ndarray,
        long_edge: int = 512,
        quality: int = 85,
        recipe_hash: str | None = None,
    ) -> Path:
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        thumb = self.thumbnail_path(photo_path, long_edge=long_edge, recipe_hash=recipe_hash)
        img = Image.fromarray(rgb_u8, mode="RGB")
        img.thumbnail((long_edge, long_edge), Image.Resampling.LANCZOS)
        img.save(thumb, format="JPEG", quality=quality, optimize=True)
        return thumb
