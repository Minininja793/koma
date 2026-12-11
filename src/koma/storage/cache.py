"""RAM LRU proxy cache and disk thumbnail cache (~/Library/Caches/koma/thumbnails/)."""

from __future__ import annotations

import hashlib
from collections import OrderedDict
from pathlib import Path

import numpy as np
from PIL import Image

from koma.engine.backend import LoadedImage


def _file_cache_key(path: Path, long_edge: int | None) -> tuple[str, int, int, int | None]:
    resolved = path.resolve()
    stat = resolved.stat()
    return (str(resolved), int(stat.st_mtime_ns), int(stat.st_size), long_edge)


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

    def thumbnail_path(self, photo_path: str | Path, long_edge: int = 512) -> Path:
        resolved = Path(photo_path).resolve()
        stat = resolved.stat()
        digest = hashlib.sha256(
            f"{resolved}|{stat.st_mtime_ns}|{stat.st_size}|{long_edge}".encode()
        ).hexdigest()
        return self.cache_dir / f"{digest}.jpg"

    def get(self, photo_path: str | Path, long_edge: int = 512) -> Path | None:
        thumb = self.thumbnail_path(photo_path, long_edge=long_edge)
        return thumb if thumb.is_file() else None

    def put(
        self,
        photo_path: str | Path,
        rgb_u8: np.ndarray,
        long_edge: int = 512,
        quality: int = 85,
    ) -> Path:
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        thumb = self.thumbnail_path(photo_path, long_edge=long_edge)
        img = Image.fromarray(rgb_u8, mode="RGB")
        img.thumbnail((long_edge, long_edge), Image.Resampling.LANCZOS)
        img.save(thumb, format="JPEG", quality=quality, optimize=True)
        return thumb
