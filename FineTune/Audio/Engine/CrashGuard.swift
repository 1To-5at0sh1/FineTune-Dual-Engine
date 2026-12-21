// FineTune/Audio/Engine/CrashGuard.swift
import AudioToolbox
import os

// MARK: - Signal-Safe Globals

// Fixed-size buffer for async-signal-safe access from crash handler.
// Allocated once at install(), never freed (process-lifetime).
// Written from main/utility threads under lock, read from signal handler (single execution).
private nonisolated(unsafe) var gDeviceSlots: UnsafeMutablePointer<AudioObjectID>?
private nonisolated(unsafe) var gDeviceCount: Int32 = 0
private nonisolated(unsafe) var gDeviceLock = os_unfair_lock()
private nonisolated let gMaxDeviceSlots = 64

/// Fallback physical output AudioDeviceID restored via Mach IPC to `coreaudiod`
/// if FineTune crashes while `FineTune Audio` (`com.finetune.hal.virtual-output`) is pinned as default.
private nonisolated(unsafe) var gFallbackPhysicalOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)

// MARK: - Crash Signal Handler

/// C-compatible crash signal handler. Destroys all tracked aggregate devices
/// and restores physical default output via IPC to coreaudiod, then re-raises the signal.
///
/// ASYNC-SIGNAL-SAFETY: CoreAudio property/aggregate calls are Mach IPC messages
/// to coreaudiod and don't depend on in-process Swift heap state.
private nonisolated func crashSignalHandler(_ sig: Int32) {
    // Reset to default FIRST to prevent infinite recursion if cleanup itself crashes
    signal(sig, SIG_DFL)

    let fallbackID = gFallbackPhysicalOutputDeviceID
    if fallbackID != AudioDeviceID(kAudioObjectUnknown) {
        var restoreID = fallbackID
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            size,
            &restoreID
        )
    }

    if let slots = gDeviceSlots {
        let n = Int(gDeviceCount)
        for i in 0..<n {
            let deviceID = slots[i]
            if deviceID != AudioObjectID(kAudioObjectUnknown) {
                AudioHardwareDestroyAggregateDevice(deviceID)
            }
        }
    }

    // Re-raise with default handler for normal crash behavior (crash report, exit code)
    raise(sig)
}

private nonisolated let logger = Logger(subsystem: "com.finetuneapp.FineTune", category: "CrashGuard")

// MARK: - Public API

/// Tracks live aggregate device IDs and HAL fallback physical output ID, cleaning up on abnormal termination.
nonisolated enum CrashGuard {
    /// Allocates the tracking buffer and installs crash/termination signal handlers.
    /// Call once on app startup, before creating any taps or engaging HAL redirection.
    static func install() {
        let buffer = UnsafeMutablePointer<AudioObjectID>.allocate(capacity: gMaxDeviceSlots)
        buffer.initialize(repeating: AudioObjectID(kAudioObjectUnknown), count: gMaxDeviceSlots)
        gDeviceSlots = buffer

        signal(SIGABRT, crashSignalHandler)
        signal(SIGSEGV, crashSignalHandler)
        signal(SIGBUS, crashSignalHandler)
        signal(SIGTRAP, crashSignalHandler)
        signal(SIGTERM, crashSignalHandler)
        signal(SIGINT, crashSignalHandler)
    }

    /// Updates the physical output device restored automatically on abnormal process exit.
    /// Pass `AudioDeviceID(kAudioObjectUnknown)` when Zero-Dot redirection is disengaged.
    static func setFallbackPhysicalOutputDevice(_ deviceID: AudioDeviceID) {
        os_unfair_lock_lock(&gDeviceLock)
        gFallbackPhysicalOutputDeviceID = deviceID
        os_unfair_lock_unlock(&gDeviceLock)
    }

    /// Registers an aggregate device for crash-safe cleanup.
    /// Call immediately after successful `AudioHardwareCreateAggregateDevice`.
    static func trackDevice(_ deviceID: AudioObjectID) {
        os_unfair_lock_lock(&gDeviceLock)
        guard let slots = gDeviceSlots else {
            os_unfair_lock_unlock(&gDeviceLock)
            return
        }
        let idx = Int(gDeviceCount)
        guard idx < gMaxDeviceSlots else {
            os_unfair_lock_unlock(&gDeviceLock)
            logger.error("Slot limit (\(gMaxDeviceSlots)) reached — device \(deviceID) not tracked for crash cleanup")
            return
        }
        slots[idx] = deviceID
        gDeviceCount += 1
        os_unfair_lock_unlock(&gDeviceLock)
    }

    /// Removes an aggregate device from crash-safe tracking.
    /// Call immediately before `AudioHardwareDestroyAggregateDevice`.
    static func untrackDevice(_ deviceID: AudioObjectID) {
        os_unfair_lock_lock(&gDeviceLock)
        defer { os_unfair_lock_unlock(&gDeviceLock) }
        guard let slots = gDeviceSlots else { return }
        let n = Int(gDeviceCount)
        for i in 0..<n {
            if slots[i] == deviceID {
                let lastIdx = n - 1
                slots[i] = slots[lastIdx]
                slots[lastIdx] = AudioObjectID(kAudioObjectUnknown)
                gDeviceCount -= 1
                return
            }
        }
    }
}
