"""Full-resolution export to JPEG, PNG, and 16-bit TIFF with ICC profile and EXIF preservation."""

from __future__ import annotations

import io
from pathlib import Path
from typing import Literal

import cv2
import numpy as np
import piexif
import tifffile
from PIL import Image
from pydantic import BaseModel, ConfigDict, Field

from koma.engine.backend import RenderBackend
from koma.engine.color_space import OutputColorSpace, get_icc_profile_bytes
from koma.engine.fuji_exif import extract_raf_embedded_jpeg
from koma.models.recipe import EditRecipe


class ExportOptions(BaseModel):
    model_config = ConfigDict(extra="forbid")

    format: Literal["jpeg", "png", "tiff"] = "jpeg"
    quality: int = Field(default=92, ge=1, le=100)
    bit_depth: Literal[8, 16] = 8
    color_space: OutputColorSpace = "srgb"
    max_long_edge: int | None = Field(default=None, ge=64)
    preserve_exif: bool = True
    overwrite: bool = False


class ExportResult(BaseModel):
    model_config = ConfigDict(extra="forbid")

    source_path: str
    output_path: str
    width: int
    height: int
    format: Literal["jpeg", "png", "tiff"]
    color_space: OutputColorSpace
    bit_depth: Literal[8, 16]
    file_size_bytes: int
    exif_preserved: bool
    icc_embedded: bool


def _extract_sanitized_exif(source_path: Path, width: int, height: int) -> bytes | None:
    """Extract EXIF from source (or embedded .RAF JPEG), reset orientation, and strip stale thumbnail."""
    raw_exif_dict: dict | None = None
    ext = source_path.suffix.lower()

    try:
        if ext == ".raf":
            embedded = extract_raf_embedded_jpeg(source_path)
            if embedded:
                raw_exif_dict = piexif.load(embedded)
        elif ext in {".jpg", ".jpeg", ".tif", ".tiff"}:
            raw_exif_dict = piexif.load(str(source_path))
        else:
            with Image.open(source_path) as img:
                exif_bytes = img.info.get("exif")
                if exif_bytes:
                    raw_exif_dict = piexif.load(exif_bytes)
    except Exception:
        return None

    if not raw_exif_dict:
        return None

    try:
        # Remove stale embedded JPEG thumbnail & incompatible MakerNote offsets after re-encoding
        raw_exif_dict["thumbnail"] = None
        raw_exif_dict["1st"] = {}
        if "0th" in raw_exif_dict:
            raw_exif_dict["0th"][piexif.ImageIFD.Orientation] = 1
            raw_exif_dict["0th"][piexif.ImageIFD.Software] = b"Koma 0.1.0"
        if "Exif" in raw_exif_dict:
            raw_exif_dict["Exif"][piexif.ExifIFD.PixelXDimension] = width
            raw_exif_dict["Exif"][piexif.ExifIFD.PixelYDimension] = height
            # Strip raw MakerNote binary block if it causes piexif dump failure on non-contiguous offsets
            try:
                return bytes(piexif.dump(raw_exif_dict))
            except Exception:
                raw_exif_dict["Exif"].pop(piexif.ExifIFD.MakerNote, None)
                return bytes(piexif.dump(raw_exif_dict))
        return bytes(piexif.dump(raw_exif_dict))
    except Exception:
        return None


def _resize_if_needed(img: np.ndarray, max_long_edge: int | None) -> np.ndarray:
    if max_long_edge is None:
        return img
    h, w = img.shape[:2]
    current_long = max(h, w)
    if current_long <= max_long_edge:
        return img
    scale = max_long_edge / float(current_long)
    new_w = max(1, int(round(w * scale)))
    new_h = max(1, int(round(h * scale)))
    return np.ascontiguousarray(cv2.resize(img, (new_w, new_h), interpolation=cv2.INTER_AREA))


def export_photo(
    source_path: str | Path,
    output_path: str | Path,
    recipe: EditRecipe,
    backend: RenderBackend,
    options: ExportOptions | None = None,
) -> ExportResult:
    """Render and export a photo non-destructively to JPEG, PNG, or 16-bit TIFF."""
    opts = options or ExportOptions()
    src = Path(source_path).resolve()
    dst = Path(output_path).resolve()

    if src == dst:
        raise ValueError("Refusing to overwrite original source image file.")
    if dst.exists() and not opts.overwrite:
        raise FileExistsError(f"Output file already exists (set overwrite=True to replace): {dst}")

    dst.parent.mkdir(parents=True, exist_ok=True)

    effective_bit_depth: Literal[8, 16] = 16 if (opts.format == "tiff" and opts.bit_depth == 16) else 8

    # When exporting a resized image, decode at sufficient oversampling to preserve quality
    # (accounting for crop) without needlessly running full 40MP demosaic for small web exports.
    decode_edge: int | None = None
    if opts.max_long_edge is not None:
        _, _, cw, ch = recipe.geometry.crop
        crop_factor = max(min(cw, ch), 0.1)
        decode_edge = int(round((opts.max_long_edge * 1.5) / crop_factor))

    loaded = backend.load_source(src, proxy_long_edge=decode_edge)
    rendered = backend.render_full(
        loaded,
        recipe,
        output_color_space=opts.color_space,
        bit_depth=effective_bit_depth,
    )
    rendered = _resize_if_needed(rendered, opts.max_long_edge)
    h, w = int(rendered.shape[0]), int(rendered.shape[1])

    icc_bytes = get_icc_profile_bytes(opts.color_space)
    exif_bytes = _extract_sanitized_exif(src, width=w, height=h) if opts.preserve_exif else None

    icc_embedded = False
    exif_preserved = False

    if opts.format == "tiff":
        extratags: list[tuple] = []
        if icc_bytes:
            # TIFF Tag 34675 = ICCProfile (type 7 = UNDEFINED)
            extratags.append((34675, 7, len(icc_bytes), icc_bytes, True))
            icc_embedded = True
        tifffile.imwrite(
            str(dst),
            rendered,
            photometric="rgb",
            compression="zlib",
            extratags=extratags or None,
        )
        # Note: exif_preserved remains False for tifffile unless explicitly injected via EXIF IFD
        if exif_bytes and effective_bit_depth == 8:
            # For 8-bit TIFF, Pillow can embed both EXIF and ICC cleanly
            pil_img = Image.fromarray(rendered, mode="RGB")
            save_kwargs: dict = {"compression": "tiff_adobe_deflate", "exif": exif_bytes}
            if icc_bytes:
                save_kwargs["icc_profile"] = icc_bytes
                icc_embedded = True
            pil_img.save(dst, format="TIFF", **save_kwargs)
            exif_preserved = True
    elif opts.format == "png":
        pil_img = Image.fromarray(rendered, mode="RGB")
        save_kwargs = {"compress_level": 6}
        if icc_bytes:
            save_kwargs["icc_profile"] = icc_bytes
            icc_embedded = True
        if exif_bytes:
            save_kwargs["exif"] = exif_bytes
            exif_preserved = True
        pil_img.save(dst, format="PNG", **save_kwargs)
    else:
        # JPEG
        pil_img = Image.fromarray(rendered, mode="RGB")
        save_kwargs = {
            "quality": opts.quality,
            "subsampling": 0 if opts.quality >= 90 else 2,
            "optimize": True,
        }
        if icc_bytes:
            save_kwargs["icc_profile"] = icc_bytes
            icc_embedded = True
        if exif_bytes:
            save_kwargs["exif"] = exif_bytes
            exif_preserved = True
        buf = io.BytesIO()
        pil_img.save(buf, format="JPEG", **save_kwargs)
        dst.write_bytes(buf.getvalue())

    return ExportResult(
        source_path=str(src),
        output_path=str(dst),
        width=w,
        height=h,
        format=opts.format,
        color_space=opts.color_space,
        bit_depth=effective_bit_depth,
        file_size_bytes=dst.stat().st_size,
        exif_preserved=exif_preserved,
        icc_embedded=icc_embedded,
    )
