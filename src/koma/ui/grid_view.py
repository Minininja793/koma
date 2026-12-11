"""Virtualized Grid View, shared PhotoListModel, ThumbnailManager, and custom tile delegate."""

from __future__ import annotations

from pathlib import Path
from typing import Literal

from PySide6.QtCore import (
    QAbstractListModel,
    QItemSelectionModel,
    QModelIndex,
    QObject,
    QPersistentModelIndex,
    QRect,
    QSize,
    Qt,
    QThreadPool,
    Signal,
)
from PySide6.QtGui import QColor, QFont, QImage, QPainter, QPen, QPixmap
from PySide6.QtWidgets import (
    QAbstractItemView,
    QComboBox,
    QFrame,
    QHBoxLayout,
    QLabel,
    QListView,
    QListWidget,
    QListWidgetItem,
    QPushButton,
    QStyle,
    QStyledItemDelegate,
    QStyleOptionViewItem,
    QVBoxLayout,
    QWidget,
)

from koma.models.metadata import PhotoEntry
from koma.models.recipe import RecipePreset
from koma.ui.state import StudioController
from koma.ui.workers import ThumbnailTask

ENTRY_ROLE = Qt.ItemDataRole.UserRole + 1
PIXMAP_ROLE = Qt.ItemDataRole.UserRole + 2
_INVALID_INDEX = QModelIndex()


class ThumbnailManager(QObject):
    """Coordinates cached & background-rendered thumbnails shared by Grid View and Filmstrip."""

    thumbnail_ready = Signal(str)  # photo_path

    def __init__(self, controller: StudioController, parent: QObject | None = None) -> None:
        super().__init__(parent)
        self._controller = controller
        self._pixmaps: dict[str, QPixmap] = {}
        self._in_flight: set[str] = set()
        self._pool = QThreadPool(self)
        self._pool.setMaxThreadCount(3)

        self._controller.thumbnail_invalidated.connect(self.invalidate)

    def get_pixmap(self, entry: PhotoEntry) -> QPixmap | None:
        pix = self._pixmaps.get(entry.path)
        if pix is not None:
            return pix
        self._request_thumbnail(entry)
        return None

    def update_from_rendered_image(self, photo_path: str, qimg: QImage) -> None:
        """Immediately update in-memory thumbnail after a Develop render without re-decoding."""
        pix = QPixmap.fromImage(qimg).scaled(
            QSize(384, 384),
            Qt.AspectRatioMode.KeepAspectRatio,
            Qt.TransformationMode.SmoothTransformation,
        )
        self._pixmaps[photo_path] = pix
        self.thumbnail_ready.emit(photo_path)

    def invalidate(self, photo_path: str) -> None:
        self._pixmaps.pop(photo_path, None)
        entry = self._controller.entry_for_path(photo_path)
        if entry is not None:
            self._in_flight.discard(photo_path)
            self._request_thumbnail(entry)

    def clear(self) -> None:
        self._pixmaps.clear()
        self._in_flight.clear()

    def _request_thumbnail(self, entry: PhotoEntry) -> None:
        if entry.path in self._in_flight:
            return
        self._in_flight.add(entry.path)

        recipe = None
        if entry.is_edited:
            try:
                sc = self._controller.sidecar_store.load_sidecar(entry.path)
                if not sc.active_recipe.is_neutral():
                    recipe = sc.active_recipe
            except Exception:
                recipe = None

        task = ThumbnailTask(
            photo_path=Path(entry.path),
            thumb_cache=self._controller.thumb_cache,
            backend=self._controller.backend,
            recipe=recipe,
            long_edge=384,
            color_space=self._controller.output_color_space,
        )
        task.signals.finished.connect(self._on_finished)
        task.signals.failed.connect(self._on_failed)
        self._pool.start(task)

    def _on_finished(self, photo_path: str, _recipe_hash: str, qimg: QImage) -> None:
        self._in_flight.discard(photo_path)
        if not qimg.isNull():
            self._pixmaps[photo_path] = QPixmap.fromImage(qimg)
            self.thumbnail_ready.emit(photo_path)

    def _on_failed(self, photo_path: str, _err: str) -> None:
        self._in_flight.discard(photo_path)


class PhotoListModel(QAbstractListModel):
    """Virtualized Qt list model backing both Grid View and Filmstrip."""

    def __init__(
        self,
        thumb_manager: ThumbnailManager,
        parent: QObject | None = None,
    ) -> None:
        super().__init__(parent)
        self._thumb_manager = thumb_manager
        self._entries: list[PhotoEntry] = []
        self._path_to_row: dict[str, int] = {}
        self._thumb_manager.thumbnail_ready.connect(self._on_thumb_ready)

    def set_entries(self, entries: list[PhotoEntry]) -> None:
        self.beginResetModel()
        self._entries = list(entries)
        self._path_to_row = {e.path: idx for idx, e in enumerate(self._entries)}
        self.endResetModel()

    def entry_at(self, row: int) -> PhotoEntry | None:
        if 0 <= row < len(self._entries):
            return self._entries[row]
        return None

    def row_for_path(self, photo_path: str) -> int:
        return self._path_to_row.get(photo_path, -1)

    def rowCount(self, parent: QModelIndex | QPersistentModelIndex = _INVALID_INDEX) -> int:
        if parent.isValid():
            return 0
        return len(self._entries)

    def data(
        self,
        index: QModelIndex | QPersistentModelIndex,
        role: int = Qt.ItemDataRole.DisplayRole,
    ) -> object:
        if not index.isValid() or not (0 <= index.row() < len(self._entries)):
            return None
        entry = self._entries[index.row()]
        if role == Qt.ItemDataRole.DisplayRole:
            return entry.filename
        if role == ENTRY_ROLE:
            return entry
        if role == PIXMAP_ROLE:
            return self._thumb_manager.get_pixmap(entry)
        return None

    def _on_thumb_ready(self, photo_path: str) -> None:
        row = self._path_to_row.get(photo_path)
        if row is not None:
            idx = self.index(row, 0)
            self.dataChanged.emit(idx, idx, [PIXMAP_ROLE])


class PhotoTileDelegate(QStyledItemDelegate):
    """Custom studio tile renderer for both Grid View (large) and Filmstrip (compact)."""

    def __init__(self, *, compact: bool = False, parent: QObject | None = None) -> None:
        super().__init__(parent)
        self._compact = compact
        self._tile_size = QSize(124, 98) if compact else QSize(212, 188)

    def sizeHint(
        self,
        option: QStyleOptionViewItem,
        index: QModelIndex | QPersistentModelIndex,
    ) -> QSize:
        del option, index
        return self._tile_size

    def paint(
        self,
        painter: QPainter,
        option: QStyleOptionViewItem,
        index: QModelIndex | QPersistentModelIndex,
    ) -> None:
        entry = index.data(ENTRY_ROLE)
        if not isinstance(entry, PhotoEntry):
            return
        pix = index.data(PIXMAP_ROLE)
        is_selected = bool(option.state & QStyle.StateFlag.State_Selected)

        painter.save()
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)
        painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform, True)

        outer = option.rect.adjusted(4, 4, -4, -4)
        bg = QColor("#29332E") if is_selected else QColor("#232323")
        border = QColor("#2E9E6F") if is_selected else QColor("#323232")
        painter.setBrush(bg)
        painter.setPen(QPen(border, 2.0 if is_selected else 1.0))
        painter.drawRoundedRect(outer, 6.0, 6.0)

        footer_h = 22 if self._compact else 38
        img_box = outer.adjusted(6, 6, -6, -footer_h)
        painter.fillRect(img_box, QColor("#161616"))

        if isinstance(pix, QPixmap) and not pix.isNull():
            scaled = pix.scaled(
                img_box.size(),
                Qt.AspectRatioMode.KeepAspectRatio,
                Qt.TransformationMode.SmoothTransformation,
            )
            tx = img_box.x() + (img_box.width() - scaled.width()) // 2
            ty = img_box.y() + (img_box.height() - scaled.height()) // 2
            if entry.flag == "reject":
                painter.setOpacity(0.45)
            painter.drawPixmap(tx, ty, scaled)
            painter.setOpacity(1.0)
        else:
            painter.setPen(QColor("#5E5E5E"))
            painter.drawText(img_box, Qt.AlignmentFlag.AlignCenter, "...")

        # Top-left format / companion pill
        badge_font = QFont(painter.font())
        badge_font.setPointSize(8 if self._compact else 9)
        badge_font.setBold(True)
        painter.setFont(badge_font)

        if entry.paired_companion:
            fmt_text = "RAW+JPG" if entry.file_type == "raw" else "JPG+RAW"
            pill_bg = QColor(32, 74, 57, 220) if entry.file_type == "raw" else QColor(45, 58, 74, 215)
        else:
            fmt_text = entry.extension.lstrip(".").upper()
            pill_bg = QColor(28, 28, 28, 205)

        fm = painter.fontMetrics()
        pill_w = fm.horizontalAdvance(fmt_text) + 10
        pill_rect = QRect(img_box.left() + 4, img_box.top() + 4, pill_w, 16)
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(pill_bg)
        painter.drawRoundedRect(pill_rect, 4.0, 4.0)
        painter.setPen(QColor("#E8E8E8"))
        painter.drawText(pill_rect, Qt.AlignmentFlag.AlignCenter, fmt_text)

        # Top-right status indicators (Flag / Edited / Pending Proposal)
        rx = img_box.right() - 4
        ry = img_box.top() + 4

        if entry.pending_proposal_count > 0:
            prop_text = f"AI {entry.pending_proposal_count}"
            pw = fm.horizontalAdvance(prop_text) + 10
            prect = QRect(rx - pw, ry, pw, 16)
            painter.setBrush(QColor("#D99B26"))
            painter.setPen(Qt.PenStyle.NoPen)
            painter.drawRoundedRect(prect, 4.0, 4.0)
            painter.setPen(QColor("#1A1A1A"))
            painter.drawText(prect, Qt.AlignmentFlag.AlignCenter, prop_text)
            rx -= pw + 4

        if entry.flag == "pick":
            frect = QRect(rx - 16, ry, 16, 16)
            painter.setBrush(QColor("#2E9E6F"))
            painter.setPen(Qt.PenStyle.NoPen)
            painter.drawRoundedRect(frect, 4.0, 4.0)
            painter.setPen(QColor("#FFFFFF"))
            painter.drawText(frect, Qt.AlignmentFlag.AlignCenter, "⚑")
            rx -= 20
        elif entry.flag == "reject":
            frect = QRect(rx - 16, ry, 16, 16)
            painter.setBrush(QColor("#9E3838"))
            painter.setPen(Qt.PenStyle.NoPen)
            painter.drawRoundedRect(frect, 4.0, 4.0)
            painter.setPen(QColor("#FFFFFF"))
            painter.drawText(frect, Qt.AlignmentFlag.AlignCenter, "✕")
            rx -= 20

        if entry.is_edited:
            dot_rect = QRect(rx - 10, ry + 3, 10, 10)
            painter.setBrush(QColor("#3CC48B"))
            painter.setPen(QPen(QColor("#161616"), 1.0))
            painter.drawEllipse(dot_rect)

        # Footer: filename + stars
        text_font = QFont(painter.font())
        text_font.setBold(False)
        text_font.setPointSize(9 if self._compact else 10)
        painter.setFont(text_font)

        if self._compact:
            footer = QRect(outer.left() + 6, img_box.bottom() + 2, outer.width() - 12, 18)
            stars = "★" * entry.rating
            painter.setPen(QColor("#D8D8D8"))
            elided = painter.fontMetrics().elidedText(
                entry.filename,
                Qt.TextElideMode.ElideMiddle,
                footer.width() - (38 if stars else 0),
            )
            painter.drawText(footer, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, elided)
            if stars:
                painter.setPen(QColor("#E3AE42"))
                painter.drawText(footer, Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter, stars)
        else:
            name_rect = QRect(outer.left() + 8, img_box.bottom() + 4, outer.width() - 16, 16)
            painter.setPen(QColor("#E2E2E2"))
            elided = painter.fontMetrics().elidedText(
                entry.filename,
                Qt.TextElideMode.ElideMiddle,
                name_rect.width(),
            )
            painter.drawText(name_rect, Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter, elided)

            star_rect = QRect(outer.left() + 8, name_rect.bottom() + 1, outer.width() - 16, 15)
            filled = "★" * entry.rating
            empty = "☆" * (5 - entry.rating)
            painter.setPen(QColor("#E3AE42") if entry.rating > 0 else QColor("#555555"))
            painter.drawText(
                star_rect,
                Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
                filled + empty,
            )

        painter.restore()


class GridView(QWidget):
    """Folder browser with left Folders/Presets sidebar, top filter bar, and virtualized grid."""

    open_folder_requested = Signal()
    develop_requested = Signal(str)  # photo_path
    save_preset_requested = Signal()

    def __init__(
        self,
        controller: StudioController,
        model: PhotoListModel,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self._controller = controller
        self._model = model
        self._syncing_selection = False
        self._presets: list[RecipePreset] = []

        root = QHBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)

        self._build_left_sidebar(root)

        center = QWidget(self)
        center_layout = QVBoxLayout(center)
        center_layout.setContentsMargins(0, 0, 0, 0)
        center_layout.setSpacing(0)
        self._build_filter_bar(center_layout)
        self._build_grid_list(center_layout)
        root.addWidget(center, 1)

        # Wire controller signals
        self._controller.folder_changed.connect(self._on_folder_changed)
        self._controller.photos_changed.connect(self._on_photos_changed)
        self._controller.active_photo_changed.connect(self._on_active_photo_changed)
        self._controller.presets_changed.connect(self._on_presets_changed)

        self._refresh_recent_folders()
        self._on_presets_changed(self._controller.list_presets())

    def _build_left_sidebar(self, root_layout: QHBoxLayout) -> None:
        sidebar = QWidget(self)
        sidebar.setObjectName("LeftBrowserPanel")
        sidebar.setFixedWidth(232)

        layout = QVBoxLayout(sidebar)
        layout.setContentsMargins(10, 10, 10, 10)
        layout.setSpacing(8)

        folders_heading = QLabel("FOLDERS", sidebar)
        folders_heading.setObjectName("SectionHeading")
        layout.addWidget(folders_heading)

        open_btn = QPushButton("Open Folder...", sidebar)
        open_btn.setObjectName("PrimaryButton")
        open_btn.setToolTip("Open any folder of RAW or JPEG photos without importing (Cmd+O)")
        open_btn.clicked.connect(self.open_folder_requested.emit)
        layout.addWidget(open_btn)

        self._recent_list = QListWidget(sidebar)
        self._recent_list.setObjectName("SidebarList")
        self._recent_list.setMaximumHeight(180)
        self._recent_list.itemClicked.connect(self._on_recent_clicked)
        layout.addWidget(self._recent_list)

        sep = QFrame(sidebar)
        sep.setFrameShape(QFrame.Shape.HLine)
        sep.setStyleSheet("color: #333333;")
        layout.addWidget(sep)

        presets_header = QHBoxLayout()
        presets_heading = QLabel("RECIPES & PRESETS", sidebar)
        presets_heading.setObjectName("SectionHeading")
        save_btn = QPushButton("+ Save", sidebar)
        save_btn.setToolTip("Save the active photo's edits as a reusable Fujifilm recipe preset")
        save_btn.clicked.connect(self.save_preset_requested.emit)
        presets_header.addWidget(presets_heading)
        presets_header.addStretch(1)
        presets_header.addWidget(save_btn)
        layout.addLayout(presets_header)

        self._preset_list = QListWidget(sidebar)
        self._preset_list.setObjectName("SidebarList")
        self._preset_list.itemDoubleClicked.connect(self._apply_selected_preset)
        layout.addWidget(self._preset_list, 1)

        preset_btns = QHBoxLayout()
        apply_btn = QPushButton("Apply", sidebar)
        apply_btn.setToolTip("Apply the selected preset to all selected photos")
        apply_btn.clicked.connect(self._apply_selected_preset)
        del_btn = QPushButton("Delete", sidebar)
        del_btn.clicked.connect(self._delete_selected_preset)
        preset_btns.addWidget(apply_btn, 1)
        preset_btns.addWidget(del_btn)
        layout.addLayout(preset_btns)

        root_layout.addWidget(sidebar)

    def _build_filter_bar(self, parent_layout: QVBoxLayout) -> None:
        bar = QWidget(self)
        bar.setObjectName("TopFilterBar")
        layout = QHBoxLayout(bar)
        layout.setContentsMargins(10, 7, 10, 7)
        layout.setSpacing(8)

        layout.addWidget(QLabel("Rating:", bar))
        self._rating_combo = QComboBox(bar)
        self._rating_combo.addItem("All", 0)
        for stars in range(1, 6):
            self._rating_combo.addItem(f"{stars}★+", stars)
        self._rating_combo.currentIndexChanged.connect(self._on_filter_ui_changed)
        layout.addWidget(self._rating_combo)

        layout.addWidget(QLabel("Flag:", bar))
        self._flag_combo = QComboBox(bar)
        self._flag_combo.addItem("All", "all")
        self._flag_combo.addItem("Picked", "pick")
        self._flag_combo.addItem("Rejected", "reject")
        self._flag_combo.addItem("Unflagged", "unflagged")
        self._flag_combo.currentIndexChanged.connect(self._on_filter_ui_changed)
        layout.addWidget(self._flag_combo)

        layout.addWidget(QLabel("Type:", bar))
        self._type_combo = QComboBox(bar)
        self._type_combo.addItem("All", "all")
        self._type_combo.addItem("RAW Only", "raw")
        self._type_combo.addItem("JPEG / Raster", "raster")
        self._type_combo.currentIndexChanged.connect(self._on_filter_ui_changed)
        layout.addWidget(self._type_combo)

        self._stack_btn = QPushButton("Stack RAW+JPG", bar)
        self._stack_btn.setObjectName("PillButton")
        self._stack_btn.setCheckable(True)
        self._stack_btn.setToolTip(
            "Group paired RAW + SOOC JPEG files into a single RAW tile (uncheck to view both side-by-side)"
        )
        self._stack_btn.toggled.connect(self._on_filter_ui_changed)
        layout.addWidget(self._stack_btn)

        self._proposal_btn = QPushButton("Has Proposal", bar)
        self._proposal_btn.setObjectName("PillButton")
        self._proposal_btn.setCheckable(True)
        self._proposal_btn.setToolTip("Show only photos with pending AI agent edit proposals")
        self._proposal_btn.toggled.connect(self._on_filter_ui_changed)
        layout.addWidget(self._proposal_btn)

        layout.addStretch(1)

        layout.addWidget(QLabel("Sort:", bar))
        self._sort_combo = QComboBox(bar)
        self._sort_combo.addItem("Name", "name")
        self._sort_combo.addItem("Date", "mtime")
        self._sort_combo.addItem("Rating", "rating")
        self._sort_combo.currentIndexChanged.connect(self._on_filter_ui_changed)
        layout.addWidget(self._sort_combo)

        self._sort_dir_btn = QPushButton("↑", bar)
        self._sort_dir_btn.setCheckable(True)
        self._sort_dir_btn.setFixedWidth(28)
        self._sort_dir_btn.setToolTip("Toggle ascending / descending sort order")
        self._sort_dir_btn.toggled.connect(self._on_sort_dir_toggled)
        layout.addWidget(self._sort_dir_btn)

        self._count_badge = QLabel("0 photos", bar)
        self._count_badge.setObjectName("BadgePill")
        layout.addWidget(self._count_badge)

        parent_layout.addWidget(bar)

    def _build_grid_list(self, parent_layout: QVBoxLayout) -> None:
        self.list_view = QListView(self)
        self.list_view.setModel(self._model)
        self.list_view.setItemDelegate(PhotoTileDelegate(compact=False, parent=self.list_view))
        self.list_view.setViewMode(QListView.ViewMode.IconMode)
        self.list_view.setResizeMode(QListView.ResizeMode.Adjust)
        self.list_view.setLayoutMode(QListView.LayoutMode.Batched)
        self.list_view.setBatchSize(24)
        self.list_view.setUniformItemSizes(True)
        self.list_view.setMovement(QListView.Movement.Static)
        self.list_view.setSpacing(8)
        self.list_view.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
        self.list_view.doubleClicked.connect(self._on_item_double_clicked)
        self.list_view.selectionModel().selectionChanged.connect(self._on_selection_changed)
        parent_layout.addWidget(self.list_view, 1)

    # ------------------------------------------------------------------
    # Slots & Synchronization
    # ------------------------------------------------------------------
    def _refresh_recent_folders(self) -> None:
        self._recent_list.clear()
        for folder_str in self._controller.recent_folders():
            p = Path(folder_str)
            item = QListWidgetItem(p.name or folder_str)
            item.setData(Qt.ItemDataRole.UserRole, folder_str)
            item.setToolTip(folder_str)
            self._recent_list.addItem(item)

    def _on_folder_changed(self, _folder_path: str) -> None:
        self._refresh_recent_folders()

    def _on_recent_clicked(self, item: QListWidgetItem) -> None:
        path = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(path, str) and Path(path).is_dir():
            self._controller.open_folder(path)

    def _on_sort_dir_toggled(self, desc: bool) -> None:
        self._sort_dir_btn.setText("↓" if desc else "↑")
        self._on_filter_ui_changed()

    def _on_filter_ui_changed(self) -> None:
        flag_val = str(self._flag_combo.currentData())
        flag_filter: Literal["all", "pick", "reject", "unflagged"] = (
            flag_val if flag_val in ("pick", "reject", "unflagged") else "all"  # type: ignore[assignment]
        )
        type_val = str(self._type_combo.currentData())
        file_type: Literal["all", "raw", "raster"] = (
            type_val if type_val in ("raw", "raster") else "all"  # type: ignore[assignment]
        )
        sort_val = str(self._sort_combo.currentData())
        sort_by: Literal["name", "mtime", "rating"] = (
            sort_val if sort_val in ("mtime", "rating") else "name"  # type: ignore[assignment]
        )

        self._controller.set_filters(
            min_rating=int(self._rating_combo.currentData()),
            flag_filter=flag_filter,
            file_type_filter=file_type,
            sort_by=sort_by,
            sort_desc=self._sort_dir_btn.isChecked(),
            stack_raw_jpeg=self._stack_btn.isChecked(),
            proposal_only=self._proposal_btn.isChecked(),
        )

    def _on_photos_changed(self, entries: list[PhotoEntry]) -> None:
        total = len(self._controller.all_entries)
        shown = len(entries)
        if shown == total:
            self._count_badge.setText(f"{shown} photo{'s' if shown != 1 else ''}")
        else:
            self._count_badge.setText(f"{shown} / {total} photos")

    def _on_active_photo_changed(self, entry: PhotoEntry | None) -> None:
        if entry is None:
            return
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

    def _on_selection_changed(self) -> None:
        if self._syncing_selection:
            return
        sel = self.list_view.selectionModel()
        if sel is None:
            return
        indexes = sel.selectedIndexes()
        paths: list[Path] = []
        for idx in indexes:
            entry = self._model.entry_at(idx.row())
            if entry is not None:
                paths.append(Path(entry.path))
        self._controller.set_selection(paths)
        if paths and (self._controller.active_path is None or self._controller.active_path not in paths):
            self._controller.set_active_photo(paths[0])

    def _on_item_double_clicked(self, index: QModelIndex) -> None:
        entry = self._model.entry_at(index.row())
        if entry is not None:
            self._controller.set_active_photo(Path(entry.path))
            self.develop_requested.emit(entry.path)

    def _on_presets_changed(self, presets: list[RecipePreset]) -> None:
        self._presets = list(presets)
        self._preset_list.clear()
        for preset in presets:
            item = QListWidgetItem(preset.name)
            item.setData(Qt.ItemDataRole.UserRole, preset.preset_id)
            item.setToolTip(preset.description or f"Double-click to apply '{preset.name}'")
            self._preset_list.addItem(item)

    def _apply_selected_preset(self) -> None:
        item = self._preset_list.currentItem()
        if item is None:
            return
        pid = item.data(Qt.ItemDataRole.UserRole)
        match = next((p for p in self._presets if p.preset_id == pid), None)
        if match is not None:
            self._controller.apply_preset(match)

    def _delete_selected_preset(self) -> None:
        item = self._preset_list.currentItem()
        if item is None:
            return
        pid = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(pid, str):
            self._controller.delete_preset(pid)
