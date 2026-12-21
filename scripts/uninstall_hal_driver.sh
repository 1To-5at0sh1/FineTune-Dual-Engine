#!/usr/bin/env bash
set -euo pipefail

# uninstall_hal_driver.sh
# Restores macOS Default Output to physical speakers, unloads the watchdog LaunchAgent,
# removes /Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver and shared-memory files,
# and reloads Core-Audio-Driver-Service.helper + coreaudiod via SIGKILL.

if [[ "${EUID}" -ne 0 ]]; then
    echo "[Info] Requesting administrator privileges to uninstall FineTuneHAL.driver..."
    exec sudo "$0" "$@"
fi

REAL_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || logname 2>/dev/null || echo "")}"
if [[ "${REAL_USER}" == "root" ]]; then
    REAL_USER="$(logname 2>/dev/null || echo "")"
fi
REAL_HOME=""
if [[ -n "${REAL_USER}" && "${REAL_USER}" != "root" ]]; then
    REAL_HOME="$(dscl . -read "/Users/${REAL_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
fi

echo "[1/4] Restoring macOS Default Output to physical speakers..."
if [[ -x "/usr/local/bin/finetune-audio-ctl" ]]; then
    /usr/local/bin/finetune-audio-ctl --restore || true
fi

echo "[2/4] Removing user LaunchAgent watchdog..."
if [[ -n "${REAL_USER}" && -n "${REAL_HOME}" && -d "${REAL_HOME}" ]]; then
    REAL_UID="$(id -u "${REAL_USER}")"
    LA_PLIST="${REAL_HOME}/Library/LaunchAgents/com.finetune.hal.watchdog.plist"
    launchctl bootout "gui/${REAL_UID}/com.finetune.hal.watchdog" 2>/dev/null || true
    rm -f "${LA_PLIST}"
fi
rm -f /usr/local/bin/finetune-audio-ctl

echo "[3/4] Removing /Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver & shared-memory files..."
rm -rf /Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver
rm -f /private/tmp/finetune_hal_v1* /private/tmp/finetune_hal_v2* /private/tmp/finetune_hal_v3.shm 2>/dev/null || true
rm -f /Library/Preferences/Audio/finetune_hal_v3.shm 2>/dev/null || true

echo "[4/4] Restarting coreaudiod daemon..."
killall -9 com.apple.audio.Core-Audio-Driver-Service.helper 2>/dev/null || true
pkill -9 -f "Core-Audio-Driver-Service" 2>/dev/null || true
pkill -9 -f "FineTuneHAL.driver" 2>/dev/null || true
killall -9 coreaudiod 2>/dev/null || true
sleep 1.5

echo "FineTuneHAL.driver cleanly uninstalled and physical audio output restored."
