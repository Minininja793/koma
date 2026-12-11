"""Koma MainWindow, keyboard shortcuts, and `koma` CLI entrypoint."""

from __future__ import annotations

import argparse
import sys
from collections.abc import Sequence
from pathlib import Path

from PySide6.QtCore import QEvent, QObject, Qt
from PySide6.QtGui import QCloseEvent, QKeyEvent, QKeySequence, QShortcut
from PySide6.QtWidgets import (
    QApplication,
    QFileDialog,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMainWindow,
    QMessageBox,
    QPushButton,
    QSpinBox,
    QStackedWidget,
    QStatusBar,
    QVBoxLayout,
    QWidget,
)

from koma.models.recipe import EditRecipe
from koma.ui.develop_view import DevelopView
from koma.ui.dialogs import CopySyncDialog, ExportDialog, SavePresetDialog, SnapshotDialog
from koma.ui.filmstrip import FilmstripWidget
from koma.ui.grid_view import GridView, PhotoListModel, ThumbnailManager
from koma.ui.state import StudioController
from koma.ui.utils import load_dark_studio_qss


class MainWindow(QMainWindow):
    """Top-level Koma Studio window hosting Grid View, Develop View, and Filmstrip."""

    def __init__(
        self,
        controller: StudioController | None = None,
        initial_folder: Path | None = None,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setWindowTitle("Koma — Fujifilm Photo Studio")
        self.resize(1380, 860)
        self.setMinimumSize(1020, 660)

        self.controller = controller or StudioController(parent=self)
        self.thumb_manager = ThumbnailManager(self.controller, parent=self)
        self.photo_model = PhotoListModel(self.thumb_manager, parent=self)

        self._build_ui()
        self._wire_signals()
        self._install_shortcuts()

        # Global event filter for press-and-hold `\` Before/After preview
        app = QApplication.instance()
        if app is not None:
            app.installEventFilter(self)

        if initial_folder is not None and initial_folder.is_dir():
            self.controller.open_folder(initial_folder)
        else:
            recents = self.controller.recent_folders()
            if recents:
                self.controller.open_folder(recents[0])

    def _build_ui(self) -> None:
        central = QWidget(self)
        self.setCentralWidget(central)
        root = QVBoxLayout(central)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)

        # Top Studio Header Bar
        header = QWidget(central)
        header.setObjectName("StudioHeader")
        hl = QHBoxLayout(header)
        hl.setContentsMargins(12, 8, 12, 8)
        hl.setSpacing(10)

        brand = QLabel("KOMA", header)
        brand.setObjectName("BrandTitle")
        hl.addWidget(brand)

        self._open_folder_btn = QPushButton("Open Folder", header)
        self._open_folder_btn.setToolTip("Open a photo folder (Cmd+O)")
        self._open_folder_btn.clicked.connect(self.open_folder_dialog)
        hl.addWidget(self._open_folder_btn)

        self._folder_label = QLabel("No folder opened", header)
        self._folder_label.setObjectName("MutedLabel")
        hl.addWidget(self._folder_label)

        hl.addStretch(1)

        # Grid / Develop Segmented Switcher
        self._grid_mode_btn = QPushButton("Grid (G)", header)
        self._grid_mode_btn.setObjectName("PillButton")
        self._grid_mode_btn.setCheckable(True)
        self._grid_mode_btn.setChecked(True)
        self._grid_mode_btn.clicked.connect(self.show_grid_view)
        hl.addWidget(self._grid_mode_btn)

        self._develop_mode_btn = QPushButton("Develop (D)", header)
        self._develop_mode_btn.setObjectName("PillButton")
        self._develop_mode_btn.setCheckable(True)
        self._develop_mode_btn.clicked.connect(self.show_develop_view)
        hl.addWidget(self._develop_mode_btn)

        hl.addStretch(1)

        # Undo / Redo / Export
        self._undo_btn = QPushButton("↶ Undo", header)
        self._undo_btn.setEnabled(False)
        self._undo_btn.setToolTip("Undo last edit (Cmd+Z)")
        self._undo_btn.clicked.connect(self.controller.undo)
        hl.addWidget(self._undo_btn)

        self._redo_btn = QPushButton("↷ Redo", header)
        self._redo_btn.setEnabled(False)
        self._redo_btn.setToolTip("Redo edit (Cmd+Shift+Z)")
        self._redo_btn.clicked.connect(self.controller.redo)
        hl.addWidget(self._redo_btn)

        self._export_btn = QPushButton("Export...", header)
        self._export_btn.setObjectName("PrimaryButton")
        self._export_btn.setToolTip("Export selected photo(s) to JPEG, PNG, or 16-bit TIFF (Cmd+E)")
        self._export_btn.clicked.connect(self.open_export_dialog)
        hl.addWidget(self._export_btn)

        root.addWidget(header)

        # Stacked Workspace Views (0 = Grid, 1 = Develop)
        self.stack = QStackedWidget(central)
        self.grid_view = GridView(self.controller, self.photo_model, self.stack)
        self.develop_view = DevelopView(self.controller, self.thumb_manager, self.stack)
        self.stack.addWidget(self.grid_view)
        self.stack.addWidget(self.develop_view)
        root.addWidget(self.stack, 1)

        # Persistent bottom Filmstrip (shown in Develop View)
        self.filmstrip = FilmstripWidget(self.controller, self.photo_model, central)
        self.filmstrip.setVisible(False)
        root.addWidget(self.filmstrip)

        # Status Bar
        status = QStatusBar(self)
        self.setStatusBar(status)
        status.showMessage("Ready — Open a photo folder to start editing")

    def _wire_signals(self) -> None:
        self.controller.folder_changed.connect(self._on_folder_changed)
        self.controller.photos_changed.connect(self.photo_model.set_entries)
        self.controller.undo_state_changed.connect(self._on_undo_state_changed)
        self.controller.status_message.connect(self._show_status)

        self.grid_view.open_folder_requested.connect(self.open_folder_dialog)
        self.grid_view.develop_requested.connect(lambda _p: self.show_develop_view())
        self.grid_view.save_preset_requested.connect(self.open_save_preset_dialog)

        self.develop_view.snapshot_create_requested.connect(self.open_snapshot_dialog)
        self.develop_view.preset_save_requested.connect(self.open_save_preset_dialog)

        self.filmstrip.copy_edits_requested.connect(self.open_copy_edits_dialog)
        self.filmstrip.paste_edits_requested.connect(self.controller.paste_edits)
        self.filmstrip.sync_edits_requested.connect(self.open_sync_edits_dialog)

    def _install_shortcuts(self) -> None:
        def _bind(seq: str, fn: object) -> None:
            sc = QShortcut(QKeySequence(seq), self)
            sc.setContext(Qt.ShortcutContext.WindowShortcut)
            sc.activated.connect(fn)  # type: ignore[arg-type]

        _bind("G", self._guarded(self.show_grid_view))
        _bind("D", self._guarded(self.show_develop_view))
        _bind("P", self._guarded(lambda: self.controller.set_flag("pick")))
        _bind("X", self._guarded(lambda: self.controller.set_flag("reject")))
        _bind("U", self._guarded(lambda: self.controller.set_flag("unflagged")))
        _bind("J", self._guarded(self.develop_view.toggle_clipping))
        _bind("C", self._guarded(self._toggle_crop_shortcut))
        _bind("Z", self._guarded(self._toggle_zoom_shortcut))
        _bind("Shift+\\", self._guarded(self.develop_view.toggle_split_view))
        _bind("Left", self._guarded(lambda: self.controller.select_adjacent(-1)))
        _bind("Right", self._guarded(lambda: self.controller.select_adjacent(1)))

        for digit in range(6):
            _bind(str(digit), self._guarded(lambda r=digit: self.controller.set_rating(r)))

        _bind("Ctrl+Z", self.controller.undo)
        _bind("Ctrl+Shift+Z", self.controller.redo)
        _bind("Ctrl+O", self.open_folder_dialog)
        _bind("Ctrl+E", self.open_export_dialog)
        _bind("Ctrl+Shift+C", self.open_copy_edits_dialog)
        _bind("Ctrl+Shift+V", self.controller.paste_edits)

    def _is_text_input_focused(self) -> bool:
        w = QApplication.focusWidget()
        return isinstance(w, (QLineEdit, QSpinBox))

    def _guarded(self, fn: object) -> object:
        def _wrapper() -> None:
            if not self._is_text_input_focused():
                fn()  # type: ignore[operator]

        return _wrapper

    def eventFilter(self, watched: QObject, event: QEvent) -> bool:
        # Hold `\` in Develop View to flash Before image; release restores After
        if (
            event.type() in (QEvent.Type.KeyPress, QEvent.Type.KeyRelease)
            and isinstance(event, QKeyEvent)
            and event.key() == Qt.Key.Key_Backslash
            and not event.isAutoRepeat()
            and not (event.modifiers() & Qt.KeyboardModifier.ShiftModifier)
            and not self._is_text_input_focused()
            and self.is_develop_view()
        ):
            self.develop_view.set_hold_before(event.type() == QEvent.Type.KeyPress)
            return True
        return super().eventFilter(watched, event)

    # ------------------------------------------------------------------
    # View Switching
    # ------------------------------------------------------------------
    def is_develop_view(self) -> bool:
        return self.stack.currentWidget() is self.develop_view

    def show_grid_view(self) -> None:
        self.stack.setCurrentWidget(self.grid_view)
        self.filmstrip.setVisible(False)
        self._grid_mode_btn.setChecked(True)
        self._develop_mode_btn.setChecked(False)

    def show_develop_view(self) -> None:
        if self.controller.active_entry is None and self.controller.filtered_entries:
            self.controller.set_active_photo(Path(self.controller.filtered_entries[0].path))
        self.stack.setCurrentWidget(self.develop_view)
        self.filmstrip.setVisible(True)
        self._grid_mode_btn.setChecked(False)
        self._develop_mode_btn.setChecked(True)

    def _toggle_crop_shortcut(self) -> None:
        if not self.is_develop_view():
            self.show_develop_view()
        self.develop_view.toggle_crop_mode()

    def _toggle_zoom_shortcut(self) -> None:
        if self.is_develop_view():
            self.develop_view.toggle_zoom_100()

    # ------------------------------------------------------------------
    # Dialog Actions
    # ------------------------------------------------------------------
    def open_folder_dialog(self) -> None:
        start_dir = (
            str(self.controller.current_folder)
            if self.controller.current_folder is not None
            else str(Path.cwd())
        )
        chosen = QFileDialog.getExistingDirectory(self, "Open Photo Folder", start_dir)
        if chosen:
            try:
                self.controller.open_folder(chosen)
            except Exception as exc:
                QMessageBox.warning(self, "Could Not Open Folder", str(exc))

    def open_copy_edits_dialog(self) -> None:
        if self.controller.active_entry is None:
            return
        dlg = CopySyncDialog(
            title=f"Copy Edits — {self.controller.active_entry.filename}",
            subtitle="Choose which adjustment groups to copy (Crop is unchecked by default):",
            parent=self,
        )
        if dlg.exec():
            cats = dlg.selected_categories()
            if cats:
                self.controller.copy_edits(cats)

    def open_sync_edits_dialog(self) -> None:
        if self.controller.active_entry is None:
            return
        targets = [
            p for p in self.controller.selected_paths if p != self.controller.active_path
        ]
        if not targets:
            self._show_status("Select 2 or more photos in the Grid or Filmstrip to Sync")
            return
        dlg = CopySyncDialog(
            title=f"Sync Edits to {len(targets)} Photo(s)",
            subtitle=f"Sync selected groups from {self.controller.active_entry.filename} onto {len(targets)} photo(s):",
            parent=self,
        )
        if dlg.exec():
            cats = dlg.selected_categories()
            if cats:
                self.controller.sync_recipe_to_photos(
                    source_recipe=self.controller.active_recipe,
                    targets=targets,
                    categories=cats,
                    label="Batch Sync Edits",
                )

    def open_save_preset_dialog(self) -> None:
        if self.controller.active_entry is None:
            return
        dlg = SavePresetDialog(self)
        if dlg.exec():
            self.controller.save_current_as_preset(
                name=dlg.preset_name(),
                description=dlg.preset_description(),
            )

    def open_snapshot_dialog(self) -> None:
        if self.controller.active_entry is None:
            return
        count = len(self.controller.active_sidecar.snapshots) if self.controller.active_sidecar else 0
        dlg = SnapshotDialog(default_name=f"Look {count + 1}", parent=self)
        if dlg.exec():
            self.controller.create_snapshot(dlg.snapshot_name())

    def open_export_dialog(self) -> None:
        self.controller.flush_autosave()
        targets = self.controller.selected_paths or (
            [self.controller.active_path] if self.controller.active_path is not None else []
        )
        if not targets:
            self._show_status("Select at least one photo to export")
            return

        export_items: list[tuple[Path, EditRecipe]] = []
        for path in targets:
            if path == self.controller.active_path:
                recipe = self.controller.active_recipe
            else:
                recipe = self.controller.sidecar_store.load_sidecar(path).active_recipe
            export_items.append((path, recipe))

        project_exports = Path(__file__).resolve().parents[3] / "exports"
        default_dir = (
            project_exports
            if project_exports.is_dir()
            else (self.controller.current_folder / "exports" if self.controller.current_folder else Path.cwd() / "exports")
        )
        dlg = ExportDialog(
            export_items,
            default_output_dir=default_dir,
            lut_registry=self.controller.lut_registry,
            parent=self,
        )
        if dlg.exec() and dlg.results:
            self._show_status(f"Exported {len(dlg.results)} photo(s) to {Path(dlg.results[0].output_path).parent}")

    # ------------------------------------------------------------------
    # Status & Cleanup
    # ------------------------------------------------------------------
    def _on_folder_changed(self, folder_path: str) -> None:
        p = Path(folder_path)
        self._folder_label.setText(str(p))
        self.setWindowTitle(f"Koma — {p.name}")

    def _on_undo_state_changed(
        self,
        can_undo: bool,
        undo_label: str,
        can_redo: bool,
        redo_label: str,
    ) -> None:
        self._undo_btn.setEnabled(can_undo)
        self._redo_btn.setEnabled(can_redo)
        self._undo_btn.setToolTip(f"Undo: {undo_label} (Cmd+Z)" if can_undo else "Nothing to undo")
        self._redo_btn.setToolTip(f"Redo: {redo_label} (Cmd+Shift+Z)" if can_redo else "Nothing to redo")

    def _show_status(self, message: str) -> None:
        self.statusBar().showMessage(message, 6000)

    def closeEvent(self, event: QCloseEvent) -> None:
        self.controller.flush_autosave()
        super().closeEvent(event)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="koma",
        description="Koma — Lightweight Fujifilm-first desktop photo studio",
    )
    parser.add_argument(
        "folder",
        nargs="?",
        default=None,
        help="Optional photo folder to open immediately on launch",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    app = QApplication.instance() or QApplication(sys.argv)
    assert isinstance(app, QApplication)
    app.setApplicationName("Koma")
    app.setOrganizationName("Koma")

    qss = load_dark_studio_qss()
    if qss:
        app.setStyleSheet(qss)

    initial_folder = Path(args.folder).expanduser().resolve() if args.folder else None
    window = MainWindow(initial_folder=initial_folder)
    window.show()
    return int(app.exec())


if __name__ == "__main__":
    raise SystemExit(main())
