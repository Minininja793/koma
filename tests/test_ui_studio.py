"""Headless PySide6 (QT_QPA_PLATFORM=offscreen) tests for Phase 2 Koma Desktop Studio."""

from __future__ import annotations

import hashlib
import os
import shutil
import time
from pathlib import Path

import numpy as np
import pytest
from PIL import Image
from PySide6.QtCore import QSettings
from PySide6.QtGui import QColorSpace
from PySide6.QtWidgets import QApplication

from koma.engine.analysis import analyze_image
from koma.models.recipe import (
    EditProposal,
    EditRecipe,
    FilmSimSettings,
    GeometrySettings,
    LightSettings,
    ToneCurveSettings,
)
from koma.storage.cache import ThumbnailCache, extract_fast_thumbnail_rgb
from koma.storage.presets import PresetStore
from koma.storage.sidecar import SidecarStore
from koma.ui.app import MainWindow
from koma.ui.dialogs import CopySyncDialog, ExportDialog
from koma.ui.state import StudioController
from koma.ui.utils import (
    DEFAULT_COPY_CATEGORIES,
    apply_clipping_overlay,
    load_dark_studio_qss,
    merge_recipe_categories,
    numpy_rgb_to_qimage,
)
from koma.ui.widgets.histogram import HistogramWidget
from koma.ui.widgets.labeled_slider import LabeledSlider
from koma.ui.widgets.split_canvas import SplitCanvas
from koma.ui.widgets.tone_curve import ToneCurveWidget
from koma.ui.widgets.wb_grid import FujiWBGrid

PROJECT_ROOT = Path(__file__).resolve().parents[1]
RAW_DIR = PROJECT_ROOT / "raw"


@pytest.fixture(scope="session")
def qapp() -> QApplication:
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    app = QApplication.instance()
    if app is None:
        app = QApplication([])
    assert isinstance(app, QApplication)
    return app


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _make_sample_folder(tmp_path: Path) -> Path:
    folder = tmp_path / "shoot"
    folder.mkdir()
    # Create two synthetic JPEG images with distinct colors
    arr1 = np.zeros((160, 240, 3), dtype=np.uint8)
    arr1[:, :, 0] = 180
    arr1[:, :, 1] = 120
    arr1[:, :, 2] = 90
    Image.fromarray(arr1, mode="RGB").save(folder / "DSCF0001.JPG", quality=92)

    arr2 = np.zeros((160, 240, 3), dtype=np.uint8)
    arr2[:, :, 0] = 60
    arr2[:, :, 1] = 140
    arr2[:, :, 2] = 200
    Image.fromarray(arr2, mode="RGB").save(folder / "DSCF0002.JPG", quality=92)
    return folder


def _make_controller(tmp_path: Path) -> StudioController:
    settings_file = tmp_path / "settings.ini"
    return StudioController(
        sidecar_store=SidecarStore(),
        preset_store=PresetStore(presets_dir=tmp_path / "presets"),
        thumb_cache=ThumbnailCache(cache_dir=tmp_path / "thumbs"),
        settings=QSettings(str(settings_file), QSettings.Format.IniFormat),
    )


def _wait_until(qapp: QApplication, predicate, timeout_s: float = 5.0) -> bool:  # type: ignore[no-untyped-def]
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        qapp.processEvents()
        if predicate():
            return True
        time.sleep(0.02)
    return bool(predicate())


def test_qss_and_color_managed_qimage(qapp: QApplication) -> None:
    del qapp
    qss = load_dark_studio_qss()
    assert "#1A1A1A" in qss
    assert "#2E9E6F" in qss

    rgb = np.array([[[0, 0, 0], [255, 255, 255], [120, 80, 40]]], dtype=np.uint8)
    p3_img = numpy_rgb_to_qimage(rgb, color_space="display_p3")
    assert p3_img.colorSpace() == QColorSpace(QColorSpace.NamedColorSpace.DisplayP3)

    srgb_img = numpy_rgb_to_qimage(rgb, color_space="srgb")
    assert srgb_img.colorSpace() == QColorSpace(QColorSpace.NamedColorSpace.SRgb)

    clipped = apply_clipping_overlay(rgb)
    assert tuple(clipped[0, 0]) == (20, 115, 255)  # shadow clip -> blue
    assert tuple(clipped[0, 1]) == (255, 48, 48)  # highlight clip -> red
    assert tuple(clipped[0, 2]) == (120, 80, 40)  # midtone untouched


def test_thumbnail_cache_recipe_hash_and_fast_raf_extract(tmp_path: Path) -> None:
    folder = _make_sample_folder(tmp_path)
    img_path = folder / "DSCF0001.JPG"
    cache = ThumbnailCache(cache_dir=tmp_path / "thumbs")

    rgb_fast = extract_fast_thumbnail_rgb(img_path, long_edge=128)
    assert max(rgb_fast.shape[:2]) == 128

    p_neutral = cache.put(img_path, rgb_fast, long_edge=128, recipe_hash=None)
    p_edited = cache.put(img_path, rgb_fast, long_edge=128, recipe_hash="sha256:abc123")
    assert p_neutral != p_edited
    assert cache.get(img_path, long_edge=128, recipe_hash=None) == p_neutral
    assert cache.get(img_path, long_edge=128, recipe_hash="sha256:abc123") == p_edited

    # If real Fujifilm .RAF exists in workspace raw/, verify fast embedded JPEG extraction (~5ms)
    sample_raf = RAW_DIR / "DSCF0475.raf"
    if sample_raf.is_file():
        t0 = time.perf_counter()
        raf_thumb = extract_fast_thumbnail_rgb(sample_raf, long_edge=384)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        assert raf_thumb.ndim == 3 and raf_thumb.shape[2] == 3
        assert max(raf_thumb.shape[:2]) == 384
        assert elapsed_ms < 500.0  # embedded JPEG should be vastly faster than full LibRaw decode


def test_controller_lazy_sidecar_undo_snapshots_presets_sync(
    qapp: QApplication,
    tmp_path: Path,
) -> None:
    folder = _make_sample_folder(tmp_path)
    p1 = folder / "DSCF0001.JPG"
    p2 = folder / "DSCF0002.JPG"
    orig_hashes = {p1: _sha256(p1), p2: _sha256(p2)}

    ctrl = _make_controller(tmp_path)
    entries = ctrl.open_folder(folder)
    assert len(entries) == 2
    # Lazy .koma creation: merely browsing must not create .koma/
    assert not (folder / ".koma").exists()

    # Interactive drag does not push undo or save to disk
    drag_recipe = EditRecipe(light=LightSettings(exposure=0.75))
    ctrl.set_recipe_interactive(drag_recipe)
    assert ctrl.current_undo_stack() is not None
    assert not ctrl.current_undo_stack().can_undo
    assert not (folder / ".koma").exists()

    # Commit pushes 1 labeled undo step and auto-saves
    committed = EditRecipe(
        film_sim=FilmSimSettings(profile_id="classic_chrome", strength=0.85),
        light=LightSettings(exposure=0.5, shadows=25.0),
        geometry=GeometrySettings(crop=(0.1, 0.1, 0.8, 0.8)),
    )
    ctrl.commit_recipe(committed, "Film + Exposure")
    ctrl.flush_autosave()
    assert (folder / ".koma" / "DSCF0001.JPG.json").is_file()
    assert ctrl.current_undo_stack().can_undo
    assert ctrl.current_undo_stack().undo_label == "Film + Exposure"

    # Undo & Redo
    assert ctrl.undo()
    assert ctrl.active_recipe.is_neutral()
    assert ctrl.redo()
    assert ctrl.active_recipe.film_sim.profile_id == "classic_chrome"

    # Snapshots
    snap = ctrl.create_snapshot("Warm Look")
    assert snap is not None
    ctrl.reset_recipe()
    assert ctrl.active_recipe.is_neutral()
    assert ctrl.restore_snapshot(snap.id)
    assert ctrl.active_recipe.film_sim.profile_id == "classic_chrome"

    # Selective Copy/Paste (default categories exclude geometry!)
    ctrl.copy_edits(DEFAULT_COPY_CATEGORIES)
    assert ctrl.has_copied_recipe
    ctrl.set_active_photo(p2)
    assert ctrl.paste_edits([p2]) == 1
    assert ctrl.active_recipe.film_sim.profile_id == "classic_chrome"
    assert ctrl.active_recipe.light.exposure == pytest.approx(0.5)
    assert ctrl.active_recipe.geometry.crop == (0.0, 0.0, 1.0, 1.0)  # crop NOT copied by default

    # Presets save & apply
    preset = ctrl.save_current_as_preset("Street Chrome", "Punchy classic chrome")
    ctrl.reset_recipe()
    assert ctrl.apply_preset(preset, targets=[p2]) == 1
    assert ctrl.active_recipe.film_sim.profile_id == "classic_chrome"

    # Culling & Filtering
    ctrl.set_rating(4, paths=[p1])
    ctrl.set_flag("pick", paths=[p1])
    ctrl.set_filters(min_rating=4, flag_filter="pick")
    assert [e.filename for e in ctrl.filtered_entries] == ["DSCF0001.JPG"]

    # Proposal filter
    ctrl.sidecar_store.add_proposal(
        p2,
        EditProposal(
            proposal_id="prop_test",
            source_agent="antigravity",
            title="Brighten",
            rationale="Lift shadows",
            base_recipe_hash=EditRecipe().canonical_hash(),
            proposed_recipe=EditRecipe(light=LightSettings(shadows=30)),
            changed_fields=["light.shadows"],
        ),
    )
    ctrl.refresh_folder()
    ctrl.set_filters(min_rating=0, flag_filter="all", proposal_only=True)
    assert [e.filename for e in ctrl.filtered_entries] == ["DSCF0002.JPG"]

    # Original source files untouched
    assert _sha256(p1) == orig_hashes[p1]
    assert _sha256(p2) == orig_hashes[p2]
    qapp.processEvents()


def test_raw_jpeg_stacking_filter(qapp: QApplication, tmp_path: Path) -> None:
    del qapp
    sample_raf = RAW_DIR / "DSCF0475.raf"
    sample_jpg = RAW_DIR / "DSCF0475.JPG"
    if not (sample_raf.is_file() and sample_jpg.is_file()):
        pytest.skip("Sample RAW+JPG pair not present in raw/")

    # Copy pair into isolated temp folder so raw/ is untouched
    shoot = tmp_path / "pair_shoot"
    shoot.mkdir()
    shutil.copy2(sample_raf, shoot / sample_raf.name)
    shutil.copy2(sample_jpg, shoot / sample_jpg.name)

    ctrl = _make_controller(tmp_path)
    ctrl.open_folder(shoot)
    # Default: unstacked -> both RAW and JPG visible, both linked as companions
    assert len(ctrl.filtered_entries) == 2
    assert all(e.paired_companion is not None for e in ctrl.filtered_entries)

    # Toggle Stack RAW+JPG -> only RAW tile shown
    ctrl.set_filters(stack_raw_jpeg=True)
    assert len(ctrl.filtered_entries) == 1
    assert ctrl.filtered_entries[0].filename == "DSCF0475.raf"
    assert ctrl.filtered_entries[0].paired_companion == "DSCF0475.JPG"


def test_custom_widgets_and_dialogs(qapp: QApplication, tmp_path: Path) -> None:
    # FujiWBGrid
    wb = FujiWBGrid()
    wb.set_shift(15, -12)
    assert wb.wb_shift == (9, -9)

    # LabeledSlider
    slider = LabeledSlider("Exposure", minimum=-5.0, maximum=5.0, default=0.0, step=0.05, decimals=2)
    committed: list[float] = []
    slider.committed.connect(committed.append)
    slider.set_value(1.25)
    assert slider.value == pytest.approx(1.25)
    slider.reset_to_default()
    assert slider.value == pytest.approx(0.0)
    assert committed[-1] == pytest.approx(0.0)

    # ToneCurveWidget
    tc = ToneCurveWidget()
    curve = ToneCurveSettings(master=[(0.0, 0.0), (0.5, 0.65), (1.0, 1.0)])
    tc.set_tone_curve(curve)
    tc.set_channel("r")
    tc.reset_current_channel()

    # HistogramWidget
    hist = HistogramWidget()
    img = np.full((64, 64, 3), 128, dtype=np.uint8)
    hist.set_analysis(analyze_image(img))
    hist.repaint()

    # SplitCanvas
    canvas = SplitCanvas()
    canvas.resize(400, 300)
    qimg = numpy_rgb_to_qimage(img, color_space="display_p3")
    canvas.set_images(qimg, before=qimg)
    canvas.set_split_enabled(True)
    canvas.set_hold_before(True)
    canvas.set_crop_mode(True, crop_rect=(0.1, 0.1, 0.8, 0.8), aspect_ratio=1.0)
    canvas.repaint()

    # CopySyncDialog default checks (Crop/Geometry unchecked!)
    dlg = CopySyncDialog()
    cats = set(dlg.selected_categories())
    assert "film_sim" in cats
    assert "light" in cats
    assert "geometry" not in cats

    # Selective merge helper
    merged = merge_recipe_categories(
        EditRecipe(geometry=GeometrySettings(rotate_90=90)),
        EditRecipe(light=LightSettings(exposure=1.2), geometry=GeometrySettings(rotate_90=180)),
        cats,
    )
    assert merged.light.exposure == pytest.approx(1.2)
    assert merged.geometry.rotate_90 == 90

    # ExportDialog options
    folder = _make_sample_folder(tmp_path)
    exp_dlg = ExportDialog(
        [(folder / "DSCF0001.JPG", EditRecipe())],
        default_output_dir=tmp_path / "out",
    )
    opts = exp_dlg.build_options()
    assert opts.format == "jpeg"
    assert opts.preserve_exif is True
    qapp.processEvents()


def test_main_window_end_to_end_develop_render(qapp: QApplication, tmp_path: Path) -> None:
    folder = _make_sample_folder(tmp_path)
    ctrl = _make_controller(tmp_path)
    win = MainWindow(controller=ctrl, initial_folder=folder)
    win.show()
    qapp.processEvents()

    assert win.photo_model.rowCount() == 2
    assert not win.is_develop_view()
    assert not win.filmstrip.isVisible()

    # Switch to Develop View and wait for background PhotoLoadTask + RenderTask
    win.show_develop_view()
    qapp.processEvents()
    assert win.is_develop_view()
    assert win.filmstrip.isVisible()

    rendered_ok = _wait_until(
        qapp,
        lambda: win.develop_view._last_rendered_rgb is not None,
        timeout_s=6.0,
    )
    assert rendered_ok
    assert win.develop_view.sidebar.histogram._analysis is not None

    # Apply an edit and verify re-render & sidecar auto-save
    ctrl.commit_recipe(
        EditRecipe(
            film_sim=FilmSimSettings(profile_id="velvia", strength=1.0),
            light=LightSettings(contrast=20.0),
        ),
        "Velvia + Contrast",
    )
    ctrl.flush_autosave()
    assert _wait_until(
        qapp,
        lambda: (folder / ".koma" / "DSCF0001.JPG.json").is_file(),
        timeout_s=3.0,
    )

    # Toggle Display P3 -> sRGB soft-proof
    ctrl.set_output_color_space("srgb")
    assert ctrl.output_color_space == "srgb"

    win.close()
    qapp.processEvents()
