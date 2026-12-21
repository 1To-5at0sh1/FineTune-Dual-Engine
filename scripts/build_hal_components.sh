#!/usr/bin/env bash
set -euo pipefail

# build_hal_components.sh
# Builds FineTuneHAL.driver (Universal arm64 + x86_64 when supported by installed SDK)
# and the finetune-audio-ctl SIGKILL fail-safe watchdog binary.
# Works with BOTH full Xcode.app AND standalone macOS Command Line Tools.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -ge 1 && -n "${1}" ]]; then
    OUT_DIR="${1}"
elif [[ -n "${BUILT_PRODUCTS_DIR:-}" && -n "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]]; then
    OUT_DIR="${BUILT_PRODUCTS_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/HALSupport"
else
    OUT_DIR="${ROOT_DIR}/build/HALSupport"
fi

mkdir -p "${OUT_DIR}"

DRIVER_BUNDLE="${OUT_DIR}/FineTuneHAL.driver"
DRIVER_CONTENTS="${DRIVER_BUNDLE}/Contents"
DRIVER_MACOS="${DRIVER_CONTENTS}/MacOS"
rm -rf "${DRIVER_BUNDLE}"
mkdir -p "${DRIVER_MACOS}"

# Probe Universal (arm64 + x86_64) support using a real temporary .c file
# (clang rejects multiple -arch flags when reading from stdin '-')
TMP_PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ft_hal_probe.XXXXXX")"
trap 'rm -rf "${TMP_PROBE_DIR}"' EXIT
printf 'int main(void) { return 0; }\n' > "${TMP_PROBE_DIR}/probe.c"

HOST_ARCH="$(uname -m)"
UNIVERSAL_SUPPORTED=0
if xcrun clang -arch arm64 -arch x86_64 "${TMP_PROBE_DIR}/probe.c" -o "${TMP_PROBE_DIR}/probe_out" >/dev/null 2>&1; then
    CLANG_ARCH_FLAGS=("-arch" "arm64" "-arch" "x86_64")
    UNIVERSAL_SUPPORTED=1
else
    CLANG_ARCH_FLAGS=("-arch" "${HOST_ARCH}")
fi

echo "[HAL Build] Compiling FineTuneHAL.driver (${CLANG_ARCH_FLAGS[*]})..."
xcrun clang \
    -std=c11 -O3 -Wall -Wextra \
    "${CLANG_ARCH_FLAGS[@]}" \
    -mmacosx-version-min=14.0 \
    -bundle \
    -fvisibility=hidden \
    -framework CoreAudio \
    -framework CoreFoundation \
    "${ROOT_DIR}/Driver/FineTuneHALDriver.c" \
    -o "${DRIVER_MACOS}/FineTuneHAL"

# Preserve a compressed copy of the pure ld64 linker-signed Mach-O (`flags=0x20002(adhoc,linker-signed)`)
# so `codesign --deep` on FineTune.app never alters it, enabling automatic fallback on macOS 27+.
gzip -cn "${DRIVER_MACOS}/FineTuneHAL" > "${OUT_DIR}/FineTuneHAL.raw.gz"

cp "${ROOT_DIR}/Driver/Info.plist" "${DRIVER_CONTENTS}/Info.plist"
codesign --force --sign - "${DRIVER_BUNDLE}"

echo "[HAL Build] Compiling finetune-audio-ctl fail-safe watchdog..."
if [[ "${UNIVERSAL_SUPPORTED}" -eq 1 ]] && \
   xcrun swiftc -O -target arm64-apple-macos14.0 \
       -framework CoreAudio -framework Foundation \
       "${ROOT_DIR}/Watchdog/FineTuneAudioCtl.swift" \
       -o "${TMP_PROBE_DIR}/ctl_arm64" >/dev/null 2>&1 && \
   xcrun swiftc -O -target x86_64-apple-macos14.0 \
       -framework CoreAudio -framework Foundation \
       "${ROOT_DIR}/Watchdog/FineTuneAudioCtl.swift" \
       -o "${TMP_PROBE_DIR}/ctl_x86_64" >/dev/null 2>&1; then
    xcrun lipo -create "${TMP_PROBE_DIR}/ctl_arm64" "${TMP_PROBE_DIR}/ctl_x86_64" -output "${OUT_DIR}/finetune-audio-ctl"
else
    xcrun swiftc \
        -O \
        -target "${HOST_ARCH}-apple-macos14.0" \
        -framework CoreAudio \
        -framework Foundation \
        "${ROOT_DIR}/Watchdog/FineTuneAudioCtl.swift" \
        -o "${OUT_DIR}/finetune-audio-ctl"
fi

chmod 755 "${OUT_DIR}/finetune-audio-ctl"
codesign --force --sign - "${OUT_DIR}/finetune-audio-ctl"

cp "${ROOT_DIR}/Watchdog/com.finetune.hal.watchdog.plist" "${OUT_DIR}/com.finetune.hal.watchdog.plist"
cp "${ROOT_DIR}/scripts/install_hal_driver.sh" "${OUT_DIR}/install_hal_driver.sh"
cp "${ROOT_DIR}/scripts/uninstall_hal_driver.sh" "${OUT_DIR}/uninstall_hal_driver.sh"
chmod 755 "${OUT_DIR}/install_hal_driver.sh" "${OUT_DIR}/uninstall_hal_driver.sh"

echo "[HAL Build] Staged Zero-Dot HAL bundle & installer into: ${OUT_DIR}"
