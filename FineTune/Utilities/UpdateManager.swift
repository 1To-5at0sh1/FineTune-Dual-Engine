// FineTune/Utilities/UpdateManager.swift
import Foundation
import Combine
import Sparkle

/// Manages app updates via Sparkle (disabled automatically when `SUFeedURL` is unset
/// in the Dual-Engine Fork so upstream releases never overwrite the Zero-Dot HAL backend).
@MainActor
final class UpdateManager: NSObject, ObservableObject {
    private let updaterController: SPUStandardUpdaterController

    /// True only when a non-empty custom fork `SUFeedURL` is configured in `Info.plist`.
    let isFeedConfigured: Bool

    @Published var canCheckForUpdates = false

    override init() {
        let feedString = (Bundle.main.infoDictionary?["SUFeedURL"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isUpstreamFeed = feedString.contains("ronitsingh10/FineTune")
        self.isFeedConfigured = !feedString.isEmpty && !isUpstreamFeed

        // Create the updater controller without auto-starting (prevents popup on launch)
        updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        super.init()

        guard isFeedConfigured else {
            canCheckForUpdates = false
            return
        }

        try? updaterController.updater.start()

        updaterController.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canCheckForUpdates)
    }

    /// Check for updates manually (no-op when upstream feed is disabled)
    func checkForUpdates() {
        guard isFeedConfigured else { return }
        updaterController.checkForUpdates(nil)
    }

    /// Whether automatic update checks are enabled
    var automaticallyChecksForUpdates: Bool {
        get { isFeedConfigured ? updaterController.updater.automaticallyChecksForUpdates : false }
        set {
            guard isFeedConfigured else { return }
            updaterController.updater.automaticallyChecksForUpdates = newValue
        }
    }

    /// Whether to automatically download updates
    var automaticallyDownloadsUpdates: Bool {
        get { isFeedConfigured ? updaterController.updater.automaticallyDownloadsUpdates : false }
        set {
            guard isFeedConfigured else { return }
            updaterController.updater.automaticallyDownloadsUpdates = newValue
        }
    }

    /// Last update check date
    var lastUpdateCheckDate: Date? {
        isFeedConfigured ? updaterController.updater.lastUpdateCheckDate : nil
    }
}
