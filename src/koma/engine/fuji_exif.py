"""Standard EXIF and Fujifilm MakerNotes parser for .RAF and raster image files."""

from __future__ import annotations

import io
import json
import shutil
import struct
import subprocess
from pathlib import Path
from typing import Any

import exifread
from PIL import Image

from koma.models.metadata import FujiMakerNotes, PhotoMetadata

RAW_EXTENSIONS: frozenset[str] = frozenset({".raf", ".cr2", ".cr3", ".nef", ".arw", ".dng"})

# Fujifilm MakerNote Tag 0x1401 (FilmMode) lookup table (ExifTool Fujifilm specification)
_FUJI_FILM_MODES: dict[int, str] = {
    0x000: "Provia/Standard",
    0x100: "Studio Portrait",
    0x110: "Studio Portrait Enhanced Saturation",
    0x120: "Astia/Soft",
    0x130: "Studio Portrait Increased Sharpness",
    0x200: "Velvia/Vivid",
    0x300: "Studio Portrait Ex",
    0x400: "Velvia",
    0x500: "Pro Neg. Std",
    0x501: "Pro Neg. Hi",
    0x600: "Classic Chrome",
    0x700: "Eterna/Cinema",
    0x800: "Classic Neg",
    0x900: "Eterna Bleach Bypass",
    0xA00: "Nostalgic Neg",
    0xB00: "Reala Ace",
}

# Fujifilm MakerNote Tag 0x1003 (Saturation) B&W / Acros modes
_FUJI_BW_MODES: dict[int, str] = {
    0x300: "Monochrome",
    0x301: "Monochrome + R Filter",
    0x302: "Monochrome + Ye Filter",
    0x303: "Monochrome + G Filter",
    0x310: "Sepia",
    0x500: "Acros",
    0x501: "Acros + R Filter",
    0x502: "Acros + Ye Filter",
    0x503: "Acros + G Filter",
}

_FUJI_WB_MODES: dict[int, str] = {
    0x000: "Auto",
    0x001: "Auto (White Priority)",
    0x002: "Auto (Ambience Priority)",
    0x100: "Daylight",
    0x200: "Cloudy",
    0x300: "Daylight Fluorescent",
    0x301: "Day White Fluorescent",
    0x302: "White Fluorescent",
    0x303: "Warm White Fluorescent",
    0x304: "Living Room Warm White Fluorescent",
    0x400: "Incandescent",
    0x500: "Flash",
    0x600: "Underwater",
    0xF00: "Custom",
    0xF01: "Custom2",
    0xF02: "Custom3",
    0xF03: "Custom4",
    0xF04: "Custom5",
    0xFF0: "Kelvin",
}

_FUJI_DYNAMIC_RANGE: dict[int, str] = {
    1: "Standard",
    3: "Wide",
}

_FUJI_STRENGTH_MAP: dict[int, str] = {
    0: "Off",
    32: "Weak",
    64: "Strong",
}

_FUJI_GRAIN_SIZE_MAP: dict[int, str] = {
    0: "Off",
    16: "Small",
    32: "Large",
}

_ORIENTATION_STR_TO_INT: dict[str, int] = {
    "Horizontal (normal)": 1,
    "Mirrored horizontal": 2,
    "Rotated 180": 3,
    "Mirrored vertical": 4,
    "Mirrored horizontal then rotated 90 CCW": 5,
    "Rotated 90 CW": 6,
    "Mirrored horizontal then rotated 90 CW": 7,
    "Rotated 90 CCW": 8,
}


def extract_raf_embedded_jpeg(raf_path: Path) -> bytes | None:
    """Extract the embedded JPEG preview (containing full EXIF + MakerNotes) from a Fujifilm .RAF."""
    with raf_path.open("rb") as f:
        header = f.read(96)
        if len(header) < 92 or not header.startswith(b"FUJIFILMCCD-RAW"):
            return None
        jpeg_offset, jpeg_length = struct.unpack(">II", header[84:92])
        if jpeg_offset == 0 or jpeg_length == 0:
            return None
        f.seek(jpeg_offset)
        data = f.read(jpeg_length)
        if len(data) >= 2 and data[:2] == b"\xff\xd8":
            return data
    return None


def _tag_int(tag: Any) -> int | None:
    if tag is None:
        return None
    vals = getattr(tag, "values", None)
    if isinstance(vals, list) and vals:
        first = vals[0]
        if isinstance(first, int):
            return first
        if hasattr(first, "num") and hasattr(first, "den") and first.den:
            return int(round(first.num / first.den))
    try:
        return int(str(tag).strip())
    except (ValueError, TypeError):
        return None


def _tag_float(tag: Any) -> float | None:
    if tag is None:
        return None
    vals = getattr(tag, "values", None)
    if isinstance(vals, list) and vals:
        first = vals[0]
        if hasattr(first, "num") and hasattr(first, "den") and first.den:
            return float(first.num) / float(first.den)
        if isinstance(first, (int, float)):
            return float(first)
    try:
        text = str(tag).strip()
        if "/" in text:
            num, den = text.split("/", 1)
            return float(num) / float(den)
        return float(text)
    except (ValueError, TypeError, ZeroDivisionError):
        return None


def _tag_int_list(tag: Any) -> list[int]:
    if tag is None:
        return []
    vals = getattr(tag, "values", None)
    if isinstance(vals, list):
        out: list[int] = []
        for v in vals:
            if isinstance(v, int):
                out.append(v)
            elif hasattr(v, "num") and hasattr(v, "den") and v.den:
                out.append(int(round(v.num / v.den)))
        return out
    return []


def _to_signed_16(val: int) -> int:
    return val - 65536 if val >= 32768 else val


def _to_signed_32(val: int) -> int:
    return val - 4294967296 if val >= 2147483648 else val


def _parse_fuji_makernotes_from_tags(tags: dict[str, Any]) -> FujiMakerNotes | None:
    """Decode Fujifilm MakerNote tags produced by exifread."""
    mn_keys = [k for k in tags if k.startswith("MakerNote ")]
    if not mn_keys:
        return None

    raw_tags: dict[str, str] = {}
    for k in sorted(mn_keys):
        raw_tags[k.removeprefix("MakerNote ")] = str(tags[k]).strip()

    # Tag 0x1401: FilmMode (color sims) and Saturation (0x1003) for Monochrome / Acros
    film_mode_raw = _tag_int(tags.get("MakerNote Tag 0x1401"))
    sat_tag = tags.get("MakerNote Saturation")
    sat_raw = _tag_int(sat_tag)

    film_mode: str | None = None
    if sat_raw is not None and sat_raw in _FUJI_BW_MODES:
        film_mode = _FUJI_BW_MODES[sat_raw]
    elif film_mode_raw is not None:
        film_mode = _FUJI_FILM_MODES.get(film_mode_raw, f"Unknown (0x{film_mode_raw:04X})")
    elif sat_tag is not None:
        sat_str = str(sat_tag).strip()
        if "acros" in sat_str.lower() or "b&w" in sat_str.lower() or "mono" in sat_str.lower():
            film_mode = sat_str

    # Dynamic Range
    dr_raw = _tag_int(tags.get("MakerNote Tag 0x1400"))
    dynamic_range = _FUJI_DYNAMIC_RANGE.get(dr_raw) if dr_raw is not None else None
    dev_dr = _tag_int(tags.get("MakerNote Tag 0x1403"))

    # ShadowTone (0x1040) & HighlightTone (0x1041): signed int32 / -16.0
    shadow_raw = _tag_int(tags.get("MakerNote Tag 0x1040"))
    highlight_raw = _tag_int(tags.get("MakerNote Tag 0x1041"))
    shadow_tone = (
        round(_to_signed_32(shadow_raw) / -16.0, 2) if shadow_raw is not None else None
    )
    highlight_tone = (
        round(_to_signed_32(highlight_raw) / -16.0, 2) if highlight_raw is not None else None
    )

    # White Balance & WhiteBalanceFineTune ([R, B] in units of 20 -> divide by 20 for -9..+9)
    wb_raw = _tag_int(tags.get("MakerNote WhiteBalance"))
    wb_mode = (
        _FUJI_WB_MODES.get(wb_raw, str(tags.get("MakerNote WhiteBalance")).strip())
        if wb_raw is not None
        else (str(tags["MakerNote WhiteBalance"]).strip() if "MakerNote WhiteBalance" in tags else None)
    )
    wb_ft = _tag_int_list(tags.get("MakerNote WhiteBalanceFineTune"))
    wb_shift_r: int | None = None
    wb_shift_b: int | None = None
    if len(wb_ft) >= 2:
        wb_shift_r = int(round(_to_signed_32(wb_ft[0]) / 20.0))
        wb_shift_b = int(round(_to_signed_32(wb_ft[1]) / 20.0))

    # Grain Effect Roughness (0x1047) & Size (0x104C)
    grain_r_raw = _tag_int(tags.get("MakerNote Tag 0x1047"))
    grain_s_raw = _tag_int(tags.get("MakerNote Tag 0x104C"))
    grain_roughness = _FUJI_STRENGTH_MAP.get(grain_r_raw) if grain_r_raw is not None else None
    grain_size = _FUJI_GRAIN_SIZE_MAP.get(grain_s_raw) if grain_s_raw is not None else None

    # Color Chrome Effect (0x1048) & Color Chrome FX Blue (0x104E)
    cc_raw = _tag_int(tags.get("MakerNote Tag 0x1048"))
    ccb_raw = _tag_int(tags.get("MakerNote Tag 0x104E"))
    color_chrome = _FUJI_STRENGTH_MAP.get(cc_raw) if cc_raw is not None else None
    color_chrome_blue = _FUJI_STRENGTH_MAP.get(ccb_raw) if ccb_raw is not None else None

    saturation_mode = str(sat_tag).strip() if sat_tag is not None else None
    sharpness = (
        str(tags["MakerNote Sharpness"]).strip() if "MakerNote Sharpness" in tags else None
    )
    noise_reduction = (
        str(tags["MakerNote Tag 0x100B"]).strip() if "MakerNote Tag 0x100B" in tags else None
    )

    return FujiMakerNotes(
        film_mode=film_mode,
        film_mode_raw=film_mode_raw,
        dynamic_range=dynamic_range,
        development_dynamic_range=dev_dr,
        highlight_tone=highlight_tone,
        shadow_tone=shadow_tone,
        saturation_mode=saturation_mode,
        white_balance_mode=wb_mode,
        wb_shift_r=wb_shift_r,
        wb_shift_b=wb_shift_b,
        grain_roughness=grain_roughness,
        grain_size=grain_size,
        color_chrome_effect=color_chrome,
        color_chrome_fx_blue=color_chrome_blue,
        sharpness=sharpness,
        noise_reduction=noise_reduction,
        raw_tags=raw_tags,
    )


def _read_exiftool_fallback(path: Path) -> dict[str, Any] | None:
    """Optional exiftool JSON fallback when exiftool is available on PATH."""
    exe = shutil.which("exiftool")
    if not exe:
        return None
    try:
        proc = subprocess.run(
            [exe, "-j", "-n", str(path)],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if proc.returncode != 0 or not proc.stdout.strip():
            return None
        parsed = json.loads(proc.stdout)
        if isinstance(parsed, list) and parsed and isinstance(parsed[0], dict):
            return parsed[0]
    except Exception:
        return None
    return None


def _parse_orientation(tag: Any) -> int:
    if tag is None:
        return 1
    int_val = _tag_int(tag)
    if int_val is not None and 1 <= int_val <= 8:
        return int_val
    return _ORIENTATION_STR_TO_INT.get(str(tag).strip(), 1)


def _extract_exifread_tags(path: Path) -> dict[str, Any]:
    ext = path.suffix.lower()
    if ext == ".raf":
        jpeg_bytes = extract_raf_embedded_jpeg(path)
        if jpeg_bytes:
            return dict(exifread.process_file(io.BytesIO(jpeg_bytes), details=True))
        return {}
    if ext in {".heic", ".heif"}:
        try:
            import pillow_heif

            pillow_heif.register_heif_opener()
            with Image.open(path) as img:
                exif_bytes = img.info.get("exif")
                if exif_bytes:
                    # Wrap TIFF payload with Exif APP1 marker for exifread
                    stream = io.BytesIO(b"\xff\xd8\xff\xe1" + struct.pack(">H", len(exif_bytes) + 2) + exif_bytes)
                    return dict(exifread.process_file(stream, details=True))
        except Exception:
            return {}
        return {}
    with path.open("rb") as f:
        return dict(exifread.process_file(f, details=True))


def _read_dimensions(path: Path, is_raw: bool) -> tuple[int | None, int | None]:
    if is_raw:
        try:
            import rawpy

            with rawpy.imread(str(path)) as raw:
                sizes = raw.sizes
                w, h = int(sizes.width), int(sizes.height)
                if sizes.flip in (5, 6):
                    return h, w
                return w, h
        except Exception:
            return None, None
    try:
        if path.suffix.lower() in {".heic", ".heif"}:
            import pillow_heif

            pillow_heif.register_heif_opener()
        with Image.open(path) as img:
            return int(img.width), int(img.height)
    except Exception:
        return None, None


def read_photo_metadata(path: str | Path, use_exiftool_fallback: bool = True) -> PhotoMetadata:
    """Read standard EXIF and Fujifilm MakerNotes without mutating the source file."""
    file_path = Path(path).resolve()
    ext = file_path.suffix.lower()
    is_raw = ext in RAW_EXTENSIONS
    stat = file_path.stat()

    tags = _extract_exifread_tags(file_path)

    camera_make = str(tags["Image Make"]).strip() if "Image Make" in tags else None
    camera_model = str(tags["Image Model"]).strip() if "Image Model" in tags else None
    lens_model = str(tags["EXIF LensModel"]).strip() if "EXIF LensModel" in tags else None
    iso = _tag_int(tags.get("EXIF ISOSpeedRatings"))
    shutter = str(tags["EXIF ExposureTime"]).strip() if "EXIF ExposureTime" in tags else None
    aperture = _tag_float(tags.get("EXIF FNumber"))
    focal_length = _tag_float(tags.get("EXIF FocalLength"))
    date_taken = (
        str(tags["EXIF DateTimeOriginal"]).strip()
        if "EXIF DateTimeOriginal" in tags
        else (str(tags["Image DateTime"]).strip() if "Image DateTime" in tags else None)
    )
    orientation = _parse_orientation(tags.get("Image Orientation"))

    fuji: FujiMakerNotes | None = None
    if (camera_make and "fujifilm" in camera_make.lower()) or any(
        k.startswith("MakerNote ") for k in tags
    ):
        fuji = _parse_fuji_makernotes_from_tags(tags)

    # Optional exiftool fallback if pure-Python parser missed Fuji MakerNotes
    if use_exiftool_fallback and fuji is None and ext == ".raf":
        et = _read_exiftool_fallback(file_path)
        if et:
            camera_make = camera_make or et.get("Make")
            camera_model = camera_model or et.get("Model")
            lens_model = lens_model or et.get("LensModel")
            if et.get("FilmMode") is not None or et.get("DevelopmentDynamicRange") is not None:
                fm_raw = et.get("FilmMode")
                fm_str = (
                    _FUJI_FILM_MODES.get(int(fm_raw), str(fm_raw))
                    if isinstance(fm_raw, int)
                    else (str(fm_raw) if fm_raw is not None else None)
                )
                fuji = FujiMakerNotes(
                    film_mode=fm_str,
                    development_dynamic_range=et.get("DevelopmentDynamicRange"),
                )

    width, height = _read_dimensions(file_path, is_raw=is_raw)

    return PhotoMetadata(
        file_path=str(file_path),
        filename=file_path.name,
        file_type="raw" if is_raw else "raster",
        extension=ext,
        file_size_bytes=int(stat.st_size),
        width=width,
        height=height,
        camera_make=camera_make,
        camera_model=camera_model,
        lens_model=lens_model,
        iso=iso,
        shutter_speed=shutter,
        aperture=round(aperture, 2) if aperture is not None else None,
        focal_length_mm=round(focal_length, 1) if focal_length is not None else None,
        date_taken=date_taken,
        orientation=orientation,
        fuji=fuji,
    )
