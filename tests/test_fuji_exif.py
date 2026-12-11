"""Tests for EXIF & Fujifilm MakerNotes parsing on real sample files in photo-editing/raw/."""

from __future__ import annotations

from pathlib import Path

import pytest

from koma.engine.fuji_exif import extract_raf_embedded_jpeg, read_photo_metadata
from koma.models.metadata import recipe_from_camera_metadata

RAW_DIR = Path(__file__).resolve().parents[1] / "raw"


@pytest.mark.skipif(not (RAW_DIR / "DSCF0475.raf").is_file(), reason="Sample .raf not present")
def test_raf_embedded_jpeg_and_fuji_makernotes() -> None:
    raf_path = RAW_DIR / "DSCF0475.raf"
    embedded = extract_raf_embedded_jpeg(raf_path)
    assert embedded is not None and embedded[:2] == b"\xff\xd8"

    meta = read_photo_metadata(raf_path, use_exiftool_fallback=False)
    assert meta.file_type == "raw"
    assert meta.camera_make == "FUJIFILM"
    assert meta.camera_model == "X-E5"
    assert meta.lens_model == "XF23mmF2.8 R WR"
    assert meta.iso == 500
    assert meta.aperture == 11.0
    assert meta.focal_length_mm == 23.0
    assert meta.fuji is not None
    assert meta.fuji.film_mode == "Classic Neg"
    assert meta.fuji.development_dynamic_range == 400
    assert meta.fuji.color_chrome_effect == "Weak"
    assert meta.fuji.color_chrome_fx_blue == "Weak"
    assert meta.fuji.wb_shift_r == 0
    assert meta.fuji.wb_shift_b == 0

    baseline = recipe_from_camera_metadata(meta)
    assert baseline.film_sim.profile_id == "classic_neg"
    assert baseline.color.color_chrome == "weak"
    assert baseline.white_balance.fuji_wb_r == 0
    assert baseline.white_balance.fuji_wb_b == 0


@pytest.mark.skipif(not (RAW_DIR / "DSCF0475.JPG").is_file(), reason="Sample .JPG not present")
def test_jpg_fuji_makernotes_matches_raf() -> None:
    jpg_meta = read_photo_metadata(RAW_DIR / "DSCF0475.JPG", use_exiftool_fallback=False)
    assert jpg_meta.file_type == "raster"
    assert jpg_meta.camera_model == "X-E5"
    assert jpg_meta.fuji is not None
    assert jpg_meta.fuji.film_mode == "Classic Neg"


@pytest.mark.skipif(not (RAW_DIR / "IMG_0071.RAF").is_file(), reason="Sample .RAF not present")
def test_second_raf_parses_cleanly() -> None:
    meta = read_photo_metadata(RAW_DIR / "IMG_0071.RAF", use_exiftool_fallback=False)
    assert meta.file_type == "raw"
    assert meta.camera_make == "FUJIFILM"
    assert meta.width is not None and meta.height is not None
    assert meta.fuji is not None
    assert meta.fuji.film_mode is not None
