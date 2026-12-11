"""Tests for Linear Display P3 <-> sRGB color math, transfer curves, and ICC profiles."""

from __future__ import annotations

import numpy as np

from koma.engine.color_space import (
    get_icc_profile_bytes,
    linear_p3_to_linear_srgb,
    linear_srgb_to_linear_p3,
    linear_to_srgb,
    soft_highlight_rolloff,
    srgb_to_linear,
)


def test_p3_srgb_matrix_round_trip_and_white_point() -> None:
    rng = np.random.default_rng(42)
    sample = rng.uniform(0.0, 1.0, size=(32, 32, 3)).astype(np.float32)

    round_trip = linear_srgb_to_linear_p3(linear_p3_to_linear_srgb(sample))
    assert np.allclose(sample, round_trip, atol=1e-5)

    # D65 white point [1, 1, 1] must stay invariant in both directions
    white = np.ones((1, 1, 3), dtype=np.float32)
    assert np.allclose(linear_p3_to_linear_srgb(white), white, atol=1e-5)
    assert np.allclose(linear_srgb_to_linear_p3(white), white, atol=1e-5)


def test_srgb_transfer_curve_round_trip() -> None:
    ramp = np.linspace(0.0, 1.0, 1024, dtype=np.float32)
    restored = linear_to_srgb(srgb_to_linear(ramp))
    assert np.allclose(ramp, restored, atol=1e-5)


def test_soft_highlight_rolloff_preserves_midtones_and_compresses_overrange() -> None:
    mid = np.linspace(0.0, 0.85, 50, dtype=np.float32)
    assert np.allclose(soft_highlight_rolloff(mid, knee=0.85), mid, atol=1e-6)

    bright = np.array([1.0, 2.0, 5.0, 10.0], dtype=np.float32)
    rolled = soft_highlight_rolloff(bright, knee=0.85)
    assert np.all(rolled > 0.85)
    assert np.all(rolled < 1.0)
    assert np.all(np.diff(rolled) > 0)


def test_icc_profiles_available() -> None:
    srgb_icc = get_icc_profile_bytes("srgb")
    p3_icc = get_icc_profile_bytes("display_p3")
    assert srgb_icc is not None and len(srgb_icc) > 200
    assert p3_icc is not None and len(p3_icc) > 200
