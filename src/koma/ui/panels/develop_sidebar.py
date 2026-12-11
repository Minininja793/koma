"""Single unified collapsible Develop sidebar with all 8 editing sections, Snapshots, and Presets."""

from __future__ import annotations

from typing import Literal

from PySide6.QtCore import QSize, Qt, Signal
from PySide6.QtGui import QIcon, QImage, QPixmap
from PySide6.QtWidgets import (
    QFrame,
    QHBoxLayout,
    QLabel,
    QListWidget,
    QListWidgetItem,
    QPushButton,
    QScrollArea,
    QVBoxLayout,
    QWidget,
)

from koma.engine.analysis import PhotoAnalysis
from koma.engine.lut import LutInfo
from koma.models.metadata import PhotoMetadata
from koma.models.recipe import (
    HSL_BANDS,
    EditRecipe,
    HSLBandAdjustment,
    RecipePreset,
    Snapshot,
    ToneCurveSettings,
)
from koma.ui.widgets.collapsible_card import CollapsibleCard
from koma.ui.widgets.histogram import HistogramWidget
from koma.ui.widgets.labeled_slider import LabeledSlider
from koma.ui.widgets.tone_curve import ToneCurveWidget
from koma.ui.widgets.wb_grid import FujiWBGrid

_HSL_COLORS: dict[str, str] = {
    "red": "#D9534F",
    "orange": "#E68A3E",
    "yellow": "#D9C24A",
    "green": "#4CAE6F",
    "aqua": "#45B8B8",
    "blue": "#4D88E5",
    "purple": "#9466D6",
    "magenta": "#D65C9E",
}

_ASPECT_PRESETS: tuple[tuple[str, float | None], ...] = (
    ("Free", None),
    ("Original", -1.0),
    ("1:1", 1.0),
    ("4:5", 4.0 / 5.0),
    ("3:2", 3.0 / 2.0),
    ("16:9", 16.0 / 9.0),
)


class _FilmSimTile(QPushButton):
    """Clickable live thumbnail card for a Film Simulation profile."""

    def __init__(self, profile_id: str | None, name: str, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.profile_id = profile_id
        self.setCheckable(True)
        self.setFixedSize(88, 76)
        self.setToolTip(f"Apply {name} Film Simulation look")
        self.setStyleSheet(
            "QPushButton { background-color: #1D1D1D; border: 1px solid #353535; border-radius: 5px; padding: 3px; }"
            "QPushButton:hover { border-color: #5A5A5A; }"
            "QPushButton:checked { border: 2px solid #2E9E6F; background-color: #1D2E26; }"
        )

        layout = QVBoxLayout(self)
        layout.setContentsMargins(2, 2, 2, 2)
        layout.setSpacing(2)

        self._thumb = QLabel(self)
        self._thumb.setFixedSize(80, 50)
        self._thumb.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self._thumb.setStyleSheet("background-color: #141414; border-radius: 3px;")
        layout.addWidget(self._thumb)

        short_name = name.replace(" (Inspired)", "").replace(" Monochrome", "")
        self._caption = QLabel(short_name, self)
        self._caption.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self._caption.setStyleSheet("font-size: 10px; color: #D5D5D5; background: transparent;")
        layout.addWidget(self._caption)

    def set_thumbnail(self, qimg: QImage) -> None:
        pix = QPixmap.fromImage(qimg).scaled(
            QSize(80, 50),
            Qt.AspectRatioMode.KeepAspectRatioByExpanding,
            Qt.TransformationMode.SmoothTransformation,
        )
        self._thumb.setPixmap(pix)


class DevelopSidebar(QWidget):
    """Single unified scrollable sidebar holding all Develop controls with plain-English tooltips."""

    recipe_dragging = Signal(object)  # EditRecipe
    recipe_committed = Signal(object, str)  # (EditRecipe, undo_label)
    apply_camera_baseline_requested = Signal()
    reset_all_requested = Signal()
    clipping_toggle_requested = Signal()
    crop_mode_toggled = Signal(bool)
    crop_aspect_selected = Signal(object)  # float | None (-1.0 means original)
    snapshot_create_requested = Signal()
    snapshot_restore_requested = Signal(str)
    snapshot_delete_requested = Signal(str)
    preset_save_requested = Signal()
    preset_apply_requested = Signal(object)  # RecipePreset

    def __init__(
        self,
        profiles: list[LutInfo],
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setObjectName("DevelopSidebar")
        self.setMinimumWidth(308)
        self.setMaximumWidth(400)

        self._recipe = EditRecipe()
        self._active_hsl_band: str = "red"
        self._syncing = False
        self._film_tiles: dict[str | None, _FilmSimTile] = {}
        self._presets: list[RecipePreset] = []

        outer = QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)
        outer.setSpacing(0)

        scroll = QScrollArea(self)
        scroll.setWidgetResizable(True)
        scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        outer.addWidget(scroll)

        container = QWidget(scroll)
        self._layout = QVBoxLayout(container)
        self._layout.setContentsMargins(8, 8, 8, 16)
        self._layout.setSpacing(8)
        scroll.setWidget(container)

        self._build_histogram_and_exif_card()
        self._build_film_look_card(profiles)
        self._build_light_card()
        self._build_color_card()
        self._build_tone_curve_card()
        self._build_hsl_card()
        self._build_detail_card()
        self._build_crop_card()
        self._build_snapshots_presets_card()

        self._layout.addStretch(1)
        self.set_recipe(self._recipe)

    # ------------------------------------------------------------------
    # Card Builders
    # ------------------------------------------------------------------
    def _build_histogram_and_exif_card(self) -> None:
        card = CollapsibleCard(
            "Histogram & Camera",
            expanded=True,
            show_reset=False,
            tooltip="Live RGB tonal distribution and parsed Fujifilm EXIF / MakerNotes.",
            parent=self,
        )
        self.histogram = HistogramWidget(card)
        self.histogram.clipping_toggle_requested.connect(self.clipping_toggle_requested.emit)
        card.body_layout.addWidget(self.histogram)

        self._camera_label = QLabel("No photo selected", card)
        self._camera_label.setWordWrap(True)
        self._camera_label.setStyleSheet("font-weight: 600; color: #E2E2E2;")
        card.body_layout.addWidget(self._camera_label)

        self._exif_label = QLabel("", card)
        self._exif_label.setObjectName("MutedLabel")
        self._exif_label.setWordWrap(True)
        card.body_layout.addWidget(self._exif_label)

        self._fuji_badge_label = QLabel("", card)
        self._fuji_badge_label.setWordWrap(True)
        self._fuji_badge_label.setStyleSheet(
            "background-color: #1D2B24; border: 1px solid #2A5743; border-radius: 4px; "
            "padding: 5px 7px; color: #A8E0C5; font-size: 11px;"
        )
        self._fuji_badge_label.setVisible(False)
        card.body_layout.addWidget(self._fuji_badge_label)

        btn_row = QHBoxLayout()
        btn_row.setSpacing(6)
        self._camera_baseline_btn = QPushButton("Apply Camera Baseline", card)
        self._camera_baseline_btn.setToolTip(
            "Apply your Fujifilm camera's in-camera Film Simulation, Color Chrome, and Grain settings "
            "as a non-destructive starting recipe."
        )
        self._camera_baseline_btn.setEnabled(False)
        self._camera_baseline_btn.clicked.connect(self.apply_camera_baseline_requested.emit)

        self._reset_all_btn = QPushButton("Reset All", card)
        self._reset_all_btn.setToolTip("Reset all adjustments on this photo back to neutral.")
        self._reset_all_btn.clicked.connect(self.reset_all_requested.emit)

        btn_row.addWidget(self._camera_baseline_btn, 1)
        btn_row.addWidget(self._reset_all_btn)
        card.body_layout.addLayout(btn_row)
        self._layout.addWidget(card)

    def _build_film_look_card(self, profiles: list[LutInfo]) -> None:
        card = CollapsibleCard(
            "Film Look & Fuji Controls",
            expanded=True,
            tooltip="Fujifilm-inspired 3D LUT Film Simulations, Color Chrome, Film Grain, and 2D R/B WB Shift.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_film_look)

        # Horizontal scrollable strip of live Film Sim preview tiles
        strip_scroll = QScrollArea(card)
        strip_scroll.setFixedHeight(92)
        strip_scroll.setWidgetResizable(True)
        strip_scroll.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        strip_scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAsNeeded)

        strip_host = QWidget(strip_scroll)
        strip_layout = QHBoxLayout(strip_host)
        strip_layout.setContentsMargins(0, 0, 0, 2)
        strip_layout.setSpacing(6)

        tile_entries: list[tuple[str | None, str]] = [(None, "Neutral")] + [
            (info.profile_id, info.name) for info in profiles
        ]
        for pid, name in tile_entries:
            tile = _FilmSimTile(pid, name, strip_host)
            tile.clicked.connect(lambda _checked=False, p=pid, n=name: self._on_film_sim_selected(p, n))
            strip_layout.addWidget(tile)
            self._film_tiles[pid] = tile
        strip_layout.addStretch(1)
        strip_scroll.setWidget(strip_host)
        card.body_layout.addWidget(strip_scroll)

        self._film_strength = LabeledSlider(
            "Profile Strength",
            minimum=0.0,
            maximum=100.0,
            default=100.0,
            step=1.0,
            decimals=0,
            suffix="%",
            signed=False,
            tooltip="Blends the selected Film Simulation 3D LUT from 0% (neutral) to 100% (full look).",
            parent=card,
        )
        self._film_strength.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"film_sim": self._recipe.film_sim.model_copy(update={"strength": round(v / 100.0, 3)})}
                ),
                interactive=True,
            )
        )
        self._film_strength.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"film_sim": self._recipe.film_sim.model_copy(update={"strength": round(v / 100.0, 3)})}
                ),
                interactive=False,
                label="Film Sim Strength",
            )
        )
        card.body_layout.addWidget(self._film_strength)

        # Color Chrome Effect pills
        cc_row = QHBoxLayout()
        cc_lbl = QLabel("Color Chrome", card)
        cc_lbl.setToolTip(
            "Deepens luminance and adds tonal depth to strongly saturated reds, oranges, and blues "
            "without clipping—inspired by Fujifilm's Color Chrome Effect."
        )
        cc_row.addWidget(cc_lbl)
        cc_row.addStretch(1)
        self._cc_btns: dict[Literal["off", "weak", "strong"], QPushButton] = {}
        for mode, text in (("off", "Off"), ("weak", "Weak"), ("strong", "Strong")):
            btn = QPushButton(text, card)
            btn.setObjectName("PillButton")
            btn.setCheckable(True)
            btn.clicked.connect(lambda _checked=False, m=mode: self._on_color_chrome_clicked(m))
            cc_row.addWidget(btn)
            self._cc_btns[mode] = btn  # type: ignore[index]
        card.body_layout.addLayout(cc_row)

        # Grain strength & size
        self._grain_strength = LabeledSlider(
            "Film Grain",
            minimum=0.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            decimals=0,
            signed=False,
            tooltip="Adds organic luminance-weighted film grain, strongest in midtones and softest in pure highlights.",
            parent=card,
        )
        self._grain_strength.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"grain_strength": v})}
                ),
                interactive=True,
            )
        )
        self._grain_strength.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"grain_strength": v})}
                ),
                interactive=False,
                label="Film Grain",
            )
        )
        card.body_layout.addWidget(self._grain_strength)

        grain_size_row = QHBoxLayout()
        gs_lbl = QLabel("Grain Size", card)
        gs_lbl.setToolTip("Fine = subtle 35mm-like texture; Coarse = bolder high-ISO film grain.")
        grain_size_row.addWidget(gs_lbl)
        grain_size_row.addStretch(1)
        self._grain_size_btns: dict[Literal["fine", "coarse"], QPushButton] = {}
        for mode, text in (("fine", "Fine"), ("coarse", "Coarse")):
            btn = QPushButton(text, card)
            btn.setObjectName("PillButton")
            btn.setCheckable(True)
            btn.clicked.connect(lambda _checked=False, m=mode: self._on_grain_size_clicked(m))
            grain_size_row.addWidget(btn)
            self._grain_size_btns[mode] = btn  # type: ignore[index]
        card.body_layout.addLayout(grain_size_row)

        # 2D Fujifilm WB Shift Pad
        wb_pad_title = QLabel("Fuji WB Shift (R / B)", card)
        wb_pad_title.setObjectName("SectionHeading")
        card.body_layout.addWidget(wb_pad_title)

        self.wb_grid = FujiWBGrid(card)
        self.wb_grid.dragging.connect(self._on_wb_grid_dragging)
        self.wb_grid.committed.connect(self._on_wb_grid_committed)
        card.body_layout.addWidget(self.wb_grid)

        self._layout.addWidget(card)

    def _build_light_card(self) -> None:
        card = CollapsibleCard(
            "Light & Tone",
            expanded=True,
            tooltip="Core brightness and dynamic range controls operating in linear & perceptual space.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_light)

        specs: tuple[tuple[str, str, float, float, float, int, str, str], ...] = (
            (
                "exposure",
                "Exposure",
                -5.0,
                5.0,
                0.05,
                2,
                " EV",
                "Overall brightness in stops (EV), mimicking changing camera exposure.",
            ),
            (
                "contrast",
                "Contrast",
                -100.0,
                100.0,
                1.0,
                0,
                "",
                "Widens or compresses the gap between bright and dark tones around mid-gray.",
            ),
            (
                "highlights",
                "Highlights",
                -100.0,
                100.0,
                1.0,
                0,
                "",
                "Recovers bright sky/specular detail (negative) or brightens highlights (positive).",
            ),
            (
                "shadows",
                "Shadows",
                -100.0,
                100.0,
                1.0,
                0,
                "",
                "Lifts detail out of dark areas (positive) or deepens shadows (negative).",
            ),
            (
                "whites",
                "Whites",
                -100.0,
                100.0,
                1.0,
                0,
                "",
                "Adjusts the brightest white point of the image.",
            ),
            (
                "blacks",
                "Blacks",
                -100.0,
                100.0,
                1.0,
                0,
                "",
                "Sets the deepest black level for richer punch or faded matte shadows.",
            ),
        )

        self._light_sliders: dict[str, LabeledSlider] = {}
        for field, label, lo, hi, step, dec, suffix, tip in specs:
            slider = LabeledSlider(
                label,
                minimum=lo,
                maximum=hi,
                default=0.0,
                step=step,
                decimals=dec,
                suffix=suffix,
                tooltip=tip,
                parent=card,
            )
            slider.dragging.connect(lambda v, f=field: self._on_light_change(f, v, interactive=True))
            slider.committed.connect(
                lambda v, f=field, lbl=label: self._on_light_change(f, v, interactive=False, label=lbl)
            )
            card.body_layout.addWidget(slider)
            self._light_sliders[field] = slider

        self._layout.addWidget(card)

    def _build_color_card(self) -> None:
        card = CollapsibleCard(
            "Color & White Balance",
            expanded=True,
            tooltip="White balance temperature/tint and global color intensity.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_color)

        self._temp_slider = LabeledSlider(
            "Temp Shift",
            minimum=-4000.0,
            maximum=4000.0,
            default=0.0,
            step=25.0,
            decimals=0,
            suffix=" K",
            tooltip="Warms (positive, golden/amber) or cools (negative, blue) white balance relative to As-Shot.",
            parent=card,
        )
        self._temp_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"white_balance": self._recipe.white_balance.model_copy(update={"temp_shift": v})}
                ),
                interactive=True,
            )
        )
        self._temp_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"white_balance": self._recipe.white_balance.model_copy(update={"temp_shift": v})}
                ),
                interactive=False,
                label="White Balance Temp",
            )
        )
        card.body_layout.addWidget(self._temp_slider)

        self._tint_slider = LabeledSlider(
            "Tint",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            decimals=0,
            tooltip="Shifts color balance toward Green (negative) or Magenta (positive).",
            parent=card,
        )
        self._tint_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"white_balance": self._recipe.white_balance.model_copy(update={"tint": v})}
                ),
                interactive=True,
            )
        )
        self._tint_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"white_balance": self._recipe.white_balance.model_copy(update={"tint": v})}
                ),
                interactive=False,
                label="White Balance Tint",
            )
        )
        card.body_layout.addWidget(self._tint_slider)

        self._vibrance_slider = LabeledSlider(
            "Vibrance",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            decimals=0,
            tooltip="Smartly boosts muted colors while protecting skin tones and already vivid hues.",
            parent=card,
        )
        self._vibrance_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"color": self._recipe.color.model_copy(update={"vibrance": v})}
                ),
                interactive=True,
            )
        )
        self._vibrance_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"color": self._recipe.color.model_copy(update={"vibrance": v})}
                ),
                interactive=False,
                label="Vibrance",
            )
        )
        card.body_layout.addWidget(self._vibrance_slider)

        self._saturation_slider = LabeledSlider(
            "Saturation",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            decimals=0,
            tooltip="Uniformly increases or decreases intensity of all colors (-100 produces monochrome).",
            parent=card,
        )
        self._saturation_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"color": self._recipe.color.model_copy(update={"saturation": v})}
                ),
                interactive=True,
            )
        )
        self._saturation_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"color": self._recipe.color.model_copy(update={"saturation": v})}
                ),
                interactive=False,
                label="Saturation",
            )
        )
        card.body_layout.addWidget(self._saturation_slider)

        self._layout.addWidget(card)

    def _build_tone_curve_card(self) -> None:
        card = CollapsibleCard(
            "Tone Curve",
            expanded=False,
            tooltip="Fine-grained contrast and split-toning via RGB / Master monotonic spline curves.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_tone_curve)
        self.tone_curve = ToneCurveWidget(card)
        self.tone_curve.dragging.connect(self._on_curve_dragging)
        self.tone_curve.committed.connect(self._on_curve_committed)
        card.body_layout.addWidget(self.tone_curve)
        self._layout.addWidget(card)

    def _build_hsl_card(self) -> None:
        card = CollapsibleCard(
            "HSL Color Mixer",
            expanded=False,
            tooltip="Targeted Hue, Saturation, and Luminance control across 8 individual color bands.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_hsl_all)

        # Two rows of 4 color-coded hue pills
        self._hsl_band_btns: dict[str, QPushButton] = {}
        for row_bands in (HSL_BANDS[:4], HSL_BANDS[4:]):
            row = QHBoxLayout()
            row.setSpacing(4)
            for band in row_bands:
                btn = QPushButton(band.title(), card)
                btn.setCheckable(True)
                swatch = _HSL_COLORS[band]
                btn.setStyleSheet(
                    f"QPushButton {{ background: #262626; border: 1px solid #3A3A3A; border-left: 4px solid {swatch}; "
                    f"border-radius: 4px; padding: 3px 5px; font-size: 11px; }}"
                    f"QPushButton:checked {{ background: #2F3A35; border-color: #2E9E6F; border-left: 4px solid {swatch}; font-weight: 600; }}"
                )
                btn.clicked.connect(lambda _checked=False, b=band: self._select_hsl_band(b))
                row.addWidget(btn, 1)
                self._hsl_band_btns[band] = btn
            card.body_layout.addLayout(row)

        self._hsl_hue = LabeledSlider(
            "Hue",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            tooltip="Rotates the hue of only the selected color range (e.g., making greens cooler or warmer).",
            parent=card,
        )
        self._hsl_sat = LabeledSlider(
            "Saturation",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            tooltip="Increases or decreases vividness of only the selected color range.",
            parent=card,
        )
        self._hsl_lum = LabeledSlider(
            "Luminance",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            tooltip="Brightens or darkens only the selected color range (e.g., darkening blue skies).",
            parent=card,
        )
        for field, slider in (("hue", self._hsl_hue), ("saturation", self._hsl_sat), ("luminance", self._hsl_lum)):
            slider.dragging.connect(lambda v, f=field: self._on_hsl_change(f, v, interactive=True))
            slider.committed.connect(lambda v, f=field: self._on_hsl_change(f, v, interactive=False))
            card.body_layout.addWidget(slider)

        self._select_hsl_band("red")
        self._layout.addWidget(card)

    def _build_detail_card(self) -> None:
        card = CollapsibleCard(
            "Detail & Optics",
            expanded=False,
            tooltip="Midtone clarity, X-Trans-safe luminance sharpening, and radial vignette.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_detail)

        self._clarity_slider = LabeledSlider(
            "Clarity",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            tooltip="Enhances local midtone contrast and punch (positive) or creates a dreamy soft glow (negative).",
            parent=card,
        )
        self._clarity_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"clarity": v})}
                ),
                interactive=True,
            )
        )
        self._clarity_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"clarity": v})}
                ),
                interactive=False,
                label="Clarity",
            )
        )
        card.body_layout.addWidget(self._clarity_slider)

        self._sharpen_slider = LabeledSlider(
            "X-Trans Sharpening",
            minimum=0.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            signed=False,
            tooltip="Thresholded luminance-only edge sharpening designed to avoid Fujifilm X-Trans 'worm' artifacts.",
            parent=card,
        )
        self._sharpen_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"sharpening": v})}
                ),
                interactive=True,
            )
        )
        self._sharpen_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"sharpening": v})}
                ),
                interactive=False,
                label="Sharpening",
            )
        )
        card.body_layout.addWidget(self._sharpen_slider)

        self._vignette_slider = LabeledSlider(
            "Vignette",
            minimum=-100.0,
            maximum=100.0,
            default=0.0,
            step=1.0,
            tooltip="Darkens (negative) or brightens (positive) the corners to draw focus to the center.",
            parent=card,
        )
        self._vignette_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"vignette": v})}
                ),
                interactive=True,
            )
        )
        self._vignette_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"detail": self._recipe.detail.model_copy(update={"vignette": v})}
                ),
                interactive=False,
                label="Vignette",
            )
        )
        card.body_layout.addWidget(self._vignette_slider)

        self._layout.addWidget(card)

    def _build_crop_card(self) -> None:
        card = CollapsibleCard(
            "Crop & Straighten",
            expanded=False,
            tooltip="Non-destructive crop overlay (C), horizon straightening, 90° rotation, and horizontal/vertical flip.",
            parent=self,
        )
        card.reset_requested.connect(self._reset_geometry)

        self._crop_toggle_btn = QPushButton("Toggle Crop Overlay (C)", card)
        self._crop_toggle_btn.setCheckable(True)
        self._crop_toggle_btn.clicked.connect(self.crop_mode_toggled.emit)
        card.body_layout.addWidget(self._crop_toggle_btn)

        # Aspect ratio pills
        self._aspect_btns: list[tuple[QPushButton, float | None]] = []
        for chunk in (_ASPECT_PRESETS[:3], _ASPECT_PRESETS[3:]):
            row = QHBoxLayout()
            row.setSpacing(4)
            for label, ratio in chunk:
                btn = QPushButton(label, card)
                btn.setObjectName("PillButton")
                btn.setCheckable(True)
                btn.setChecked(ratio is None)
                btn.clicked.connect(lambda _checked=False, r=ratio, b=btn: self._on_aspect_clicked(b, r))
                row.addWidget(btn, 1)
                self._aspect_btns.append((btn, ratio))
            card.body_layout.addLayout(row)

        self._straighten_slider = LabeledSlider(
            "Straighten",
            minimum=-45.0,
            maximum=45.0,
            default=0.0,
            step=0.1,
            decimals=1,
            suffix="°",
            tooltip="Fine-tune horizon level from -45° to +45° with automatic inner crop.",
            parent=card,
        )
        self._straighten_slider.dragging.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"geometry": self._recipe.geometry.model_copy(update={"straighten_deg": v})}
                ),
                interactive=True,
            )
        )
        self._straighten_slider.committed.connect(
            lambda v: self._emit_update(
                self._recipe.model_copy(
                    update={"geometry": self._recipe.geometry.model_copy(update={"straighten_deg": v})}
                ),
                interactive=False,
                label="Straighten",
            )
        )
        card.body_layout.addWidget(self._straighten_slider)

        # Rotate & Flip buttons
        tf_row = QHBoxLayout()
        tf_row.setSpacing(4)
        rot_l = QPushButton("↺ 90°", card)
        rot_l.setToolTip("Rotate 90° counter-clockwise")
        rot_l.clicked.connect(lambda: self._rotate_90(-90))
        rot_r = QPushButton("↻ 90°", card)
        rot_r.setToolTip("Rotate 90° clockwise")
        rot_r.clicked.connect(lambda: self._rotate_90(90))
        self._flip_h_btn = QPushButton("Flip H", card)
        self._flip_h_btn.setCheckable(True)
        self._flip_h_btn.clicked.connect(self._toggle_flip_h)
        self._flip_v_btn = QPushButton("Flip V", card)
        self._flip_v_btn.setCheckable(True)
        self._flip_v_btn.clicked.connect(self._toggle_flip_v)
        for btn in (rot_l, rot_r, self._flip_h_btn, self._flip_v_btn):
            tf_row.addWidget(btn, 1)
        card.body_layout.addLayout(tf_row)

        self._layout.addWidget(card)

    def _build_snapshots_presets_card(self) -> None:
        card = CollapsibleCard(
            "Snapshots & Presets",
            expanded=False,
            show_reset=False,
            tooltip="Save named recipe checkpoints in this photo's sidecar, or apply reusable Fujifilm recipe presets.",
            parent=self,
        )

        snap_header = QHBoxLayout()
        snap_lbl = QLabel("Snapshots", card)
        snap_lbl.setObjectName("SectionHeading")
        add_snap_btn = QPushButton("+ Snapshot", card)
        add_snap_btn.clicked.connect(self.snapshot_create_requested.emit)
        snap_header.addWidget(snap_lbl)
        snap_header.addStretch(1)
        snap_header.addWidget(add_snap_btn)
        card.body_layout.addLayout(snap_header)

        self._snapshot_list = QListWidget(card)
        self._snapshot_list.setObjectName("SidebarList")
        self._snapshot_list.setMaximumHeight(96)
        self._snapshot_list.itemDoubleClicked.connect(self._on_snapshot_activated)
        card.body_layout.addWidget(self._snapshot_list)

        snap_actions = QHBoxLayout()
        restore_btn = QPushButton("Restore", card)
        restore_btn.clicked.connect(self._restore_selected_snapshot)
        del_snap_btn = QPushButton("Delete", card)
        del_snap_btn.clicked.connect(self._delete_selected_snapshot)
        snap_actions.addWidget(restore_btn)
        snap_actions.addWidget(del_snap_btn)
        snap_actions.addStretch(1)
        card.body_layout.addLayout(snap_actions)

        divider = QFrame(card)
        divider.setFrameShape(QFrame.Shape.HLine)
        divider.setStyleSheet("color: #333333;")
        card.body_layout.addWidget(divider)

        preset_header = QHBoxLayout()
        preset_lbl = QLabel("Saved Presets", card)
        preset_lbl.setObjectName("SectionHeading")
        save_preset_btn = QPushButton("+ Save Preset", card)
        save_preset_btn.clicked.connect(self.preset_save_requested.emit)
        preset_header.addWidget(preset_lbl)
        preset_header.addStretch(1)
        preset_header.addWidget(save_preset_btn)
        card.body_layout.addLayout(preset_header)

        self._preset_list = QListWidget(card)
        self._preset_list.setObjectName("SidebarList")
        self._preset_list.setMaximumHeight(96)
        self._preset_list.itemDoubleClicked.connect(self._on_preset_activated)
        card.body_layout.addWidget(self._preset_list)

        apply_preset_btn = QPushButton("Apply Selected Preset", card)
        apply_preset_btn.clicked.connect(self._apply_selected_preset)
        card.body_layout.addWidget(apply_preset_btn)

        self._layout.addWidget(card)

    # ------------------------------------------------------------------
    # External State Sync
    # ------------------------------------------------------------------
    def set_analysis(self, analysis: PhotoAnalysis | None) -> None:
        self.histogram.set_analysis(analysis)

    def set_clipping_active(self, active: bool) -> None:
        self.histogram.set_clipping_active(active)

    def set_crop_mode_checked(self, active: bool) -> None:
        self._crop_toggle_btn.setChecked(active)

    def set_metadata(self, metadata: PhotoMetadata | None) -> None:
        if metadata is None:
            self._camera_label.setText("No photo selected")
            self._exif_label.setText("")
            self._fuji_badge_label.setVisible(False)
            self._camera_baseline_btn.setEnabled(False)
            return

        cam_parts = [p for p in (metadata.camera_make, metadata.camera_model) if p]
        cam_title = " ".join(cam_parts) if cam_parts else metadata.filename
        if metadata.lens_model:
            cam_title = f"{cam_title}  •  {metadata.lens_model}"
        self._camera_label.setText(cam_title)

        shot_parts: list[str] = []
        if metadata.focal_length_mm is not None:
            shot_parts.append(f"{metadata.focal_length_mm:.0f}mm")
        if metadata.aperture is not None:
            shot_parts.append(f"f/{metadata.aperture:g}")
        if metadata.shutter_speed:
            shot_parts.append(f"{metadata.shutter_speed}s")
        if metadata.iso is not None:
            shot_parts.append(f"ISO {metadata.iso}")
        if metadata.width and metadata.height:
            shot_parts.append(f"{metadata.width}×{metadata.height}")
        self._exif_label.setText("  ·  ".join(shot_parts) if shot_parts else metadata.filename)

        fuji = metadata.fuji
        if fuji is not None:
            lines: list[str] = []
            if fuji.film_mode:
                lines.append(f"Film Sim: {fuji.film_mode}")
            if fuji.dynamic_range:
                lines.append(f"DR: {fuji.dynamic_range}")
            if fuji.wb_shift_r is not None or fuji.wb_shift_b is not None:
                r = fuji.wb_shift_r or 0
                b = fuji.wb_shift_b or 0
                lines.append(f"Cam WB Shift: R{r:+d} / B{b:+d}")
            if fuji.color_chrome_effect:
                lines.append(f"Color Chrome: {fuji.color_chrome_effect}")
            if fuji.grain_roughness:
                gs = f" ({fuji.grain_size})" if fuji.grain_size else ""
                lines.append(f"Grain: {fuji.grain_roughness}{gs}")
            if lines:
                self._fuji_badge_label.setText("Fujifilm Camera Settings\n" + "  •  ".join(lines))
                self._fuji_badge_label.setVisible(True)
            else:
                self._fuji_badge_label.setVisible(False)
            self._camera_baseline_btn.setEnabled(True)
        else:
            self._fuji_badge_label.setVisible(False)
            self._camera_baseline_btn.setEnabled(False)

    def update_film_sim_thumbnails(self, items: list[tuple[str | None, str, QImage]]) -> None:
        for pid, _name, qimg in items:
            tile = self._film_tiles.get(pid)
            if tile is not None:
                tile.set_thumbnail(qimg)

    def set_snapshots(self, snapshots: list[Snapshot]) -> None:
        self._snapshot_list.clear()
        for snap in snapshots:
            item = QListWidgetItem(snap.name)
            item.setData(Qt.ItemDataRole.UserRole, snap.id)
            item.setToolTip(f"Double-click to restore snapshot '{snap.name}' ({snap.created_at})")
            self._snapshot_list.addItem(item)

    def set_presets(self, presets: list[RecipePreset]) -> None:
        self._presets = list(presets)
        self._preset_list.clear()
        for preset in presets:
            item = QListWidgetItem(preset.name)
            item.setData(Qt.ItemDataRole.UserRole, preset.preset_id)
            item.setToolTip(preset.description or f"Double-click to apply '{preset.name}'")
            self._preset_list.addItem(item)

    def set_recipe(self, recipe: EditRecipe) -> None:
        self._syncing = True
        self._recipe = recipe.model_copy(deep=True)
        try:
            # Film look
            for pid, tile in self._film_tiles.items():
                tile.setChecked(pid == recipe.film_sim.profile_id)
            self._film_strength.set_value(recipe.film_sim.strength * 100.0)
            for mode, btn in self._cc_btns.items():
                btn.setChecked(mode == recipe.color.color_chrome)
            self._grain_strength.set_value(recipe.detail.grain_strength)
            for gmode, btn in self._grain_size_btns.items():
                btn.setChecked(gmode == recipe.detail.grain_size)
            self.wb_grid.set_shift(recipe.white_balance.fuji_wb_r, recipe.white_balance.fuji_wb_b)

            # Light
            for field, slider in self._light_sliders.items():
                slider.set_value(float(getattr(recipe.light, field)))

            # Color & WB
            self._temp_slider.set_value(recipe.white_balance.temp_shift)
            self._tint_slider.set_value(recipe.white_balance.tint)
            self._vibrance_slider.set_value(recipe.color.vibrance)
            self._saturation_slider.set_value(recipe.color.saturation)

            # Curve
            self.tone_curve.set_tone_curve(recipe.tone_curve)

            # HSL
            self._sync_hsl_sliders()

            # Detail
            self._clarity_slider.set_value(recipe.detail.clarity)
            self._sharpen_slider.set_value(recipe.detail.sharpening)
            self._vignette_slider.set_value(recipe.detail.vignette)

            # Geometry
            self._straighten_slider.set_value(recipe.geometry.straighten_deg)
            self._flip_h_btn.setChecked(recipe.geometry.flip_h)
            self._flip_v_btn.setChecked(recipe.geometry.flip_v)
        finally:
            self._syncing = False

    # ------------------------------------------------------------------
    # Internal Event Handlers
    # ------------------------------------------------------------------
    def _emit_update(self, recipe: EditRecipe, *, interactive: bool, label: str = "Edit") -> None:
        if self._syncing:
            return
        self._recipe = recipe.model_copy(deep=True)
        if interactive:
            self.recipe_dragging.emit(self._recipe)
        else:
            self.recipe_committed.emit(self._recipe, label)

    def _on_film_sim_selected(self, profile_id: str | None, name: str) -> None:
        for pid, tile in self._film_tiles.items():
            tile.setChecked(pid == profile_id)
        updated = self._recipe.model_copy(
            update={"film_sim": self._recipe.film_sim.model_copy(update={"profile_id": profile_id})}
        )
        self._emit_update(updated, interactive=False, label=f"Film Sim: {name}")

    def _on_color_chrome_clicked(self, mode: str) -> None:
        cc: Literal["off", "weak", "strong"] = (
            "strong" if mode == "strong" else ("weak" if mode == "weak" else "off")
        )
        for m, btn in self._cc_btns.items():
            btn.setChecked(m == cc)
        updated = self._recipe.model_copy(
            update={"color": self._recipe.color.model_copy(update={"color_chrome": cc})}
        )
        self._emit_update(updated, interactive=False, label=f"Color Chrome: {cc.title()}")

    def _on_grain_size_clicked(self, mode: str) -> None:
        gs: Literal["fine", "coarse"] = "coarse" if mode == "coarse" else "fine"
        for m, btn in self._grain_size_btns.items():
            btn.setChecked(m == gs)
        updated = self._recipe.model_copy(
            update={"detail": self._recipe.detail.model_copy(update={"grain_size": gs})}
        )
        self._emit_update(updated, interactive=False, label=f"Grain Size: {gs.title()}")

    def _on_wb_grid_dragging(self, wb_r: int, wb_b: int) -> None:
        updated = self._recipe.model_copy(
            update={
                "white_balance": self._recipe.white_balance.model_copy(
                    update={"fuji_wb_r": wb_r, "fuji_wb_b": wb_b}
                )
            }
        )
        self._emit_update(updated, interactive=True)

    def _on_wb_grid_committed(self, wb_r: int, wb_b: int) -> None:
        updated = self._recipe.model_copy(
            update={
                "white_balance": self._recipe.white_balance.model_copy(
                    update={"fuji_wb_r": wb_r, "fuji_wb_b": wb_b}
                )
            }
        )
        self._emit_update(updated, interactive=False, label=f"Fuji WB Shift (R{wb_r:+d}/B{wb_b:+d})")

    def _on_light_change(
        self,
        field: str,
        value: float,
        *,
        interactive: bool,
        label: str = "Light",
    ) -> None:
        updated = self._recipe.model_copy(
            update={"light": self._recipe.light.model_copy(update={field: value})}
        )
        self._emit_update(updated, interactive=interactive, label=label)

    def _on_curve_dragging(self, curve: ToneCurveSettings) -> None:
        updated = self._recipe.model_copy(update={"tone_curve": curve})
        self._emit_update(updated, interactive=True)

    def _on_curve_committed(self, curve: ToneCurveSettings) -> None:
        updated = self._recipe.model_copy(update={"tone_curve": curve})
        self._emit_update(updated, interactive=False, label="Tone Curve")

    def _select_hsl_band(self, band: str) -> None:
        self._active_hsl_band = band
        for b, btn in self._hsl_band_btns.items():
            btn.setChecked(b == band)
        self._sync_hsl_sliders()

    def _sync_hsl_sliders(self) -> None:
        adj = self._recipe.hsl.get(self._active_hsl_band, HSLBandAdjustment())
        prev_sync = self._syncing
        self._syncing = True
        try:
            self._hsl_hue.set_value(adj.hue)
            self._hsl_sat.set_value(adj.saturation)
            self._hsl_lum.set_value(adj.luminance)
        finally:
            self._syncing = prev_sync

    def _on_hsl_change(self, field: str, value: float, *, interactive: bool) -> None:
        band = self._active_hsl_band
        cur = self._recipe.hsl.get(band, HSLBandAdjustment())
        new_adj = cur.model_copy(update={field: value})
        new_hsl = {k: v.model_copy(deep=True) for k, v in self._recipe.hsl.items()}
        if new_adj.is_neutral():
            new_hsl.pop(band, None)
        else:
            new_hsl[band] = new_adj
        updated = self._recipe.model_copy(update={"hsl": new_hsl})
        self._emit_update(
            updated,
            interactive=interactive,
            label=f"HSL {band.title()} {field.title()}",
        )

    def _on_aspect_clicked(self, clicked_btn: QPushButton, ratio: float | None) -> None:
        for btn, _r in self._aspect_btns:
            btn.setChecked(btn is clicked_btn)
        self.crop_aspect_selected.emit(ratio)

    def _rotate_90(self, delta_deg: int) -> None:
        next_rot = (self._recipe.geometry.rotate_90 + delta_deg) % 360
        rot_val: Literal[0, 90, 180, 270] = (
            90 if next_rot == 90 else (180 if next_rot == 180 else (270 if next_rot == 270 else 0))
        )
        updated = self._recipe.model_copy(
            update={"geometry": self._recipe.geometry.model_copy(update={"rotate_90": rot_val})}
        )
        self._emit_update(updated, interactive=False, label=f"Rotate {delta_deg:+d}°")

    def _toggle_flip_h(self, checked: bool) -> None:
        updated = self._recipe.model_copy(
            update={"geometry": self._recipe.geometry.model_copy(update={"flip_h": checked})}
        )
        self._emit_update(updated, interactive=False, label="Flip Horizontal")

    def _toggle_flip_v(self, checked: bool) -> None:
        updated = self._recipe.model_copy(
            update={"geometry": self._recipe.geometry.model_copy(update={"flip_v": checked})}
        )
        self._emit_update(updated, interactive=False, label="Flip Vertical")

    # Section Resets
    def _reset_film_look(self) -> None:
        neutral = EditRecipe()
        updated = self._recipe.model_copy(
            update={
                "film_sim": neutral.film_sim,
                "white_balance": self._recipe.white_balance.model_copy(
                    update={"fuji_wb_r": 0, "fuji_wb_b": 0}
                ),
                "color": self._recipe.color.model_copy(update={"color_chrome": "off"}),
                "detail": self._recipe.detail.model_copy(
                    update={"grain_strength": 0.0, "grain_size": "fine"}
                ),
            }
        )
        self._emit_update(updated, interactive=False, label="Reset Film Look")

    def _reset_light(self) -> None:
        updated = self._recipe.model_copy(update={"light": EditRecipe().light})
        self._emit_update(updated, interactive=False, label="Reset Light & Tone")

    def _reset_color(self) -> None:
        updated = self._recipe.model_copy(
            update={
                "white_balance": self._recipe.white_balance.model_copy(
                    update={"temp_shift": 0.0, "tint": 0.0}
                ),
                "color": self._recipe.color.model_copy(update={"vibrance": 0.0, "saturation": 0.0}),
            }
        )
        self._emit_update(updated, interactive=False, label="Reset Color & WB")

    def _reset_tone_curve(self) -> None:
        updated = self._recipe.model_copy(update={"tone_curve": ToneCurveSettings()})
        self._emit_update(updated, interactive=False, label="Reset Tone Curve")

    def _reset_hsl_all(self) -> None:
        updated = self._recipe.model_copy(update={"hsl": {}})
        self._emit_update(updated, interactive=False, label="Reset HSL Mixer")

    def _reset_detail(self) -> None:
        updated = self._recipe.model_copy(
            update={
                "detail": self._recipe.detail.model_copy(
                    update={"clarity": 0.0, "sharpening": 0.0, "vignette": 0.0}
                )
            }
        )
        self._emit_update(updated, interactive=False, label="Reset Detail & Optics")

    def _reset_geometry(self) -> None:
        updated = self._recipe.model_copy(update={"geometry": EditRecipe().geometry})
        self._emit_update(updated, interactive=False, label="Reset Crop & Straighten")

    # Snapshots & Presets Actions
    def _on_snapshot_activated(self, item: QListWidgetItem) -> None:
        snap_id = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(snap_id, str):
            self.snapshot_restore_requested.emit(snap_id)

    def _restore_selected_snapshot(self) -> None:
        item = self._snapshot_list.currentItem()
        if item is not None:
            self._on_snapshot_activated(item)

    def _delete_selected_snapshot(self) -> None:
        item = self._snapshot_list.currentItem()
        if item is None:
            return
        snap_id = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(snap_id, str):
            self.snapshot_delete_requested.emit(snap_id)

    def _on_preset_activated(self, item: QListWidgetItem) -> None:
        pid = item.data(Qt.ItemDataRole.UserRole)
        match = next((p for p in self._presets if p.preset_id == pid), None)
        if match is not None:
            self.preset_apply_requested.emit(match)

    def _apply_selected_preset(self) -> None:
        item = self._preset_list.currentItem()
        if item is not None:
            self._on_preset_activated(item)

    def set_icon_placeholder(self) -> None:
        # Keeps QIcon imported cleanly if needed later
        _ = QIcon
