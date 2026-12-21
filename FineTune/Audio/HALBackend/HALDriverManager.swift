// FineTune/Audio/HALBackend/HALDriverManager.swift
import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import os

/// Manages detection, status monitoring, crash-safe fallback state persistence,
/// and one-click privileged install/repair/uninstall of `FineTuneHAL.driver`.
@Observable
@MainActor
final class HALDriverManager {
    nonisolated static let virtualDeviceUID = "com.finetune.hal.virtual-output"
    nonisolated static let virtualDeviceName = "FineTune Audio"
    nonisolated static let pluginBundleID = "com.finetune.hal.driver"
    nonisolated static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver"

    /// Current CoreAudio `AudioDeviceID` of `FineTune Audio` (`.unknown` when not loaded).
    private(set) var virtualDeviceID: AudioDeviceID = .unknown

    /// True when `FineTuneHAL.driver` is loaded by `coreaudiod` and visible in CoreAudio's device list.
    private(set) var isDriverLoaded: Bool = false

    /// True when the bundle exists on disk under `/Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver`.
    private(set) var isDriverBundleOnDisk: Bool = false

    /// True while a privileged install/repair/uninstall operation is running.
    private(set) var isBusy: Bool = false

    /// Most recent user-facing install/uninstall error, if any.
    private(set) var lastErrorMessage: String?

    /// Invoked whenever `isDriverLoaded` flips (e.g. immediately after 1-click install or uninstall).
    var onDriverAvailabilityChanged: ((Bool) -> Void)?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "HALDriverManager")
    private var deviceListListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    init() {
        refreshStatus(notifyIfChanged: false)
        startListening()
    }

    // MARK: - CoreAudio Device List Listener

    func startListening() {
        guard deviceListListenerBlock == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                self?.refreshStatus(notifyIfChanged: true)
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(.system, &deviceListAddress, .main, block)
        if status == noErr {
            deviceListListenerBlock = block
        } else {
            logger.error("Failed to observe CoreAudio device list for HAL driver status: \(status)")
        }
    }

    func stopListening() {
        if let block = deviceListListenerBlock {
            AudioObjectRemovePropertyListenerBlock(.system, &deviceListAddress, .main, block)
            deviceListListenerBlock = nil
        }
    }

    @discardableResult
    func refreshStatus(notifyIfChanged: Bool = true) -> Bool {
        let wasLoaded = isDriverLoaded
        isDriverBundleOnDisk = FileManager.default.fileExists(atPath: Self.installedDriverPath)

        if let foundID = Self.findVirtualDeviceID() {
            virtualDeviceID = foundID
            isDriverLoaded = true
        } else {
            virtualDeviceID = .unknown
            isDriverLoaded = false
        }

        if notifyIfChanged && wasLoaded != isDriverLoaded {
            logger.info("FineTuneHAL driver availability changed: loaded=\(self.isDriverLoaded)")
            onDriverAvailabilityChanged?(isDriverLoaded)
        }
        return isDriverLoaded
    }

    func clearError() {
        lastErrorMessage = nil
    }

    // MARK: - CoreAudio Lookup & Watchdog State Persistence

    static var stateFileURL: URL {
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSup.appendingPathComponent("FineTuneHAL", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("last_physical_device_uid.txt")
    }

    static func persistFallbackPhysicalUID(_ uid: String?) {
        guard let uid, !uid.isEmpty, uid != virtualDeviceUID else { return }
        try? uid.write(to: stateFileURL, atomically: true, encoding: .utf8)
    }

    static func loadPersistedFallbackPhysicalUID() -> String? {
        guard let raw = try? String(contentsOf: stateFileURL, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != virtualDeviceUID else { return nil }
        return trimmed
    }

    static func findVirtualDeviceID() -> AudioDeviceID? {
        guard let deviceIDs = try? AudioObjectID.readDeviceList() else { return nil }
        for id in deviceIDs {
            if let uid = try? id.readDeviceUID(), uid == virtualDeviceUID {
                return id
            }
        }
        return nil
    }

    static func findBestPhysicalOutputDevice(preferredUID: String? = nil) -> (id: AudioDeviceID, uid: String, name: String)? {
        guard let deviceIDs = try? AudioObjectID.readDeviceList() else { return nil }

        struct Candidate {
            let id: AudioDeviceID
            let uid: String
            let name: String
            let isBuiltIn: Bool
        }

        var candidates: [Candidate] = []
        for id in deviceIDs {
            guard id.hasOutputStreams(),
                  !id.isHidden(),
                  id.isDeviceAlive(),
                  let uid = try? id.readDeviceUID(),
                  let name = try? id.readDeviceName() else {
                continue
            }
            if uid == virtualDeviceUID { continue }
            if id.isAggregateDevice() && name.hasPrefix("FineTune-") { continue }
            let isBuiltIn = (id.readTransportType() == .builtIn)
            candidates.append(Candidate(id: id, uid: uid, name: name, isBuiltIn: isBuiltIn))
        }

        guard !candidates.isEmpty else { return nil }

        let savedUID = preferredUID ?? loadPersistedFallbackPhysicalUID()
        if let savedUID, let match = candidates.first(where: { $0.uid == savedUID }) {
            return (match.id, match.uid, match.name)
        }
        if let builtIn = candidates.first(where: { $0.isBuiltIn }) {
            return (builtIn.id, builtIn.uid, builtIn.name)
        }
        let first = candidates[0]
        return (first.id, first.uid, first.name)
    }

    // MARK: - Privileged One-Click Driver Install & Uninstall

    func installOrRepairDriver() async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastErrorMessage = nil
        defer { isBusy = false }

        guard let installerInfo = locateScript(named: "install_hal_driver.sh") else {
            lastErrorMessage = "Bundled HAL driver resources were not found. Run `make install-driver` from the repository root."
            return false
        }

        let cmd: String
        if let stageDir = installerInfo.stageDir {
            cmd = "\(Self.shellQuote(installerInfo.scriptPath)) \(Self.shellQuote(stageDir))"
        } else {
            cmd = Self.shellQuote(installerInfo.scriptPath)
        }

        let result = await Self.runPrivilegedShellCommand(cmd)
        if !result.success {
            if !result.wasCancelled {
                lastErrorMessage = result.errorMessage ?? "Failed to install FineTuneHAL.driver."
            }
            return false
        }

        // Wait up to ~5.0s for coreaudiod + HALS_RemotePlugInRegistrar to finish publishing FineTune Audio
        for _ in 0..<25 {
            if refreshStatus(notifyIfChanged: true) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(200))
        }

        let loaded = refreshStatus(notifyIfChanged: true)
        if !loaded {
            lastErrorMessage = "Driver bundle was installed, but coreaudiod has not published 'FineTune Audio' yet. Run `sudo killall -9 coreaudiod` in Terminal."
        }
        return loaded
    }

    func uninstallDriver() async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastErrorMessage = nil
        defer { isBusy = false }

        guard let uninstallerInfo = locateScript(named: "uninstall_hal_driver.sh") else {
            lastErrorMessage = "Uninstaller script not found. Run `sudo ./scripts/uninstall_hal_driver.sh`."
            return false
        }

        let cmd = Self.shellQuote(uninstallerInfo.scriptPath)
        let result = await Self.runPrivilegedShellCommand(cmd)
        if !result.success {
            if !result.wasCancelled {
                lastErrorMessage = result.errorMessage ?? "Failed to uninstall FineTuneHAL.driver."
            }
            return false
        }

        for _ in 0..<10 {
            if !refreshStatus(notifyIfChanged: true) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return !refreshStatus(notifyIfChanged: true)
    }

    // MARK: - Script Discovery & Privileged Execution

    private func locateScript(named scriptName: String) -> (scriptPath: String, stageDir: String?)? {
        let fm = FileManager.default

        // 1. Inside FineTune.app/Contents/Resources/HALSupport/
        if let resURL = Bundle.main.resourceURL {
            let halSupport = resURL.appendingPathComponent("HALSupport", isDirectory: true)
            let bundledScript = halSupport.appendingPathComponent(scriptName)
            if fm.fileExists(atPath: bundledScript.path) {
                return (bundledScript.path, halSupport.path)
            }
        }

        // 2. Repo-relative fallback when running directly from Xcode DerivedData or local checkout
        let sourceFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = sourceFileURL
            .deletingLastPathComponent() // HALBackend
            .deletingLastPathComponent() // Audio
            .deletingLastPathComponent() // FineTune
            .deletingLastPathComponent() // Repo root
        let repoScript = repoRoot.appendingPathComponent("scripts").appendingPathComponent(scriptName)
        if fm.fileExists(atPath: repoScript.path) {
            let buildStage = repoRoot.appendingPathComponent("build/HALSupport")
            let stagePath = fm.fileExists(atPath: buildStage.path) ? buildStage.path : nil
            return (repoScript.path, stagePath)
        }

        return nil
    }

    nonisolated private static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func runPrivilegedShellCommand(
        _ shellCommand: String
    ) async -> (success: Bool, wasCancelled: Bool, errorMessage: String?) {
        await Task.detached(priority: .userInitiated) {
            let escapedForAppleScript = shellCommand
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", appleScriptSource]

            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()

            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                return (false, false, error.localizedDescription)
            }

            if proc.terminationStatus == 0 {
                return (true, false, nil)
            }

            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // User clicked Cancel in macOS Touch ID / password sheet (-128)
            if errStr.contains("(-128)") || errStr.localizedCaseInsensitiveContains("User canceled") {
                return (false, true, nil)
            }
            return (false, false, errStr.isEmpty ? "osascript exited with status \(proc.terminationStatus)" : errStr)
        }.value
    }
}
