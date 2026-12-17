---
name: koma-photo-editor
description: End-to-end Fujifilm-first photo editing, inspection, culling, and non-destructive proposal workflow using Koma Photo Studio's Metal GPU MCP server (both Live Studio IPC and Headless GPU modes).
---

# Koma Photo Editor Workflow

Use this skill whenever the user wants to inspect, analyze, grade, cull, batch-match, or export photos with **Koma Photo Studio** (`koma` MCP server).

## 1. Two Operating Modes (Automatic)

The `koma` MCP server automatically detects whether `Koma.app` is running via its Unix domain socket (`~/Library/Caches/koma/ipc.sock`):

- **Live Studio Mode (`mode: "live"`)**: `Koma.app` is open. `get_studio_state` returns the active folder, active photo, and selected photos. Submitting `propose_edit`, `propose_batch_edits`, or `propose_culling_flags` pushes updates straight into the live SwiftUI + Metal GUI with Before/After split compare, A/B variant pills, and amber slider delta badges.
- **Headless GPU Mode (`mode: "headless"`)**: `Koma.app` is closed. Metal GPU decoding, histogram analysis, preview rendering, non-destructive sidecar proposals (`.koma/<filename>.json`), and exports still run at full GPU speed. Proposals wait cleanly in the sidecar and appear automatically the next time the user opens that folder in `Koma.app`.

## 2. Mandatory Inspect-Before-Edit Loop

Never propose blind edits. Always gather objective context and visually inspect the image first:

1. **Discover context**:
   - Call `get_studio_state` first to see whether Koma is `"live"` or `"headless"`, what folder is open, and which photo(s) are active/selected.
   - Call `list_photos` (optionally filtering by `folder_path`, `file_type`, `min_rating`, `flag`, or `has_proposals`) when surveying a folder or when no active photo is selected.
   - Call `list_film_profiles` to confirm available `.cube` 3D LUT profiles and saved presets.
2. **Inspect the target photo (all 3 before editing)**:
   - `get_photo_metadata` — reads EXIF, decoded Fujifilm MakerNotes, current `active_recipe`, culling state, pending proposals, and snapshots.
   - `get_photo_analysis` — runs Metal GPU rendering and returns 256-bin RGB/Luma histograms, shadow/highlight clipping percentages, dynamic range (`p01`..`p99`), and dominant colors.
   - `render_photo_preview` — renders a downscaled Display P3 / sRGB JPEG/PNG preview so you can visually evaluate composition, skin tones, lighting, and color balance before designing a grade.
3. **Optionally self-check your candidate recipe**:
   - Pass `recipe_patch` to `get_photo_analysis` or `render_photo_preview` to verify your grade doesn't clip highlights/shadows or introduce color casts before submitting to the user.

## 3. Fujifilm MakerNotes & Color Science Discipline

Koma is built around a linear Display P3 Metal pipeline with first-class Fujifilm support:

- **Respect in-camera MakerNotes (`metadata.fuji`)**:
  - Check `film_mode`, `wb_shift_r`, `wb_shift_b`, `dynamic_range` (`DR100`/`DR200`/`DR400`), `highlight_tone`, `shadow_tone`, `color_chrome_effect`, `color_chrome_fx_blue`, `grain_roughness`, and `grain_size`.
  - **Avoid double-applying WB shift**:
    - On RAW (`.RAF`) files, Apple's `CIRAWFilter` already decodes using the camera's As-Shot white balance (which includes in-camera WB shift). Start `white_balance.fuji_wb_r` / `fuji_wb_b` at `0` unless you are making an *additional creative delta* from the shot's As-Shot look.
    - On SOOC JPEGs (`.JPG` / `.jpeg`), the camera's film simulation, tone curve, and WB shift are already baked into the pixels—apply gentle finishing adjustments rather than stacking a full-strength LUT on top unless intentionally restyling.
- **Official Fujifilm F-Log / F-Log2 / F-Log2C 3D `.cube` Film Simulations** (`film_sim.profile_id`, `strength` in `0.0...1.0`):
  - Koma ships **zero synthetic starter LUTs** and instead natively evaluates user-imported official Fujifilm **F-Log**, **F-Log2**, and **F-Log2C** `.cube` packs (with exact Data Sheet log OETF and Display P3 → F-Gamut / F-Gamut C matrices) plus any custom `.cube` LUTs installed in `~/.config/koma/luts/`.
  - **Always call `list_film_profiles` first** to inspect which LUT profiles are actually installed before setting `film_sim.profile_id`.
  - Canonical alias IDs (`provia`, `velvia`, `astia`, `classic_chrome`, `classic_neg`, `reala_ace`, `pro_neg_std`, `pro_neg_hi`, `eterna`, `eterna_bleach_bypass`, `nostalgic_neg`, `acros`) automatically resolve to matching official Fujifilm LUT files when installed; if no LUTs are imported yet, omit `film_sim.profile_id` (or leave `null`) and craft the look with Koma's linear Tone Curve, 8-band HSL, Color Chrome, WB Shift, and Grain controls.
- **Fujifilm Creative Controls**:
  - **2D Fuji WB Shift**: `white_balance.fuji_wb_r` (`-9..+9`, Cyan ↔ Red) and `white_balance.fuji_wb_b` (`-9..+9`, Yellow ↔ Blue), plus `temp_shift` (`-4000..+4000`) and `tint` (`-100..+100`).
  - **Color Chrome**: `color.color_chrome` (`"off"`, `"weak"`, `"strong"`) to deepen luminance in highly saturated reds, blues, and foliage without clipping.
  - **Monotonic Cubic Tone Curve**: `tone_curve.master` (and optional `r`, `g`, `b` channels) using strictly increasing `[x, y]` control points in `[0.0, 1.0]` (e.g., `[[0.0, 0.02], [0.25, 0.22], [0.75, 0.78], [1.0, 0.98]]`).
  - **Detail & Organic Grain**: `detail.clarity`, `detail.sharpening`, `detail.grain_strength` (`0..100`), `detail.grain_size` (`"fine"` or `"coarse"`), `detail.vignette` (`-100..+100`).

## 4. Exact `EditRecipe` Patch Schema Reference

`EditRecipe` strictly rejects unknown keys. Use only these top-level sections and keys inside `recipe_patch`:

```json
{
  "film_sim": { "profile_id": "classic_neg", "strength": 0.9 },
  "white_balance": { "temp_shift": 0, "tint": 0, "fuji_wb_r": 2, "fuji_wb_b": -2 },
  "light": { "exposure": 0.15, "contrast": 10, "highlights": -20, "shadows": 15, "whites": 5, "blacks": -5 },
  "color": { "vibrance": 8, "saturation": 0, "color_chrome": "weak" },
  "tone_curve": {
    "master": [[0.0, 0.0], [0.25, 0.23], [0.75, 0.77], [1.0, 1.0]]
  },
  "hsl": {
    "blue": { "hue": -4, "saturation": -8, "luminance": -6 }
  },
  "detail": { "clarity": 8, "sharpening": 12, "grain_strength": 15, "grain_size": "fine", "vignette": -8 },
  "geometry": {
    "crop": [0.0, 0.0, 1.0, 1.0],
    "straighten_deg": 0.0,
    "rotate_90": 0,
    "flip_h": false,
    "flip_v": false,
    "perspective_vertical": 0.0,
    "perspective_horizontal": 0.0,
    "perspective_aspect": 0.0,
    "perspective_scale": 100.0,
    "constrain_crop": true
  }
}
```

Valid `hsl` bands: `red`, `orange`, `yellow`, `green`, `aqua`, `blue`, `purple`, `magenta` (each `hue`, `saturation`, `luminance` in `-100..100`).
Valid `geometry` perspective ranges: `perspective_vertical` (`-100..100`, positive widens converging top of upward-shot buildings), `perspective_horizontal` (`-100..100`), `perspective_aspect` (`-100..100`), `perspective_scale` (`50..150`, default `100`), `constrain_crop` (`true`/`false`, default `true` auto-crops blank warped corners).

## 5. Non-Destructive Proposal, Batch & Culling Rules

- **Single photo edits — always use `propose_edit`**:
  - Prefer submitting **2 distinct A/B variants** via the `variants` array (`[{title, rationale, recipe_patch}, ...]`), e.g. a faithful natural grade alongside a stylized Fujifilm look, so the user can toggle A/B pills and Before/After split in Koma Studio.
  - Keep titles concise (3–6 words) and write clear plain-English rationales grounded in what you observed in the metadata, histogram, and preview.
  - Use `clear_proposals` if the user asks to dismiss stale proposals before sending a fresh set.
- **Multi-photo sets — use `propose_batch_edits`**:
  - Group consistent series adjustments under one batch (`photo_paths` + shared `recipe_patch`, or per-photo `items`) so the user can review and selectively accept in Koma's Batch Review Drawer.
- **Culling — use `propose_culling_flags` only**:
  - Pass `suggestions: [{photo_path, suggested_flag, suggested_rating, reason, confidence?}]`.
  - Never modify or assume permission to overwrite user ratings/flags.
- **Presets — use `save_recipe_preset`**:
  - When the user asks to save a reusable look, call `save_recipe_preset` so it persists and refreshes live in Koma's Presets sidebar.
- **Exports — require explicit confirmation**:
  - Never call `export_photos` until the user explicitly asks to export. Always pass `confirm_export: true`, write to a non-destructive `output_dir` (e.g., `exports/`), and never target source originals.

## 6. MCP Tool Reference (12 Tools)

| Tool | Purpose |
| :--- | :--- |
| `get_studio_state` | Current mode (`live`/`headless`), open folder, active photo, selected photos |
| `list_photos` | Folder inventory with RAW+JPEG pairing, ratings, flags, sidecar & proposal counts |
| `get_photo_metadata` | EXIF, Fujifilm MakerNotes, active `EditRecipe`, culling state, proposals, snapshots |
| `get_photo_analysis` | GPU 256-bin RGB/Luma histograms, clipping %, DR span, dominant palette |
| `render_photo_preview` | Downscaled GPU preview image block (current recipe, `recipe_patch`, or `proposal_id`) |
| `propose_edit` | Submit single edit or A/B `variants` into `pending_proposals` (never mutates `active_recipe`) |
| `clear_proposals` | Dismiss one `proposal_id` or clear all pending proposals on a photo |
| `list_film_profiles` | Discover built-in/custom `.cube` 3D LUTs and saved presets |
| `save_recipe_preset` | Save reusable recipe preset JSON and refresh live GUI |
| `propose_batch_edits` | Submit grouped batch proposals (`batch_id`) across multiple photos |
| `propose_culling_flags` | Submit non-destructive `agent_cull_suggestion` flags/ratings with rationale |
| `export_photos` | Full-res non-destructive export (`jpeg`/`png`/`tiff16`/`heic`); requires `confirm_export: true` |
