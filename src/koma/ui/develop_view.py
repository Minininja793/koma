"""Develop View orchestrating dual-resolution proxy rendering, SOOC compare, clipping, crop, and DevelopSidebar."""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

import numpy as np
from PySide6.QtCore import Qt, QThreadPool, QTimer, Signal
from PySide6.QtGui import QImage
from PySide6.QtWidgets import (
    QHBoxLayout,
    QLabel,
    QPushButton,
    QSplitter,
    QVBoxLayout,
    QWidget,
)

from koma.engine.backend import LoadedImage
from koma.engine.color_space import OutputColorSpace
from koma.models.metadata import PhotoEntry
from koma.models.recipe import EditRecipe, RecipePreset
from koma.ui.grid_view import ThumbnailManager
from koma.ui.panels.develop_sidebar import DevelopSidebar
from koma.ui.state import StudioController
from koma.ui.utils import apply_clipping_overlay, numpy_rgb_to_qimage
from koma.ui.widgets.split_canvas import CropRect, SplitCanvas
from koma.ui.workers import (
    CompanionLoadTask,
    FilmSimStripTask,
    FullResLoadTask,
    LoadedPhotoBundle,
    PhotoLoadTask,
    RenderResultPayload,
    RenderTask,
)


class DevelopView(QWidget):
    """Center photo canvas + toolbar + unified collapsible Develop sidebar."""

    snapshot_create_requested = Signal()
    preset_save_requested = Signal()

    def __init__(
        self,
        controller: StudioController,
        thumb_manager: ThumbnailManager,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self._controller = controller
        self._thumb_manager = thumb_manager

        # Dedicated worker pool for Develop pipeline
        self._pool = QThreadPool(self)
        self._pool.setMaxThreadCount(3)

        self._photo_gen: int = 0
        self._render_gen: int = 0
        self._bundle: LoadedPhotoBundle | None = None
        self._full_res_loaded: LoadedImage | None = None
        self._companion_qimg: QImage | None = None
        self._neutral_qimg: QImage | None = None
        self._last_rendered_rgb: np.ndarray | None = None
        self._last_color_space: OutputColorSpace = self._controller.output_color_space

        self._clipping_enabled: bool = False
        self._compare_sooc: bool = False
        self._crop_mode: bool = False
        self._is_zoomed_in: bool = False

        # Coalescing timer for interactive drags (~20ms) so fast slider scrubs stay silky smooth
        self._pending_drag_recipe: EditRecipe | None = None
        self._drag_timer = QTimer(self)
        self._drag_timer.setSingleShot(True)
        self._drag_timer.setInterval(20)
        self._drag_timer.timeout.connect(self._flush_drag_render)

        self._build_ui()
        self._wire_signals()

    def _build_ui(self) -> None:
        root = QHBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)

        splitter = QSplitter(Qt.Orientation.Horizontal, self)
        root.addWidget(splitter)

        # Left/Center: Canvas Toolbar + SplitCanvas
        canvas_col = QWidget(splitter)
        col_layout = QVBoxLayout(canvas_col)
        col_layout.setContentsMargins(0, 0, 0, 0)
        col_layout.setSpacing(0)

        toolbar = QWidget(canvas_col)
        toolbar.setObjectName("CanvasToolbar")
        tb = QHBoxLayout(toolbar)
        tb.setContentsMargins(10, 6, 10, 6)
        tb.setSpacing(6)

        self._fit_btn = QPushButton("Fit", toolbar)
        self._fit_btn.setObjectName("PillButton")
        self._fit_btn.setCheckable(True)
        self._fit_btn.setChecked(True)
        self._fit_btn.setToolTip("Fit photo to canvas (Z)")
        self._fit_btn.clicked.connect(self._on_zoom_fit_clicked)
        tb.addWidget(self._fit_btn)

        self._zoom100_btn = QPushButton("100%", toolbar)
        self._zoom100_btn.setObjectName("PillButton")
        self._zoom100_btn.setCheckable(True)
        self._zoom100_btn.setToolTip("Inspect at 100% loupe (triggers on-demand full-res decode)")
        self._zoom100_btn.clicked.connect(self._on_zoom_100_clicked)
        tb.addWidget(self._zoom100_btn)

        self._split_btn = QPushButton("Split B/A", toolbar)
        self._split_btn.setObjectName("PillButton")
        self._split_btn.setCheckable(True)
        self._split_btn.setToolTip("Draggable Before / After split curtain (Shift+\\, or hold \\ to flash Before)")
        self._split_btn.toggled.connect(self._on_split_toggled)
        tb.addWidget(self._split_btn)

        self._sooc_btn = QPushButton("Compare SOOC", toolbar)
        self._sooc_btn.setObjectName("PillButton")
        self._sooc_btn.setCheckable(True)
        self._sooc_btn.setVisible(False)
        self._sooc_btn.setToolTip(
            "Compare your RAW edit against the paired straight-out-of-camera (SOOC) Fujifilm JPEG"
        )
        self._sooc_btn.toggled.connect(self._on_compare_sooc_toggled)
        tb.addWidget(self._sooc_btn)

        self._clipping_btn = QPushButton("Clipping (J)", toolbar)
        self._clipping_btn.setObjectName("PillButton")
        self._clipping_btn.setCheckable(True)
        self._clipping_btn.setToolTip("Highlight clipped shadows in blue and clipped highlights in red (J)")
        self._clipping_btn.toggled.connect(self.set_clipping_enabled)
        tb.addWidget(self._clipping_btn)

        self._crop_btn = QPushButton("Crop (C)", toolbar)
        self._crop_btn.setObjectName("PillButton")
        self._crop_btn.setCheckable(True)
        self._crop_btn.setToolTip("Toggle interactive non-destructive crop overlay (C)")
        self._crop_btn.toggled.connect(self.set_crop_mode)
        tb.addWidget(self._crop_btn)

        tb.addStretch(1)

        self._color_space_btn = QPushButton("Display P3", toolbar)
        self._color_space_btn.setObjectName("PillButton")
        self._color_space_btn.setCheckable(True)
        self._color_space_btn.setToolTip(
            "Canvas color gamut: Display P3 (macOS Retina wide gamut) vs sRGB soft proof. Click to toggle."
        )
        self._color_space_btn.clicked.connect(self._toggle_color_space)
        tb.addWidget(self._color_space_btn)

        self._res_badge = QLabel("Idle", toolbar)
        self._res_badge.setObjectName("BadgePill")
        tb.addWidget(self._res_badge)

        col_layout.addWidget(toolbar)

        self.canvas = SplitCanvas(canvas_col)
        col_layout.addWidget(self.canvas, 1)

        # Right: Unified Develop Sidebar
        self.sidebar = DevelopSidebar(self._controller.available_film_profiles(), splitter)

        splitter.addWidget(canvas_col)
        splitter.addWidget(self.sidebar)
        splitter.setStretchFactor(0, 1)
        splitter.setStretchFactor(1, 0)
        splitter.setSizes([960, 340])

    def _wire_signals(self) -> None:
        # Controller -> DevelopView
        self._controller.active_photo_changed.connect(self._on_active_photo_changed)
        self._controller.recipe_changed.connect(self._on_controller_recipe_changed)
        self._controller.snapshots_changed.connect(self.sidebar.set_snapshots)
        self._controller.presets_changed.connect(self.sidebar.set_presets)
        self._controller.color_space_changed.connect(self._on_color_space_changed)

        # Sidebar -> Controller / DevelopView
        self.sidebar.recipe_dragging.connect(self._controller.set_recipe_interactive)
        self.sidebar.recipe_committed.connect(self._controller.commit_recipe)
        self.sidebar.apply_camera_baseline_requested.connect(self._controller.apply_camera_baseline)
        self.sidebar.reset_all_requested.connect(self._controller.reset_recipe)
        self.sidebar.clipping_toggle_requested.connect(self.toggle_clipping)
        self.sidebar.crop_mode_toggled.connect(self.set_crop_mode)
        self.sidebar.crop_aspect_selected.connect(self._on_crop_aspect_selected)
        self.sidebar.snapshot_create_requested.connect(self.snapshot_create_requested.emit)
        self.sidebar.snapshot_restore_requested.connect(self._controller.restore_snapshot)
        self.sidebar.snapshot_delete_requested.connect(self._controller.delete_snapshot)
        self.sidebar.preset_save_requested.connect(self.preset_save_requested.emit)
        self.sidebar.preset_apply_requested.connect(self._on_preset_apply)

        # Canvas -> DevelopView / Controller
        self.canvas.zoom_changed.connect(self._on_canvas_zoom_changed)
        self.canvas.full_res_needed.connect(self._request_full_res_load)
        self.canvas.crop_committed.connect(self._on_canvas_crop_committed)

        self.sidebar.set_presets(self._controller.list_presets())

    # ------------------------------------------------------------------
    # Public Toggles (also triggered by MainWindow shortcuts)
    # ------------------------------------------------------------------
    def set_hold_before(self, active: bool) -> None:
        self.canvas.set_hold_before(active)

    def toggle_split_view(self) -> None:
        self._split_btn.setChecked(not self._split_btn.isChecked())

    def toggle_clipping(self) -> None:
        self.set_clipping_enabled(not self._clipping_enabled)

    def set_clipping_enabled(self, enabled: bool) -> None:
        self._clipping_enabled = enabled
        self._clipping_btn.setChecked(enabled)
        self.sidebar.set_clipping_active(enabled)
        self._refresh_displayed_canvas_image()

    def toggle_crop_mode(self) -> None:
        self.set_crop_mode(not self._crop_mode)

    def set_crop_mode(self, enabled: bool) -> None:
        if self._crop_mode == enabled:
            return
        self._crop_mode = enabled
        self._crop_btn.setChecked(enabled)
        self.sidebar.set_crop_mode_checked(enabled)
        recipe = self._controller.active_recipe
        self.canvas.set_crop_mode(enabled, crop_rect=recipe.geometry.crop)
        # Re-render so entering crop shows full uncropped canvas behind the crop handles,
        # and exiting crop shows the cropped result cleanly.
        if self._bundle is not None:
            self._schedule_render(recipe, is_interactive=False)

    def toggle_zoom_100(self) -> None:
        self.canvas.toggle_zoom_100()

    def _make_photo_stale_check(self, gen: int) -> Callable[[], bool]:
        def _is_stale() -> bool:
            return gen != self._photo_gen

        return _is_stale

    def _make_render_stale_check(self, rgen: int, pgen: int) -> Callable[[], bool]:
        def _is_stale() -> bool:
            return rgen != self._render_gen or pgen != self._photo_gen

        return _is_stale

    # ------------------------------------------------------------------
    # Active Photo Loading
    # ------------------------------------------------------------------
    def _on_active_photo_changed(self, entry: PhotoEntry | None) -> None:
        self._photo_gen += 1
        self._render_gen += 1
        self._bundle = None
        self._full_res_loaded = None
        self._companion_qimg = None
        self._neutral_qimg = None
        self._last_rendered_rgb = None
        self._drag_timer.stop()
        self._pending_drag_recipe = None

        if self._crop_mode:
            self.set_crop_mode(False)

        self.canvas.reset_view_for_new_photo()

        if entry is None:
            self.canvas.clear_images("Open a folder or select a photo to begin developing")
            self.sidebar.set_metadata(None)
            self.sidebar.set_analysis(None)
            self._sooc_btn.setVisible(False)
            self._res_badge.setText("Idle")
            return

        has_companion = bool(entry.paired_companion and entry.file_type == "raw")
        self._sooc_btn.setVisible(has_companion)
        if not has_companion and self._compare_sooc:
            self._compare_sooc = False
            self._sooc_btn.setChecked(False)

        self.canvas.set_status_overlay(f"Loading {entry.filename}...")
        self._res_badge.setText("Loading...")

        gen = self._photo_gen
        task = PhotoLoadTask(
            generation=gen,
            photo_path=Path(entry.path),
            backend=self._controller.backend,
            proxy_cache=self._controller.proxy_cache,
            cache_lock=self._controller.cache_lock,
            color_space=self._controller.output_color_space,
            is_stale=self._make_photo_stale_check(gen),
        )
        task.signals.finished.connect(self._on_photo_loaded)
        task.signals.failed.connect(self._on_photo_load_failed)
        self._pool.start(task)

        if has_companion:
            comp_path = self._controller.companion_path_for(entry)
            if comp_path is not None:
                comp_task = CompanionLoadTask(gen, comp_path, max_long_edge=1600)
                comp_task.signals.finished.connect(self._on_companion_loaded)
                self._pool.start(comp_task)

    def _on_photo_loaded(self, generation: int, bundle: LoadedPhotoBundle) -> None:
        if generation != self._photo_gen:
            return
        self._bundle = bundle
        self._controller.set_active_metadata(bundle.metadata)
        self.sidebar.set_metadata(bundle.metadata)
        self._neutral_qimg = numpy_rgb_to_qimage(
            bundle.neutral_rgb_1600,
            color_space=self._controller.output_color_space,
        )
        self._update_before_image()
        self.canvas.set_status_overlay("")

        # Render live Film Sim thumbnail strip in background
        strip_task = FilmSimStripTask(
            generation=generation,
            strip_image=bundle.strip_160,
            backend=self._controller.backend,
            profiles=self._controller.available_film_profiles(),
            color_space=self._controller.output_color_space,
            is_stale=self._make_photo_stale_check(generation),
        )
        strip_task.signals.finished.connect(self._on_film_strip_ready)
        self._pool.start(strip_task)

        # Render active recipe immediately at crisp 1600px
        self._schedule_render(self._controller.active_recipe, is_interactive=False)

    def _on_photo_load_failed(self, generation: int, photo_path: str, error: str) -> None:
        if generation != self._photo_gen:
            return
        self.canvas.clear_images(f"Could not open {Path(photo_path).name}:\n{error}")
        self._res_badge.setText("Load error")

    def _on_companion_loaded(self, generation: int, _path: str, qimg: QImage) -> None:
        if generation != self._photo_gen:
            return
        self._companion_qimg = qimg
        self._update_before_image()

    def _on_film_strip_ready(
        self,
        generation: int,
        items: list[tuple[str | None, str, QImage]],
    ) -> None:
        if generation != self._photo_gen:
            return
        self.sidebar.update_film_sim_thumbnails(items)

    def _request_full_res_load(self) -> None:
        if self._bundle is None or self._full_res_loaded is not None:
            return
        if not self._bundle.proxy_1600.is_proxy:
            self._full_res_loaded = self._bundle.proxy_1600
            return
        gen = self._photo_gen
        self._res_badge.setText("Decoding full-res...")
        task = FullResLoadTask(
            generation=gen,
            photo_path=self._bundle.photo_path,
            backend=self._controller.backend,
            proxy_cache=self._controller.proxy_cache,
            cache_lock=self._controller.cache_lock,
            is_stale=self._make_photo_stale_check(gen),
        )
        task.signals.finished.connect(self._on_full_res_loaded)
        self._pool.start(task)

    def _on_full_res_loaded(self, generation: int, full_img: LoadedImage) -> None:
        if generation != self._photo_gen:
            return
        self._full_res_loaded = full_img
        if self._is_zoomed_in:
            self._schedule_render(self._controller.active_recipe, is_interactive=False)

    # ------------------------------------------------------------------
    # Rendering Pipeline (800px Drag -> 1600px Crisp -> Full-Res Loupe)
    # ------------------------------------------------------------------
    def _on_controller_recipe_changed(self, recipe: EditRecipe, is_interactive: bool) -> None:
        if not is_interactive:
            self.sidebar.set_recipe(recipe)
            if self._crop_mode:
                self.canvas.set_crop_rect(recipe.geometry.crop)
            self._drag_timer.stop()
            self._pending_drag_recipe = None
            if self._bundle is not None:
                self._schedule_render(recipe, is_interactive=False)
        else:
            if self._bundle is None:
                return
            self._pending_drag_recipe = recipe.model_copy(deep=True)
            if not self._drag_timer.isActive():
                self._drag_timer.start()

    def _flush_drag_render(self) -> None:
        if self._pending_drag_recipe is not None and self._bundle is not None:
            recipe = self._pending_drag_recipe
            self._pending_drag_recipe = None
            self._schedule_render(recipe, is_interactive=True)

    def _effective_render_recipe(self, recipe: EditRecipe) -> EditRecipe:
        if self._crop_mode:
            # Show uncropped canvas behind the live crop overlay rectangle
            return recipe.model_copy(
                update={"geometry": recipe.geometry.model_copy(update={"crop": (0.0, 0.0, 1.0, 1.0)})}
            )
        return recipe

    def _schedule_render(self, recipe: EditRecipe, *, is_interactive: bool) -> None:
        if self._bundle is None:
            return
        self._render_gen += 1
        rgen = self._render_gen
        pgen = self._photo_gen

        if is_interactive:
            source_buf = self._bundle.drag_800
            is_full = False
            compute_hist = False
        elif self._is_zoomed_in and self._full_res_loaded is not None and not self._crop_mode:
            source_buf = self._full_res_loaded
            is_full = True
            compute_hist = True
        else:
            source_buf = self._bundle.proxy_1600
            is_full = not source_buf.is_proxy
            compute_hist = True

        task = RenderTask(
            generation=rgen,
            loaded=source_buf,
            recipe=self._effective_render_recipe(recipe),
            backend=self._controller.backend,
            color_space=self._controller.output_color_space,
            is_interactive=is_interactive,
            is_full_res=is_full,
            compute_histogram=compute_hist,
            is_stale=self._make_render_stale_check(rgen, pgen),
        )
        task.signals.finished.connect(self._on_render_finished)
        self._pool.start(task)

    def _on_render_finished(self, payload: RenderResultPayload) -> None:
        if payload.generation != self._render_gen:
            return
        self._last_rendered_rgb = payload.rgb_u8
        self._last_color_space = payload.color_space
        self._refresh_displayed_canvas_image()

        if payload.analysis is not None:
            self.sidebar.set_analysis(payload.analysis)

        h, w = payload.rgb_u8.shape[:2]
        if payload.is_interactive:
            self._res_badge.setText(f"Drag {w}×{h}")
        elif payload.is_full_res:
            self._res_badge.setText(f"Full {w}×{h}")
        else:
            self._res_badge.setText(f"Proxy {w}×{h}")

        # Update Grid & Filmstrip thumbnail immediately on crisp non-crop render
        if not payload.is_interactive and not self._crop_mode and self._bundle is not None:
            active_recipe = self._controller.active_recipe
            recipe_hash = None if active_recipe.is_neutral() else active_recipe.canonical_hash()
            try:
                if recipe_hash is not None:
                    self._controller.thumb_cache.put(
                        payload.photo_path,
                        payload.rgb_u8,
                        long_edge=384,
                        recipe_hash=recipe_hash,
                    )
                    qimg = numpy_rgb_to_qimage(payload.rgb_u8, color_space=payload.color_space)
                    self._thumb_manager.update_from_rendered_image(str(payload.photo_path), qimg)
            except Exception:
                pass

    def _refresh_displayed_canvas_image(self) -> None:
        if self._last_rendered_rgb is None:
            return
        display_rgb = (
            apply_clipping_overlay(self._last_rendered_rgb)
            if self._clipping_enabled
            else self._last_rendered_rgb
        )
        after_qimg = numpy_rgb_to_qimage(display_rgb, color_space=self._last_color_space)
        before_label = "SOOC JPEG" if (self._compare_sooc and self._companion_qimg is not None) else "Before"
        after_label = "RAW Edit" if (self._compare_sooc and self._companion_qimg is not None) else "After"
        self.canvas.set_images(
            after_qimg,
            before=self._companion_qimg if (self._compare_sooc and self._companion_qimg is not None) else self._neutral_qimg,
            before_label=before_label,
            after_label=after_label,
        )

    def _update_before_image(self) -> None:
        if self._compare_sooc and self._companion_qimg is not None:
            self.canvas.set_before_image(self._companion_qimg, label="SOOC JPEG")
        elif self._neutral_qimg is not None:
            self.canvas.set_before_image(self._neutral_qimg, label="Before")

    # ------------------------------------------------------------------
    # Toolbar & Canvas Callbacks
    # ------------------------------------------------------------------
    def _on_zoom_fit_clicked(self) -> None:
        self._fit_btn.setChecked(True)
        self._zoom100_btn.setChecked(False)
        self.canvas.zoom_to_fit()

    def _on_zoom_100_clicked(self) -> None:
        self._fit_btn.setChecked(False)
        self._zoom100_btn.setChecked(True)
        self.canvas.zoom_to_100()

    def _on_canvas_zoom_changed(self, zoom: float, is_fit: bool) -> None:
        self._fit_btn.setChecked(is_fit)
        self._zoom100_btn.setChecked(not is_fit and zoom >= 0.95)
        self._is_zoomed_in = not is_fit and zoom >= 0.95

    def _on_split_toggled(self, checked: bool) -> None:
        self.canvas.set_split_enabled(checked)

    def _on_compare_sooc_toggled(self, checked: bool) -> None:
        self._compare_sooc = checked
        self._update_before_image()
        if checked and not self._split_btn.isChecked():
            self._split_btn.setChecked(True)
        self._refresh_displayed_canvas_image()

    def _toggle_color_space(self) -> None:
        next_cs: OutputColorSpace = (
            "srgb" if self._controller.output_color_space == "display_p3" else "display_p3"
        )
        self._controller.set_output_color_space(next_cs)

    def _on_color_space_changed(self, cs: str) -> None:
        is_srgb = cs == "srgb"
        self._color_space_btn.setChecked(is_srgb)
        self._color_space_btn.setText("sRGB Proof" if is_srgb else "Display P3")
        if self._bundle is not None:
            # Re-render Before neutral buffer & active image in new color profile
            neutral_rgb = self._controller.backend.render_preview(
                self._bundle.proxy_1600,
                EditRecipe(),
                output_color_space=self._controller.output_color_space,
            )
            self._neutral_qimg = numpy_rgb_to_qimage(
                neutral_rgb,
                color_space=self._controller.output_color_space,
            )
            self._schedule_render(self._controller.active_recipe, is_interactive=False)

    def _on_crop_aspect_selected(self, ratio: object) -> None:
        if not self._crop_mode:
            self.set_crop_mode(True)
        if ratio is None:
            self.canvas.set_crop_aspect(None)
        elif isinstance(ratio, float) and ratio < 0 and self._bundle is not None:
            orig_ratio = self._bundle.proxy_1600.width / float(max(self._bundle.proxy_1600.height, 1))
            self.canvas.set_crop_aspect(orig_ratio)
        elif isinstance(ratio, (int, float)) and ratio > 0:
            self.canvas.set_crop_aspect(float(ratio))

    def _on_canvas_crop_committed(self, crop_rect: CropRect) -> None:
        current = self._controller.active_recipe
        updated = current.model_copy(
            update={"geometry": current.geometry.model_copy(update={"crop": crop_rect})}
        )
        self._controller.commit_recipe(updated, "Crop")

    def _on_preset_apply(self, preset: RecipePreset) -> None:
        self._controller.apply_preset(preset)
