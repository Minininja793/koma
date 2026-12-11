# Phase 2 Handoff: PySide6 Desktop App (Unified Studio UX)

> **Status:** Phase 1 (Core Engine, Fujifilm Pipeline, Sidecars & CLI) is complete and verified (`30/30 pytest`, `ruff`, `mypy` passing).  
> **Reference Spec:** [`specification.md`](../specification.md) (Sections 6, 8, and 9 — Phase 2).

---

## 1. Phase 1 Design Decisions Locked In

1. **Working Color Space:** Internal `float32` buffers are **Linear Display P3** (`rawpy.ColorSpace.P3D65` for RAW, ICC-aware conversion for rasters). Standard `.cube` 3D LUTs convert cleanly `Linear P3 -> Linear sRGB -> sRGB [0,1] -> LUT -> Linear sRGB -> Linear P3` while preserving linear highlight headroom `> 1.0`.
2. **Complete Section 4.3 Engine Already Built:** `CpuNumpyBackend` implements all 8 stages: White Balance + Fujifilm 2D R/B Shift (`-9..+9`), Exposure/Highlights/Shadows/Whites/Blacks/Contrast, `.cube` 3D LUT (tetrahedral interpolation + strength), Color Chrome (`off`/`weak`/`strong`), Vibrance/Saturation, monotonic cubic Hermite RGB Tone Curve (Master/R/G/B), 8-band HSL Color Mixer, Clarity, X-Trans-safe Luminance Sharpening, deterministic Film Grain (`fine`/`coarse`), Vignette, and Geometry (90° rotate, H/V flip, Straighten, Crop).
3. **Neutral Default + Opt-In Camera Baseline:** New photos start with a strictly neutral `EditRecipe()`. Call `recipe_from_camera_metadata(metadata)` to apply in-camera Fujifilm MakerNotes (`FilmMode`, Color Chrome, Grain). `fuji_wb_r`/`fuji_wb_b` intentionally remain `(0, 0)` relative to As-Shot WB because `rawpy`'s `use_camera_wb=True` already incorporates the camera's baked-in WB shift.
4. **RAW+JPEG Pairing & Sidecars:** Sidecars are keyed strictly by exact filename (`.koma/<filename>.json`, created lazily on write only). `SidecarStore.list_folder_photos()` populates `paired_companion` via case-insensitive stem matching (e.g., `DSCF0475.raf` ↔ `DSCF0475.JPG`) so the UI can optionally stack or compare RAW vs SOOC JPEG.
5. **In-Memory Undo + Persisted Snapshots:** `UndoStack` tracks labeled per-session transitions; only explicit named `snapshots` are persisted in `.koma/<filename>.json`.
6. **Fast 40MP X-Trans Proxy Decoding:** `load_image(path, proxy_long_edge=1600)` automatically uses LibRaw `half_size=True` whenever `max(full_w, full_h) >= proxy_long_edge * 2` (~1.3s vs ~22.3s on 40MP Fujifilm X-E5 `.RAF` files).
7. **Compute Stack:** Vectorized NumPy + OpenCV in Phase 1; `numba` is an optional extra (`[project.optional-dependencies] accel`) reserved for Phase 4 profiling if needed.

---

## 2. Ready-to-Use Core APIs for Phase 2 UI

- **Rendering & Decoding (`koma.engine`):**
  - `CpuNumpyBackend`: `load_source(path, proxy_long_edge=1600)`, `render_preview(loaded, recipe, output_color_space="display_p3") -> uint8 HxWx3`, `render_full(...)`, `compute_histogram(rgb_u8) -> PhotoAnalysis`.
  - `LutRegistry`: `list_profiles() -> list[LutInfo]` (7 starter 33³ `.cube` LUTs in `assets/luts/` + `luts/` + `~/.config/koma/luts/`).
  - `read_photo_metadata(path) -> PhotoMetadata` (standard EXIF + pure-Python Fujifilm MakerNotes directly from `.RAF` embedded JPEG headers).
  - `export_photo(source, output, recipe, backend, ExportOptions(...)) -> ExportResult`.
- **Models (`koma.models`):**
  - `EditRecipe` (with `apply_patch()`, `diff_fields()`, `canonical_hash()`, `is_neutral()`), `Sidecar`, `Snapshot`, `EditProposal`, `CullingState`, `FolderState`, `RecipePreset`, `PhotoMetadata`, `PhotoEntry`, `recipe_from_camera_metadata`.
- **Storage & Caching (`koma.storage`):**
  - `SidecarStore`: `list_folder_photos()`, `load_sidecar()`, `save_sidecar()`, `load_folder_state()`, `save_folder_state()`, `create_snapshot()`, `add_proposal()`, `accept_proposal()`, `dismiss_proposal()`, `clear_proposals()`.
  - `UndoStack`: labeled `push()`, `undo()`, `redo()`.
  - `PresetStore`: `save_preset()`, `load_preset()`, `list_presets()`, `delete_preset()`.
  - `ProxyLRUCache(max_items=5)` and `ThumbnailCache()` (`~/Library/Caches/koma/thumbnails/`).

---

## 3. Environment Setup for Phase 2

`PySide6` is already declared in `pyproject.toml` under the `gui` optional extra. To enable it:

```bash
cd /Users/hechangli/Documents/AIos/photo-editing
uv sync --extra gui
```

Also add the GUI entrypoint to `pyproject.toml` when creating `src/koma/ui/app.py`:

```toml
[project.scripts]
koma = "koma.ui.app:main"
koma-cli = "koma.cli:main"
```

Verify everything anytime with:

```bash
uv run pytest -v
uv run ruff check src tests scripts
uv run mypy src/koma
```

---

## 4. Phase 2 Build Checklist (from `specification.md`)

- [ ] Neutral dark studio QSS theme (`assets/styles/dark_studio.qss`, `#1A1A1A` canvas, `#242424` panels, `#333333` hairlines, emerald/amber accents).
- [ ] `src/koma/ui/app.py` — `MainWindow` with folder picker, view switching (`G` Grid / `D` Develop), Export dialog, keyboard shortcuts (`\`, `1`–`5`, `P`/`X`/`U`, `C`, `G`, `D`, `Cmd+Z`/`Cmd+Shift+Z`).
- [ ] `src/koma/ui/grid_view.py` — Virtualized thumbnail grid, background thumbnail worker using `ThumbnailCache`, top filter bar (Rating, Flag, RAW/Raster, Has Proposal), and Preset/Recipe browser sidebar.
- [ ] `src/koma/ui/filmstrip.py` — Bottom photo strip + Copy/Paste/Batch Sync edits.
- [ ] `src/koma/ui/develop_view.py` & `widgets/split_canvas.py` — Responsive `1600px` proxy canvas (worker thread + debounced slider updates), zoom/pan, hold-`\` & draggable Before/After split, clipping overlay, interactive Crop/Straighten overlay.
- [ ] `src/koma/ui/panels/develop_sidebar.py` — Single unified collapsible sidebar with plain-English hover tooltips:
  1. Live RGB Histogram + Fujifilm EXIF/MakerNote card + "Apply Camera Baseline" button
  2. Film Look (live Film Simulation thumbnail strip + Strength + Grain + Color Chrome + custom `widgets/wb_grid.py` 2D R/B pad)
  3. Light & Tone (Exposure, Contrast, Highlights, Shadows, Whites, Blacks)
  4. Color (Temperature, Tint, Vibrance, Saturation)
  5. Tone Curve (`widgets/tone_curve.py` interactive spline editor for Master/R/G/B)
  6. HSL Color Mixer (8 hue pills + H/S/L sliders)
  7. Detail & Optics (Clarity, X-Trans Sharpening, Vignette)
  8. Crop & Straighten (aspect presets, straighten dial, rotate/flip)
- [ ] Full `UndoStack`, Snapshots manager, Presets save/apply, Copy/Paste/Batch Sync, and GUI tests (headless Qt / `QT_QPA_PLATFORM=offscreen`).
