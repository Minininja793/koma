# Koma — Fujifilm-First Agentic Photo Studio

Lightweight, non-destructive photo editor built with a **Fujifilm-first RAW pipeline** (X-Trans `.RAF`, MakerNotes, `.cube` 3D LUTs, Linear Display P3 working color space) and designed for external agent collaboration via MCP.

See [specification.md](specification.md) for the full design specification and phased roadmap.

## Workspace Layout

- `raw/` — Original, unmodified source images (strictly read-only).
- `edits/` — Working presets and intermediate edit artifacts.
- `exports/` — Final exported outputs (JPEG, PNG, 16-bit TIFF).
- `assets/luts/` — Built-in starter Fujifilm-inspired 33³ `.cube` 3D LUTs (`provia`, `velvia`, `astia`, `classic_chrome`, `classic_neg`, `acros`, `eterna`).
- `src/koma/` — Core engine, domain models, storage layer, and CLI.

## Phase 1 Quickstart (`uv`)

```bash
cd /Users/hechangli/Documents/AIos/photo-editing
uv sync --python 3.12
```

### CLI Examples (`koma-cli`)

```bash
# List available built-in & custom .cube Film Simulation profiles
uv run koma-cli profiles

# List photos in a folder (shows RAW+JPEG pairing and sidecar status)
uv run koma-cli list raw/

# Inspect EXIF & Fujifilm MakerNotes (FilmMode, DR, WB Shift, Color Chrome, Grain)
uv run koma-cli inspect raw/DSCF0475.raf

# Analyze RGB histogram, clipping stats, dynamic range, and dominant palette
uv run koma-cli analyze raw/DSCF0475.raf --apply-camera-baseline

# Render a fast 1600px Display P3 preview
uv run koma-cli render raw/DSCF0475.raf -o exports/preview.jpg --profile classic_neg --shadows 20

# Full-resolution export (JPEG / PNG / 16-bit TIFF) with ICC profile & EXIF preservation
uv run koma-cli export raw/DSCF0475.raf -o exports/DSCF0475_classic_neg.jpg \
  --profile classic_neg --color-space display_p3 --quality 92
```

### Tests & Checks

```bash
uv run pytest -v
uv run ruff check src tests scripts
uv run mypy src/koma
```
