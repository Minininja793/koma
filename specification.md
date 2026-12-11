# Specification: Koma *(working title)* — Lightweight Fujifilm-First Agentic Photo Studio

> **Project Location:** `/Users/hechangli/Documents/AIos/photo-editing/`  
> **Target Platform:** macOS (Apple Silicon & Intel), local Python CLI via `uv`  
> **Version Target:** v1.0 (MVP)

---

## 1. Vision & Design Principles

**Koma** is a lightweight, beginner-friendly desktop photo editor inspired by Adobe Lightroom, built with a **Fujifilm-first RAW pipeline** and **first-class external agent support (MCP)** while keeping **human control at the center**.

### Core Pillars
1. **User Control First, Agentic by Design:** No bloated built-in chatbot. Users edit directly with tactile, non-destructive controls. External AI agents (such as Antigravity) connect via a Model Context Protocol (MCP) bridge to inspect photos and submit *non-destructive edit proposals* that users can visually diff, learn from, tweak, accept, or revert.
2. **Fujifilm-First Image Pipeline:** Purpose-built support for Fujifilm `.RAF` (X-Trans & Bayer) files, EXIF MakerNotes (in-camera Film Simulation, WB Shift, Dynamic Range), 3D LUT (`.cube`) film profiles, and Fujifilm-native creative dials alongside standard tone/color tools.
3. **Approachable Full-Control Studio:** Exposes the full editing toolkit in a single uncluttered, collapsible sidebar—made intuitive for beginners through visual Film Simulation previews, clear section grouping, plain-English hover explanations, and educational agent rationales rather than hiding controls behind separate modes.
4. **Lightweight & Hackable:** Pure Python + PySide6 + NumPy/OpenCV prototype with folder-based browsing (zero mandatory catalog import), human-readable JSON sidecars, and a pluggable `RenderBackend` interface designed to support a future GPU (`wgpu-py`/Metal) or C++ backend without architectural rewrites.

---

## 2. Target Scope

### In Scope (v1.0)
- **File Formats:**
  - **Camera RAW:** Fujifilm `.RAF` (primary focus, X-Trans-safe demosaicing) plus general RAW formats supported by LibRaw (`.CR2`, `.CR3`, `.NEF`, `.ARW`, `.DNG`).
  - **Standard Raster:** `.JPG`/`.JPEG`, `.PNG`, `.TIFF` (8-bit & 16-bit), `.HEIC`/`.HEIF`.
- **Non-Destructive Develop Engine:**
  - Fujifilm Film Simulation / 3D LUT (`.cube`) profile engine.
  - Fujifilm-native controls: White Balance Shift (2D Red/Blue grid), Film Grain (strength & roughness), Color Chrome Effect.
  - Core Light & Tone: Exposure, Contrast, Highlights, Shadows, Whites, Blacks.
  - Core Color: White Balance (Temperature & Tint), Vibrance, Saturation.
  - Advanced Controls: RGB Tone Curve, HSL Color Mixer (8 color bands: Red, Orange, Yellow, Green, Aqua, Blue, Purple, Magenta), Detail (Clarity/Texture, X-Trans-safe Sharpening, Vignette).
  - Geometry: Crop (free & aspect-ratio presets: Original, 1:1, 4:5, 3:2, 16:9), Straighten/Rotate, Flip H/V.
  - Presets & Fujifilm Recipes (save, apply, export/import JSON), Copy/Paste edits, Batch Sync across selected photos.
- **Library & Organization:**
  - Folder-based browser (Grid View + Develop View with Filmstrip)—no import step required.
  - Basic culling: 1–5 star ratings, Pick / Reject / Unflagged status, filter bar.
  - Non-destructive JSON sidecars stored in a hidden per-folder directory (`.koma/`).
- **External Agent Integration (Full Studio MCP Bridge):**
  - Works **live** when the desktop app is open (via local IPC) and **headlessly** on any photo folder when the app is closed.
  - Supports image/EXIF/histogram inspection, single and A/B edit proposals with plain-English rationales, batch consistency proposals, and culling flag suggestions.
- **Export:**
  - Full-resolution export to JPEG (configurable quality), PNG, and 16-bit TIFF with sRGB / Display P3 ICC profile embedding, resize options, and EXIF preservation.

### Out of Scope for v1.0 (Planned for v2+)
- Local adjustments: linear/radial gradient masks, freehand brush masks, spot healing/clone stamp.
- AI semantic masking (auto subject/sky/background segmentation).
- GPU-accelerated real-time rendering backend (`wgpu-py` / Metal shaders) and/or C++20 native extension.
- Lens distortion / chromatic aberration database profiles (Lensfun).
- Standalone macOS `.app` / `.dmg` installer bundling.

---

## 3. System Architecture

The application is structured into four cleanly decoupled layers so the GUI, CLI, and MCP server all share the exact same image engine and storage layer:

```
┌────────────────────────────┐      ┌──────────────────────────────────┐
│   Desktop GUI (PySide6)    │      │   External Agent (Antigravity)   │
│  • Grid & Develop Views    │      │        via MCP (stdio)           │
│  • Unified Develop Sidebar │      └────────────────┬─────────────────┘
│  • Proposal Diff & Review  │                       │
└─────────────┬──────────────┘                       ▼
              │                       ┌──────────────────────────────────┐
              │   Local Unix Socket   │        Koma MCP Server           │
              │◄───── (JSON-RPC) ────►│  • Live mode (forwards to GUI)   │
              │   when GUI is open    │  • Headless mode (direct engine) │
              ▼                       └────────────────┬─────────────────┘
┌──────────────────────────────────────────────────────┴─────────────────┐
│                       Core Domain & Engine Layer                       │
│  • EditRecipe (Pydantic schema)   • ProposalManager & UndoStack        │
│  • MetadataReader (Fuji EXIF)     • SidecarStore (.koma/*.json)        │
│  • RenderBackend (ABC) ──► CpuNumpyBackend (v1) / WgpuMetalBackend(v2) │
│  • RawLoader (rawpy/LibRaw)       • Exporter (JPEG/PNG/TIFF + EXIF)    │
└────────────────────────────────────────────────────────────────────────┘
```

### Key Architectural Invariants
1. **Single Source of Truth (`EditRecipe`):** Every edit—whether made by a user dragging a slider, applying a preset, or an agent submitting a proposal—produces a validated, versioned `EditRecipe` JSON object.
2. **Never Mutate Originals:** Source files (e.g., `raw/*.RAF`) are strictly read-only. All edits, snapshots, ratings, and pending agent proposals live in `.koma/` sidecars.
3. **Pluggable `RenderBackend`:** The rendering pipeline implements a strict interface (`load_source`, `render_preview`, `render_full`, `compute_histogram`). v1 implements `CpuNumpyBackend`; v2 can drop in `WgpuMetalBackend` without touching the UI, sidecar schema, or MCP layer.
4. **Live + Headless Parity:** If the GUI is open for a folder, the MCP server communicates over a local Unix domain socket (`~/Library/Caches/koma/ipc.sock`) so proposals appear instantly in the UI. If the GUI is closed, the MCP server reads/writes `.koma/` sidecars directly and renders previews headlessly with the same `RenderBackend`.

---

## 4. Image Processing & Fujifilm Pipeline

### 4.1 Decoding & Working Color Space
- **Fujifilm `.RAF` Decoding (`rawpy` / LibRaw):**
  - Use **X-Trans-aware demosaicing** (`DemosaicAlgorithm.DHT` or `Markesteijn` / LibRaw default X-Trans path) rather than generic Bayer interpolation.
  - Decode into **16-bit linear RGB** (`output_bps=16`, `gamma=(1, 1)`, `no_auto_bright=True`, `use_camera_wb=True`) and normalize to `float32` in `[0.0, 1.0+]` (preserving highlight headroom for recovery).
- **Standard Images (JPEG/PNG/TIFF/HEIC):**
  - Loaded via `Pillow` + `pillow-heif` + `tifffile`, converted to `float32` linear RGB (applying inverse sRGB / Display P3 transfer curve).
- **Interactive Proxy Strategy (Performance):**
  - Upon opening a photo, generate and cache a **float32 working proxy** (default `1600px` long edge, configurable `1200px`–`2400px`) in RAM (LRU cache of last 5 opened photos).
  - Slider drags re-evaluate the vectorized NumPy/OpenCV/Numba pipeline on the `1600px` proxy for responsive (~30–60 fps) feedback on Apple Silicon, with debounced full-resolution preview on zoom (`100%` loupe) and full-resolution rendering on export.

### 4.2 Fujifilm EXIF & MakerNotes Parsing
Extract standard EXIF (camera body, lens, ISO, shutter, aperture, focal length, timestamp) plus Fujifilm-specific MakerNotes (via `exifread` / custom Fujifilm MakerNote tags, with optional `exiftool` fallback if installed):
- `FilmMode` (e.g., Provia, Velvia, Astia, Classic Chrome, Classic Neg, Acros, Eterna, Nostalgic Neg, Reala Ace)
- `DynamicRange` / `DevelopmentDynamicRange` (DR100, DR200, DR400)
- `HighlightTone`, `ShadowTone`, `Saturation` / `Color`
- `WhiteBalance` & `WhiteBalanceFineTune` (Red/Blue shift coordinates)
- `GrainEffectRoughness`, `GrainEffectSize`, `ColorChromeEffect`, `ColorChromeFXBlue`

On first open of a `.RAF` file, Koma displays the camera's original Fujifilm settings in the inspector and optionally maps the camera's `FilmMode` + `WBShift` as the starting baseline recipe.

### 4.3 Deterministic Non-Destructive Pipeline Order
Every render evaluates operations in a fixed, mathematically deterministic order on `float32` RGB buffers:

1. **White Balance & Fuji WB Shift** (linear space):
   - Temperature (Kelvin shift) + Tint (Green/Magenta).
   - **Fujifilm 2D WB Shift Grid** (`red_shift` `-9..+9`, `blue_shift` `-9..+9`), mapping directly to familiar Fujifilm camera shifts.
2. **Exposure & Basic Tone** (linear → perceptual working space):
   - Exposure (`-5.0` to `+5.0` EV, multiplicative `2^EV` in linear space).
   - Highlights, Shadows, Whites, Blacks (smooth luminance-weighted tonal masks preserving color ratios).
   - Contrast (pivoted S-curve around mid-gray).
3. **Film Simulation / 3D LUT Engine:**
   - Supports standard `.cube` 3D LUT files (17³, 33³, 65³) evaluated via **tetrahedral interpolation** (accelerated with Numba/vectorized NumPy) with adjustable **Strength** (`0%–100%`).
   - Ships with a starter library of open/custom Fujifilm-inspired `.cube` profiles (e.g., *Standard / Provia-inspired*, *Vivid / Velvia-inspired*, *Soft / Astia-inspired*, *Classic Chrome-inspired*, *Classic Neg-inspired*, *Acros Monochrome-inspired*, *Eterna Cinema-inspired*). Users can also drop custom `.cube` LUTs into `~/.config/koma/luts/` or `photo-editing/luts/`.
4. **Fujifilm Color Chrome & Global Color:**
   - **Color Chrome Effect** (`Off / Weak / Strong`): selectively deepens luminance and enriches saturation of highly saturated tones without clipping.
   - **Vibrance** (protects skin tones and already-saturated hues) & **Saturation**.
5. **Advanced Tone & Color (when non-default):**
   - **RGB Tone Curve** (cubic Hermite / monotonic spline with control points for Master, R, G, B).
   - **HSL Color Mixer** (8 hue bands with smooth Gaussian/cosine overlap; Hue, Saturation, Luminance offsets).
6. **Detail, Film Grain & Optics:**
   - **Clarity / Texture** (local mid-tone contrast via fast bilateral/guided filter).
   - **X-Trans-Safe Sharpening** (luminance-only unsharp mask / Richardson-Lucy-style low-radius edge sharpening with threshold to avoid Fujifilm X-Trans "worm" artifacts).
   - **Fujifilm-Style Film Grain** (luminance-weighted organic procedural noise with `strength` and `size/roughness` controls, stronger in midtones/shadows, softer in pure highlights).
   - **Vignette** (radial darkening/brightening around crop center).
7. **Geometry (Applied at Display / Export Stage):**
   - Straighten (`-45°..+45°`), 90° rotation, H/V flip, and Crop rectangle (normalized coordinates `[x, y, w, h]`).
8. **Output Display Transform:**
   - Convert linear/working space to target color space (`sRGB` or `Display P3`), clip/soft-rolloff to `[0, 1]`, quantize to 8-bit (UI/JPEG/PNG) or 16-bit (TIFF).

---

## 5. Data Model & Storage (Folder-Based + Sidecar JSON)

### 5.1 Directory Layout Inside Any Photo Folder
When a user opens `/path/to/shoot/`, Koma creates (only when an edit/rating/proposal is saved) a hidden `.koma/` directory:

```
/path/to/shoot/
├── DSCF1024.RAF                  # Untouched original
├── DSCF1025.RAF
└── .koma/
    ├── folder.json               # Folder-level state (sort order, filters)
    ├── DSCF1024.RAF.json         # Sidecar: active recipe, rating, history, proposals
    └── DSCF1025.RAF.json
```

Thumbnails and decoded preview caches are stored outside the photo folder in `~/Library/Caches/koma/thumbnails/` keyed by `(file_path_hash, mtime, size)`.

### 5.2 Sidecar Schema (`<filename>.json`)
Validated with `Pydantic v2`, human-readable, and diff-friendly:

```json
{
  "schema_version": "1.0",
  "source_file": "DSCF1024.RAF",
  "culling": {
    "rating": 4,
    "flag": "pick",
    "agent_cull_suggestion": null
  },
  "active_recipe": {
    "film_sim": { "profile_id": "classic_chrome", "strength": 1.0 },
    "white_balance": { "temp_shift": 300, "tint": 4, "fuji_wb_r": 2, "fuji_wb_b": -3 },
    "light": { "exposure": 0.35, "contrast": 12, "highlights": -30, "shadows": 25, "whites": 5, "blacks": -10 },
    "color": { "vibrance": 10, "saturation": 0, "color_chrome": "weak" },
    "tone_curve": { "master": [[0, 0], [1, 1]], "r": null, "g": null, "b": null },
    "hsl": {},
    "detail": { "clarity": 8, "sharpening": 20, "grain_strength": 25, "grain_size": "fine", "vignette": -10 },
    "geometry": { "crop": [0.0, 0.0, 1.0, 1.0], "straighten_deg": 0.0, "rotate_90": 0, "flip_h": false, "flip_v": false }
  },
  "snapshots": [
    { "id": "snap_01", "name": "Camera Baseline", "created_at": "...", "recipe": { "..." : "..." } }
  ],
  "pending_proposals": [
    {
      "proposal_id": "prop_a1b2",
      "source_agent": "antigravity",
      "title": "Warm Kyoto Golden Hour",
      "rationale": "Lifted shadows (+25) to recover jacket detail, pulled highlights (-30) for the sky, and applied Classic Chrome with +2R/-3B Fuji WB shift for warm late-afternoon tones.",
      "created_at": "2026-12-10T21:40:00Z",
      "base_recipe_hash": "sha256:...",
      "proposed_recipe": { "..." : "..." },
      "changed_fields": ["film_sim.profile_id", "white_balance.fuji_wb_r", "light.highlights", "light.shadows"]
    }
  ]
}
```

---

## 6. Beginner-Friendly UI & User Experience (PySide6)

### 6.1 Visual Aesthetic
- **Neutral Dark Studio Theme** (`#1A1A1A` canvas background, `#242424` panels, subtle `#333333` hairlines, crisp monochrome typography with Fujifilm-inspired subtle emerald/amber accents) so surrounding UI chrome never biases color perception.
- Keyboard-first ergonomics (`\`: hold/toggle Before/After, `1`–`5`: star rating, `P`/`X`/`U`: Pick/Reject/Unflag, `C`: Crop, `G`: Grid View, `D`: Develop View, `Cmd+Z` / `Cmd+Shift+Z`: Undo/Redo).

### 6.2 Workspace Modes
1. **Grid / Browser View (`G`):**
   - Left sidebar: Quick folders / open folder button + presets/recipes library.
   - Center: Fast virtualized thumbnail grid with rating stars, pick/reject badges, and a subtle badge on photos that have **Pending Agent Proposals** or **Agent Culling Suggestions**.
   - Top filter bar: Filter by Rating, Pick/Reject, File Type (RAW/JPEG), or "Has Agent Proposal".
2. **Develop View (`D`):**
   - **Center Canvas:** Large photo canvas with smooth pan/zoom, Before/After split slider, optional highlight/shadow clipping overlay, and non-destructive Crop overlay.
   - **Bottom Filmstrip:** Quick switching between photos in the current folder + Copy/Paste/Sync Edit buttons.
   - **Right Edit Sidebar (Single Unified Studio Panel):**
     All tools live in one clean, scrollable sidebar organized into collapsible cards with plain-English hover tooltips describing each control's visual effect:
     1. **Histogram & Camera Info:** Live **RGB Histogram** (with clipping indicators) + Fujifilm EXIF/MakerNote readout card.
     2. **Film Look:** Live thumbnail strip of Film Simulations + Strength slider + Grain & Color Chrome controls + visual **2D Fuji WB Shift Grid** (draggable dot on R/B plane).
     3. **Light & Tone:** Exposure, Contrast, Highlights, Shadows, Whites, Blacks.
     4. **Color:** Temperature, Tint, Vibrance, Saturation.
     5. **Tone Curve:** Interactive RGB / Master / R / G / B spline editor.
     6. **HSL Color Mixer:** 8 hue pills + Hue, Saturation, Luminance sliders.
     7. **Detail & Optics:** Clarity/Texture, X-Trans-Safe Sharpening, Vignette.
     8. **Crop & Straighten:** Aspect ratio pills + Straighten dial + Rotate/Flip.

### 6.3 Agent Proposal Review Experience (Human-in-the-Loop)
When an external agent (e.g., Antigravity) submits one or more proposals for the active photo (or batch of photos):
- A sleek **Proposal Review Banner** slides in at the top of the canvas (never blocking manual edits):
  - Displays Proposal Title(s) (with **A / B / Original** switcher pills if multiple variants were submitted).
  - Displays the agent's **plain-English rationale** (teaching beginners *why* each edit improves the image).
  - Splits the canvas into a draggable **Before / After comparison** by default.
  - Highlights every modified slider in the right sidebar with an accent indicator and **delta badge** (e.g., `Shadows +25`, `WB Shift +2R / -3B`).
  - Users can **drag any slider directly** while previewing a proposal to fine-tune it.
  - Action buttons: **`Accept`** (commits to `active_recipe` as a single labeled Undo step), **`Save as Snapshot`**, or **`Revert / Dismiss`**.
- For **Batch Proposals** (e.g., exposure matching across 15 photos), a lightweight **Batch Review Drawer** lists affected photos with side-by-side thumbnails, checkboxes to include/exclude individual photos, and **Accept Selected** / **Dismiss All**.

---

## 7. External Agent Interface (MCP Server & Local IPC)

### 7.1 Transport & Lifecycle
- **MCP Server Entrypoint:** `uv run koma-mcp` (standard MCP `stdio` transport, easily registered in Antigravity's `mcp_config.json`).
- **Live IPC Bridge:** When the desktop GUI (`uv run koma`) is running, it opens a local Unix domain socket (`~/Library/Caches/koma/ipc.sock`) speaking lightweight JSON-RPC 2.0.
  - `koma-mcp` auto-detects the socket: if alive, queries live state (active folder, active photo, selection) and pushes proposals live to the GUI.
  - If the GUI is not running, `koma-mcp` seamlessly falls back to **Headless Mode**, operating on a `folder_path` parameter by reading/writing `.koma/` sidecars and rendering previews directly via `CpuNumpyBackend`.

### 7.2 MCP Tool Surface

| Category | Tool Name | Description |
| :--- | :--- | :--- |
| **Workspace** | `get_studio_state` | Returns open folder, active photo, selected photos, and GUI live/headless mode. |
| | `list_photos` | Lists photos in a folder with filenames, file type, rating, flag, edit status, and pending proposal count. |
| **Inspection** | `get_photo_metadata` | Returns EXIF + parsed Fujifilm MakerNotes (FilmMode, WB Shift, DR, lens, exposure settings) and current `EditRecipe`. |
| | `get_photo_analysis` | Computes RGB histogram, exposure stats (mean luminance, shadow/highlight clipping %, dynamic range utilization), and dominant color palette. |
| | `render_photo_preview` | Renders the current (or a hypothetical proposed) recipe as a downscaled JPEG/PNG (e.g., 1024px) returned as an image content block so vision-capable agents can visually inspect results. |
| **Single Proposals** | `propose_edit` | Submits a non-destructive edit proposal (partial parameter patch or full recipe) with `title` and plain-English `rationale`. Supports submitting multiple named A/B variants for the same photo. |
| | `clear_proposals` | Dismisses pending unaccepted agent proposals for a photo. |
| **Recipes & Presets** | `list_film_profiles` | Lists available built-in and custom `.cube` 3D LUT Film Simulations and saved recipes. |
| | `save_recipe_preset` | Saves a reusable named Fujifilm-style recipe preset (JSON) to the user's preset library. |
| **Batch & Culling** | `propose_batch_edits` | Submits a grouped batch proposal across multiple photos (e.g., matching exposure/WB across a shoot or applying a consistent Film Simulation recipe) for user review in the Batch Review Drawer. |
| | `propose_culling_flags` | Suggests Pick/Reject flags or star ratings with per-photo reasoning (e.g., underexposed, clipped highlights, duplicate framing) shown as reviewable suggestions—never silently overwriting user ratings. |
| **Export** | `export_photos` | Exports accepted photos to a target directory (e.g., `exports/`) with format/quality/size options. Requires explicit `confirm_export=true` and never overwrites originals. |

### 7.3 Safety & Guardrails
- **Read-Only Originals:** No MCP tool can delete, rename, or modify original source image files.
- **Proposal-Only Mutation:** By default, agent edits land in `pending_proposals` (never silently overwriting `active_recipe` without user acceptance in the GUI). In Headless CLI/MCP workflows, proposals are still saved cleanly in `pending_proposals` so the next time the user opens the folder in the GUI, they can review and accept/tweak them.

---

## 8. Tech Stack & Project Structure

### 8.1 Dependencies (Managed via `uv` & `pyproject.toml`)
- **Python:** `>=3.12`
- **GUI:** `PySide6` (Qt6)
- **Image Decoding & Processing:** `rawpy` (LibRaw), `numpy`, `opencv-python-headless`, `numba` (JIT for 3D LUT tetrahedral interpolation & tonal kernels), `Pillow`, `pillow-heif`, `tifffile`, `piexif`
- **Metadata:** `exifread` (+ lightweight Fujifilm MakerNote decoder)
- **Schema & Validation:** `pydantic>=2.0`
- **MCP Server:** `mcp` (official Python MCP SDK)
- **Testing & Quality:** `pytest`, `ruff`, `mypy`

### 8.2 Repository Layout (`/Users/hechangli/Documents/AIos/photo-editing/`)

```
photo-editing/
├── specification.md              # This design specification
├── README.md                     # Quickstart, setup & usage docs
├── pyproject.toml                # uv package config & CLI entrypoints
├── raw/                          # Sample/test source images (untouched originals, e.g. Fujifilm .RAF)
├── edits/                        # Sample/test sidecar & preset workspace
├── exports/                      # Default export output folder
├── assets/
│   ├── luts/                     # Built-in Fujifilm-inspired .cube 3D LUTs
│   └── styles/                   # Neutral dark studio QSS stylesheet
├── src/
│   └── koma/
│       ├── __init__.py
│       ├── cli.py                # CLI entrypoints (`koma`, `koma-mcp`, `koma-cli`)
│       ├── models/
│       │   ├── recipe.py         # Pydantic EditRecipe, Proposal, Sidecar schemas
│       │   └── metadata.py       # EXIF + Fujifilm MakerNotes data models
│       ├── engine/
│       │   ├── backend.py        # Abstract RenderBackend interface
│       │   ├── cpu_backend.py    # NumPy/OpenCV/Numba implementation
│       │   ├── raw_loader.py     # rawpy X-Trans RAF & raster loader + proxy cache
│       │   ├── lut.py            # .cube parser & tetrahedral interpolation
│       │   ├── fuji_exif.py      # Fujifilm MakerNote extractor
│       │   ├── analysis.py       # Histogram & tonal statistics
│       │   └── exporter.py       # Full-res JPEG/PNG/TIFF export + ICC/EXIF
│       ├── storage/
│       │   ├── sidecar.py        # Atomic .koma/*.json reader/writer + undo history
│       │   ├── presets.py        # Film recipe & preset library manager
│       │   └── cache.py          # Disk thumbnail & RAM proxy LRU cache
│       ├── ipc/
│       │   └── server.py         # Local Unix domain socket JSON-RPC bridge
│       ├── mcp_server/
│       │   └── server.py         # Live + Headless MCP tool server
│       └── ui/
│           ├── app.py            # Main window, theme, shortcuts
│           ├── grid_view.py      # Folder browser, filter bar, thumbnail grid
│           ├── develop_view.py   # Canvas, zoom/pan, before/after split, crop overlay
│           ├── filmstrip.py      # Bottom thumbnail strip & batch sync bar
│           ├── panels/
│           │   ├── develop_sidebar.py # Unified collapsible Develop cards (Histogram, Film Look, Light, Color, Curve, HSL, Detail, Crop)
│           │   └── proposal_bar.py    # Agent Proposal Review banner & Batch Drawer
│           └── widgets/
│               ├── wb_grid.py         # Interactive Fujifilm R/B WB Shift pad
│               ├── tone_curve.py      # Interactive spline curve widget
│               └── split_canvas.py    # Draggable Before/After photo canvas
└── tests/
    ├── test_recipe_schema.py
    ├── test_cpu_pipeline.py
    ├── test_lut_interpolation.py
    ├── test_fuji_exif.py
    ├── test_sidecar_store.py
    └── test_mcp_tools.py
```

---

## 9. Phased Implementation Plan

### Phase 1: Core Engine, Fujifilm Pipeline & Sidecars (Headless Foundation)
- Initialize `uv` project (`pyproject.toml`) inside `photo-editing/`.
- Define `EditRecipe`, `Proposal`, and `Sidecar` Pydantic models + atomic `.koma/` persistence.
- Implement `raw_loader.py` (Fujifilm `.RAF` X-Trans demosaicing via `rawpy` + JPEG/PNG/TIFF/HEIC) and `fuji_exif.py` (EXIF + Fujifilm MakerNotes).
- Implement `RenderBackend` ABC and `CpuNumpyBackend` (WB + Fuji R/B shift, Exposure/Tone, `.cube` 3D LUT engine, Color Chrome, Vibrance/Sat, Grain, Clarity/Sharpening, Crop/Straighten).
- Implement `analysis.py` (histogram/clipping stats) and `exporter.py` (JPEG/PNG/16-bit TIFF with EXIF).
- Unit tests validating deterministic rendering, LUT accuracy, sidecar round-trips, and full-res export on sample images in `raw/`.

### Phase 2: Lightweight PySide6 Desktop App (Unified Studio UX)
- Build dark neutral studio `MainWindow` with folder open, **Grid View**, **Filmstrip**, ratings/flags, and background thumbnail caching.
- Build **Develop View** with responsive `1600px` proxy rendering, zoom/pan, hold-`\` & draggable split Before/After, clipping overlay, and interactive Crop/Straighten overlay.
- Build the unified collapsible Develop sidebar with plain-English hover tooltips: live RGB Histogram & Fujifilm MakerNotes readout, live Film Simulation thumbnail strip, custom **2D Fujifilm WB Shift Grid**, Light & Color sliders, interactive **Tone Curve** widget, 8-band **HSL Color Mixer**, Detail & Optics, and Crop/Straighten.
- Wire full Undo/Redo stack, Snapshots, Presets, and Copy/Paste/Batch Sync.

### Phase 3: External Agent MCP Bridge & Proposal Review UX
- Build `ipc/server.py` (Unix socket JSON-RPC server hosted inside the Qt event loop).
- Build `mcp_server/server.py` exposing all inspection, proposal, preset, batch, culling, and export tools—supporting both **Live GUI mode** and **Headless folder mode**.
- Build **Proposal Review Banner** (A/B variant switcher, plain-English rationale, highlighted slider delta badges, Accept / Tweak / Revert) and **Batch Review Drawer** in the GUI.
- End-to-end integration test with Antigravity connected via MCP: inspect a `.RAF` photo, submit A/B Fujifilm recipe proposals, visually diff in the GUI, tweak a slider, accept, and export.

### Phase 4: Polish, Performance Tuning & Portfolio Readiness
- Profile interactive slider latency on Apple Silicon (target `<33ms` / `>=30fps` on `1600px` proxy; optimize hot loops with Numba `@njit`).
- Ship 6–8 carefully tuned Fujifilm-inspired `.cube` Film Simulation profiles + starter recipes.
- Document architecture, Fujifilm X-Trans/MakerNote design choices, and Antigravity MCP configuration in `README.md` (with screenshots/GIFs for portfolio & CV presentation).

---

## 10. Verification & Success Criteria

1. **Lightweight Footprint:** Cold launch to interactive window in `<2s`; idle memory `<250 MB` with a folder of 50 `.RAF` files open.
2. **Interactive Responsiveness:** Slider adjustments render smoothly (`>=30fps`) on `1600px` float32 proxies on macOS without UI stutter.
3. **Fujifilm Fidelity:** `.RAF` files demosaic cleanly without X-Trans sharpening artifacts, MakerNotes accurately display in-camera Film Simulation and WB Shift, and `.cube` LUTs interpolate smoothly without banding.
4. **Zero Destructive Edits:** Automated tests verify original files in `raw/` maintain identical SHA-256 checksums across all edit, proposal, culling, and export workflows.
5. **Agentic Loop End-to-End:** Antigravity can connect via `koma-mcp`, inspect a photo's preview + histogram + Fuji EXIF, submit two A/B edit proposals with beginner-friendly explanations, and have them appear live in the GUI for one-click diffing, tweaking, and acceptance—and the same MCP tools succeed headlessly when the GUI is closed.
