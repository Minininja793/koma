"""Bottom Filmstrip with quick photo switching, multi-select, Copy/Paste/Sync, and quick culling."""

from __future__ import annotations

from pathlib import Path

from PySide6.QtCore import QItemSelectionModel, QModelIndex, Qt, Signal
from PySide6.QtWidgets import (
    QAbstractItemView,
    QHBoxLayout,
    QLabel,
    QListView,
    QPushButton,
    QVBoxLayout,
    QWidget,
)

from koma.models.metadata import PhotoEntry
from koma.ui.grid_view import PhotoListModel, PhotoTileDelegate
from koma.ui.state import StudioController


class FilmstripWidget(QWidget):
    """Horizontal photo strip and batch-sync toolbar shown beneath Develop View."""

    copy_edits_requested = Signal()
    paste_edits_requested = Signal()
    sync_edits_requested = Signal()

    def __init__(
        self,
        controller: StudioController,
        model: PhotoListModel,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setObjectName("FilmstripContainer")
        self.setFixedHeight(148)

        self._controller = controller
        self._model = model
        self._syncing_selection = False

        root = QVBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)

        # Quick action strip
        bar = QWidget(self)
        bar.setObjectName("FilmstripBar")
        bar_layout = QHBoxLayout(bar)
        bar_layout.setContentsMargins(10, 4, 10, 4)
        bar_layout.setSpacing(6)

        self._info_label = QLabel("No photo selected", bar)
        self._info_label.setObjectName("MutedLabel")
        bar_layout.addWidget(self._info_label)

        bar_layout.addStretch(1)

        # Quick culling controls
        self._pick_btn = QPushButton("⚑ Pick (P)", bar)
        self._pick_btn.setObjectName("PillButton")
        self._pick_btn.setToolTip("Mark selected photo(s) as Pick (P)")
        self._pick_btn.clicked.connect(lambda: self._controller.set_flag("pick"))
        bar_layout.addWidget(self._pick_btn)

        self._reject_btn = QPushButton("✕ Reject (X)", bar)
        self._reject_btn.setObjectName("PillButton")
        self._reject_btn.setToolTip("Mark selected photo(s) as Reject (X)")
        self._reject_btn.clicked.connect(lambda: self._controller.set_flag("reject"))
        bar_layout.addWidget(self._reject_btn)

        self._copy_btn = QPushButton("Copy Edits...", bar)
        self._copy_btn.setToolTip("Copy selected adjustment groups from the active photo (Cmd+Shift+C)")
        self._copy_btn.clicked.connect(self.copy_edits_requested.emit)
        bar_layout.addWidget(self._copy_btn)

        self._paste_btn = QPushButton("Paste Edits", bar)
        self._paste_btn.setEnabled(False)
        self._paste_btn.setToolTip("Paste copied adjustments onto selected photo(s) (Cmd+Shift+V)")
        self._paste_btn.clicked.connect(self.paste_edits_requested.emit)
        bar_layout.addWidget(self._paste_btn)

        self._sync_btn = QPushButton("Sync Selected...", bar)
        self._sync_btn.setEnabled(False)
        self._sync_btn.setToolTip(
            "Batch-sync chosen edits from the active photo onto all selected photos in the filmstrip"
        )
        self._sync_btn.clicked.connect(self.sync_edits_requested.emit)
        bar_layout.addWidget(self._sync_btn)

        root.addWidget(bar)

        # Horizontal thumbnail list
        self.list_view = QListView(self)
        self.list_view.setModel(self._model)
        self.list_view.setItemDelegate(PhotoTileDelegate(compact=True, parent=self.list_view))
        self.list_view.setViewMode(QListView.ViewMode.IconMode)
        self.list_view.setFlow(QListView.Flow.LeftToRight)
        self.list_view.setWrapping(False)
        self.list_view.setUniformItemSizes(True)
        self.list_view.setMovement(QListView.Movement.Static)
        self.list_view.setSpacing(4)
        self.list_view.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.list_view.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAsNeeded)
        self.list_view.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
        self.list_view.clicked.connect(self._on_clicked)
        self.list_view.selectionModel().selectionChanged.connect(self._on_selection_changed)
        root.addWidget(self.list_view, 1)

        # Wire controller signals
        self._controller.active_photo_changed.connect(self._on_active_photo_changed)
        self._controller.selection_changed.connect(self._on_controller_selection_changed)
        self._controller.clipboard_changed.connect(self._paste_btn.setEnabled)

    def _on_active_photo_changed(self, entry: PhotoEntry | None) -> None:
        if entry is None:
            self._info_label.setText("No photo selected")
            return
        extra = f"  •  Paired: {entry.paired_companion}" if entry.paired_companion else ""
        self._info_label.setText(f"{entry.filename}{extra}")

        row = self._model.row_for_path(entry.path)
        if row < 0:
            return
        idx = self._model.index(row, 0)
        sel = self.list_view.selectionModel()
        if sel is None:
            return
        if not sel.isSelected(idx):
            self._syncing_selection = True
            try:
                sel.select(idx, QItemSelectionModel.SelectionFlag.ClearAndSelect)
                self.list_view.scrollTo(idx)
            finally:
                self._syncing_selection = False

    def _on_controller_selection_changed(self, paths: list[Path]) -> None:
        self._sync_btn.setEnabled(len(paths) >= 2)

    def _on_clicked(self, index: QModelIndex) -> None:
        entry = self._model.entry_at(index.row())
        if entry is not None:
            self._controller.set_active_photo(Path(entry.path))

    def _on_selection_changed(self) -> None:
        if self._syncing_selection:
            return
        sel = self.list_view.selectionModel()
        if sel is None:
            return
        paths: list[Path] = []
        for idx in sel.selectedIndexes():
            entry = self._model.entry_at(idx.row())
            if entry is not None:
                paths.append(Path(entry.path))
        self._controller.set_selection(paths)
        self._sync_btn.setEnabled(len(paths) >= 2)
