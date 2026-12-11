"""RAW (Fujifilm X-Trans .RAF / LibRaw) and raster image decoder into Linear Display P3 float32."""

from __future__ import annotations

from pathlib import Path

import cv2
import numpy as np
import rawpy
import tifffile
from PIL import Image, ImageOps

from koma.engine.backend import LoadedImage
from koma.engine.color_space import linear_srgb_to_linear_p3, srgb_to_linear

RAW_EXTENSIONS: frozenset[str] = frozenset({".raf", ".cr2", ".cr3", ".nef", ".arw", ".dng"})
RASTER_EXTENSIONS: frozenset[str] = frozenset(
    {".jpg", ".jpeg", ".png", ".tif", ".tiff", ".heic", ".heif"}
)
ALL_SUPPORTED_EXTENSIONS: frozenset[str] = RAW_EXTENSIONS | RASTER_EXTENSIONS

_HEIF_REGISTERED = False


def _ensure_heif_registered() -> None:
    global _HEIF_REGISTERED
    if not _HEIF_REGISTERED:
        import pillow_heif

        pillow_heif.register_heif_opener()
        _HEIF_REGISTERED = True


def is_raw_file(path: str | Path) -> bool:
    return Path(path).suffix.lower() in RAW_EXTENSIONS


def is_supported_image(path: str | Path) -> bool:
    return Path(path).suffix.lower() in ALL_SUPPORTED_EXTENSIONS


def _downsample_proxy(pixels: np.ndarray, long_edge: int) -> tuple[np.ndarray, bool]:
    h, w = pixels.shape[:2]
    current_long = max(h, w)
    if current_long <= long_edge:
        return pixels, False
    scale = long_edge / float(current_long)
    new_w = max(1, int(round(w * scale)))
    new_h = max(1, int(round(h * scale)))
    resized = cv2.resize(pixels, (new_w, new_h), interpolation=cv2.INTER_AREA)
    return np.ascontiguousarray(resized, dtype=np.float32), True


def _decode_raw(path: Path, proxy_long_edge: int | None) -> LoadedImage:
    """Decode RAW via rawpy using X-Trans-aware demosaicing into Linear Display P3 float32.

    When `proxy_long_edge` is at most half the sensor's native long edge, uses LibRaw's
    `half_size=True` fast path (~15-20x faster on 40MP X-Trans sensors with >=2x
    oversampling before area downsampling). Full-resolution loads always use DHT.
    """
    with rawpy.imread(str(path)) as raw:
        sizes = raw.sizes
        if sizes.flip in (5, 6):
            full_w, full_h = int(sizes.height), int(sizes.width)
        else:
            full_w, full_h = int(sizes.width), int(sizes.height)

        use_half = (
            proxy_long_edge is not None
            and max(full_w, full_h) >= proxy_long_edge * 2
        )
        rgb16 = raw.postprocess(
            demosaic_algorithm=rawpy.DemosaicAlgorithm.DHT,
            half_size=use_half,
            output_bps=16,
            gamma=(1.0, 1.0),
            no_auto_bright=True,
            use_camera_wb=True,
            output_color=rawpy.ColorSpace.P3D65,
            highlight_mode=rawpy.HighlightMode.Blend,
        )

    if not use_half:
        full_h, full_w = int(rgb16.shape[0]), int(rgb16.shape[1])

    pixels = (rgb16.astype(np.float32) / np.float32(65535.0)).astype(np.float32, copy=False)

    is_proxy = use_half
    if proxy_long_edge is not None:
        pixels, downsampled = _downsample_proxy(pixels, proxy_long_edge)
        is_proxy = is_proxy or downsampled

    return LoadedImage(
        pixels=np.ascontiguousarray(pixels, dtype=np.float32),
        source_path=path,
        full_width=full_w,
        full_height=full_h,
        is_proxy=is_proxy,
    )


def _icc_looks_like_p3(icc_bytes: bytes | None) -> bool:
    if not icc_bytes:
        return False
    lower = icc_bytes.lower()
    return b"display p3" in lower or b"dci-p3" in lower or b"apple p3" in lower


def _decode_tiff(path: Path, proxy_long_edge: int | None) -> LoadedImage:
    """Decode 8-bit or 16-bit TIFF preserving bit depth and ICC gamut."""
    icc_bytes: bytes | None = None
    try:
        with Image.open(path) as pil_img:
            icc_bytes = pil_img.info.get("icc_profile")
    except Exception:
        icc_bytes = None

    arr = tifffile.imread(str(path))
    if arr.ndim == 2:
        arr = np.stack([arr, arr, arr], axis=-1)
    elif arr.ndim == 3 and arr.shape[2] >= 4:
        arr = arr[..., :3]

    if arr.dtype == np.uint16:
        encoded = arr.astype(np.float32) / np.float32(65535.0)
    elif arr.dtype == np.uint8:
        encoded = arr.astype(np.float32) / np.float32(255.0)
    else:
        encoded = np.clip(arr.astype(np.float32), 0.0, 1.0)

    linear = srgb_to_linear(encoded)
    if not _icc_looks_like_p3(icc_bytes):
        linear = linear_srgb_to_linear_p3(linear)

    full_h, full_w = int(linear.shape[0]), int(linear.shape[1])
    is_proxy = False
    if proxy_long_edge is not None:
        linear, is_proxy = _downsample_proxy(linear, proxy_long_edge)

    return LoadedImage(
        pixels=np.ascontiguousarray(linear, dtype=np.float32),
        source_path=path,
        full_width=full_w,
        full_height=full_h,
        is_proxy=is_proxy,
    )


def _decode_raster(path: Path, proxy_long_edge: int | None) -> LoadedImage:
    ext = path.suffix.lower()
    if ext in {".tif", ".tiff"}:
        return _decode_tiff(path, proxy_long_edge)
    if ext in {".heic", ".heif"}:
        _ensure_heif_registered()

    with Image.open(path) as pil_img:
        icc_bytes = pil_img.info.get("icc_profile")
        oriented = ImageOps.exif_transpose(pil_img)
        rgb = oriented.convert("RGB")
        arr_u8 = np.asarray(rgb, dtype=np.uint8)

    encoded = arr_u8.astype(np.float32) / np.float32(255.0)
    linear = srgb_to_linear(encoded)
    if not _icc_looks_like_p3(icc_bytes):
        linear = linear_srgb_to_linear_p3(linear)

    full_h, full_w = int(linear.shape[0]), int(linear.shape[1])
    is_proxy = False
    if proxy_long_edge is not None:
        linear, is_proxy = _downsample_proxy(linear, proxy_long_edge)

    return LoadedImage(
        pixels=np.ascontiguousarray(linear, dtype=np.float32),
        source_path=path,
        full_width=full_w,
        full_height=full_h,
        is_proxy=is_proxy,
    )


def load_image(
    path: str | Path,
    proxy_long_edge: int | None = None,
) -> LoadedImage:
    """Decode any supported RAW or raster image into Linear Display P3 float32."""
    file_path = Path(path).resolve()
    if not file_path.is_file():
        raise FileNotFoundError(f"Image file not found: {file_path}")
    if not is_supported_image(file_path):
        raise ValueError(f"Unsupported image extension: {file_path.suffix}")

    if is_raw_file(file_path):
        return _decode_raw(file_path, proxy_long_edge=proxy_long_edge)
    return _decode_raster(file_path, proxy_long_edge=proxy_long_edge)
