# Koma Non-Destructive Photo Editing Guardrails

- **Originals are strictly read-only.** Never overwrite, modify, rename, move, or delete original camera, RAW (`.RAF`, `.DNG`, `.CR2`, `.CR3`, `.NEF`, `.ARW`), or source photo files.
- **Always use Koma's MCP proposal workflow.** Never hand-edit `.koma/*.json` sidecar files directly or silently mutate `active_recipe`. Submit all adjustments through `propose_edit` (prefer A/B variants with plain-English rationales) or `propose_batch_edits` so the user stays in full control and can compare, tweak, accept, or dismiss.
- **Never overwrite user culling state.** Always submit pick/reject or star-rating recommendations through `propose_culling_flags`, which writes strictly to `agent_cull_suggestion` and leaves the user's manual flags and ratings untouched.
- **Exports must be explicit and non-destructive.** Route rendered outputs to a dedicated export directory (e.g., `exports/`) rather than alongside source originals, and never invoke `export_photos` (`confirm_export: true`) unless the user explicitly asks to export.
