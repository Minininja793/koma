"""Recipe & Fujifilm preset library manager (JSON files)."""

from __future__ import annotations

import json
import re
from pathlib import Path

from koma.models.recipe import EditRecipe, RecipePreset
from koma.storage.sidecar import _atomic_write_text


def _slugify(text: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")
    return slug or "preset"


class PresetStore:
    """Manages reusable JSON film recipe presets."""

    def __init__(self, presets_dir: Path | None = None) -> None:
        if presets_dir is not None:
            self.presets_dir = presets_dir.resolve()
        else:
            project_root = Path(__file__).resolve().parents[3]
            self.presets_dir = project_root / "edits" / "presets"

    def save_preset(
        self,
        name: str,
        recipe: EditRecipe,
        description: str = "",
        author: str = "user",
        preset_id: str | None = None,
    ) -> RecipePreset:
        pid = _slugify(preset_id or name)
        preset = RecipePreset(
            preset_id=pid,
            name=name,
            description=description,
            author=author,
            recipe=recipe.model_copy(deep=True),
        )
        out_path = self.presets_dir / f"{pid}.json"
        payload = json.dumps(preset.model_dump(mode="json"), indent=2) + "\n"
        _atomic_write_text(out_path, payload)
        return preset

    def load_preset(self, preset_id: str) -> RecipePreset:
        pid = _slugify(preset_id)
        path = self.presets_dir / f"{pid}.json"
        if not path.is_file():
            raise FileNotFoundError(f"Preset {preset_id!r} not found at {path}.")
        return RecipePreset.model_validate(json.loads(path.read_text(encoding="utf-8")))

    def list_presets(self) -> list[RecipePreset]:
        if not self.presets_dir.is_dir():
            return []
        presets: list[RecipePreset] = []
        for path in sorted(self.presets_dir.glob("*.json")):
            try:
                presets.append(RecipePreset.model_validate(json.loads(path.read_text(encoding="utf-8"))))
            except Exception:
                continue
        return presets

    def delete_preset(self, preset_id: str) -> bool:
        pid = _slugify(preset_id)
        path = self.presets_dir / f"{pid}.json"
        if path.is_file():
            path.unlink()
            return True
        return False
