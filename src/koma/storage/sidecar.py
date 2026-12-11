"""Atomic .koma/*.json sidecar persistence, folder scanning with RAW+JPEG pairing, and UndoStack."""

from __future__ import annotations

import json
import os
import tempfile
import uuid
from dataclasses import dataclass
from pathlib import Path

from koma.engine.raw_loader import is_raw_file, is_supported_image
from koma.models.metadata import PhotoEntry, photo_stem_key
from koma.models.recipe import (
    EditProposal,
    EditRecipe,
    FolderState,
    Sidecar,
    Snapshot,
)

SIDECAR_DIR_NAME = ".koma"
FOLDER_STATE_FILE = "folder.json"


def _atomic_write_text(target: Path, content: str) -> None:
    """Atomically write UTF-8 text to `target` using a temp file in the same directory."""
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=target.parent)
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, target)
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)
        raise


@dataclass(frozen=True, slots=True)
class UndoEntry:
    """Single labeled undoable edit transition stored in memory."""

    label: str
    before: EditRecipe
    after: EditRecipe


class UndoStack:
    """Per-session in-memory Undo/Redo stack with labeled steps."""

    def __init__(self, max_depth: int = 100) -> None:
        self._max_depth = max_depth
        self._undo: list[UndoEntry] = []
        self._redo: list[UndoEntry] = []

    @property
    def can_undo(self) -> bool:
        return bool(self._undo)

    @property
    def can_redo(self) -> bool:
        return bool(self._redo)

    @property
    def undo_label(self) -> str | None:
        return self._undo[-1].label if self._undo else None

    @property
    def redo_label(self) -> str | None:
        return self._redo[-1].label if self._redo else None

    def push(self, label: str, before: EditRecipe, after: EditRecipe) -> None:
        """Record a transition; clears redo history."""
        if before == after:
            return
        self._undo.append(
            UndoEntry(
                label=label,
                before=before.model_copy(deep=True),
                after=after.model_copy(deep=True),
            )
        )
        if len(self._undo) > self._max_depth:
            self._undo.pop(0)
        self._redo.clear()

    def undo(self) -> UndoEntry | None:
        if not self._undo:
            return None
        entry = self._undo.pop()
        self._redo.append(entry)
        return entry

    def redo(self) -> UndoEntry | None:
        if not self._redo:
            return None
        entry = self._redo.pop()
        self._undo.append(entry)
        return entry

    def clear(self) -> None:
        self._undo.clear()
        self._redo.clear()


class SidecarStore:
    """Manages non-destructive `.koma/<filename>.json` sidecars inside any photo folder.

    Never modifies original source photos and lazily creates `.koma/` only when
    writing an edit, rating, snapshot, or proposal.
    """

    def sidecar_dir(self, folder: str | Path) -> Path:
        return Path(folder).resolve() / SIDECAR_DIR_NAME

    def sidecar_path(self, photo_path: str | Path) -> Path:
        photo = Path(photo_path).resolve()
        return photo.parent / SIDECAR_DIR_NAME / f"{photo.name}.json"

    def has_sidecar(self, photo_path: str | Path) -> bool:
        return self.sidecar_path(photo_path).is_file()

    def load_sidecar(self, photo_path: str | Path) -> Sidecar:
        """Load sidecar if present, or return a neutral default Sidecar (without creating `.koma/`)."""
        photo = Path(photo_path).resolve()
        sc_path = self.sidecar_path(photo)
        if not sc_path.is_file():
            return Sidecar(source_file=photo.name)
        data = json.loads(sc_path.read_text(encoding="utf-8"))
        return Sidecar.model_validate(data)

    def save_sidecar(self, photo_path: str | Path, sidecar: Sidecar) -> Path:
        """Atomically persist a validated Sidecar to `.koma/<filename>.json`."""
        photo = Path(photo_path).resolve()
        normalized = sidecar.model_copy(update={"source_file": photo.name})
        sc_path = self.sidecar_path(photo)
        serialized = json.dumps(normalized.model_dump(mode="json"), indent=2) + "\n"
        _atomic_write_text(sc_path, serialized)
        return sc_path

    def load_folder_state(self, folder: str | Path) -> FolderState:
        state_path = self.sidecar_dir(folder) / FOLDER_STATE_FILE
        if not state_path.is_file():
            return FolderState()
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return FolderState.model_validate(data)

    def save_folder_state(self, folder: str | Path, state: FolderState) -> Path:
        state_path = self.sidecar_dir(folder) / FOLDER_STATE_FILE
        serialized = json.dumps(state.model_dump(mode="json"), indent=2) + "\n"
        _atomic_write_text(state_path, serialized)
        return state_path

    def list_folder_photos(self, folder: str | Path) -> list[PhotoEntry]:
        """Scan `folder` for supported photos, detect RAW+JPEG pairs, and attach sidecar status."""
        root = Path(folder).resolve()
        if not root.is_dir():
            raise NotADirectoryError(f"Photo folder not found: {root}")

        image_paths = sorted(
            (p for p in root.iterdir() if p.is_file() and not p.name.startswith(".") and is_supported_image(p)),
            key=lambda p: p.name.casefold(),
        )

        # Build case-insensitive stem index to link RAW <-> JPEG/HEIC companions
        by_stem: dict[str, list[Path]] = {}
        for p in image_paths:
            by_stem.setdefault(photo_stem_key(p), []).append(p)

        companion_map: dict[str, str] = {}
        for group in by_stem.values():
            if len(group) < 2:
                continue
            raws = [p for p in group if is_raw_file(p)]
            rasters = [p for p in group if not is_raw_file(p)]
            if raws and rasters:
                primary_raw = raws[0]
                primary_raster = rasters[0]
                companion_map[primary_raw.name] = primary_raster.name
                companion_map[primary_raster.name] = primary_raw.name

        entries: list[PhotoEntry] = []
        for p in image_paths:
            stat = p.stat()
            has_sc = self.has_sidecar(p)
            rating = 0
            flag = "unflagged"
            is_edited = False
            pending_count = 0
            if has_sc:
                try:
                    sc = self.load_sidecar(p)
                    rating = sc.culling.rating
                    flag = sc.culling.flag
                    is_edited = not sc.active_recipe.is_neutral()
                    pending_count = len(sc.pending_proposals)
                except Exception:
                    pass

            entries.append(
                PhotoEntry(
                    filename=p.name,
                    path=str(p),
                    file_type="raw" if is_raw_file(p) else "raster",
                    extension=p.suffix.lower(),
                    file_size_bytes=int(stat.st_size),
                    mtime=float(stat.st_mtime),
                    paired_companion=companion_map.get(p.name),
                    has_sidecar=has_sc,
                    rating=rating,
                    flag=flag,  # type: ignore[arg-type]
                    is_edited=is_edited,
                    pending_proposal_count=pending_count,
                )
            )
        return entries

    def create_snapshot(
        self,
        photo_path: str | Path,
        name: str,
        recipe: EditRecipe | None = None,
    ) -> Snapshot:
        """Persist a named snapshot inside the photo's sidecar."""
        sc = self.load_sidecar(photo_path)
        snap = Snapshot(
            id=f"snap_{uuid.uuid4().hex[:8]}",
            name=name,
            recipe=(recipe or sc.active_recipe).model_copy(deep=True),
        )
        sc.snapshots.append(snap)
        self.save_sidecar(photo_path, sc)
        return snap

    def add_proposal(self, photo_path: str | Path, proposal: EditProposal) -> Sidecar:
        """Append (or replace matching proposal_id) a non-destructive pending proposal."""
        sc = self.load_sidecar(photo_path)
        sc.pending_proposals = [
            p for p in sc.pending_proposals if p.proposal_id != proposal.proposal_id
        ]
        sc.pending_proposals.append(proposal)
        self.save_sidecar(photo_path, sc)
        return sc

    def accept_proposal(
        self,
        photo_path: str | Path,
        proposal_id: str,
        undo_stack: UndoStack | None = None,
    ) -> Sidecar:
        """Commit a pending proposal into `active_recipe` as a single labeled undo step."""
        sc = self.load_sidecar(photo_path)
        match = next((p for p in sc.pending_proposals if p.proposal_id == proposal_id), None)
        if match is None:
            raise KeyError(f"Proposal {proposal_id!r} not found for {Path(photo_path).name}.")

        before = sc.active_recipe.model_copy(deep=True)
        after = match.proposed_recipe.model_copy(deep=True)
        sc.active_recipe = after
        sc.pending_proposals = [p for p in sc.pending_proposals if p.proposal_id != proposal_id]
        self.save_sidecar(photo_path, sc)

        if undo_stack is not None:
            undo_stack.push(f"Accept Proposal: {match.title}", before=before, after=after)
        return sc

    def dismiss_proposal(self, photo_path: str | Path, proposal_id: str) -> Sidecar:
        sc = self.load_sidecar(photo_path)
        sc.pending_proposals = [p for p in sc.pending_proposals if p.proposal_id != proposal_id]
        self.save_sidecar(photo_path, sc)
        return sc

    def clear_proposals(self, photo_path: str | Path) -> Sidecar:
        sc = self.load_sidecar(photo_path)
        sc.pending_proposals.clear()
        self.save_sidecar(photo_path, sc)
        return sc
