"""Dialogs for selective Copy/Sync, Save Preset, Create Snapshot, and Export."""

from __future__ import annotations

from collections.abc import Iterable
from pathlib import Path
from typing import Literal

from PySide6.QtCore import Qt, QThreadPool
from PySide6.QtWidgets import (
    QCheckBox,
    QComboBox,
    QDialog,
    QDialogButtonBox,
    QFileDialog,
    QFormLayout,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMessageBox,
    QProgressBar,
    QPushButton,
    QSlider,
    QSpinBox,
    QVBoxLayout,
    QWidget,
)

from koma.engine.color_space import OutputColorSpace
from koma.engine.exporter import ExportOptions, ExportResult
from koma.engine.lut import LutRegistry
from koma.models.recipe import EditRecipe
from koma.ui.utils import DEFAULT_COPY_CATEGORIES, RECIPE_CATEGORIES
from koma.ui.workers import ExportTask


class CopySyncDialog(QDialog):
    """Lightweight checklist dialog for choosing which EditRecipe categories to Copy or Sync."""

    def __init__(
        self,
        *,
        title: str = "Copy / Sync Edits",
        subtitle: str = "Choose which adjustment groups to include:",
        initial_categories: Iterable[str] | None = None,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setWindowTitle(title)
        self.setMinimumWidth(360)

        selected = (
            set(initial_categories)
            if initial_categories is not None
            else set(DEFAULT_COPY_CATEGORIES)
        )

        root = QVBoxLayout(self)
        root.setSpacing(10)

        intro = QLabel(subtitle, self)
        intro.setObjectName("MutedLabel")
        root.addWidget(intro)

        self._checks: dict[str, QCheckBox] = {}
        for key, label, _default in RECIPE_CATEGORIES:
            cb = QCheckBox(label, self)
            cb.setChecked(key in selected)
            self._checks[key] = cb
            root.addWidget(cb)

        quick_row = QHBoxLayout()
        all_btn = QPushButton("Select All", self)
        all_btn.clicked.connect(lambda: self._set_all(True))
        none_btn = QPushButton("Select None", self)
        none_btn.clicked.connect(lambda: self._set_all(False))
        quick_row.addWidget(all_btn)
        quick_row.addWidget(none_btn)
        quick_row.addStretch(1)
        root.addLayout(quick_row)

        buttons = QDialogButtonBox(
            QDialogButtonBox.StandardButton.Ok | QDialogButtonBox.StandardButton.Cancel,
            self,
        )
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)
        root.addWidget(buttons)

    def _set_all(self, checked: bool) -> None:
        for cb in self._checks.values():
            cb.setChecked(checked)

    def selected_categories(self) -> list[str]:
        return [key for key, cb in self._checks.items() if cb.isChecked()]


class SavePresetDialog(QDialog):
    """Prompts for a name and description when saving the current recipe as a reusable preset."""

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.setWindowTitle("Save Film Recipe Preset")
        self.setMinimumWidth(340)

        root = QVBoxLayout(self)
        form = QFormLayout()
        self._name_edit = QLineEdit(self)
        self._name_edit.setPlaceholderText("e.g., Kyoto Warm Classic Neg")
        self._desc_edit = QLineEdit(self)
        self._desc_edit.setPlaceholderText("Optional short notes about this look")
        form.addRow("Preset Name:", self._name_edit)
        form.addRow("Description:", self._desc_edit)
        root.addLayout(form)

        buttons = QDialogButtonBox(
            QDialogButtonBox.StandardButton.Save | QDialogButtonBox.StandardButton.Cancel,
            self,
        )
        buttons.accepted.connect(self._on_accept)
        buttons.rejected.connect(self.reject)
        root.addWidget(buttons)

    def _on_accept(self) -> None:
        if not self._name_edit.text().strip():
            self._name_edit.setFocus()
            return
        self.accept()

    def preset_name(self) -> str:
        return self._name_edit.text().strip()

    def preset_description(self) -> str:
        return self._desc_edit.text().strip()


class SnapshotDialog(QDialog):
    """Prompts for a snapshot name."""

    def __init__(self, default_name: str = "Snapshot", parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.setWindowTitle("Create Snapshot")
        self.setMinimumWidth(300)

        root = QVBoxLayout(self)
        form = QFormLayout()
        self._name_edit = QLineEdit(default_name, self)
        self._name_edit.selectAll()
        form.addRow("Snapshot Name:", self._name_edit)
        root.addLayout(form)

        buttons = QDialogButtonBox(
            QDialogButtonBox.StandardButton.Save | QDialogButtonBox.StandardButton.Cancel,
            self,
        )
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)
        root.addWidget(buttons)

    def snapshot_name(self) -> str:
        return self._name_edit.text().strip() or "Snapshot"


class ExportDialog(QDialog):
    """Full-resolution non-destructive Export dialog (JPEG / PNG / 16-bit TIFF + ICC & EXIF)."""

    def __init__(
        self,
        items: list[tuple[Path, EditRecipe]],
        *,
        default_output_dir: Path,
        lut_registry: LutRegistry | None = None,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setWindowTitle(f"Export Photos ({len(items)})")
        self.setMinimumWidth(460)

        self._items = list(items)
        self._lut_registry = lut_registry
        self._results: list[ExportResult] = []
        self._active_task: ExportTask | None = None

        root = QVBoxLayout(self)
        root.setSpacing(10)

        summary = QLabel(
            f"Exporting {len(items)} photo{'s' if len(items) != 1 else ''}. "
            "Original source files are never modified.",
            self,
        )
        summary.setObjectName("MutedLabel")
        root.addWidget(summary)

        form = QFormLayout()
        form.setSpacing(8)

        # Output folder row
        dir_row = QHBoxLayout()
        self._dir_edit = QLineEdit(str(default_output_dir), self)
        browse_btn = QPushButton("Browse...", self)
        browse_btn.clicked.connect(self._browse_dir)
        dir_row.addWidget(self._dir_edit, 1)
        dir_row.addWidget(browse_btn)
        form.addRow("Destination:", dir_row)

        self._suffix_edit = QLineEdit("_koma", self)
        self._suffix_edit.setPlaceholderText("e.g., _koma or leave empty")
        form.addRow("Filename Suffix:", self._suffix_edit)

        self._format_combo = QComboBox(self)
        self._format_combo.addItem("JPEG (.jpg)", "jpeg")
        self._format_combo.addItem("PNG (.png)", "png")
        self._format_combo.addItem("TIFF (.tiff)", "tiff")
        self._format_combo.currentIndexChanged.connect(self._sync_format_controls)
        form.addRow("Format:", self._format_combo)

        # JPEG quality
        qual_row = QHBoxLayout()
        self._quality_slider = QSlider(Qt.Orientation.Horizontal, self)
        self._quality_slider.setRange(50, 100)
        self._quality_slider.setValue(92)
        self._quality_label = QLabel("92", self)
        self._quality_label.setFixedWidth(28)
        self._quality_slider.valueChanged.connect(lambda v: self._quality_label.setText(str(v)))
        qual_row.addWidget(self._quality_slider, 1)
        qual_row.addWidget(self._quality_label)
        form.addRow("JPEG Quality:", qual_row)

        self._bit_depth_combo = QComboBox(self)
        self._bit_depth_combo.addItem("8-bit", 8)
        self._bit_depth_combo.addItem("16-bit (TIFF)", 16)
        form.addRow("Bit Depth:", self._bit_depth_combo)

        self._color_space_combo = QComboBox(self)
        self._color_space_combo.addItem("sRGB (Web / Universal)", "srgb")
        self._color_space_combo.addItem("Display P3 (Wide Gamut)", "display_p3")
        form.addRow("Color Profile:", self._color_space_combo)

        # Resize
        resize_row = QHBoxLayout()
        self._resize_combo = QComboBox(self)
        self._resize_combo.addItem("Original Size", 0)
        self._resize_combo.addItem("2048 px (Web)", 2048)
        self._resize_combo.addItem("3840 px (4K)", 3840)
        self._resize_combo.addItem("Custom...", -1)
        self._resize_combo.currentIndexChanged.connect(self._sync_resize_controls)
        self._custom_edge_spin = QSpinBox(self)
        self._custom_edge_spin.setRange(256, 16000)
        self._custom_edge_spin.setValue(2400)
        self._custom_edge_spin.setSuffix(" px")
        self._custom_edge_spin.setEnabled(False)
        resize_row.addWidget(self._resize_combo, 1)
        resize_row.addWidget(self._custom_edge_spin)
        form.addRow("Resize Long Edge:", resize_row)

        self._preserve_exif_cb = QCheckBox("Preserve EXIF metadata", self)
        self._preserve_exif_cb.setChecked(True)
        form.addRow("", self._preserve_exif_cb)

        self._overwrite_cb = QCheckBox("Overwrite existing exported files", self)
        self._overwrite_cb.setChecked(False)
        form.addRow("", self._overwrite_cb)

        root.addLayout(form)

        self._progress = QProgressBar(self)
        self._progress.setVisible(False)
        root.addWidget(self._progress)

        self._status_label = QLabel("", self)
        self._status_label.setObjectName("MutedLabel")
        root.addWidget(self._status_label)

        btn_row = QHBoxLayout()
        btn_row.addStretch(1)
        self._cancel_btn = QPushButton("Cancel", self)
        self._cancel_btn.clicked.connect(self.reject)
        self._export_btn = QPushButton("Export", self)
        self._export_btn.setObjectName("PrimaryButton")
        self._export_btn.clicked.connect(self._start_export)
        btn_row.addWidget(self._cancel_btn)
        btn_row.addWidget(self._export_btn)
        root.addLayout(btn_row)

        self._sync_format_controls()

    def _browse_dir(self) -> None:
        chosen = QFileDialog.getExistingDirectory(
            self,
            "Select Export Folder",
            self._dir_edit.text(),
        )
        if chosen:
            self._dir_edit.setText(chosen)

    def _sync_format_controls(self) -> None:
        fmt = str(self._format_combo.currentData())
        self._quality_slider.setEnabled(fmt == "jpeg")
        self._bit_depth_combo.setEnabled(fmt == "tiff")
        if fmt != "tiff":
            self._bit_depth_combo.setCurrentIndex(0)

    def _sync_resize_controls(self) -> None:
        val = int(self._resize_combo.currentData())
        self._custom_edge_spin.setEnabled(val == -1)

    def build_options(self) -> ExportOptions:
        fmt_raw = str(self._format_combo.currentData())
        fmt: Literal["jpeg", "png", "tiff"] = (
            "png" if fmt_raw == "png" else ("tiff" if fmt_raw == "tiff" else "jpeg")
        )
        bit_val = int(self._bit_depth_combo.currentData())
        bit_depth: Literal[8, 16] = 16 if (fmt == "tiff" and bit_val == 16) else 8
        cs_raw = str(self._color_space_combo.currentData())
        color_space: OutputColorSpace = "display_p3" if cs_raw == "display_p3" else "srgb"

        resize_val = int(self._resize_combo.currentData())
        if resize_val == -1:
            max_edge: int | None = int(self._custom_edge_spin.value())
        elif resize_val > 0:
            max_edge = resize_val
        else:
            max_edge = None

        return ExportOptions(
            format=fmt,
            quality=int(self._quality_slider.value()),
            bit_depth=bit_depth,
            color_space=color_space,
            max_long_edge=max_edge,
            preserve_exif=self._preserve_exif_cb.isChecked(),
            overwrite=self._overwrite_cb.isChecked(),
        )

    def _start_export(self) -> None:
        out_dir = Path(self._dir_edit.text().strip()).expanduser()
        if not str(out_dir):
            return
        options = self.build_options()
        ext_map = {"jpeg": ".jpg", "png": ".png", "tiff": ".tiff"}
        ext = ext_map[options.format]
        suffix = self._suffix_edit.text().strip()

        export_jobs: list[tuple[Path, Path, EditRecipe]] = []
        for src, recipe in self._items:
            dst = out_dir / f"{src.stem}{suffix}{ext}"
            export_jobs.append((src, dst, recipe))

        self._export_btn.setEnabled(False)
        self._cancel_btn.setEnabled(False)
        self._progress.setVisible(True)
        self._progress.setRange(0, len(export_jobs))
        self._progress.setValue(0)
        self._status_label.setText("Preparing export...")

        task = ExportTask(export_jobs, options, lut_registry=self._lut_registry)
        task.signals.progress.connect(self._on_progress)
        task.signals.finished.connect(self._on_finished)
        task.signals.failed.connect(self._on_failed)
        self._active_task = task
        QThreadPool.globalInstance().start(task)

    def _on_progress(self, idx: int, total: int, filename: str) -> None:
        self._progress.setValue(idx - 1)
        self._status_label.setText(f"Exporting {idx}/{total}: {filename}...")

    def _on_finished(self, results: list[ExportResult]) -> None:
        self._results = list(results)
        self._progress.setValue(len(results))
        self._status_label.setText(f"Exported {len(results)} file(s) successfully.")
        self._active_task = None
        self.accept()

    def _on_failed(self, error: str) -> None:
        self._active_task = None
        self._export_btn.setEnabled(True)
        self._cancel_btn.setEnabled(True)
        self._status_label.setText(f"Export failed: {error}")
        QMessageBox.warning(self, "Export Error", error)

    @property
    def results(self) -> list[ExportResult]:
        return list(self._results)
