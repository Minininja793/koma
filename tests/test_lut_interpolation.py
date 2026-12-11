"""Tests for .cube 3D LUT parsing, tetrahedral interpolation, and starter Fujifilm LUTs."""

from __future__ import annotations

from pathlib import Path

import numpy as np

from koma.engine.lut import CubeLUT, LutRegistry


def _make_identity_lut(size: int = 17) -> CubeLUT:
    axis = np.linspace(0.0, 1.0, size, dtype=np.float32)
    r, g, b = np.meshgrid(axis, axis, axis, indexing="ij")
    table = np.stack([r, g, b], axis=-1)
    return CubeLUT(table=table, title="Identity")


def test_identity_lut_exactness_and_file_round_trip(tmp_path: Path) -> None:
    lut = _make_identity_lut(size=17)
    cube_file = tmp_path / "identity.cube"
    lut.to_file(cube_file)

    loaded = CubeLUT.from_file(cube_file)
    assert loaded.size == 17
    assert loaded.title == "Identity"

    # Test dense random colors spanning all 6 tetrahedral regions of every cell
    rng = np.random.default_rng(7)
    pixels = rng.uniform(0.0, 1.0, size=(64, 64, 3)).astype(np.float32)
    out = loaded.apply(pixels, strength=1.0)
    assert np.allclose(pixels, out, atol=1e-5)


def test_tetrahedral_interpolation_exact_on_affine_transform() -> None:
    # Any affine RGB transform must be reproduced exactly by tetrahedral interpolation
    size = 9
    axis = np.linspace(0.0, 1.0, size, dtype=np.float32)
    r, g, b = np.meshgrid(axis, axis, axis, indexing="ij")
    grid = np.stack([r, g, b], axis=-1)
    mat = np.array(
        [[0.7, 0.2, 0.1], [0.1, 0.8, 0.1], [0.05, 0.15, 0.8]],
        dtype=np.float32,
    )
    table = np.einsum("...j,ij->...i", grid, mat)
    lut = CubeLUT(table=table, title="Affine")

    rng = np.random.default_rng(99)
    pixels = rng.uniform(0.0, 1.0, size=(32, 32, 3)).astype(np.float32)
    expected = np.einsum("...j,ij->...i", pixels, mat)
    actual = lut.apply(pixels, strength=1.0)
    assert np.allclose(actual, expected, atol=1e-5)

    # Strength blending
    half = lut.apply(pixels, strength=0.5)
    assert np.allclose(half, 0.5 * pixels + 0.5 * expected, atol=1e-5)
    zero = lut.apply(pixels, strength=0.0)
    assert np.allclose(zero, pixels, atol=1e-6)


def test_builtin_starter_luts_discovered_and_valid() -> None:
    reg = LutRegistry()
    profiles = reg.list_profiles()
    ids = {p.profile_id for p in profiles}
    expected = {"provia", "velvia", "astia", "classic_chrome", "classic_neg", "acros", "eterna"}
    assert expected.issubset(ids)

    # Verify Acros produces clean monochrome output (R == G == B)
    acros = reg.get("acros")
    sample = np.array([[[0.8, 0.2, 0.1], [0.1, 0.7, 0.3], [0.2, 0.3, 0.9]]], dtype=np.float32)
    mono = acros.apply(sample)
    assert np.allclose(mono[..., 0], mono[..., 1], atol=1e-5)
    assert np.allclose(mono[..., 1], mono[..., 2], atol=1e-5)
