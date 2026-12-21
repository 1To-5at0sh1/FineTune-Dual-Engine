#!/usr/bin/env bash
set -euo pipefail

# build-dmg.sh
# Packages "FineTune Dual Engine.app" into OTA-ready ZIP + drag-to-Applications DMG + SHA256SUMS.txt
# using native macOS /usr/bin/ditto and /usr/bin/hdiutil (zero Node.js / Homebrew / Xcode.app required).
#
# Usage:
#   ./scripts/build-dmg.sh               # Builds app first, then creates OTA .zip + .dmg
#   ./scripts/build-dmg.sh --skip-build  # Packages already-built ./build/FineTune Dual Engine.app

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${PROJECT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/FineTune Dual Engine.app"

if [[ "${1:-}" != "--skip-build" || ! -d "${APP_BUNDLE}" ]]; then
    echo "==> Building FineTune Dual Engine.app..."
    "${SCRIPT_DIR}/build_app.sh"
fi

if [[ ! -d "${APP_BUNDLE}" ]]; then
    echo "[Error] ${APP_BUNDLE} not found." >&2
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || echo "${APP_VERSION:-1.9.9}")"

ZIP_NAME="FineTune-Dual-Engine-v${VERSION}-macOS.zip"
DMG_NAME="FineTune-Dual-Engine-v${VERSION}.dmg"
ZIP_PATH="${BUILD_DIR}/${ZIP_NAME}"
DMG_PATH="${BUILD_DIR}/${DMG_NAME}"
DMG_STAGE="${BUILD_DIR}/dmg_stage"

rm -f "${ZIP_PATH}" "${DMG_PATH}" "${BUILD_DIR}/SHA256SUMS.txt"
rm -rf "${DMG_STAGE}"

echo "==> Packaging symlink-safe OTA archive: ${ZIP_NAME}..."
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

echo "==> Packaging drag-to-Applications disk image: ${DMG_NAME}..."
mkdir -p "${DMG_STAGE}"
/usr/bin/ditto "${APP_BUNDLE}" "${DMG_STAGE}/FineTune Dual Engine.app"
ln -s /Applications "${DMG_STAGE}/Applications"
/usr/bin/hdiutil create \
    -volname "FineTune Dual Engine" \
    -srcfolder "${DMG_STAGE}" \
    -ov -format UDZO \
    "${DMG_PATH}" >/dev/null
rm -rf "${DMG_STAGE}"

if [[ -n "${CODESIGN_IDENTITY:-}" && "${CODESIGN_IDENTITY}" != "-" ]]; then
    echo "==> Signing DMG with ${CODESIGN_IDENTITY}..."
    codesign --force --timestamp --sign "${CODESIGN_IDENTITY}" "${DMG_PATH}"
fi

(
    cd "${BUILD_DIR}"
    shasum -a 256 "${ZIP_NAME}" "${DMG_NAME}" > SHA256SUMS.txt
)

echo "==> OTA Release artifacts ready in ${BUILD_DIR}:"
ls -lh "${ZIP_PATH}" "${DMG_PATH}" "${BUILD_DIR}/SHA256SUMS.txt"
