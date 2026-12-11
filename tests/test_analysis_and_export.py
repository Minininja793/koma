"""Tests for histogram/tonal analysis and JPEG/PNG/16-bit TIFF export with ICC & EXIF."""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pytest
import tifffile
from PIL import Image

from koma.engine.analysis import analyze_image
from koma.engine.cpu_backend import CpuNumpyBackend
from koma.engine.exporter import ExportOptions, export_photo
from koma.models.recipe import EditRecipe

RAW_DIR = Path(__file__).resolve().parents[1] / "raw"


def test_analyze_image_histogram_and_clipping() -> None:
    # Half pure black, half pure white -> 50% shadow clip, 50% highlight clip
    img = np.zeros((100, 100, 3), dtype=np.uint8)
    img[50:, :, :] = 255
    stats = analyze_image(img)
    assert sum(stats.histogram_r) == 100 * 100
    assert sum(stats.histogram_luma) == 100 * 100
    assert abs(stats.shadow_clip_pct - 50.0) < 0.5
    assert abs(stats.highlight_clip_pct - 50.0) < 0.5
    assert abs(stats.mean_luminance - 0.5) < 0.02
    assert len(stats.dominant_colors) >= 2


def test_export_jpeg_png_16bit_tiff_and_refuse_overwrite_source(tmp_path: Path) -> None:
    src = tmp_path / "source.png"
    arr = np.zeros((120, 160, 3), dtype=np.uint8)
    arr[:, :80] = (200, 80, 40)
    arr[:, 80:] = (40, 140, 210)
    Image.fromarray(arr, mode="RGB").save(src)

    backend = CpuNumpyBackend()
    recipe = EditRecipe().apply_patch({"film_sim": {"profile_id": "provia", "strength": 1.0}})

    # Must refuse to overwrite original source
    with pytest.raises(ValueError, match="Refusing to overwrite"):
        export_photo(src, src, recipe, backend, ExportOptions(overwrite=True))

    # JPEG export with Display P3 ICC
    jpg_out = tmp_path / "out.jpg"
    res_jpg = export_photo(
        src,
        jpg_out,
        recipe,
        backend,
        ExportOptions(format="jpeg", quality=92, color_space="display_p3"),
    )
    assert res_jpg.width == 160 and res_jpg.height == 120
    assert res_jpg.icc_embedded is True
    with Image.open(jpg_out) as im:
        assert im.info.get("icc_profile") is not None

    # PNG export with resize
    png_out = tmp_path / "out.png"
    res_png = export_photo(
        src,
        png_out,
        recipe,
        backend,
        ExportOptions(format="png", color_space="srgb", max_long_edge=80),
    )
    assert max(res_png.width, res_png.height) == 80
    assert res_png.icc_embedded is True

    # 16-bit TIFF export
    tif_out = tmp_path / "out16.tiff"
    res_tif = export_photo(
        src,
        tif_out,
        recipe,
        backend,
        ExportOptions(format="tiff", bit_depth=16, color_space="display_p3"),
    )
    assert res_tif.bit_depth == 16
    assert res_tif.icc_embedded is True
    tif_arr = tifffile.imread(str(tif_out))
    assert tif_arr.dtype == np.uint16
    assert tif_arr.shape == (120, 160, 3)


@pytest.mark.skipif(not (RAW_DIR / "DSCF0475.raf").is_file(), reason="Sample .raf not present")
def test_export_real_raf_preserves_exif_and_icc(tmp_path: Path) -> None:
    backend = CpuNumpyBackend()
    recipe = EditRecipe().apply_patch(
        {
            "film_sim": {"profile_id": "classic_neg", "strength": 1.0},
            "light": {"exposure": 0.2},
        }
    )
    out_jpg = tmp_path / "DSCF0475_export.jpg"
    res = export_photo(
        RAW_DIR / "DSCF0475.raf",
        out_jpg,
        recipe,
        backend,
        ExportOptions(format="jpeg", quality=92, color_space="srgb", max_long_edge=1200, preserve_exif=True),
    )
    assert out_jpg.is_file()
    assert res.icc_embedded is True
    assert res.exif_preserved is True
    assert max(res.width, res.height) == 1200
