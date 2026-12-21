#!/usr/bin/env bash
set -euo pipefail

# install_hal_driver.sh
# Installs FineTuneHAL.driver into /Library/Audio/Plug-Ins/HAL with strict _coreaudiod
# traversal permissions (755 root:wheel), cleans stale shared memory files, pre-seeds
# the Seatbelt-whitelisted /Library/Preferences/Audio fallback segment (0666), registers
# the user-level SIGKILL fail-safe LaunchAgent watchdog, forces both Core-Audio-Driver-Service
# and coreaudiod reload via SIGKILL, and verifies device publication.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $# -ge 1 && -d "${1}" ]]; then
    STAGE_DIR="${1}"
elif [[ -d "${SCRIPT_DIR}/FineTuneHAL.driver" ]]; then
    STAGE_DIR="${SCRIPT_DIR}"
else
    ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
    STAGE_DIR="${ROOT_DIR}/build/HALSupport"
    if [[ ! -d "${STAGE_DIR}/FineTuneHAL.driver" ]]; then
        "${ROOT_DIR}/scripts/build_hal_components.sh" "${STAGE_DIR}"
    fi
fi

DRIVER_BUNDLE="${STAGE_DIR}/FineTuneHAL.driver"
RAW_MACHO_GZ="${STAGE_DIR}/FineTuneHAL.raw.gz"
WATCHDOG_BIN="${STAGE_DIR}/finetune-audio-ctl"
WATCHDOG_PLIST="${STAGE_DIR}/com.finetune.hal.watchdog.plist"

HAL_DIR="/Library/Audio/Plug-Ins/HAL"
TARGET_DRIVER="${HAL_DIR}/FineTuneHAL.driver"
INSTALL_BIN_DIR="/usr/local/bin"
PREFS_AUDIO_DIR="/Library/Preferences/Audio"
PREFS_SHM_FILE="${PREFS_AUDIO_DIR}/finetune_hal_v3.shm"

if [[ ! -d "${DRIVER_BUNDLE}" ]]; then
    echo "[Error] ${DRIVER_BUNDLE} not found. Run 'make driver' first." >&2
    exit 1
fi

if [[ "${EUID}" -ne 0 ]]; then
    echo "[Info] Requesting administrator privileges to install FineTuneHAL.driver..."
    exec sudo "$0" "${STAGE_DIR}"
fi

REAL_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || logname 2>/dev/null || echo "")}"
if [[ "${REAL_USER}" == "root" ]]; then
    REAL_USER="$(logname 2>/dev/null || echo "")"
fi
REAL_HOME=""
if [[ -n "${REAL_USER}" && "${REAL_USER}" != "root" ]]; then
    REAL_HOME="$(dscl . -read "/Users/${REAL_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
fi

echo "[1/5] Enforcing /Library/Audio/Plug-Ins/HAL & shared-memory permissions..."
mkdir -p "${HAL_DIR}"
chown root:wheel /Library/Audio /Library/Audio/Plug-Ins "${HAL_DIR}"
chmod 755 /Library/Audio /Library/Audio/Plug-Ins "${HAL_DIR}"

# Clean any stale cross-UID SHM files and pre-seed Seatbelt Tier-2 fallback file (0666)
rm -f /private/tmp/finetune_hal_v1* /private/tmp/finetune_hal_v2* /private/tmp/finetune_hal_v3.shm 2>/dev/null || true
mkdir -p "${PREFS_AUDIO_DIR}"
chmod 755 "${PREFS_AUDIO_DIR}" 2>/dev/null || true
: > "${PREFS_SHM_FILE}"
if [[ -n "${REAL_USER}" && "${REAL_USER}" != "root" ]]; then
    chown "${REAL_USER}:wheel" "${PREFS_SHM_FILE}" 2>/dev/null || chown root:wheel "${PREFS_SHM_FILE}"
else
    chown root:wheel "${PREFS_SHM_FILE}"
fi
chmod 666 "${PREFS_SHM_FILE}"

echo "[2/5] Installing FineTuneHAL.driver..."
rm -rf "${TARGET_DRIVER}"
cp -R "${DRIVER_BUNDLE}" "${TARGET_DRIVER}"
xattr -cr "${TARGET_DRIVER}" 2>/dev/null || true
chown -R root:wheel "${TARGET_DRIVER}"
chmod 755 "${TARGET_DRIVER}" "${TARGET_DRIVER}/Contents" "${TARGET_DRIVER}/Contents/MacOS" "${TARGET_DRIVER}/Contents/MacOS/FineTuneHAL"
chmod 644 "${TARGET_DRIVER}/Contents/Info.plist"

echo "[3/5] Signing FineTuneHAL.driver..."
DEV_ID_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
if [[ -n "${DEV_ID_CERT}" ]]; then
    echo "      Using Developer ID certificate: ${DEV_ID_CERT}"
    codesign --force --options runtime --sign "${DEV_ID_CERT}" "${TARGET_DRIVER}"
else
    codesign --force --sign - "${TARGET_DRIVER}"
fi

echo "[4/5] Installing user-space SIGKILL fail-safe audio watchdog..."
mkdir -p "${INSTALL_BIN_DIR}"
chown root:wheel "${INSTALL_BIN_DIR}" 2>/dev/null || true
chmod 755 "${INSTALL_BIN_DIR}" 2>/dev/null || true

if [[ -f "${WATCHDOG_BIN}" ]]; then
    cp "${WATCHDOG_BIN}" "${INSTALL_BIN_DIR}/finetune-audio-ctl"
    xattr -cr "${INSTALL_BIN_DIR}/finetune-audio-ctl" 2>/dev/null || true
    chown root:wheel "${INSTALL_BIN_DIR}/finetune-audio-ctl"
    chmod 755 "${INSTALL_BIN_DIR}/finetune-audio-ctl"
    codesign --force --sign - "${INSTALL_BIN_DIR}/finetune-audio-ctl"

    if [[ -f "${WATCHDOG_PLIST}" && -n "${REAL_USER}" && -n "${REAL_HOME}" && -d "${REAL_HOME}" ]]; then
        LA_DIR="${REAL_HOME}/Library/LaunchAgents"
        LA_PLIST="${LA_DIR}/com.finetune.hal.watchdog.plist"
        REAL_UID="$(id -u "${REAL_USER}")"

        sudo -u "${REAL_USER}" mkdir -p "${LA_DIR}"
        sed "s|__INSTALL_BIN_DIR__|${INSTALL_BIN_DIR}|g" "${WATCHDOG_PLIST}" > "${LA_PLIST}"
        chown "${REAL_USER}:staff" "${LA_PLIST}"
        chmod 644 "${LA_PLIST}"

        launchctl bootout "gui/${REAL_UID}/com.finetune.hal.watchdog" 2>/dev/null || true
        launchctl bootstrap "gui/${REAL_UID}" "${LA_PLIST}" 2>/dev/null || true
    fi
fi

is_driver_published() {
    if [[ -x "${INSTALL_BIN_DIR}/finetune-audio-ctl" ]]; then
        "${INSTALL_BIN_DIR}/finetune-audio-ctl" --status 2>/dev/null | grep -q "Zero-Dot Driver: LOADED"
        return $?
    fi
    system_profiler SPAudioDataType 2>/dev/null | grep -q "FineTune Audio"
}

reload_and_wait_coreaudiod() {
    # Restart BOTH out-of-process Core-Audio-Driver-Service.helper (so the newly installed
    # FineTuneHAL Mach-O binary is guaranteed to reload) AND coreaudiod via SIGKILL.
    killall -9 com.apple.audio.Core-Audio-Driver-Service.helper 2>/dev/null || true
    pkill -9 -f "Core-Audio-Driver-Service" 2>/dev/null || true
    pkill -9 -f "FineTuneHAL.driver" 2>/dev/null || true
    killall -9 coreaudiod 2>/dev/null || true

    for _ in $(seq 1 20); do
        sleep 0.25
        if is_driver_published; then
            return 0
        fi
    done
    return 1
}

echo "[5/5] Restarting coreaudiod & Core-Audio-Driver-Service (SIGKILL reload)..."
if reload_and_wait_coreaudiod; then
    "${INSTALL_BIN_DIR}/finetune-audio-ctl" --status 2>/dev/null | grep -E "Zero-Dot Driver|Driver Telemetry|FineTune Audio" || true
    echo "FineTuneHAL.driver v1.9.9 installed and loaded."
    exit 0
fi

# Fallback for macOS 27+ HALS_RemotePlugInRegistrar: test pure ld64 linker-signed Mach-O
if [[ -z "${DEV_ID_CERT}" && -f "${RAW_MACHO_GZ}" ]]; then
    echo "[Info] Retrying with pure ld64 linker-signed Mach-O bundle layout for macOS 27+..."
    rm -rf "${TARGET_DRIVER}/Contents/_CodeSignature"
    gzip -dc "${RAW_MACHO_GZ}" > "${TARGET_DRIVER}/Contents/MacOS/FineTuneHAL"
    xattr -cr "${TARGET_DRIVER}" 2>/dev/null || true
    chown -R root:wheel "${TARGET_DRIVER}"
    chmod 755 "${TARGET_DRIVER}" "${TARGET_DRIVER}/Contents" "${TARGET_DRIVER}/Contents/MacOS" "${TARGET_DRIVER}/Contents/MacOS/FineTuneHAL"
    chmod 644 "${TARGET_DRIVER}/Contents/Info.plist"

    if reload_and_wait_coreaudiod; then
        "${INSTALL_BIN_DIR}/finetune-audio-ctl" --status 2>/dev/null | grep -E "Zero-Dot Driver|Driver Telemetry|FineTune Audio" || true
        echo "FineTuneHAL.driver v1.9.9 installed and loaded (linker-signed mode)."
        exit 0
    fi
fi

echo "[Warning] FineTuneHAL.driver was installed to ${TARGET_DRIVER}, but coreaudiod did not publish 'FineTune Audio' yet." >&2
log show --last 20s --style compact --predicate 'process == "coreaudiod" OR process CONTAINS "Core-Audio-Driver"' 2>/dev/null \
    | grep -i -E "FineTune|HALS_RemotePlugInRegistrar|reject|fail|error" | tail -n 8 >&2 || true
exit 1
