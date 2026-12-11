"""Tests for EditRecipe, Sidecar, Proposal, and Metadata Pydantic schemas."""

from __future__ import annotations

import pytest
from pydantic import ValidationError

from koma.models.metadata import (
    FujiMakerNotes,
    PhotoMetadata,
    recipe_from_camera_metadata,
)
from koma.models.recipe import (
    EditProposal,
    EditRecipe,
    HSLBandAdjustment,
    Sidecar,
    Snapshot,
)


def test_neutral_recipe_defaults_and_hash_determinism() -> None:
    r1 = EditRecipe()
    r2 = EditRecipe()
    assert r1.is_neutral()
    assert r1.film_sim.profile_id is None
    assert r1.white_balance.fuji_wb_r == 0
    assert r1.white_balance.fuji_wb_b == 0
    assert r1.canonical_hash() == r2.canonical_hash()
    assert r1.canonical_hash().startswith("sha256:")


def test_recipe_patch_and_diff_fields() -> None:
    base = EditRecipe()
    patched = base.apply_patch(
        {
            "film_sim": {"profile_id": "classic_chrome", "strength": 0.85},
            "white_balance": {"fuji_wb_r": 2, "fuji_wb_b": -3},
            "light": {"highlights": -30, "shadows": 25},
            "hsl": {"red": {"hue": 5, "saturation": -10, "luminance": 0}},
        }
    )
    assert not patched.is_neutral()
    assert patched.film_sim.profile_id == "classic_chrome"
    assert patched.white_balance.fuji_wb_r == 2
    assert patched.white_balance.fuji_wb_b == -3
    assert patched.light.highlights == -30
    assert patched.hsl["red"].saturation == -10

    diff = base.diff_fields(patched)
    assert "film_sim.profile_id" in diff
    assert "film_sim.strength" in diff
    assert "white_balance.fuji_wb_r" in diff
    assert "white_balance.fuji_wb_b" in diff
    assert "light.highlights" in diff
    assert "light.shadows" in diff


def test_recipe_validation_bounds() -> None:
    with pytest.raises(ValidationError):
        EditRecipe.model_validate({"white_balance": {"fuji_wb_r": 10}})
    with pytest.raises(ValidationError):
        EditRecipe.model_validate({"light": {"exposure": 6.0}})
    with pytest.raises(ValidationError):
        EditRecipe.model_validate({"hsl": {"chartreuse": HSLBandAdjustment(hue=10)}})
    with pytest.raises(ValidationError):
        EditRecipe.model_validate({"geometry": {"crop": (0.8, 0.0, 0.5, 1.0)}})
    with pytest.raises(ValidationError):
        EditRecipe.model_validate({"tone_curve": {"master": [(0.0, 0.0), (0.0, 1.0)]}})


def test_sidecar_json_round_trip() -> None:
    base = EditRecipe()
    proposed = base.apply_patch({"light": {"exposure": 0.5}})
    sidecar = Sidecar(
        source_file="DSCF0475.raf",
        active_recipe=base,
        snapshots=[Snapshot(id="snap_01", name="Neutral", recipe=base)],
        pending_proposals=[
            EditProposal(
                proposal_id="prop_01",
                source_agent="antigravity",
                title="Lift Exposure",
                rationale="Brightens midtones by +0.5 EV.",
                base_recipe_hash=base.canonical_hash(),
                proposed_recipe=proposed,
                changed_fields=base.diff_fields(proposed),
            )
        ],
    )
    dumped = sidecar.model_dump_json()
    restored = Sidecar.model_validate_json(dumped)
    assert restored == sidecar


def test_recipe_from_camera_metadata_avoids_double_wb_shift() -> None:
    meta = PhotoMetadata(
        file_path="/tmp/DSCF0475.raf",
        filename="DSCF0475.raf",
        file_type="raw",
        extension=".raf",
        file_size_bytes=1234,
        camera_make="FUJIFILM",
        camera_model="X-E5",
        fuji=FujiMakerNotes(
            film_mode="Classic Neg",
            wb_shift_r=3,
            wb_shift_b=-4,
            color_chrome_effect="Weak",
            grain_roughness="Strong",
            grain_size="Large",
        ),
    )
    recipe = recipe_from_camera_metadata(meta)
    assert recipe.film_sim.profile_id == "classic_neg"
    assert recipe.color.color_chrome == "weak"
    assert recipe.detail.grain_strength == 50.0
    assert recipe.detail.grain_size == "coarse"
    # Critical invariant: WB shift stays relative (0, 0) since rawpy already applies As-Shot WB
    assert recipe.white_balance.fuji_wb_r == 0
    assert recipe.white_balance.fuji_wb_b == 0
