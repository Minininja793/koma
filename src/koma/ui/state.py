"""Decoupled StudioController owning workspace state, recipes, UndoStack, auto-save, and filtering."""

from __future__ import annotations

import threading
from collections.abc import Iterable
from pathlib import Path
from typing import Literal

from PySide6.QtCore import QObject, QSettings, QTimer, Signal

from koma.engine.color_space import OutputColorSpace
from koma.engine.cpu_backend import CpuNumpyBackend
from koma.engine.lut import LutInfo, LutRegistry
from koma.models.metadata import PhotoEntry, PhotoMetadata, recipe_from_camera_metadata
from koma.models.recipe import (
    EditRecipe,
    FolderState,
    RecipePreset,
    Sidecar,
    Snapshot,
)
from koma.storage.cache import ProxyLRUCache, ThumbnailCache
from koma.storage.presets import PresetStore
from koma.storage.sidecar import SidecarStore, UndoStack
from koma.ui.utils import DEFAULT_COPY_CATEGORIES, merge_recipe_categories

MAX_RECENT_FOLDERS = 8


class StudioController(QObject):
    """Central state & command controller shared by Grid View, Develop View, Filmstrip, and future IPC."""

    folder_changed = Signal(str)  # folder path
    photos_changed = Signal(list)  # filtered list[PhotoEntry]
    selection_changed = Signal(list)  # list[Path]
    active_photo_changed = Signal(object)  # PhotoEntry | None
    recipe_changed = Signal(object, bool)  # (EditRecipe, is_interactive)
    culling_changed = Signal(str, object)  # (photo_path, CullingState)
    snapshots_changed = Signal(list)  # list[Snapshot]
    presets_changed = Signal(list)  # list[RecipePreset]
    undo_state_changed = Signal(bool, str, bool, str)  # can_undo, undo_lbl, can_redo, redo_lbl
    color_space_changed = Signal(str)  # "display_p3" | "srgb"
    thumbnail_invalidated = Signal(str)  # photo_path needing thumbnail refresh
    clipboard_changed = Signal(bool)  # has_copied_recipe
    status_message = Signal(str)

    def __init__(
        self,
        sidecar_store: SidecarStore | None = None,
        preset_store: PresetStore | None = None,
        lut_registry: LutRegistry | None = None,
        proxy_cache: ProxyLRUCache | None = None,
        thumb_cache: ThumbnailCache | None = None,
        settings: QSettings | None = None,
        parent: QObject | None = None,
    ) -> None:
        super().__init__(parent)
        self.sidecar_store = sidecar_store or SidecarStore()
        self.preset_store = preset_store or PresetStore()
        self.lut_registry = lut_registry or LutRegistry()
        self.backend = CpuNumpyBackend(lut_registry=self.lut_registry)
        self.proxy_cache = proxy_cache or ProxyLRUCache(max_items=5)
        self.cache_lock = threading.Lock()
        self.thumb_cache = thumb_cache or ThumbnailCache()
        self._settings = settings or QSettings("Koma", "KomaStudio")

        self.current_folder: Path | None = None
        self.folder_state: FolderState = FolderState()
        self.stack_raw_jpeg: bool = False
        self.proposal_only_filter: bool = False

        self._all_entries: list[PhotoEntry] = []
        self._filtered_entries: list[PhotoEntry] = []
        self._selected_paths: list[Path] = []
        self._active_entry: PhotoEntry | None = None
        self._active_sidecar: Sidecar | None = None
        self._active_metadata: PhotoMetadata | None = None
        self._active_recipe: EditRecipe = EditRecipe()

        self._undo_stacks: dict[Path, UndoStack] = {}
        self._copied_recipe: EditRecipe | None = None
        self._copied_categories: frozenset[str] = DEFAULT_COPY_CATEGORIES
        self._output_color_space: OutputColorSpace = "display_p3"

        self._dirty_sidecar_path: Path | None = None
        self._autosave_timer = QTimer(self)
        self._autosave_timer.setSingleShot(True)
        self._autosave_timer.setInterval(300)
        self._autosave_timer.timeout.connect(self.flush_autosave)

    # ------------------------------------------------------------------
    # Properties
    # ------------------------------------------------------------------
    @property
    def all_entries(self) -> list[PhotoEntry]:
        return list(self._all_entries)

    @property
    def filtered_entries(self) -> list[PhotoEntry]:
        return list(self._filtered_entries)

    @property
    def selected_paths(self) -> list[Path]:
        return list(self._selected_paths)

    @property
    def active_entry(self) -> PhotoEntry | None:
        return self._active_entry

    @property
    def active_path(self) -> Path | None:
        return Path(self._active_entry.path) if self._active_entry is not None else None

    @property
    def active_recipe(self) -> EditRecipe:
        return self._active_recipe.model_copy(deep=True)

    @property
    def active_sidecar(self) -> Sidecar | None:
        return self._active_sidecar

    @property
    def active_metadata(self) -> PhotoMetadata | None:
        return self._active_metadata

    @property
    def output_color_space(self) -> OutputColorSpace:
        return self._output_color_space

    @property
    def has_copied_recipe(self) -> bool:
        return self._copied_recipe is not None

    def available_film_profiles(self) -> list[LutInfo]:
        return self.lut_registry.list_profiles()

    def recent_folders(self) -> list[str]:
        raw = self._settings.value("recent_folders", [])
        if isinstance(raw, str):
            raw_list = [raw] if raw else []
        elif isinstance(raw, list):
            raw_list = [str(item) for item in raw if item]
        else:
            raw_list = []
        return [p for p in raw_list if Path(p).is_dir()][:MAX_RECENT_FOLDERS]

    def _record_recent_folder(self, folder: Path) -> None:
        resolved = str(folder.resolve())
        existing = [p for p in self.recent_folders() if p != resolved]
        updated = [resolved, *existing][:MAX_RECENT_FOLDERS]
        self._settings.setValue("recent_folders", updated)

    # ------------------------------------------------------------------
    # Folder & Filtering
    # ------------------------------------------------------------------
    def open_folder(self, folder: str | Path) -> list[PhotoEntry]:
        self.flush_autosave()
        root = Path(folder).resolve()
        if not root.is_dir():
            raise NotADirectoryError(f"Folder not found: {root}")

        self.current_folder = root
        self.folder_state = self.sidecar_store.load_folder_state(root)
        self._all_entries = self.sidecar_store.list_folder_photos(root)
        self._record_recent_folder(root)
        self._apply_filters_and_sort(preserve_active=False)
        self.folder_changed.emit(str(root))
        self.presets_changed.emit(self.preset_store.list_presets())

        if self._filtered_entries:
            self.set_active_photo(Path(self._filtered_entries[0].path))
        else:
            self.set_active_photo(None)

        self.status_message.emit(f"Opened {root.name} ({len(self._all_entries)} photos)")
        return self.filtered_entries

    def refresh_folder(self) -> None:
        if self.current_folder is None:
            return
        self.flush_autosave()
        self._all_entries = self.sidecar_store.list_folder_photos(self.current_folder)
        self._apply_filters_and_sort(preserve_active=True)

    def set_filters(
        self,
        *,
        min_rating: int | None = None,
        flag_filter: Literal["all", "pick", "reject", "unflagged"] | None = None,
        file_type_filter: Literal["all", "raw", "raster"] | None = None,
        sort_by: Literal["name", "mtime", "rating"] | None = None,
        sort_desc: bool | None = None,
        stack_raw_jpeg: bool | None = None,
        proposal_only: bool | None = None,
        persist_folder_state: bool = False,
    ) -> None:
        updates: dict[str, object] = {}
        if min_rating is not None:
            updates["min_rating"] = min_rating
        if flag_filter is not None:
            updates["flag_filter"] = flag_filter
        if file_type_filter is not None:
            updates["file_type_filter"] = file_type_filter
        if sort_by is not None:
            updates["sort_by"] = sort_by
        if sort_desc is not None:
            updates["sort_desc"] = sort_desc
        if updates:
            self.folder_state = self.folder_state.model_copy(update=updates)
            if persist_folder_state and self.current_folder is not None:
                self.sidecar_store.save_folder_state(self.current_folder, self.folder_state)

        if stack_raw_jpeg is not None:
            self.stack_raw_jpeg = stack_raw_jpeg
        if proposal_only is not None:
            self.proposal_only_filter = proposal_only

        self._apply_filters_and_sort(preserve_active=True)

    def _apply_filters_and_sort(self, *, preserve_active: bool) -> None:
        fs = self.folder_state
        items: list[PhotoEntry] = []

        # When RAW+JPG stacking is enabled, hide raster files that have a paired RAW companion
        # (unless user explicitly filtered to Raster only).
        hide_paired_rasters = self.stack_raw_jpeg and fs.file_type_filter != "raster"

        for entry in self._all_entries:
            if hide_paired_rasters and entry.file_type == "raster" and entry.paired_companion:
                continue
            if entry.rating < fs.min_rating:
                continue
            if fs.flag_filter != "all" and entry.flag != fs.flag_filter:
                continue
            if fs.file_type_filter != "all" and entry.file_type != fs.file_type_filter:
                continue
            if self.proposal_only_filter and entry.pending_proposal_count == 0:
                continue
            items.append(entry)

        if fs.sort_by == "mtime":
            items.sort(key=lambda e: (e.mtime, e.filename.casefold()), reverse=fs.sort_desc)
        elif fs.sort_by == "rating":
            items.sort(key=lambda e: (e.rating, e.filename.casefold()), reverse=fs.sort_desc)
        else:
            items.sort(key=lambda e: e.filename.casefold(), reverse=fs.sort_desc)

        self._filtered_entries = items
        self.photos_changed.emit(list(self._filtered_entries))

        if preserve_active and self._active_entry is not None:
            still_visible = next(
                (e for e in self._filtered_entries if e.path == self._active_entry.path),
                None,
            )
            if still_visible is not None:
                self._active_entry = still_visible
            elif self._filtered_entries:
                self.set_active_photo(Path(self._filtered_entries[0].path))
            else:
                self.set_active_photo(None)

    # ------------------------------------------------------------------
    # Active Photo & Selection
    # ------------------------------------------------------------------
    def set_selection(self, paths: list[Path]) -> None:
        resolved = [p.resolve() for p in paths]
        self._selected_paths = resolved
        self.selection_changed.emit(list(resolved))

    def entry_for_path(self, path: str | Path) -> PhotoEntry | None:
        key = str(Path(path).resolve())
        for entry in self._all_entries:
            if entry.path == key:
                return entry
        return None

    def companion_path_for(self, entry: PhotoEntry | None) -> Path | None:
        if entry is None or not entry.paired_companion:
            return None
        candidate = Path(entry.path).parent / entry.paired_companion
        return candidate if candidate.is_file() else None

    def set_active_photo(self, photo_path: str | Path | None) -> None:
        self.flush_autosave()

        if photo_path is None:
            self._active_entry = None
            self._active_sidecar = None
            self._active_metadata = None
            self._active_recipe = EditRecipe()
            self._selected_paths = []
            self.active_photo_changed.emit(None)
            self.recipe_changed.emit(self.active_recipe, False)
            self.snapshots_changed.emit([])
            self._emit_undo_state()
            return

        resolved = Path(photo_path).resolve()
        entry = self.entry_for_path(resolved)
        if entry is None:
            return

        self._active_entry = entry
        if resolved not in self._selected_paths:
            self._selected_paths = [resolved]
            self.selection_changed.emit([resolved])

        self._active_sidecar = self.sidecar_store.load_sidecar(resolved)
        self._active_metadata = None
        self._active_recipe = self._active_sidecar.active_recipe.model_copy(deep=True)
        self._undo_stacks.setdefault(resolved, UndoStack())

        self.active_photo_changed.emit(entry)
        self.recipe_changed.emit(self.active_recipe, False)
        self.snapshots_changed.emit(list(self._active_sidecar.snapshots))
        self._emit_undo_state()

    def set_active_metadata(self, metadata: PhotoMetadata) -> None:
        if self.active_path is not None and Path(metadata.file_path).resolve() == self.active_path:
            self._active_metadata = metadata

    def select_adjacent(self, delta: int) -> None:
        if not self._filtered_entries:
            return
        if self._active_entry is None:
            self.set_active_photo(Path(self._filtered_entries[0].path))
            return
        idx = next(
            (i for i, e in enumerate(self._filtered_entries) if e.path == self._active_entry.path),
            0,
        )
        target_idx = max(0, min(len(self._filtered_entries) - 1, idx + delta))
        if target_idx != idx:
            self.set_active_photo(Path(self._filtered_entries[target_idx].path))

    # ------------------------------------------------------------------
    # Recipe Editing, Undo/Redo, Auto-Save
    # ------------------------------------------------------------------
    def current_undo_stack(self) -> UndoStack | None:
        if self.active_path is None:
            return None
        return self._undo_stacks.setdefault(self.active_path, UndoStack())

    def set_recipe_interactive(self, recipe: EditRecipe) -> None:
        """Update in-memory recipe during continuous slider drag (no undo push / no disk write yet)."""
        if self._active_entry is None:
            return
        self._active_recipe = recipe.model_copy(deep=True)
        self.recipe_changed.emit(self.active_recipe, True)

    def commit_recipe(
        self,
        recipe: EditRecipe,
        label: str,
        *,
        before_override: EditRecipe | None = None,
    ) -> None:
        """Commit an edit step to UndoStack, schedule debounced sidecar save, and re-render crisp."""
        if self._active_entry is None or self._active_sidecar is None or self.active_path is None:
            return

        before = (
            before_override.model_copy(deep=True)
            if before_override is not None
            else self._active_sidecar.active_recipe.model_copy(deep=True)
        )
        after = recipe.model_copy(deep=True)

        if before == after:
            # Ensure crisp 1600px render runs even if drag ended back at starting value
            self._active_recipe = after
            self.recipe_changed.emit(self.active_recipe, False)
            return

        stack = self._undo_stacks.setdefault(self.active_path, UndoStack())
        stack.push(label, before=before, after=after)

        self._active_recipe = after
        self._active_sidecar = self._active_sidecar.model_copy(update={"active_recipe": after})
        self._update_entry_status(
            self.active_path,
            is_edited=not after.is_neutral(),
            has_sidecar=True,
        )
        self._schedule_autosave(self.active_path)
        self.recipe_changed.emit(self.active_recipe, False)
        self._emit_undo_state()
        self.thumbnail_invalidated.emit(str(self.active_path))

    def apply_camera_baseline(self) -> bool:
        if self._active_metadata is None or self._active_entry is None:
            return False
        baseline = recipe_from_camera_metadata(self._active_metadata)
        self.commit_recipe(baseline, "Apply Camera Baseline")
        film_label = self._active_metadata.fuji.film_mode if self._active_metadata.fuji else "Camera"
        self.status_message.emit(f"Applied camera baseline ({film_label})")
        return True

    def reset_recipe(self) -> None:
        if self._active_entry is None:
            return
        self.commit_recipe(EditRecipe(), "Reset All Edits")
        self.status_message.emit("Reset all edits to neutral")

    def undo(self) -> bool:
        stack = self.current_undo_stack()
        if stack is None or self._active_sidecar is None or self.active_path is None:
            return False
        entry = stack.undo()
        if entry is None:
            return False
        self._active_recipe = entry.before.model_copy(deep=True)
        self._active_sidecar = self._active_sidecar.model_copy(
            update={"active_recipe": self._active_recipe}
        )
        self._update_entry_status(
            self.active_path,
            is_edited=not self._active_recipe.is_neutral(),
            has_sidecar=True,
        )
        self._schedule_autosave(self.active_path)
        self.recipe_changed.emit(self.active_recipe, False)
        self._emit_undo_state()
        self.thumbnail_invalidated.emit(str(self.active_path))
        self.status_message.emit(f"Undo: {entry.label}")
        return True

    def redo(self) -> bool:
        stack = self.current_undo_stack()
        if stack is None or self._active_sidecar is None or self.active_path is None:
            return False
        entry = stack.redo()
        if entry is None:
            return False
        self._active_recipe = entry.after.model_copy(deep=True)
        self._active_sidecar = self._active_sidecar.model_copy(
            update={"active_recipe": self._active_recipe}
        )
        self._update_entry_status(
            self.active_path,
            is_edited=not self._active_recipe.is_neutral(),
            has_sidecar=True,
        )
        self._schedule_autosave(self.active_path)
        self.recipe_changed.emit(self.active_recipe, False)
        self._emit_undo_state()
        self.thumbnail_invalidated.emit(str(self.active_path))
        self.status_message.emit(f"Redo: {entry.label}")
        return True

    def _emit_undo_state(self) -> None:
        stack = self.current_undo_stack()
        if stack is None:
            self.undo_state_changed.emit(False, "", False, "")
            return
        self.undo_state_changed.emit(
            stack.can_undo,
            stack.undo_label or "",
            stack.can_redo,
            stack.redo_label or "",
        )

    def _schedule_autosave(self, photo_path: Path) -> None:
        self._dirty_sidecar_path = photo_path
        self._autosave_timer.start()

    def flush_autosave(self) -> None:
        if self._autosave_timer.isActive():
            self._autosave_timer.stop()
        if (
            self._dirty_sidecar_path is not None
            and self._active_sidecar is not None
            and self.active_path == self._dirty_sidecar_path
        ):
            self.sidecar_store.save_sidecar(self._dirty_sidecar_path, self._active_sidecar)
        self._dirty_sidecar_path = None

    # ------------------------------------------------------------------
    # Culling (Ratings & Flags)
    # ------------------------------------------------------------------
    def _target_paths_for_culling(self) -> list[Path]:
        if self._selected_paths:
            return list(self._selected_paths)
        if self.active_path is not None:
            return [self.active_path]
        return []

    def set_rating(self, rating: int, paths: list[Path] | None = None) -> None:
        clamped = max(0, min(5, int(rating)))
        targets = paths if paths is not None else self._target_paths_for_culling()
        if not targets:
            return

        for target in targets:
            resolved = target.resolve()
            if resolved == self.active_path and self._active_sidecar is not None:
                sc = self._active_sidecar
            else:
                sc = self.sidecar_store.load_sidecar(resolved)
            new_culling = sc.culling.model_copy(update={"rating": clamped})
            updated = sc.model_copy(update={"culling": new_culling})
            self.sidecar_store.save_sidecar(resolved, updated)
            if resolved == self.active_path:
                self._active_sidecar = updated
            self._update_entry_status(resolved, rating=clamped, has_sidecar=True)
            self.culling_changed.emit(str(resolved), new_culling)

        self._apply_filters_and_sort(preserve_active=True)
        label = f"{clamped}★" if clamped > 0 else "Unrated"
        self.status_message.emit(f"Set rating to {label} ({len(targets)} photo{'s' if len(targets) != 1 else ''})")

    def set_flag(
        self,
        flag: Literal["unflagged", "pick", "reject"],
        paths: list[Path] | None = None,
    ) -> None:
        targets = paths if paths is not None else self._target_paths_for_culling()
        if not targets:
            return

        for target in targets:
            resolved = target.resolve()
            if resolved == self.active_path and self._active_sidecar is not None:
                sc = self._active_sidecar
            else:
                sc = self.sidecar_store.load_sidecar(resolved)
            new_culling = sc.culling.model_copy(update={"flag": flag})
            updated = sc.model_copy(update={"culling": new_culling})
            self.sidecar_store.save_sidecar(resolved, updated)
            if resolved == self.active_path:
                self._active_sidecar = updated
            self._update_entry_status(resolved, flag=flag, has_sidecar=True)
            self.culling_changed.emit(str(resolved), new_culling)

        self._apply_filters_and_sort(preserve_active=True)
        self.status_message.emit(f"Marked {flag} ({len(targets)} photo{'s' if len(targets) != 1 else ''})")

    def _update_entry_status(
        self,
        photo_path: Path,
        *,
        rating: int | None = None,
        flag: Literal["unflagged", "pick", "reject"] | None = None,
        is_edited: bool | None = None,
        has_sidecar: bool | None = None,
    ) -> None:
        key = str(photo_path.resolve())
        for idx, entry in enumerate(self._all_entries):
            if entry.path != key:
                continue
            updates: dict[str, object] = {}
            if rating is not None:
                updates["rating"] = rating
            if flag is not None:
                updates["flag"] = flag
            if is_edited is not None:
                updates["is_edited"] = is_edited
            if has_sidecar is not None:
                updates["has_sidecar"] = has_sidecar
            updated = entry.model_copy(update=updates)
            self._all_entries[idx] = updated
            if self._active_entry is not None and self._active_entry.path == key:
                self._active_entry = updated
            break

        for idx, entry in enumerate(self._filtered_entries):
            if entry.path == key:
                refreshed = self.entry_for_path(photo_path)
                if refreshed is not None:
                    self._filtered_entries[idx] = refreshed
                break
        self.photos_changed.emit(list(self._filtered_entries))

    # ------------------------------------------------------------------
    # Snapshots, Presets, Copy/Paste & Batch Sync
    # ------------------------------------------------------------------
    def create_snapshot(self, name: str) -> Snapshot | None:
        if self.active_path is None or self._active_sidecar is None:
            return None
        self.flush_autosave()
        snap = self.sidecar_store.create_snapshot(
            self.active_path,
            name=name.strip() or "Snapshot",
            recipe=self._active_recipe,
        )
        self._active_sidecar = self.sidecar_store.load_sidecar(self.active_path)
        self.snapshots_changed.emit(list(self._active_sidecar.snapshots))
        self.status_message.emit(f"Saved snapshot '{snap.name}'")
        return snap

    def restore_snapshot(self, snapshot_id: str) -> bool:
        if self._active_sidecar is None:
            return False
        match = next((s for s in self._active_sidecar.snapshots if s.id == snapshot_id), None)
        if match is None:
            return False
        self.commit_recipe(match.recipe, f"Snapshot: {match.name}")
        self.status_message.emit(f"Restored snapshot '{match.name}'")
        return True

    def delete_snapshot(self, snapshot_id: str) -> bool:
        if self.active_path is None or self._active_sidecar is None:
            return False
        remaining = [s for s in self._active_sidecar.snapshots if s.id != snapshot_id]
        if len(remaining) == len(self._active_sidecar.snapshots):
            return False
        self._active_sidecar = self._active_sidecar.model_copy(update={"snapshots": remaining})
        self.sidecar_store.save_sidecar(self.active_path, self._active_sidecar)
        self.snapshots_changed.emit(list(remaining))
        return True

    def list_presets(self) -> list[RecipePreset]:
        return self.preset_store.list_presets()

    def save_current_as_preset(self, name: str, description: str = "") -> RecipePreset:
        preset = self.preset_store.save_preset(
            name=name,
            recipe=self._active_recipe,
            description=description,
        )
        self.presets_changed.emit(self.preset_store.list_presets())
        self.status_message.emit(f"Saved preset '{preset.name}'")
        return preset

    def apply_preset(self, preset: RecipePreset, targets: list[Path] | None = None) -> int:
        chosen = targets if targets is not None else self._target_paths_for_culling()
        if not chosen:
            return 0
        count = 0
        for path in chosen:
            resolved = path.resolve()
            if resolved == self.active_path:
                # Apply preset preserving current geometry
                merged = merge_recipe_categories(
                    self._active_recipe,
                    preset.recipe,
                    DEFAULT_COPY_CATEGORIES,
                )
                self.commit_recipe(merged, f"Preset: {preset.name}")
                count += 1
            else:
                sc = self.sidecar_store.load_sidecar(resolved)
                before = sc.active_recipe.model_copy(deep=True)
                after = merge_recipe_categories(before, preset.recipe, DEFAULT_COPY_CATEGORIES)
                sc = sc.model_copy(update={"active_recipe": after})
                self.sidecar_store.save_sidecar(resolved, sc)
                self._undo_stacks.setdefault(resolved, UndoStack()).push(
                    f"Preset: {preset.name}", before=before, after=after
                )
                self._update_entry_status(resolved, is_edited=not after.is_neutral(), has_sidecar=True)
                self.thumbnail_invalidated.emit(str(resolved))
                count += 1
        self.status_message.emit(
            f"Applied preset '{preset.name}' to {count} photo{'s' if count != 1 else ''}"
        )
        return count

    def delete_preset(self, preset_id: str) -> bool:
        deleted = self.preset_store.delete_preset(preset_id)
        if deleted:
            self.presets_changed.emit(self.preset_store.list_presets())
        return deleted

    def copy_edits(self, categories: Iterable[str] | None = None) -> None:
        if self._active_entry is None:
            return
        self._copied_recipe = self._active_recipe.model_copy(deep=True)
        self._copied_categories = (
            frozenset(categories) if categories is not None else DEFAULT_COPY_CATEGORIES
        )
        self.clipboard_changed.emit(True)
        self.status_message.emit(
            f"Copied edits from {self._active_entry.filename} ({len(self._copied_categories)} groups)"
        )

    def paste_edits(self, targets: list[Path] | None = None) -> int:
        if self._copied_recipe is None:
            return 0
        return self.sync_recipe_to_photos(
            source_recipe=self._copied_recipe,
            targets=targets if targets is not None else self._target_paths_for_culling(),
            categories=self._copied_categories,
            label="Paste Edits",
        )

    def sync_recipe_to_photos(
        self,
        source_recipe: EditRecipe,
        targets: list[Path],
        categories: Iterable[str],
        label: str = "Sync Edits",
    ) -> int:
        cats = tuple(categories)
        if not cats or not targets:
            return 0

        count = 0
        for path in targets:
            resolved = path.resolve()
            if resolved == self.active_path:
                merged = merge_recipe_categories(self._active_recipe, source_recipe, cats)
                self.commit_recipe(merged, label)
                count += 1
            else:
                sc = self.sidecar_store.load_sidecar(resolved)
                before = sc.active_recipe.model_copy(deep=True)
                after = merge_recipe_categories(before, source_recipe, cats)
                if before == after:
                    continue
                sc = sc.model_copy(update={"active_recipe": after})
                self.sidecar_store.save_sidecar(resolved, sc)
                self._undo_stacks.setdefault(resolved, UndoStack()).push(
                    label, before=before, after=after
                )
                self._update_entry_status(resolved, is_edited=not after.is_neutral(), has_sidecar=True)
                self.thumbnail_invalidated.emit(str(resolved))
                count += 1

        self.status_message.emit(
            f"{label}: updated {count} photo{'s' if count != 1 else ''}"
        )
        return count

    # ------------------------------------------------------------------
    # Color Management
    # ------------------------------------------------------------------
    def set_output_color_space(self, color_space: OutputColorSpace) -> None:
        if color_space == self._output_color_space:
            return
        self._output_color_space = color_space
        self.color_space_changed.emit(color_space)
        label = "Display P3 (Wide Gamut)" if color_space == "display_p3" else "sRGB (Soft Proof)"
        self.status_message.emit(f"Canvas color profile: {label}")
