# Phase 3 Handoff: External Agent MCP Bridge & Proposal Review UX

> **Status:** Phase 2 (PySide6 Desktop App — Unified Studio UX) is complete and verified (`36/36 pytest`, `ruff`, `mypy` passing).  
> **Reference Spec:** [`specification.md`](../specification.md) (Sections 6.3, 7, and 9 — Phase 3).

---

## 1. Phase 2 Architecture Ready for Phase 3

1. **Decoupled `StudioController` (`src/koma/ui/state.py`):**
   - Owns `current_folder`, `filtered_entries`, `selected_paths`, `active_entry`, `active_recipe`, `active_sidecar`, `active_metadata`, `SidecarStore`, `PresetStore`, `CpuNumpyBackend`, `ProxyLRUCache`, and per-photo `UndoStack`.
   - Emits Qt signals (`folder_changed`, `photos_changed`, `active_photo_changed`, `recipe_changed`, `culling_changed`, `snapshots_changed`, `presets_changed`, `undo_state_changed`).
   - Phase 3's local Unix socket IPC server (`src/koma/ipc/server.py`) can attach directly to `StudioController` inside the Qt event loop (`QLocalServer` or `QSocketNotifier`) without refactoring `MainWindow`.
2. **Proposal Filtering & Badges Already Wired:**
   - `GridView` already includes the **"Has Proposal"** filter pill and renders an amber `AI N` badge on any tile whose sidecar has `pending_proposals`.
   - `SidecarStore` already implements `add_proposal()`, `accept_proposal(undo_stack=...)`, `dismiss_proposal()`, and `clear_proposals()`.
3. **Dual-Resolution Develop Pipeline (`src/koma/ui/develop_view.py`):**
   - `SplitCanvas` already supports draggable Before/After split comparisons and custom labels (`before_label`, `after_label`) — ready for Phase 3's **Proposal Review Banner** (A / B / Original switcher + draggable diff + slider delta badges).
4. **Thumbnail Caching & Fast `.RAF` Extraction (`src/koma/storage/cache.py`):**
   - `ThumbnailCache` keys thumbnails by `(path, mtime_ns, size, long_edge, recipe_hash)`.
   - `extract_fast_thumbnail_rgb()` extracts `.RAF` embedded JPEGs (~5ms) for unedited tiles, while edited photos cache rendered previews under `recipe.canonical_hash()`.

---

## 2. Phase 3 Build Checklist (from `specification.md`)

- [ ] Enable `mcp` optional extra (`uv sync --extra gui --extra mcp`) and register `koma-mcp = "koma.mcp_server.server:main"` in `pyproject.toml`.
- [ ] `src/koma/ipc/server.py` — Local Unix domain socket (`~/Library/Caches/koma/ipc.sock`) JSON-RPC 2.0 server hosted in the Qt event loop, wired to `StudioController`.
- [ ] `src/koma/mcp_server/server.py` — Full Studio MCP server supporting Live GUI mode (via IPC) + Headless folder mode (direct `SidecarStore` + `CpuNumpyBackend`):
  - `get_studio_state`, `list_photos`, `get_photo_metadata`, `get_photo_analysis`, `render_photo_preview`
  - `propose_edit` (single & A/B variants with rationale), `clear_proposals`
  - `list_film_profiles`, `save_recipe_preset`
  - `propose_batch_edits`, `propose_culling_flags`, `export_photos` (`confirm_export=true`)
- [ ] `src/koma/ui/panels/proposal_bar.py` — Proposal Review Banner (A/B/Original switcher, plain-English rationale, highlighted sidebar slider delta badges, live tweak, Accept / Save as Snapshot / Dismiss) and Batch Review Drawer.
- [ ] `tests/test_mcp_tools.py` — Live IPC + Headless MCP integration tests verifying read-only source immutability and end-to-end proposal review.
