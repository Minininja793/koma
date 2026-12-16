#!/usr/bin/env bash
set -euo pipefail

# Sync version-controlled Koma Antigravity plugin (`photo-editing/plugin/`)
# into the local Antigravity plugin directory (`~/.gemini/config/plugins/koma/`).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC_DIR="${PROJECT_DIR}/plugin"
DEST_DIR="${HOME}/.gemini/config/plugins/koma"

if [ ! -f "${SRC_DIR}/plugin.json" ]; then
    echo "Error: Plugin manifest not found at ${SRC_DIR}/plugin.json" >&2
    exit 1
fi

mkdir -p "${DEST_DIR}"
rsync -a --delete "${SRC_DIR}/" "${DEST_DIR}/"

echo "Installed Koma Antigravity plugin to ${DEST_DIR}"
ls -la "${DEST_DIR}"
