# Koma — Fujifilm-First Metal RAW Photo Studio

**Koma** is a lightweight, zero-catalog, non-destructive macOS photo studio written in **Swift 6 + Metal + SwiftUI**, engineered around a **Fujifilm X-Trans RAW pipeline** and designed for real-time AI collaboration over the **Model Context Protocol (MCP)**.

- **Zero catalog lock-in**: Open any folder directly; non-destructive recipes, snapshots, culling state, and agent proposals live in human-readable `.koma/<filename>.json` sidecars. Originals are strictly read-only.
- **Native Apple Silicon GPU pipeline**: Linear Display P3 16-bit half-float Metal compute shaders, tetrahedral 3D `.cube` LUT interpolation, monotonic cubic tone curves, and single-pass 256-bin GPU histograms.
- **Live & Headless AI Collaboration**: Ships with a local Antigravity plugin (`koma`) and stdio MCP server (`koma-mcp`) exposing 12 tools. When `Koma.app` is open, agent proposals stream straight into the live studio canvas with A/B variant pills and Before/After split compare; when closed, GPU analysis and proposals run headlessly.

---

## Architecture

```mermaid
flowchart LR
    subgraph Studio["Koma.app (Standalone macOS Bundle)"]
        App["KomaApp<br/>SwiftUI + MTKView Studio"]
        IPC["StudioIPCBridge<br/>Unix Socket JSON-RPC 2.0"]
    end

    subgraph Helpers["Bundled CLI & MCP Helpers"]
        MCP["koma-mcp<br/>KomaMCPLib (12 MCP Tools)"]
        CLI["koma-cli<br/>Inspect / Analyze / Render / Export / Bench"]
    end

    subgraph Engine["Core Swift Packages"]
        Metal["KomaMetal<br/>CIRAWFilter + 4-Pass Metal Pipeline<br/>ImageExporter + PhotoAnalyzer"]
        Core["KomaCore<br/>EditRecipe + FujiExifReader<br/>CubeLUT + Atomic SidecarStore"]
    end

    Agent["Antigravity Agent<br/>(koma Plugin)"] <-->|stdio JSON-RPC 2.0| MCP
    MCP <-->|Live Mode: ~/Library/Caches/koma/ipc.sock| IPC
    IPC <--> App
    MCP -.->|Headless GPU Fallback| Metal
    App --> Metal
    CLI --> Metal
    Metal --> Core
    MCP --> Core
    App --> Core
```

| Module / Target | Role |
| :--- | :--- |
| **`KomaCore`** | Zero-dependency domain models (`EditRecipe`, `Sidecar`, `EditProposal`, `AgentCullSuggestion`), binary TIFF/Exif/Fujifilm MakerNotes parser (`FujiExifReader`), 3D `.cube` LUT parser/registry (`LutRegistry`), atomic sidecar persistence (`SidecarStore`), presets, undo stack, and Unix socket IPC protocol. |
| **`KomaMetal`** | Apple `CIRAWFilter` X-Trans `.RAF` & raster decoding with LRU texture caching, 4-pass runtime-compiled Metal compute pipeline (linear Display P3 grading, clarity/X-Trans sharpening, deterministic grain/vignette/geometry, 256-bin GPU histogram), `PhotoAnalyzer`, and ICC-embedded `ImageExporter` (JPEG, PNG, 16-bit TIFF, HEIC). |
| **`KomaMCPLib` / `koma-mcp`** | Persistent stdio MCP JSON-RPC 2.0 server exposing 12 non-destructive tools with automatic Live Studio IPC routing and Headless GPU fallback. |
| **`KomaApp` / `Koma`** | Neutral Dark SwiftUI + Metal desktop studio with virtualized Grid & Develop modes, live Film Simulation strip with official Fujifilm LUT importer, 8-band Polar Color Wheel & Canvas Eyedropper, GPU Perspective Correction & Guided Upright Lines, 2D Fuji WB Shift pad, Fritsch-Carlson monotonic Tone Curve editor, Develop Presets browser (`⌘⇧S`), Before/After split compare, A/B Proposal Review Banner, Batch Review Drawer, and Export Sheet. |
| **`KomaCLI` / `koma-cli`** | Fast headless command-line interface for folder listing, MakerNotes inspection, official LUT import (`import-luts`), GPU analysis, preview rendering, full-res export, and Apple Silicon benchmarking. |

---

## Apple M2 Metal Benchmarks

Measured on **Apple M2** using `koma-cli bench raw/DSCF0475.raf --profile classic_neg` (40 MP Fujifilm X-E5 X-Trans `.RAF`, `5152 × 7728` native, `1067 × 1600` interactive proxy):

| Stage | Measured Performance | Notes |
| :--- | :---: | :--- |
| **Embedded JPEG Preview** | **0.68 ms** | Direct `.RAF` header offset extraction (`4.86 MB`) for instant Grid thumbnails |
| **Proxy RAW Decode (`1600px`)** | **640.97 ms** | `CIRAWFilter` demosaic + embedded lens correction into linear Display P3 |
| **Full-Res RAW Decode (40 MP)** | **755.76 ms** | Background full-resolution decode for `100%` loupe & export |
| **GPU Grade + 256-Bin Histogram** | **2.87 ms avg** *(2.65 ms min · 3.98 ms p95)* | **348.4 FPS** across all 4 Metal passes (`n = 20`) with `classic_neg` 33³ 3D LUT |
| **Full 40 MP JPEG Export** | **301.07 ms** | Display P3 ICC embedded + sanitized EXIF (`5.53 MB`) |

---

## Fujifilm X-Trans, Color Mixer, Perspective & Develop Presets

- **Zero-Dependency Fujifilm MakerNotes Parser**: Extracts `FilmMode`, `WBShift R/B`, `DynamicRange` (`DR100`/`DR200`/`DR400`), `HighlightTone`, `ShadowTone`, `ColorChromeEffect`, `ColorChromeFXBlue`, `GrainRoughness`, `GrainSize`, `Sharpness`, `NoiseReduction`, and embedded preview JPEG directly from `.RAF` and `.JPG` headers.
- **Official Fujifilm F-Log / F-Log2 / F-Log2C LUT Engine**: Zero synthetic starter LUTs. Koma's Metal Pass 1 implements Fujifilm's published Data Sheet F-Log / F-Log2 / F-Log2C OETFs and exact CIE 1931 D65 Display P3 → F-Gamut (BT.2020) / F-Gamut C 3×3 matrices, feeding full linear RAW highlight headroom (`> 1.0`) into exact 6-tetrahedra 3D LUT interpolation. Import Fujifilm's official `.zip` LUT pack with one click in Develop → **Film Look** or via `koma-cli import-luts <pack.zip>`.
- **Polar Color Wheel + Canvas Eyedropper**: 8-band opposing counter-color wheel (`Red ↔ Aqua`, `Orange ↔ Blue`, `Yellow ↔ Purple`, `Green ↔ Magenta`) paired with compact gradient sliders and a zero-copy `.shared` Metal **Canvas Eyedropper** that samples a 5×5 neighborhood and smoothly adjusts multi-band Saturation, Luminance, or Hue as you drag up/down directly on the photo.
- **GPU Perspective Correction & Guided Upright Lines**: Unified 3×3 projective homography in Pass 3 (`Vertical`, `Horizontal`, `Aspect`, `Scale`, `Constrain Crop` auto-framing, dark studio matte toggle, automatic rectilinear alignment grid while dragging) plus an interactive **Guided Lines** canvas tool backed by a Levenberg-Marquardt homography solver.
- **First-Class Develop Presets (`⌘⇧S`)**: Collapsible **Presets** card inside the Develop sidebar for one-click apply, right-click update/delete, and selective category checkboxes in **Save Preset** (defaulting Crop & Perspective OFF).
- **2D Fujifilm White Balance Shift Pad, Color Chrome, Grain & Monotonic Tone Curve**: Interactive `R/B` WB grid, luminance-deepening Color Chrome (`Off`/`Weak`/`Strong`), deterministic Box-Muller film grain (`Fine`/`Coarse`), and Fritsch-Carlson monotonic cubic Tone Curves.

---

## Studio Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `G` / `D` | Switch between **Grid** and **Develop** views |
| `←` / `→` | Navigate previous / next photo (`Return` opens Develop from Grid) |
| `1`–`5` / `0` | Set 1–5 star rating or clear rating |
| `P` / `X` / `U` | Flag **Pick** / **Reject** / **Unflagged** |
| `\` *(hold)* | Flash **Before** (neutral or paired SOOC JPEG) |
| `Shift + \` | Toggle draggable **Before / After** split compare |
| `Z` | Toggle **Fit** ↔ **100% Retina Loupe** *(also `⌘0` / `⌘1`)* |
| `C` / `Esc` | Enter / exit interactive **Crop**, **Guided Upright**, or **Color Eyedropper** overlay |
| `J` | Toggle highlight (red) & shadow (blue) clipping overlay |
| `⌘Z` / `⌘⇧Z` | Coalesced **Undo** / **Redo** *(including single-step proposal acceptance)* |
| `⌘⇧S` | Save current edits as a reusable **Recipe Preset** (selective categories) |
| `⌘⇧C` / `⌘⇧V` | Copy / Paste edit settings *(or selective Sync sheet)* |
| `⌘O` / `⌘R` / `⌘E` | Open Folder or Photo / Refresh Folder / Export Sheet |

---

## Build, Bundle & Test

Requires macOS 14+ (Apple Silicon recommended) with Swift 6 / Xcode Command Line Tools.

```bash
cd <koma-repo>

# Build release binaries, generate AppIcon.icns, sign build/Koma.app, and install to /Applications/Koma.app
./scripts/bundle_app.sh --install

# Build build/Koma.app only (without copying to /Applications)
./scripts/bundle_app.sh

# Run full Swift test suite (69 tests across KomaCore, KomaMetal, KomaMCP, KomaApp)
swift test --disable-sandbox
```

### CLI Quickstart (`koma-cli`)

```bash
KOMA_CLI=/Applications/Koma.app/Contents/Helpers/koma-cli

# Import official Fujifilm F-Log / F-Log2 / F-Log2C LUTs (.zip, folder, or .cube)
"$KOMA_CLI" import-luts ~/Downloads/FLog2_LUT.zip

# List discovered imported & custom .cube Film Simulation profiles
"$KOMA_CLI" profiles

# List photos in a folder (RAW+JPEG companion pairing & sidecar status)
"$KOMA_CLI" list raw/

# Inspect EXIF & Fujifilm MakerNotes
"$KOMA_CLI" inspect raw/DSCF0475.raf

# Run GPU histogram & clipping analysis
"$KOMA_CLI" analyze raw/DSCF0475.raf --profile classic_neg

# Render a Display P3 preview or full-resolution export
"$KOMA_CLI" export raw/DSCF0475.raf -o exports/DSCF0475_classic_neg.jpg \
  --profile classic_neg --color-space display_p3 --quality 92

# Run Apple Silicon Metal benchmark
"$KOMA_CLI" bench raw/DSCF0475.raf --profile classic_neg
```

---

## Antigravity Plugin Setup (`koma`)

Koma ships with a self-contained Antigravity plugin source under `plugin/` containing:
- `plugin/plugin.json` — Plugin manifest, suggested prompts, and Neutral Dark + Fujifilm Emerald vector logo (`plugin/assets/logo.svg`).
- `plugin/mcp_config.json` — Registers the `koma` stdio MCP server pointing to `/Applications/Koma.app/Contents/Helpers/koma-mcp`.
- `plugin/skills/koma-photo-editor/SKILL.md` — Teaches the inspect-before-edit workflow, Fujifilm MakerNotes discipline, 3D LUT profiles, A/B proposals, and Live/Headless modes.
- `plugin/rules/AGENTS.md` — Always-on non-destructive guardrails protecting originals and user culling state.

Install or update the local Antigravity plugin in one command:

```bash
./scripts/install_plugin.sh
```

This syncs `plugin/` to `~/.gemini/config/plugins/koma/`. Antigravity discovers it automatically without a restart. To rebuild and update `Koma.app` after future code edits, simply re-run `./scripts/bundle_app.sh --install`.

---

## Workspace Layout

- `Sources/` — `KomaCore`, `KomaMetal`, `KomaMCPLib`, `KomaCLI`, `KomaMCP`, `KomaApp`, `KomaLauncher`
- `Tests/` — `KomaCoreTests`, `KomaMetalTests`, `KomaMCPTests`, `KomaAppTests`
- `assets/luts/` — Official Fujifilm LUT import instructions (`README.md`; zero synthetic LUTs bundled)
- `assets/branding/` — Vector logo (`koma_logo.svg`) and compiled `AppIcon.icns`
- `plugin/` — Version-controlled Antigravity plugin bundle (`koma`)
- `scripts/` — `bundle_app.sh`, `generate_icon.swift`, `install_plugin.sh`
- `raw/` — Original unmodified source media (strictly read-only; sidecars stored in `raw/.koma/`)
- `exports/` — Non-destructive rendered exports
- `specification.md` — Detailed technical architecture & protocol specification

---

## License

Koma is open-source software licensed under the [MIT License](LICENSE).

## Trademarks & Non-Affiliation

Koma is an independent open-source project and is **not** affiliated with, endorsed by, or sponsored by FUJIFILM Corporation. **FUJIFILM**, **X-Trans**, **F-Log**, **F-Log2**, **Provia**, **Velvia**, **Astia**, **Acros**, **Eterna**, **Classic Chrome**, and related film simulation names are trademarks or registered trademarks of FUJIFILM Corporation. All other product names and trademarks (including Apple, macOS, Metal, Adobe Lightroom, and Capture One) are the property of their respective owners.

Koma does **not** redistribute any proprietary Fujifilm `.cube` LUT files. Users download official LUT packs directly from [Fujifilm's official support portal](https://fujifilm-x.com/global/support/download/lut/) and import them locally.
