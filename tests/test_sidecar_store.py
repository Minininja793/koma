"""Tests for SidecarStore, RAW+JPEG pairing, UndoStack, PresetStore, and caches."""

from __future__ import annotations

from pathlib import Path

import numpy as np

from koma.engine.backend import LoadedImage
from koma.models.recipe import EditProposal, EditRecipe, FolderState
from koma.storage.cache import ProxyLRUCache, ThumbnailCache
from koma.storage.presets import PresetStore
from koma.storage.sidecar import SidecarStore, UndoStack


def test_lazy_sidecar_creation_and_raw_jpeg_pairing(tmp_path: Path) -> None:
    # Create paired RAW + JPEG with mixed-case extensions plus standalone JPEG
    (tmp_path / "DSCF0475.raf").write_bytes(b"fake-raf")
    (tmp_path / "DSCF0475.JPG").write_bytes(b"fake-jpg")
    (tmp_path / "IMG_0071.RAF").write_bytes(b"fake-raf-2")
    (tmp_path / "IMG_0071.jpeg").write_bytes(b"fake-jpeg-2")
    (tmp_path / "DSCF0859.JPG").write_bytes(b"solo-jpg")

    store = SidecarStore()
    entries = store.list_folder_photos(tmp_path)
    assert len(entries) == 5
    # Lazy invariant: reading/listing must NOT create .koma/
    assert not (tmp_path / ".koma").exists()

    by_name = {e.filename: e for e in entries}
    assert by_name["DSCF0475.raf"].paired_companion == "DSCF0475.JPG"
    assert by_name["DSCF0475.JPG"].paired_companion == "DSCF0475.raf"
    assert by_name["IMG_0071.RAF"].paired_companion == "IMG_0071.jpeg"
    assert by_name["IMG_0071.jpeg"].paired_companion == "IMG_0071.RAF"
    assert by_name["DSCF0859.JPG"].paired_companion is None

    # Loading missing sidecar returns neutral default without creating .koma/
    sc = store.load_sidecar(tmp_path / "DSCF0475.raf")
    assert sc.source_file == "DSCF0475.raf"
    assert sc.active_recipe.is_neutral()
    assert not (tmp_path / ".koma").exists()


def test_sidecar_atomic_save_proposals_snapshots_and_undo(tmp_path: Path) -> None:
    photo = tmp_path / "DSCF0475.raf"
    photo.write_bytes(b"fake-raf")

    store = SidecarStore()
    undo = UndoStack()

    base = EditRecipe()
    proposed = base.apply_patch(
        {
            "film_sim": {"profile_id": "classic_chrome", "strength": 1.0},
            "light": {"shadows": 30},
        }
    )
    prop = EditProposal(
        proposal_id="prop_a1",
        source_agent="antigravity",
        title="Kyoto Dusk",
        rationale="Lifts shadows and adds Classic Chrome.",
        base_recipe_hash=base.canonical_hash(),
        proposed_recipe=proposed,
        changed_fields=base.diff_fields(proposed),
    )

    store.add_proposal(photo, prop)
    assert store.has_sidecar(photo)
    assert store.sidecar_path(photo).name == "DSCF0475.raf.json"

    # Active recipe still untouched until user accepts
    before_accept = store.load_sidecar(photo)
    assert before_accept.active_recipe.is_neutral()
    assert len(before_accept.pending_proposals) == 1

    # Accept commits as a single labeled undo step
    after_accept = store.accept_proposal(photo, "prop_a1", undo_stack=undo)
    assert after_accept.active_recipe == proposed
    assert len(after_accept.pending_proposals) == 0
    assert undo.can_undo
    assert undo.undo_label == "Accept Proposal: Kyoto Dusk"

    undone = undo.undo()
    assert undone is not None and undone.before == base and undone.after == proposed
    assert undo.can_redo
    redone = undo.redo()
    assert redone is not None and redone.after == proposed

    # Snapshot persistence
    snap = store.create_snapshot(photo, "Final Look")
    reloaded = store.load_sidecar(photo)
    assert len(reloaded.snapshots) == 1
    assert reloaded.snapshots[0].id == snap.id

    # FolderState round-trip
    fstate = FolderState(sort_by="rating", sort_desc=True, min_rating=3, flag_filter="pick")
    store.save_folder_state(tmp_path, fstate)
    assert store.load_folder_state(tmp_path) == fstate


def test_preset_store_and_caches(tmp_path: Path) -> None:
    presets = PresetStore(presets_dir=tmp_path / "presets")
    recipe = EditRecipe().apply_patch({"film_sim": {"profile_id": "velvia", "strength": 0.8}})
    saved = presets.save_preset("Summer Velvia", recipe, description="Punchy greens")
    assert saved.preset_id == "summer_velvia"
    assert len(presets.list_presets()) == 1
    assert presets.load_preset("summer_velvia").recipe == recipe
    assert presets.delete_preset("summer_velvia") is True
    assert presets.list_presets() == []

    # ProxyLRUCache eviction at capacity 2
    lru = ProxyLRUCache(max_items=2)
    files = []
    for i in range(3):
        p = tmp_path / f"img_{i}.jpg"
        p.write_bytes(f"data-{i}".encode())
        files.append(p)
        lru.put(
            LoadedImage(
                pixels=np.zeros((4, 4, 3), dtype=np.float32),
                source_path=p,
                full_width=4,
                full_height=4,
                is_proxy=True,
            ),
            proxy_long_edge=1600,
        )
    assert len(lru) == 2
    assert lru.get(files[0], 1600) is None
    assert lru.get(files[2], 1600) is not None

    # ThumbnailCache write + hit
    tcache = ThumbnailCache(cache_dir=tmp_path / "thumbs")
    assert tcache.get(files[0], long_edge=256) is None
    written = tcache.put(files[0], np.full((64, 64, 3), 128, dtype=np.uint8), long_edge=256)
    assert written.is_file()
    assert tcache.get(files[0], long_edge=256) == written
