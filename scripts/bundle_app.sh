#!/usr/bin/env bash
set -euo pipefail

# Build & package standalone macOS bundle: build/Koma.app
# Usage:
#   ./scripts/bundle_app.sh              # Build & sign build/Koma.app
#   ./scripts/bundle_app.sh --install    # Also install signed bundle to /Applications/Koma.app
#   ./scripts/bundle_app.sh --skip-icon  # Reuse existing assets/branding/AppIcon.icns
#
# Includes:
#   - Contents/MacOS/Koma              (Native SwiftUI + Metal Studio GUI)
#   - Contents/Helpers/koma-mcp        (Antigravity MCP stdio server)
#   - Contents/Helpers/koma-cli        (Headless GPU render / export / analyze CLI)
#   - Contents/Resources/AppIcon.icns  (Retina macOS application icon)
#   - Contents/Resources/Shaders/      (Runtime-compiled .metal shaders)
#   - Contents/Resources/luts/         (Official Fujifilm LUT docs & optional bundled .cube LUTs)
#   - Contents/Info.plist              (Document types for .RAF/.JPG/.PNG/.TIFF/.HEIC + folders)

INSTALL_TO_APPLICATIONS=0
SKIP_ICON_GEN=0

for arg in "$@"; do
    case "${arg}" in
        --install)
            INSTALL_TO_APPLICATIONS=1
            ;;
        --skip-icon)
            SKIP_ICON_GEN=1
            ;;
        -h|--help)
            sed -n '4,9p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown argument: ${arg}" >&2
            echo "Usage: $0 [--install] [--skip-icon]" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${PROJECT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/Koma.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
HELPERS_DIR="${CONTENTS_DIR}/Helpers"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICON_SRC="${PROJECT_DIR}/assets/branding/AppIcon.icns"
ICON_GEN="${SCRIPT_DIR}/generate_icon.swift"

cd "${PROJECT_DIR}"

if [ "${SKIP_ICON_GEN}" -eq 0 ] && [ -f "${ICON_GEN}" ]; then
    if [ ! -f "${ICON_SRC}" ] || [ "${ICON_GEN}" -nt "${ICON_SRC}" ]; then
        echo "==> Generating macOS AppIcon.icns..."
        CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" \
            swift "${ICON_GEN}" "${ICON_SRC}"
    fi
fi

echo "==> Building release binaries (Koma, koma-mcp, koma-cli)..."
CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" \
    swift build -c release --disable-sandbox

BIN_DIR="$(CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}" swift build -c release --disable-sandbox --show-bin-path)"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${HELPERS_DIR}" "${RESOURCES_DIR}/Shaders" "${RESOURCES_DIR}/luts"

cp "${BIN_DIR}/Koma" "${MACOS_DIR}/Koma"
cp "${BIN_DIR}/koma-mcp" "${HELPERS_DIR}/koma-mcp"
cp "${BIN_DIR}/koma-cli" "${HELPERS_DIR}/koma-cli"
chmod +x "${MACOS_DIR}/Koma" "${HELPERS_DIR}/koma-mcp" "${HELPERS_DIR}/koma-cli"

# Copy macOS application icon
if [ -f "${ICON_SRC}" ]; then
    cp "${ICON_SRC}" "${RESOURCES_DIR}/AppIcon.icns"
else
    echo "Warning: ${ICON_SRC} not found; bundle will not include a custom AppIcon.icns." >&2
fi

# Copy SwiftPM KomaMetal resource bundle if generated
if [ -d "${BIN_DIR}/Koma_KomaMetal.bundle" ]; then
    cp -R "${BIN_DIR}/Koma_KomaMetal.bundle" "${RESOURCES_DIR}/"
fi

# Copy runtime-compiled Metal shaders directly into Resources/Shaders/
cp "${PROJECT_DIR}/Sources/KomaMetal/Shaders/"*.metal "${RESOURCES_DIR}/Shaders/"

# Copy built-in Fujifilm .cube LUTs into Resources/luts/
if [ -d "${PROJECT_DIR}/assets/luts" ]; then
    cp "${PROJECT_DIR}/assets/luts/"*.cube "${RESOURCES_DIR}/luts/" 2>/dev/null || true
    if [ -f "${PROJECT_DIR}/assets/luts/README.md" ]; then
        cp "${PROJECT_DIR}/assets/luts/README.md" "${RESOURCES_DIR}/luts/"
    fi
fi

# Generate Info.plist registering app icon, native macOS document types & Finder Open With
cat > "${CONTENTS_DIR}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Koma</string>
    <key>CFBundleExecutable</key>
    <string>Koma</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.minininja793.koma</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Koma</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.photography</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>RAW Camera Image</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>raf</string>
                <string>RAF</string>
                <string>cr2</string>
                <string>cr3</string>
                <string>nef</string>
                <string>arw</string>
                <string>dng</string>
                <string>orf</string>
                <string>rw2</string>
            </array>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.camera-raw-image</string>
                <string>com.fuji.raw-image</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Raster Image</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>jpg</string>
                <string>jpeg</string>
                <string>png</string>
                <string>tif</string>
                <string>tiff</string>
                <string>heic</string>
                <string>heif</string>
            </array>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.jpeg</string>
                <string>public.png</string>
                <string>public.tiff</string>
                <string>public.heic</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Photo Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

BUNDLE_SIZE="$(du -sh "${APP_BUNDLE}" | awk '{print $1}')"
MCP_BIN_PATH="${HELPERS_DIR}/koma-mcp"

if [ "${INSTALL_TO_APPLICATIONS}" -eq 1 ]; then
    INSTALL_TARGET="/Applications/Koma.app"
    echo "==> Installing signed bundle to ${INSTALL_TARGET}..."
    rm -rf "${INSTALL_TARGET}"
    ditto "${APP_BUNDLE}" "${INSTALL_TARGET}"
    codesign --verify --deep --strict "${INSTALL_TARGET}"
    touch "${INSTALL_TARGET}"
    MCP_BIN_PATH="${INSTALL_TARGET}/Contents/Helpers/koma-mcp"
    echo "Installed standalone app bundle: ${INSTALL_TARGET} (${BUNDLE_SIZE})"
else
    echo ""
    echo "Built standalone app bundle: ${APP_BUNDLE} (${BUNDLE_SIZE})"
fi

echo ""
echo "Antigravity mcp_config.json snippet:"
cat <<JSON
{
  "mcpServers": {
    "koma": {
      "command": "${MCP_BIN_PATH}"
    }
  }
}
JSON
