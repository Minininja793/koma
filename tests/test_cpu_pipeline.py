"""Tests for the deterministic CpuNumpyBackend across all Section 4.3 pipeline stages."""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pytest

from koma.engine.backend import LoadedImage
from koma.engine.cpu_backend import CpuNumpyBackend
from koma.models.recipe import EditRecipe, HSLBandAdjustment

RAW_DIR = Path(__file__).resolve().parents[1] / "raw"


def _synthetic_chart(h: int = 128, w: int = 192) -> LoadedImage:
    """Create a Linear Display P3 synthetic test chart with neutral, skin, red, green, blue bands."""
    img = np.zeros((h, w, 3), dtype=np.float32)
    # Horizontal luminance ramp in top half
    ramp = np.linspace(0.02, 0.75, w, dtype=np.float32)[None, :, None]
    img[: h // 2, :, :] = ramp
    # Vivid color patches in bottom half (linear values)
    third = w // 3
    img[h // 2 :, :third, :] = np.array([0.55, 0.04, 0.04], dtype=np.float32)  # Red
    img[h // 2 :, third : 2 * third, :] = np.array([0.04, 0.45, 0.06], dtype=np.float32)  # Green
    img[h // 2 :, 2 * third :, :] = np.array([0.04, 0.08, 0.55], dtype=np.float32)  # Blue
    return LoadedImage(
        pixels=img,
        source_path=Path("/tmp/synthetic.raf"),
        full_width=w,
        full_height=h,
        is_proxy=True,
    )


def test_deterministic_render_and_input_immutability() -> None:
    backend = CpuNumpyBackend()
    chart = _synthetic_chart()
    snapshot = chart.pixels.copy()

    recipe = EditRecipe().apply_patch(
        {
            "film_sim": {"profile_id": "classic_chrome", "strength": 0.9},
            "white_balance": {"temp_shift": 400, "fuji_wb_r": 2, "fuji_wb_b": -2},
            "light": {"exposure": 0.3, "contrast": 15, "highlights": -20, "shadows": 20},
            "color": {"color_chrome": "weak", "vibrance": 15},
            "detail": {"clarity": 15, "sharpening": 25, "grain_strength": 30, "vignette": -20},
        }
    )

    out1 = backend.render_preview(chart, recipe, output_color_space="display_p3")
    out2 = backend.render_preview(chart, recipe, output_color_space="display_p3")
    assert np.array_equal(out1, out2)
    assert np.array_equal(chart.pixels, snapshot)


def test_white_balance_and_fuji_wb_shift_direction() -> None:
    backend = CpuNumpyBackend()
    # Flat mid-gray card
    gray = LoadedImage(
        pixels=np.full((32, 32, 3), 0.18, dtype=np.float32),
        source_path=Path("/tmp/gray.raf"),
        full_width=32,
        full_height=32,
    )
    warm = backend.render_preview(gray, EditRecipe().apply_patch({"white_balance": {"temp_shift": 1500}}))
    assert float(warm[..., 0].mean()) > float(warm[..., 2].mean()) + 10.0

    fuji_rb = backend.render_preview(
        gray, EditRecipe().apply_patch({"white_balance": {"fuji_wb_r": 5, "fuji_wb_b": -5}})
    )
    assert float(fuji_rb[..., 0].mean()) > float(fuji_rb[..., 2].mean()) + 10.0


def test_exposure_and_tone_directions() -> None:
    backend = CpuNumpyBackend()
    chart = _synthetic_chart()
    neutral = backend.render_preview(chart, EditRecipe())
    brighter = backend.render_preview(chart, EditRecipe().apply_patch({"light": {"exposure": 1.0}}))
    darker = backend.render_preview(chart, EditRecipe().apply_patch({"light": {"exposure": -1.0}}))
    assert brighter.mean() > neutral.mean() + 15.0
    assert darker.mean() < neutral.mean() - 15.0

    lifted_shadows = backend.render_preview(chart, EditRecipe().apply_patch({"light": {"shadows": 80}}))
    # Dark left edge of ramp should brighten
    assert lifted_shadows[:32, :20].mean() > neutral[:32, :20].mean() + 5.0

    pulled_highs = backend.render_preview(chart, EditRecipe().apply_patch({"light": {"highlights": -80}}))
    # Bright right edge of ramp should darken
    assert pulled_highs[:32, -20:].mean() < neutral[:32, -20:].mean() - 5.0


def test_film_sim_luts_and_color_chrome() -> None:
    backend = CpuNumpyBackend()
    chart = _synthetic_chart()
    acros = backend.render_preview(
        chart, EditRecipe().apply_patch({"film_sim": {"profile_id": "acros", "strength": 1.0}}), output_color_space="srgb"
    )
    # Monochrome output: R == G == B within 1 LSB quantization tolerance
    assert np.max(np.abs(acros[..., 0].astype(int) - acros[..., 1].astype(int))) <= 1
    assert np.max(np.abs(acros[..., 1].astype(int) - acros[..., 2].astype(int))) <= 1

    # Color Chrome deepens vivid red patch while leaving neutral gray ramp almost unchanged
    neutral = backend.render_preview(chart, EditRecipe())
    cc_strong = backend.render_preview(chart, EditRecipe().apply_patch({"color": {"color_chrome": "strong"}}))
    red_neutral = neutral[80:, 10:50].mean()
    red_cc = cc_strong[80:, 10:50].mean()
    assert red_cc < red_neutral - 3.0
    # Neutral top ramp should stay nearly unchanged
    assert abs(float(cc_strong[:40, 60:120].mean()) - float(neutral[:40, 60:120].mean())) < 1.5


def test_saturation_tone_curve_and_hsl_isolation() -> None:
    backend = CpuNumpyBackend()
    chart = _synthetic_chart()

    desat = backend.render_preview(chart, EditRecipe().apply_patch({"color": {"saturation": -100}}))
    assert np.max(np.abs(desat[..., 0].astype(int) - desat[..., 2].astype(int))) <= 1

    # Tone curve boosting midtones
    lifted = backend.render_preview(
        chart,
        EditRecipe().apply_patch({"tone_curve": {"master": [(0.0, 0.0), (0.5, 0.72), (1.0, 1.0)]}}),
    )
    neutral = backend.render_preview(chart, EditRecipe())
    assert lifted[:64, 60:120].mean() > neutral[:64, 60:120].mean() + 10.0

    # HSL targeting red saturation should change red patch much more than blue patch
    hsl_red = backend.render_preview(
        chart,
        EditRecipe(hsl={"red": HSLBandAdjustment(saturation=-80, luminance=-30)}),
    )
    red_diff = float(np.abs(hsl_red[80:, 10:50].astype(float) - neutral[80:, 10:50].astype(float)).mean())
    blue_diff = float(np.abs(hsl_red[80:, 140:180].astype(float) - neutral[80:, 140:180].astype(float)).mean())
    assert red_diff > 15.0
    assert blue_diff < 2.0


def test_detail_grain_vignette_and_geometry() -> None:
    backend = CpuNumpyBackend()
    chart = _synthetic_chart(h=100, w=200)
    neutral = backend.render_preview(chart, EditRecipe())

    # Vignette darkens corners relative to center
    flat = LoadedImage(
        pixels=np.full((100, 100, 3), 0.25, dtype=np.float32),
        source_path=Path("/tmp/flat.raf"),
        full_width=100,
        full_height=100,
    )
    vig = backend.render_preview(flat, EditRecipe().apply_patch({"detail": {"vignette": -80}}))
    assert vig[50, 50].mean() > vig[2, 2].mean() + 30.0

    # Grain adds deterministic variance to flat mid-gray
    grained = backend.render_preview(
        flat, EditRecipe().apply_patch({"detail": {"grain_strength": 70, "grain_size": "coarse"}})
    )
    assert float(grained.std()) > 3.0

    # Geometry: rotate 90 swaps W/H
    rot = backend.render_preview(chart, EditRecipe().apply_patch({"geometry": {"rotate_90": 90}}))
    assert rot.shape == (200, 100, 3)

    # Crop halves dimensions
    cropped = backend.render_preview(
        chart, EditRecipe().apply_patch({"geometry": {"crop": (0.25, 0.25, 0.5, 0.5)}})
    )
    assert cropped.shape == (50, 100, 3)

    # Straighten produces smaller clean inscribed frame with no pure-black corners
    straight = backend.render_preview(
        flat, EditRecipe().apply_patch({"geometry": {"straighten_deg": 12.0}})
    )
    assert straight.shape[0] < 100 and straight.shape[1] < 100
    assert straight[0, 0].mean() > 100.0
    assert neutral.shape == (100, 200, 3)


@pytest.mark.skipif(not (RAW_DIR / "DSCF0475.raf").is_file(), reason="Sample .raf not present")
def test_real_raf_proxy_decode_and_render() -> None:
    backend = CpuNumpyBackend()
    loaded = backend.load_source(RAW_DIR / "DSCF0475.raf", proxy_long_edge=800)
    assert loaded.is_proxy is True
    assert max(loaded.width, loaded.height) == 800
    assert loaded.pixels.dtype == np.float32

    recipe = EditRecipe().apply_patch(
        {
            "film_sim": {"profile_id": "classic_neg", "strength": 1.0},
            "light": {"shadows": 20, "highlights": -15},
            "color": {"color_chrome": "weak"},
        }
    )
    out = backend.render_preview(loaded, recipe, output_color_space="display_p3")
    assert out.dtype == np.uint8
    assert out.shape == (loaded.height, loaded.width, 3)
    assert 15.0 < float(out.mean()) < 245.0
