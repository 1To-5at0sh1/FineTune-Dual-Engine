// FineTune/Utilities/UpdateManager.swift
import AppKit
import Combine
import Foundation
import Sparkle
import os

extension Notification.Name {
    static let fineTuneOpenSettingsSection = Notification.Name("FineTuneOpenSettingsSection")
}

// MARK: - OTA Data Models (Sendable for Swift 6 Strict Concurrency)

struct OTAAssetInfo: Sendable, Equatable {
    let name: String
    let downloadURL: URL
    let sizeBytes: Int64
    let isZip: Bool
}

struct OTAReleaseInfo: Sendable, Equatable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let htmlURL: URL
    let publishedAt: Date?
    let asset: OTAAssetInfo?
}

enum OTAUpdateState: Sendable, Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(OTAReleaseInfo)
    case downloading(release: OTAReleaseInfo, progress: Double, downloadedMB: Double, totalMB: Double)
    case extracting(release: OTAReleaseInfo)
    case installingDriver(release: OTAReleaseInfo)
    case applyingAndRelaunching(release: OTAReleaseInfo)
    case error(String)
}

struct FTSemanticVersion: Comparable, Sendable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int
    let preRelease: String?

    init(_ raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        let dashParts = cleaned.split(separator: "-", maxSplits: 1)
        let core = String(dashParts.first ?? "")
        self.preRelease = dashParts.count > 1 ? String(dashParts[1]) : nil

        let nums = core.split(separator: ".").map { Int($0) ?? 0 }
        self.major = nums.count > 0 ? nums[0] : 0
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
    }

    static func < (lhs: FTSemanticVersion, rhs: FTSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.preRelease, rhs.preRelease) {
        case (.some, .none): return true
        case (.none, .some): return false
        case let (.some(a), .some(b)): return a < b
        case (.none, .none): return false
        }
    }
}

private enum OTAExtractionError: LocalizedError, Sendable {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let msg): return msg
        }
    }
}

// MARK: - Dual-Mode Update Manager (Native GitHub Releases OTA + Optional Sparkle)

@MainActor
final class UpdateManager: NSObject, ObservableObject {
    static let defaultGitHubRepo = "1To-5at0sh1/FineTune-Dual-Engine"

    private static let repoDefaultsKey = "FTOTAUpdateRepo"
    private static let autoCheckDefaultsKey = "FTOTAAutoCheckEnabled"
    private static let lastCheckDefaultsKey = "FTOTALastCheckTimestamp"

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTuneDualEngine", category: "UpdateManager")
    private var sparkleController: SPUStandardUpdaterController?
    private var periodicCheckTask: Task<Void, Never>?
    private var activeDownloadTask: Task<Void, Never>?

    /// True only when both a custom `SUFeedURL` AND a valid `SUPublicEDKey` are configured for Sparkle.
    let usesSparkleBackend: Bool

    @Published var canCheckForUpdates: Bool = true
    @Published private(set) var state: OTAUpdateState = .idle
    @Published private(set) var availableRelease: OTAReleaseInfo?
    @Published var gitHubRepo: String

    var currentVersionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
    }

    var currentBuildString: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "10"
    }

    var hasUpdateAvailable: Bool {
        availableRelease != nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .extracting, .installingDriver, .applyingAndRelaunching:
            return true
        default:
            return false
        }
    }

    override init() {
        let info = Bundle.main.infoDictionary
        let feedString = (info?["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let edKey = (info?["SUPublicEDKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isUpstreamFeed = feedString.contains("ronitsingh10/FineTune")
        self.usesSparkleBackend = !feedString.isEmpty && !edKey.isEmpty && !isUpstreamFeed

        let bundledRepo = (info?["FTGitHubRepo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let savedRepo = UserDefaults.standard.string(forKey: Self.repoDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !savedRepo.isEmpty {
            self.gitHubRepo = savedRepo
        } else if !bundledRepo.isEmpty {
            self.gitHubRepo = bundledRepo
        } else {
            self.gitHubRepo = Self.defaultGitHubRepo
        }

        if UserDefaults.standard.object(forKey: Self.autoCheckDefaultsKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.autoCheckDefaultsKey)
        }

        super.init()

        if usesSparkleBackend {
            let ctrl = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
            sparkleController = ctrl
            try? ctrl.updater.start()
            ctrl.updater.publisher(for: \.canCheckForUpdates)
                .receive(on: DispatchQueue.main)
                .assign(to: &$canCheckForUpdates)
        } else {
            canCheckForUpdates = true
            startPeriodicOTASchedule()
        }
    }

    // MARK: - Settings Properties

    var automaticallyChecksForUpdates: Bool {
        get {
            if usesSparkleBackend, let ctrl = sparkleController {
                return ctrl.updater.automaticallyChecksForUpdates
            }
            return UserDefaults.standard.bool(forKey: Self.autoCheckDefaultsKey)
        }
        set {
            objectWillChange.send()
            if usesSparkleBackend, let ctrl = sparkleController {
                ctrl.updater.automaticallyChecksForUpdates = newValue
            } else {
                UserDefaults.standard.set(newValue, forKey: Self.autoCheckDefaultsKey)
                if newValue {
                    startPeriodicOTASchedule()
                } else {
                    periodicCheckTask?.cancel()
                    periodicCheckTask = nil
                }
            }
        }
    }

    var lastUpdateCheckDate: Date? {
        if usesSparkleBackend, let ctrl = sparkleController {
            return ctrl.updater.lastUpdateCheckDate
        }
        let ts = UserDefaults.standard.double(forKey: Self.lastCheckDefaultsKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    func updateGitHubRepo(_ newRepo: String) {
        let trimmed = Self.normalizeRepoSlug(newRepo)
        let effective = trimmed.isEmpty ? Self.bundledOrDefaultRepo() : trimmed
        gitHubRepo = effective
        if effective == Self.bundledOrDefaultRepo() {
            UserDefaults.standard.removeObject(forKey: Self.repoDefaultsKey)
        } else {
            UserDefaults.standard.set(effective, forKey: Self.repoDefaultsKey)
        }
        availableRelease = nil
        state = .idle
    }

    func resetGitHubRepoToDefault() {
        UserDefaults.standard.removeObject(forKey: Self.repoDefaultsKey)
        gitHubRepo = Self.bundledOrDefaultRepo()
        availableRelease = nil
        state = .idle
    }

    private static func bundledOrDefaultRepo() -> String {
        let bundled = (Bundle.main.infoDictionary?["FTGitHubRepo"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return bundled.isEmpty ? defaultGitHubRepo : bundled
    }

    private static func normalizeRepoSlug(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "github.com/") {
            s = String(s[range.upperBound...])
        }
        if s.hasSuffix(".git") {
            s.removeLast(4)
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        let parts = s.split(separator: "/")
        if parts.count >= 2 {
            return "\(parts[0])/\(parts[1])"
        }
        return s
    }

    // MARK: - Periodic & Manual Update Checks

    private func startPeriodicOTASchedule() {
        periodicCheckTask?.cancel()
        guard automaticallyChecksForUpdates else { return }

        periodicCheckTask = Task { @MainActor [weak self] in
            // Wait 4 seconds after cold launch so UI and audio engine initialize with zero contention
            try? await Task.sleep(for: .seconds(4))
            while !Task.isCancelled {
                guard let self, self.automaticallyChecksForUpdates else { return }
                let shouldCheck: Bool
                if let last = self.lastUpdateCheckDate {
                    shouldCheck = Date().timeIntervalSince(last) >= 12 * 3600
                } else {
                    shouldCheck = true
                }
                if shouldCheck && !self.isBusy {
                    await self.performGitHubUpdateCheck(userInitiated: false)
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func checkForUpdates() {
        if usesSparkleBackend, let ctrl = sparkleController {
            ctrl.checkForUpdates(nil)
            return
        }
        guard !isBusy else { return }
        Task { @MainActor in
            await performGitHubUpdateCheck(userInitiated: true)
        }
    }

    private func performGitHubUpdateCheck(userInitiated: Bool) async {
        let slug = Self.normalizeRepoSlug(gitHubRepo)
        guard slug.split(separator: "/").count == 2,
              let apiURL = URL(string: "https://api.github.com/repos/\(slug)/releases/latest") else {
            if userInitiated {
                state = .error("Invalid GitHub repository format. Expected 'owner/repo' (e.g. \(Self.defaultGitHubRepo)).")
            }
            return
        }

        state = .checking
        var request = URLRequest(url: apiURL)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FineTuneDualEngine/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OTAExtractionError.message("Invalid response from GitHub Releases API.")
            }

            if http.statusCode == 404 {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckDefaultsKey)
                if userInitiated {
                    state = .upToDate(currentVersion: currentVersionString)
                } else {
                    state = .idle
                }
                logger.info("No published GitHub Releases yet at \(slug, privacy: .public) (HTTP 404)")
                return
            }

            guard (200...299).contains(http.statusCode) else {
                throw OTAExtractionError.message("GitHub API returned HTTP \(http.statusCode).")
            }

            let release = try Self.parseGitHubRelease(data: data, fallbackSlug: slug)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckDefaultsKey)

            let localVer = FTSemanticVersion(currentVersionString)
            let remoteVer = FTSemanticVersion(release.version)

            if remoteVer > localVer {
                availableRelease = release
                state = .updateAvailable(release)
                logger.info("OTA update available: v\(release.version, privacy: .public) (current v\(self.currentVersionString, privacy: .public))")
            } else {
                availableRelease = nil
                state = .upToDate(currentVersion: currentVersionString)
            }
        } catch {
            logger.warning("OTA update check failed: \(error.localizedDescription, privacy: .public)")
            if userInitiated {
                state = .error("Update check failed: \(error.localizedDescription)")
            } else {
                state = .idle
            }
        }
    }

    private nonisolated static func parseGitHubRelease(data: Data, fallbackSlug: String) throws -> OTAReleaseInfo {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OTAExtractionError.message("Malformed JSON payload from GitHub Releases.")
        }

        let tagName = (json["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !tagName.isEmpty else {
            throw OTAExtractionError.message("GitHub Release is missing tag_name.")
        }

        var cleanVer = tagName
        if cleanVer.hasPrefix("v") || cleanVer.hasPrefix("V") {
            cleanVer.removeFirst()
        }

        let title = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Version \(cleanVer)"
        let notes = (json["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let htmlStr = (json["html_url"] as? String) ?? "https://github.com/\(fallbackSlug)/releases/latest"
        let htmlURL = URL(string: htmlStr) ?? URL(string: "https://github.com/\(fallbackSlug)")!

        var publishedDate: Date?
        if let pubStr = json["published_at"] as? String {
            let iso = ISO8601DateFormatter()
            publishedDate = iso.date(from: pubStr)
        }

        var zipCandidates: [OTAAssetInfo] = []
        var dmgCandidates: [OTAAssetInfo] = []

        if let assets = json["assets"] as? [[String: Any]] {
            for item in assets {
                guard let name = item["name"] as? String,
                      let dlStr = item["browser_download_url"] as? String,
                      let dlURL = URL(string: dlStr) else {
                    continue
                }
                let lower = name.lowercased()
                if lower.contains("source") || lower.hasSuffix(".txt") || lower.hasSuffix(".sha256") {
                    continue
                }
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                if lower.hasSuffix(".zip") {
                    zipCandidates.append(OTAAssetInfo(name: name, downloadURL: dlURL, sizeBytes: size, isZip: true))
                } else if lower.hasSuffix(".dmg") {
                    dmgCandidates.append(OTAAssetInfo(name: name, downloadURL: dlURL, sizeBytes: size, isZip: false))
                }
            }
        }

        let bestZip = zipCandidates.first(where: { $0.name.localizedCaseInsensitiveContains("macos") || $0.name.localizedCaseInsensitiveContains("app") })
            ?? zipCandidates.first
        let bestDMG = dmgCandidates.first
        let chosenAsset = bestZip ?? bestDMG

        return OTAReleaseInfo(
            tagName: tagName,
            version: cleanVer,
            title: title,
            notes: notes,
            htmlURL: htmlURL,
            publishedAt: publishedDate,
            asset: chosenAsset
        )
    }

    // MARK: - 1-Click In-App OTA Download, Optional Driver Upgrade & Atomic Relaunch

    func openLatestReleaseInBrowser() {
        if let url = availableRelease?.htmlURL {
            NSWorkspace.shared.open(url)
        } else {
            let slug = Self.normalizeRepoSlug(gitHubRepo)
            if let url = URL(string: "https://github.com/\(slug)/releases") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        if let rel = availableRelease {
            state = .updateAvailable(rel)
        } else {
            state = .idle
        }
    }

    func downloadAndInstallUpdate() {
        guard let release = availableRelease else { return }
        guard let asset = release.asset else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }
        guard !isBusy else { return }

        activeDownloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runOTAInstallFlow(release: release, asset: asset)
        }
    }

    private func runOTAInstallFlow(release: OTAReleaseInfo, asset: OTAAssetInfo) async {
        let workDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("FineTuneOTA-\(UUID().uuidString)", isDirectory: true)
        let archiveFile = workDir.appendingPathComponent(asset.name)

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            let expectedTotal = Double(max(asset.sizeBytes, 0)) / (1024.0 * 1024.0)
            state = .downloading(release: release, progress: 0.0, downloadedMB: 0.0, totalMB: expectedTotal)

            var req = URLRequest(url: asset.downloadURL)
            req.timeoutInterval = 120
            req.setValue("FineTuneDualEngine/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw OTAExtractionError.message("Asset download failed with HTTP \(http.statusCode).")
            }

            let totalLength = response.expectedContentLength > 0 ? response.expectedContentLength : asset.sizeBytes
            FileManager.default.createFile(atPath: archiveFile.path, contents: nil)
            let handle = try FileHandle(forWritingTo: archiveFile)

            var buffer = Data()
            buffer.reserveCapacity(65_536)
            var receivedBytes: Int64 = 0
            var lastUIUpdateBytes: Int64 = 0

            do {
                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    if buffer.count >= 65_536 {
                        try handle.write(contentsOf: buffer)
                        receivedBytes += Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)

                        if receivedBytes - lastUIUpdateBytes >= 131_072 {
                            lastUIUpdateBytes = receivedBytes
                            let dlMB = Double(receivedBytes) / (1024.0 * 1024.0)
                            let totMB = totalLength > 0 ? Double(totalLength) / (1024.0 * 1024.0) : max(dlMB, expectedTotal)
                            let prog = totalLength > 0 ? min(1.0, Double(receivedBytes) / Double(totalLength)) : 0.5
                            state = .downloading(release: release, progress: prog, downloadedMB: dlMB, totalMB: totMB)
                        }
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                    receivedBytes += Int64(buffer.count)
                    buffer.removeAll()
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }

            // 2. Extract .zip or mount .dmg off the main thread
            state = .extracting(release: release)
            let stagedAppURL = try await Self.extractAppBundle(from: archiveFile, isZip: asset.isZip, workDir: workDir)

            // 3. Check if FineTuneHAL.driver is installed on this Mac and needs a protocol/build upgrade
            if Self.shouldUpgradeInstalledHALDriver(fromNewApp: stagedAppURL) {
                state = .installingDriver(release: release)
                let halSupportDir = stagedAppURL.appendingPathComponent("Contents/Resources/HALSupport", isDirectory: true)
                let installerScript = halSupportDir.appendingPathComponent("install_hal_driver.sh")
                if FileManager.default.fileExists(atPath: installerScript.path) {
                    _ = await Self.runPrivilegedInstaller(scriptPath: installerScript.path, stageDir: halSupportDir.path)
                }
            }

            // 4. Spawn detached atomic bundle swapper & terminate cleanly for instant relaunch
            state = .applyingAndRelaunching(release: release)
            let targetAppURL = Self.resolveTargetInstallAppURL()
            try Self.launchDetachedSwapAndRelaunch(
                stagedAppURL: stagedAppURL,
                targetAppURL: targetAppURL,
                workDir: workDir,
                currentPID: ProcessInfo.processInfo.processIdentifier
            )

            // Give detached bash helper 150ms to start waiting on our PID, then terminate cleanly
            try? await Task.sleep(for: .milliseconds(150))
            NSApp.terminate(nil)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: workDir)
            state = .updateAvailable(release)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            logger.error("OTA install failed: \(error.localizedDescription, privacy: .public)")
            state = .error("Update failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Detached Extraction, Driver Check & Atomic Bundle Replacement Helpers

    private nonisolated static func extractAppBundle(
        from archiveURL: URL,
        isZip: Bool,
        workDir: URL
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let unpackDir = workDir.appendingPathComponent("unpacked", isDirectory: true)
            try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)

            if isZip {
                let ditto = Process()
                ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                ditto.arguments = ["-x", "-k", archiveURL.path, unpackDir.path]
                try ditto.run()
                ditto.waitUntilExit()
                guard ditto.terminationStatus == 0 else {
                    throw OTAExtractionError.message("Failed to extract update ZIP archive (ditto exit \(ditto.terminationStatus)).")
                }
            } else {
                let mountDir = workDir.appendingPathComponent("mnt", isDirectory: true)
                try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)

                let attach = Process()
                attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                attach.arguments = ["attach", "-nobrowse", "-readonly", "-noverify", "-mountpoint", mountDir.path, archiveURL.path]
                try attach.run()
                attach.waitUntilExit()
                guard attach.terminationStatus == 0 else {
                    throw OTAExtractionError.message("Failed to mount update DMG image (hdiutil exit \(attach.terminationStatus)).")
                }
                defer {
                    let detach = Process()
                    detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    detach.arguments = ["detach", mountDir.path, "-force"]
                    try? detach.run()
                    detach.waitUntilExit()
                }

                if let foundInDMG = findAppBundle(in: mountDir) {
                    let dest = unpackDir.appendingPathComponent("FineTune Dual Engine.app", isDirectory: true)
                    let copyProc = Process()
                    copyProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    copyProc.arguments = [foundInDMG.path, dest.path]
                    try copyProc.run()
                    copyProc.waitUntilExit()
                }
            }

            guard let foundApp = findAppBundle(in: unpackDir) else {
                throw OTAExtractionError.message("No valid macOS .app bundle found inside the downloaded update.")
            }

            let execPath = foundApp.appendingPathComponent("Contents/MacOS/FineTune").path
            guard fm.isExecutableFile(atPath: execPath) else {
                throw OTAExtractionError.message("Downloaded app bundle is missing Contents/MacOS/FineTune.")
            }

            // Strip quarantine attributes immediately so Gatekeeper never blocks relaunch
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-cr", foundApp.path]
            try? xattr.run()
            xattr.waitUntilExit()

            return foundApp
        }.value
    }

    private nonisolated static func findAppBundle(in root: URL) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in enumerator {
            if url.pathExtension == "app" {
                let infoPlist = url.appendingPathComponent("Contents/Info.plist")
                if fm.fileExists(atPath: infoPlist.path) {
                    return url
                }
            }
        }
        return nil
    }

    private nonisolated static func shouldUpgradeInstalledHALDriver(fromNewApp newAppURL: URL) -> Bool {
        let installedPlist = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/FineTuneHAL.driver/Contents/Info.plist")
        let bundledPlist = newAppURL.appendingPathComponent("Contents/Resources/HALSupport/FineTuneHAL.driver/Contents/Info.plist")

        guard FileManager.default.fileExists(atPath: installedPlist.path),
              FileManager.default.fileExists(atPath: bundledPlist.path),
              let installedDict = NSDictionary(contentsOf: installedPlist) as? [String: Any],
              let bundledDict = NSDictionary(contentsOf: bundledPlist) as? [String: Any] else {
            return false
        }

        let installedBuild = Int((installedDict["CFBundleVersion"] as? String) ?? "0") ?? 0
        let bundledBuild = Int((bundledDict["CFBundleVersion"] as? String) ?? "0") ?? 0
        if bundledBuild > installedBuild {
            return true
        }
        let installedShort = (installedDict["CFBundleShortVersionString"] as? String) ?? "0"
        let bundledShort = (bundledDict["CFBundleShortVersionString"] as? String) ?? "0"
        return FTSemanticVersion(bundledShort) > FTSemanticVersion(installedShort)
    }

    private nonisolated static func runPrivilegedInstaller(scriptPath: String, stageDir: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let quotedScript = "'" + scriptPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let quotedStage = "'" + stageDir.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let cmd = "\(quotedScript) \(quotedStage)"
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", "do shell script \"\(cmd)\" with administrator privileges"]
            try? proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        }.value
    }

    private static func resolveTargetInstallAppURL() -> URL {
        let currentURL = Bundle.main.bundleURL.standardizedFileURL
        let path = currentURL.path
        if path.hasSuffix(".app") && (path.hasPrefix("/Applications/") || path.contains("/Applications/")) {
            // If upgrading from legacy /Applications/FineTune.app, migrate cleanly to FineTune Dual Engine.app
            if currentURL.lastPathComponent == "FineTune.app" {
                return currentURL.deletingLastPathComponent().appendingPathComponent("FineTune Dual Engine.app", isDirectory: true)
            }
            return currentURL
        }
        return URL(fileURLWithPath: "/Applications/FineTune Dual Engine.app", isDirectory: true)
    }

    private nonisolated static func launchDetachedSwapAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        workDir: URL,
        currentPID: Int32
    ) throws {
        let oldRunningURL = Bundle.main.bundleURL.standardizedFileURL
        let scriptURL = workDir.appendingPathComponent("apply_ota.sh")

        let qStaged = shellQuote(stagedAppURL.path)
        let qTarget = shellQuote(targetAppURL.path)
        let qOld = shellQuote(oldRunningURL.path)
        let qWork = shellQuote(workDir.path)

        let script = """
        #!/bin/bash
        OLD_PID=\(currentPID)
        STAGED_APP=\(qStaged)
        TARGET_APP=\(qTarget)
        OLD_APP=\(qOld)
        WORK_DIR=\(qWork)

        for _ in $(seq 1 40); do
            if ! kill -0 "$OLD_PID" 2>/dev/null; then
                break
            fi
            sleep 0.2
        done

        TARGET_PARENT="$(dirname "$TARGET_APP")"
        if [ -w "$TARGET_PARENT" ]; then
            rm -rf "$TARGET_APP"
            if [ "$OLD_APP" != "$TARGET_APP" ] && [ "$OLD_APP" = "/Applications/FineTune.app" ]; then
                rm -rf "$OLD_APP" 2>/dev/null || true
            fi
            /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"
            /usr/bin/xattr -cr "$TARGET_APP" 2>/dev/null || true
        else
            /usr/bin/osascript -e "do shell script \\"rm -rf '$TARGET_APP' && /usr/bin/ditto '$STAGED_APP' '$TARGET_APP' && /usr/bin/xattr -cr '$TARGET_APP'\\" with administrator privileges"
        fi

        /usr/bin/open "$TARGET_APP"
        rm -rf "$WORK_DIR" 2>/dev/null || true
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        launcher.arguments = ["/bin/bash", scriptURL.path]
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
    }

    private nonisolated static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
