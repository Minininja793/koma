"""Pydantic v2 schemas for EditRecipe, Sidecar, Proposals, Snapshots, and Presets."""

from __future__ import annotations

import hashlib
import json
from datetime import UTC, datetime
from typing import Any, Literal

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator

HSL_BANDS: tuple[str, ...] = (
    "red",
    "orange",
    "yellow",
    "green",
    "aqua",
    "blue",
    "purple",
    "magenta",
)

CurvePoint = tuple[float, float]


def _utc_now_iso() -> str:
    return datetime.now(UTC).isoformat().replace("+00:00", "Z")


def _validate_curve_points(points: list[CurvePoint] | None) -> list[CurvePoint] | None:
    if points is None:
        return None
    if len(points) < 2:
        raise ValueError("Tone curve must contain at least 2 control points.")
    cleaned: list[CurvePoint] = []
    for x, y in points:
        if not (0.0 <= x <= 1.0 and 0.0 <= y <= 1.0):
            raise ValueError(f"Curve point ({x}, {y}) must lie within [0.0, 1.0].")
        cleaned.append((float(x), float(y)))
    cleaned.sort(key=lambda pt: pt[0])
    # Ensure strictly increasing x values so spline interpolation stays well-defined.
    for i in range(1, len(cleaned)):
        if cleaned[i][0] <= cleaned[i - 1][0]:
            raise ValueError("Tone curve control points must have distinct x coordinates.")
    return cleaned


class FilmSimSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    profile_id: str | None = Field(
        default=None,
        description="Film simulation / .cube LUT profile ID (None = neutral, no LUT).",
    )
    strength: float = Field(default=1.0, ge=0.0, le=1.0)


class WhiteBalanceSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    temp_shift: float = Field(
        default=0.0,
        ge=-4000.0,
        le=4000.0,
        description="Relative color temperature shift in Kelvin from As-Shot WB.",
    )
    tint: float = Field(
        default=0.0,
        ge=-100.0,
        le=100.0,
        description="Green (-100) to Magenta (+100) tint shift.",
    )
    fuji_wb_r: int = Field(
        default=0,
        ge=-9,
        le=9,
        description="Fujifilm 2D WB Shift Red/Cyan axis (-9..+9, relative to As-Shot).",
    )
    fuji_wb_b: int = Field(
        default=0,
        ge=-9,
        le=9,
        description="Fujifilm 2D WB Shift Blue/Amber axis (-9..+9, relative to As-Shot).",
    )


class LightSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    exposure: float = Field(default=0.0, ge=-5.0, le=5.0, description="Exposure offset in EV.")
    contrast: float = Field(default=0.0, ge=-100.0, le=100.0)
    highlights: float = Field(default=0.0, ge=-100.0, le=100.0)
    shadows: float = Field(default=0.0, ge=-100.0, le=100.0)
    whites: float = Field(default=0.0, ge=-100.0, le=100.0)
    blacks: float = Field(default=0.0, ge=-100.0, le=100.0)


class ColorSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    vibrance: float = Field(default=0.0, ge=-100.0, le=100.0)
    saturation: float = Field(default=0.0, ge=-100.0, le=100.0)
    color_chrome: Literal["off", "weak", "strong"] = "off"


class ToneCurveSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    master: list[CurvePoint] = Field(default_factory=lambda: [(0.0, 0.0), (1.0, 1.0)])
    r: list[CurvePoint] | None = None
    g: list[CurvePoint] | None = None
    b: list[CurvePoint] | None = None

    @field_validator("master")
    @classmethod
    def _check_master(cls, value: list[CurvePoint]) -> list[CurvePoint]:
        validated = _validate_curve_points(value)
        assert validated is not None
        return validated

    @field_validator("r", "g", "b")
    @classmethod
    def _check_channel(cls, value: list[CurvePoint] | None) -> list[CurvePoint] | None:
        return _validate_curve_points(value)

    def is_identity(self) -> bool:
        def _is_linear(pts: list[CurvePoint] | None) -> bool:
            if pts is None:
                return True
            return all(abs(x - y) < 1e-6 for x, y in pts)

        return (
            _is_linear(self.master)
            and _is_linear(self.r)
            and _is_linear(self.g)
            and _is_linear(self.b)
        )


class HSLBandAdjustment(BaseModel):
    model_config = ConfigDict(extra="forbid")

    hue: float = Field(default=0.0, ge=-100.0, le=100.0)
    saturation: float = Field(default=0.0, ge=-100.0, le=100.0)
    luminance: float = Field(default=0.0, ge=-100.0, le=100.0)

    def is_neutral(self) -> bool:
        return (
            abs(self.hue) < 1e-6
            and abs(self.saturation) < 1e-6
            and abs(self.luminance) < 1e-6
        )


class DetailSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    clarity: float = Field(default=0.0, ge=-100.0, le=100.0)
    sharpening: float = Field(default=0.0, ge=0.0, le=100.0)
    grain_strength: float = Field(default=0.0, ge=0.0, le=100.0)
    grain_size: Literal["fine", "coarse"] = "fine"
    vignette: float = Field(default=0.0, ge=-100.0, le=100.0)


class GeometrySettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    crop: tuple[float, float, float, float] = Field(
        default=(0.0, 0.0, 1.0, 1.0),
        description="Normalized crop rectangle (x, y, width, height) in [0, 1].",
    )
    straighten_deg: float = Field(default=0.0, ge=-45.0, le=45.0)
    rotate_90: Literal[0, 90, 180, 270] = 0
    flip_h: bool = False
    flip_v: bool = False

    @model_validator(mode="after")
    def _validate_crop(self) -> GeometrySettings:
        x, y, w, h = self.crop
        if not (0.0 <= x < 1.0 and 0.0 <= y < 1.0):
            raise ValueError(f"Crop origin ({x}, {y}) must be in [0.0, 1.0).")
        if not (0.0 < w <= 1.0 and 0.0 < h <= 1.0):
            raise ValueError(f"Crop size ({w}, {h}) must be in (0.0, 1.0].")
        if x + w > 1.0 + 1e-6 or y + h > 1.0 + 1e-6:
            raise ValueError(f"Crop rectangle {self.crop} exceeds normalized bounds [0, 1].")
        return self

    def is_identity(self) -> bool:
        x, y, w, h = self.crop
        return (
            abs(x) < 1e-6
            and abs(y) < 1e-6
            and abs(w - 1.0) < 1e-6
            and abs(h - 1.0) < 1e-6
            and abs(self.straighten_deg) < 1e-6
            and self.rotate_90 == 0
            and not self.flip_h
            and not self.flip_v
        )


def _deep_merge(base: dict[str, Any], patch: dict[str, Any]) -> dict[str, Any]:
    merged = dict(base)
    for key, val in patch.items():
        if isinstance(val, dict) and isinstance(merged.get(key), dict):
            merged[key] = _deep_merge(merged[key], val)
        else:
            merged[key] = val
    return merged


def _flatten_dict(data: dict[str, Any], prefix: str = "") -> dict[str, Any]:
    flat: dict[str, Any] = {}
    for key, val in data.items():
        dotted = f"{prefix}.{key}" if prefix else key
        if isinstance(val, dict):
            if not val:
                flat[dotted] = {}
            else:
                flat.update(_flatten_dict(val, dotted))
        else:
            flat[dotted] = val
    return flat


class EditRecipe(BaseModel):
    """Single source of truth representing all non-destructive adjustments."""

    model_config = ConfigDict(extra="forbid")

    film_sim: FilmSimSettings = Field(default_factory=FilmSimSettings)
    white_balance: WhiteBalanceSettings = Field(default_factory=WhiteBalanceSettings)
    light: LightSettings = Field(default_factory=LightSettings)
    color: ColorSettings = Field(default_factory=ColorSettings)
    tone_curve: ToneCurveSettings = Field(default_factory=ToneCurveSettings)
    hsl: dict[str, HSLBandAdjustment] = Field(default_factory=dict)
    detail: DetailSettings = Field(default_factory=DetailSettings)
    geometry: GeometrySettings = Field(default_factory=GeometrySettings)

    @field_validator("hsl")
    @classmethod
    def _validate_hsl_bands(
        cls, value: dict[str, HSLBandAdjustment]
    ) -> dict[str, HSLBandAdjustment]:
        normalized: dict[str, HSLBandAdjustment] = {}
        for band, adj in value.items():
            key = band.lower()
            if key not in HSL_BANDS:
                raise ValueError(f"Unknown HSL band {band!r}; expected one of {HSL_BANDS}.")
            if not adj.is_neutral():
                normalized[key] = adj
        return normalized

    def canonical_hash(self) -> str:
        payload = json.dumps(
            self.model_dump(mode="json"),
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        return f"sha256:{hashlib.sha256(payload).hexdigest()}"

    def is_neutral(self) -> bool:
        return self == EditRecipe()

    def apply_patch(self, patch: dict[str, Any]) -> EditRecipe:
        """Apply a partial nested dictionary patch and return a validated EditRecipe."""
        merged = _deep_merge(self.model_dump(mode="python"), patch)
        return EditRecipe.model_validate(merged)

    def diff_fields(self, other: EditRecipe) -> list[str]:
        """Return sorted dotted field names where `self` and `other` differ."""
        left = _flatten_dict(self.model_dump(mode="json"))
        right = _flatten_dict(other.model_dump(mode="json"))
        keys = sorted(set(left) | set(right))
        return [k for k in keys if left.get(k) != right.get(k)]


class AgentCullSuggestion(BaseModel):
    model_config = ConfigDict(extra="forbid")

    source_agent: str
    suggested_flag: Literal["unflagged", "pick", "reject"] | None = None
    suggested_rating: int | None = Field(default=None, ge=0, le=5)
    rationale: str = ""
    created_at: str = Field(default_factory=_utc_now_iso)


class CullingState(BaseModel):
    model_config = ConfigDict(extra="forbid")

    rating: int = Field(default=0, ge=0, le=5)
    flag: Literal["unflagged", "pick", "reject"] = "unflagged"
    agent_cull_suggestion: AgentCullSuggestion | None = None


class Snapshot(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: str
    name: str
    created_at: str = Field(default_factory=_utc_now_iso)
    recipe: EditRecipe


class EditProposal(BaseModel):
    model_config = ConfigDict(extra="forbid")

    proposal_id: str
    source_agent: str
    title: str
    rationale: str
    created_at: str = Field(default_factory=_utc_now_iso)
    base_recipe_hash: str
    proposed_recipe: EditRecipe
    changed_fields: list[str] = Field(default_factory=list)
    batch_id: str | None = None


class Sidecar(BaseModel):
    model_config = ConfigDict(extra="forbid")

    schema_version: str = "1.0"
    source_file: str
    culling: CullingState = Field(default_factory=CullingState)
    active_recipe: EditRecipe = Field(default_factory=EditRecipe)
    snapshots: list[Snapshot] = Field(default_factory=list)
    pending_proposals: list[EditProposal] = Field(default_factory=list)


class FolderState(BaseModel):
    model_config = ConfigDict(extra="forbid")

    schema_version: str = "1.0"
    sort_by: Literal["name", "mtime", "rating"] = "name"
    sort_desc: bool = False
    min_rating: int = Field(default=0, ge=0, le=5)
    flag_filter: Literal["all", "pick", "reject", "unflagged"] = "all"
    file_type_filter: Literal["all", "raw", "raster"] = "all"


class RecipePreset(BaseModel):
    model_config = ConfigDict(extra="forbid")

    schema_version: str = "1.0"
    preset_id: str
    name: str
    description: str = ""
    author: str = "user"
    created_at: str = Field(default_factory=_utc_now_iso)
    recipe: EditRecipe
