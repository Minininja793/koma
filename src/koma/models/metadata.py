"""Metadata models for standard EXIF, Fujifilm MakerNotes, and folder entries."""

from __future__ import annotations

from pathlib import Path
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field

from koma.models.recipe import ColorSettings, DetailSettings, EditRecipe, FilmSimSettings


class FujiMakerNotes(BaseModel):
    """Parsed Fujifilm-specific EXIF MakerNotes."""

    model_config = ConfigDict(extra="forbid")

    film_mode: str | None = None
    film_mode_raw: int | None = None
    dynamic_range: str | None = None
    development_dynamic_range: int | None = None
    highlight_tone: float | None = None
    shadow_tone: float | None = None
    saturation_mode: str | None = None
    white_balance_mode: str | None = None
    wb_shift_r: int | None = None
    wb_shift_b: int | None = None
    grain_roughness: str | None = None
    grain_size: str | None = None
    color_chrome_effect: str | None = None
    color_chrome_fx_blue: str | None = None
    sharpness: str | None = None
    noise_reduction: str | None = None
    raw_tags: dict[str, str] = Field(default_factory=dict)


class PhotoMetadata(BaseModel):
    """Combined standard EXIF and Fujifilm MakerNotes metadata for a photo."""

    model_config = ConfigDict(extra="forbid")

    file_path: str
    filename: str
    file_type: Literal["raw", "raster"]
    extension: str
    file_size_bytes: int
    width: int | None = None
    height: int | None = None
    camera_make: str | None = None
    camera_model: str | None = None
    lens_model: str | None = None
    iso: int | None = None
    shutter_speed: str | None = None
    aperture: float | None = None
    focal_length_mm: float | None = None
    date_taken: str | None = None
    orientation: int = 1
    fuji: FujiMakerNotes | None = None


class PhotoEntry(BaseModel):
    """Lightweight directory entry returned when listing a photo folder."""

    model_config = ConfigDict(extra="forbid")

    filename: str
    path: str
    file_type: Literal["raw", "raster"]
    extension: str
    file_size_bytes: int
    mtime: float
    paired_companion: str | None = Field(
        default=None,
        description="Filename of a matching RAW/JPEG companion sharing the same case-insensitive stem.",
    )
    has_sidecar: bool = False
    rating: int = 0
    flag: Literal["unflagged", "pick", "reject"] = "unflagged"
    is_edited: bool = False
    pending_proposal_count: int = 0


_FILM_MODE_TO_PROFILE: dict[str, str] = {
    "provia": "provia",
    "standard": "provia",
    "velvia": "velvia",
    "vivid": "velvia",
    "astia": "astia",
    "soft": "astia",
    "classic chrome": "classic_chrome",
    "classic neg": "classic_neg",
    "classic negative": "classic_neg",
    "acros": "acros",
    "monochrome": "acros",
    "b&w": "acros",
    "eterna": "eterna",
    "cinema": "eterna",
    # Closest starter profile mappings for newer sims until dedicated LUTs are added
    "reala ace": "provia",
    "nostalgic neg": "classic_neg",
    "pro neg hi": "astia",
    "pro neg std": "astia",
    "eterna bleach bypass": "classic_chrome",
}


def map_fuji_film_mode_to_profile(film_mode: str | None) -> str | None:
    """Map a parsed Fujifilm FilmMode string to a built-in starter LUT profile ID."""
    if not film_mode:
        return None
    lower = film_mode.lower()
    for needle, profile_id in _FILM_MODE_TO_PROFILE.items():
        if needle in lower:
            return profile_id
    return None


def recipe_from_camera_metadata(metadata: PhotoMetadata) -> EditRecipe:
    """Build an opt-in starting EditRecipe from Fujifilm MakerNotes.

    Note: `fuji_wb_r` and `fuji_wb_b` intentionally remain (0, 0) because LibRaw
    decoding with `use_camera_wb=True` already incorporates the camera's As-Shot
    white balance multipliers (including in-camera WB fine-tune).
    """
    fuji = metadata.fuji
    if fuji is None:
        return EditRecipe()

    profile_id = map_fuji_film_mode_to_profile(fuji.film_mode)

    color_chrome: Literal["off", "weak", "strong"] = "off"
    if fuji.color_chrome_effect:
        cc = fuji.color_chrome_effect.lower()
        if "strong" in cc:
            color_chrome = "strong"
        elif "weak" in cc:
            color_chrome = "weak"

    grain_strength = 0.0
    if fuji.grain_roughness:
        gr = fuji.grain_roughness.lower()
        if "strong" in gr:
            grain_strength = 50.0
        elif "weak" in gr:
            grain_strength = 22.0

    grain_size: Literal["fine", "coarse"] = "fine"
    if fuji.grain_size and "large" in fuji.grain_size.lower():
        grain_size = "coarse"

    return EditRecipe(
        film_sim=FilmSimSettings(profile_id=profile_id, strength=1.0),
        color=ColorSettings(color_chrome=color_chrome),
        detail=DetailSettings(grain_strength=grain_strength, grain_size=grain_size),
    )


def photo_stem_key(path: str | Path) -> str:
    """Case-insensitive stem key for RAW+JPEG companion detection."""
    return Path(path).stem.casefold()
