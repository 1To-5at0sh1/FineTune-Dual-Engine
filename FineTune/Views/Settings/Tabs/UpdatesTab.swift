// FineTune/Views/Settings/Tabs/UpdatesTab.swift
import SwiftUI

@MainActor
struct UpdatesTab: View {
    @ObservedObject var updateManager: UpdateManager
    @State private var repoDraft: String = ""
    @State private var hasEditedRepo: Bool = false

    private var automaticallyChecksBinding: Binding<Bool> {
        Binding(
            get: { updateManager.automaticallyChecksForUpdates },
            set: { updateManager.automaticallyChecksForUpdates = $0 }
        )
    }

    private var statusSubtitle: String {
        let ver = updateManager.currentVersionString
        let build = updateManager.currentBuildString

        switch updateManager.state {
        case .checking:
            return "Current v\(ver) (\(build)) · Checking GitHub Releases…"
        case .upToDate:
            return "Current v\(ver) (\(build)) · FineTune Dual Engine is up to date"
        case .updateAvailable(let rel):
            return "New version v\(rel.version) is ready to install (current v\(ver))"
        case .downloading(_, _, let dlMB, let totMB):
            if totMB > 0.1 {
                return String(format: "Downloading update package… %.1f / %.1f MB", dlMB, totMB)
            }
            return String(format: "Downloading update package… %.1f MB", dlMB)
        case .extracting(let rel):
            return "Extracting and verifying FineTune Dual Engine v\(rel.version)…"
        case .installingDriver(let rel):
            return "Upgrading FineTuneHAL.driver for v\(rel.version)…"
        case .applyingAndRelaunching(let rel):
            return "Applying v\(rel.version) and relaunching FineTune Dual Engine…"
        case .error(let msg):
            return "v\(ver) · \(msg)"
        case .idle:
            if let date = updateManager.lastUpdateCheckDate {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .abbreviated
                return "Current v\(ver) (\(build)) · Last checked \(formatter.localizedString(for: date, relativeTo: .now))"
            }
            return "Current v\(ver) (\(build)) · Not checked yet"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                softwareUpdatesSection

                if let release = updateManager.availableRelease {
                    availableUpdateCard(release)
                }

                if !updateManager.usesSparkleBackend {
                    otaSourceSection
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onAppear {
            repoDraft = updateManager.gitHubRepo
            hasEditedRepo = false
        }
        .onChange(of: updateManager.gitHubRepo) { _, newValue in
            if !hasEditedRepo {
                repoDraft = newValue
            }
        }
    }

    // MARK: - Sections

    private var softwareUpdatesSection: some View {
        SettingsSection("Software Updates") {
            SettingsRow(
                "Automatic Updates",
                description: "Automatically check GitHub Releases in the background for new OTA updates"
            ) {
                Toggle("", isOn: automaticallyChecksBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }

            SettingsRowDivider()

            SettingsRow(
                "Version Status",
                description: statusSubtitle
            ) {
                HStack(spacing: 8) {
                    if case .checking = updateManager.state {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("Check Now") {
                        updateManager.checkForUpdates()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(updateManager.isBusy || !updateManager.canCheckForUpdates)
                }
            }
        }
    }

    private func availableUpdateCard(_ release: OTAReleaseInfo) -> some View {
        SettingsSection("Available OTA Update") {
            SettingsRow(
                "FineTune Dual Engine v\(release.version)",
                description: release.asset != nil
                    ? "One-click OTA package ready (\(release.asset!.name))"
                    : "Release published on GitHub Releases"
            ) {
                HStack(spacing: 8) {
                    if case .downloading = updateManager.state {
                        Button("Cancel") {
                            updateManager.cancelDownload()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("Release Page") {
                            updateManager.openLatestReleaseInBrowser()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(updateManager.isBusy)

                        Button(release.asset != nil ? "Update & Relaunch" : "Download from GitHub") {
                            updateManager.downloadAndInstallUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(updateManager.isBusy)
                    }
                }
            }

            if case .downloading(_, let progress, _, _) = updateManager.state {
                SettingsRowDivider()
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                    Text("\(Int((progress * 100).rounded()))% completed")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            } else if updateManager.isBusy {
                SettingsRowDivider()
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(statusSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            if !release.notes.isEmpty {
                SettingsRowDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Release Notes")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(release.notes)
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private var otaSourceSection: some View {
        SettingsSection("OTA Update Source") {
            SettingsRow(
                "GitHub Repository",
                description: "Repository slug (owner/repo) queried for OTA releases and update packages"
            ) {
                HStack(spacing: 6) {
                    TextField("owner/repo", text: $repoDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 220)
                        .onChange(of: repoDraft) { _, newVal in
                            hasEditedRepo = (newVal != updateManager.gitHubRepo)
                        }
                        .onSubmit {
                            updateManager.updateGitHubRepo(repoDraft)
                            repoDraft = updateManager.gitHubRepo
                            hasEditedRepo = false
                        }

                    if hasEditedRepo {
                        Button("Save") {
                            updateManager.updateGitHubRepo(repoDraft)
                            repoDraft = updateManager.gitHubRepo
                            hasEditedRepo = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button("Releases") {
                            updateManager.openLatestReleaseInBrowser()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}
