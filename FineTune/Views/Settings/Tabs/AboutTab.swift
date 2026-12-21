// FineTune/Views/Settings/Tabs/AboutTab.swift
import AppKit
import SwiftUI

@MainActor
struct AboutTab: View {
    @ObservedObject var updateManager: UpdateManager

    private var versionShort: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    private var yearText: String {
        let startYear = 2026
        let currentYear = Calendar.current.component(.year, from: .now)
        return startYear == currentYear ? "\(startYear)" : "\(startYear)-\(currentYear)"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 96, height: 96)

                VStack(spacing: 4) {
                    Text("FineTune Dual Engine")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)

                    Text("Zero-Dot HAL · Dual Audio Engine")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }

                Text("Version \(versionShort) (\(buildNumber))")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)

                if let release = updateManager.availableRelease {
                    Button {
                        NotificationCenter.default.post(name: .fineTuneOpenSettingsSection, object: "updates")
                    } label: {
                        Label("Update Available (v\(release.version))", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 4)
                } else {
                    Button {
                        NotificationCenter.default.post(name: .fineTuneOpenSettingsSection, object: "updates")
                        updateManager.checkForUpdates()
                    } label: {
                        Text("Check for Updates…")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }

            Spacer()

            footer
                .padding(.top, 16)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.open(DesignTokens.Links.license)
            } label: {
                Text("GPL-3.0")
            }
            .buttonStyle(.plain)

            Text("·")
            Text("© \(yearText) Ronit Singh")
        }
        .font(.system(size: 10))
        .foregroundStyle(.tertiary)
    }
}
