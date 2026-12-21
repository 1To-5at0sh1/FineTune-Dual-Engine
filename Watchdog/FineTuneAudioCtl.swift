import Foundation
import CoreAudio

/// Standalone Zero-Permission CLI Utility & SIGKILL Fail-Safe Watchdog (`finetune-audio-ctl`).
/// Restores macOS Default Output back to the user's physical speaker/headphones if FineTune Dual Engine
/// exits abnormally (`SIGKILL`) while `com.finetune.hal.virtual-output` is pinned as default,
/// and reports live CoreAudio HAL SHM & IO telemetry (`--status`).
///
/// Usage:
///   finetune-audio-ctl --status         # Print physical & virtual output device status + driver SHM/IO telemetry
///   finetune-audio-ctl --restore        # Immediately restore Default Output to physical hardware
///   finetune-audio-ctl --watchdog-loop  # LaunchAgent daemon: auto-restore if FineTune Dual Engine is not running

private struct WatchdogOutputDevice {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let sampleRate: Double
    let transportType: UInt32
}

private enum WatchdogCoreAudio {
    static let virtualDeviceUID = "com.finetune.hal.virtual-output"
    static let diagSelector = AudioObjectPropertySelector(0x66746467) // 'ftdg'

    static var stateFileURL: URL {
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSup
            .appendingPathComponent("FineTuneHAL", isDirectory: true)
            .appendingPathComponent("last_physical_device_uid.txt")
    }

    static func listOutputDevices(includeVirtual: Bool) -> [WatchdogOutputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }

        var devices: [WatchdogOutputDevice] = []
        for id in ids {
            guard hasOutputStreams(id),
                  let uid = readString(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = readString(id, selector: kAudioObjectPropertyName) else {
                continue
            }
            if !includeVirtual && uid == virtualDeviceUID { continue }
            if isHidden(id) && uid != virtualDeviceUID { continue }
            if name.hasPrefix("FineTune-") { continue }

            let rate = readFloat64(id, selector: kAudioDevicePropertyNominalSampleRate) ?? 48000.0
            let transport = readUInt32(id, selector: kAudioDevicePropertyTransportType) ?? 0
            devices.append(WatchdogOutputDevice(id: id, uid: uid, name: name, sampleRate: rate, transportType: transport))
        }
        return devices
    }

    static func currentDefaultOutput() -> (id: AudioDeviceID, uid: String)? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != 0,
              let uid = readString(devID, selector: kAudioDevicePropertyDeviceUID) else {
            return nil
        }
        return (devID, uid)
    }

    static func queryDriverDiagnostics(_ virtualID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: diagSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(virtualID, &addr) else { return nil }
        return readString(virtualID, selector: diagSelector)
    }

    @discardableResult
    static func restorePhysicalOutput() -> WatchdogOutputDevice? {
        let physicals = listOutputDevices(includeVirtual: false)
        guard !physicals.isEmpty else { return nil }

        let savedUID = (try? String(contentsOf: stateFileURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let target = physicals.first(where: { $0.uid == savedUID })
            ?? physicals.first(where: { $0.transportType == kAudioDeviceTransportTypeBuiltIn })
            ?? physicals[0]

        var targetID = target.id
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &outAddr, 0, nil, size, &targetID)

        var sysAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var curSysID: AudioDeviceID = 0
        var sysSize = size
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sysAddr, 0, nil, &sysSize, &curSysID) == noErr,
           let sysUID = readString(curSysID, selector: kAudioDevicePropertyDeviceUID),
           sysUID == virtualDeviceUID {
            _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sysAddr, 0, nil, size, &targetID)
        }
        return target
    }

    private static func hasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return false }
        return size >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func isHidden(_ id: AudioDeviceID) -> Bool {
        (readUInt32(id, selector: kAudioDevicePropertyIsHidden) ?? 0) != 0
    }

    private static func readString(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, let cfStr = unmanaged?.takeRetainedValue() else { return nil }
        return cfStr as String
    }

    private static func readUInt32(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val
    }

    private static func readFloat64(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val
    }
}

enum FineTuneAudioCtlMain {
    private static func hostProcessIsAlive() -> Bool {
        for procName in ["FineTune", "FineTune Dual Engine", "FineTuneHALHost"] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            task.arguments = ["-x", procName]
            try? task.run()
            task.waitUntilExit()
            if task.terminationStatus == 0 {
                return true
            }
        }
        return false
    }

    static func main() {
        let args = CommandLine.arguments

        if args.contains("--restore") {
            if let restored = WatchdogCoreAudio.restorePhysicalOutput() {
                print("[FineTuneAudioCtl] Restored macOS Default Output -> \(restored.name) (\(restored.uid))")
            } else {
                print("[FineTuneAudioCtl] No physical output device found.")
            }
            return
        }

        if args.contains("--watchdog-loop") {
            while true {
                autoreleasepool {
                    if let current = WatchdogCoreAudio.currentDefaultOutput(),
                       current.uid == WatchdogCoreAudio.virtualDeviceUID,
                       !hostProcessIsAlive() {
                        if let restored = WatchdogCoreAudio.restorePhysicalOutput() {
                            fputs("[FineTuneWatchdog] FineTune Dual Engine exited unexpectedly; restored output to \(restored.name)\n", stderr)
                        }
                    }
                }
                Thread.sleep(forTimeInterval: 2.5)
            }
        }

        print("=== FineTune Dual Engine HAL Status (v2.0.0) ===")
        let allDevices = WatchdogCoreAudio.listOutputDevices(includeVirtual: true)
        if let virtualDev = allDevices.first(where: { $0.uid == WatchdogCoreAudio.virtualDeviceUID }) {
            print("Zero-Dot Driver: LOADED (ObjectID \(virtualDev.id), UID: \(virtualDev.uid))")
            if let diag = WatchdogCoreAudio.queryDriverDiagnostics(virtualDev.id) {
                print("Driver Telemetry: \(diag)")
            }
        } else {
            print("Zero-Dot Driver: NOT LOADED (Install via FineTune Dual Engine Settings -> Audio -> Install Driver, or `make install-driver`)")
        }

        if let current = WatchdogCoreAudio.currentDefaultOutput() {
            print("CoreAudio Default Output: \(current.uid) (ObjectID \(current.id))")
        }

        print("\nOutput Devices (\(allDevices.count)):")
        for d in allDevices {
            let tag = (d.uid == WatchdogCoreAudio.virtualDeviceUID) ? " [VIRTUAL ZERO-DOT]" : ""
            print("  - [\(d.id)] \(d.name) | \(Int(d.sampleRate)) Hz | UID=\(d.uid)\(tag)")
        }
    }
}

FineTuneAudioCtlMain.main()
