// FineTune/Views/Settings/SettingsRootView.swift
import SwiftUI

@MainActor
struct SettingsRootView: View {
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine
    @Bindable var deviceVolumeMonitor: DeviceVolumeMonitor
    @Bindable var accessibility: AccessibilityPermissionService
    @Bindable var mediaKeyStatus: MediaKeyStatus
    let mediaKeyMonitor: MediaKeyMonitor
    let shortcutsRegistry: ShortcutsRegistry
    @ObservedObject var updateManager: UpdateManager

    enum Section: String, Hashable, CaseIterable, Identifiable {
        case general, audio, shortcuts, updates, about
        var id: Self { self }
    }

    @State private var selection: Section = .general

    var body: some View {
        TabView(selection: $selection) {
            GeneralTab(
                settings: settings,
                onResetAll: {
                    audioEngine.handleSettingsReset()
                    deviceVolumeMonitor.setSystemFollowDefault()
                }
            )
            .tabItem {
                Label(
                    L10n.tr("General", zhHans: "通用", zhHant: "一般", ja: "一般"),
                    systemImage: "gearshape"
                )
            }
            .tag(Section.general)

            AudioTab(
                settings: settings,
                audioEngine: audioEngine,
                deviceVolumeMonitor: deviceVolumeMonitor
            )
            .tabItem {
                Label(
                    L10n.tr("Audio", zhHans: "音频", zhHant: "音訊", ja: "オーディオ"),
                    systemImage: "speaker.wave.2"
                )
            }
            .tag(Section.audio)

            ShortcutsTab(
                settings: settings,
                accessibility: accessibility,
                mediaKeyStatus: mediaKeyStatus,
                mediaKeyMonitor: mediaKeyMonitor,
                shortcutsRegistry: shortcutsRegistry
            )
            .tabItem {
                Label(
                    L10n.tr("Shortcuts", zhHans: "快捷键", zhHant: "快捷鍵", ja: "ショートカット"),
                    systemImage: "command"
                )
            }
            .tag(Section.shortcuts)

            UpdatesTab(updateManager: updateManager)
                .tabItem {
                    Label(
                        L10n.tr("Updates", zhHans: "更新", zhHant: "更新", ja: "アップデート"),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                }
                .tag(Section.updates)

            AboutTab(updateManager: updateManager)
                .tabItem {
                    Label(
                        L10n.tr("About", zhHans: "关于", zhHant: "關於", ja: "情報"),
                        systemImage: "info.circle"
                    )
                }
                .tag(Section.about)
        }
        .frame(width: 720, height: 580)
        .preferredColorScheme(settings.appSettings.appearance.swiftUIColorScheme)
        .background(WindowAppearanceBridge(appearance: settings.appSettings.appearance.nsAppearance))
        .background(
            WindowTitleBridge(
                title: L10n.tr(
                    "FineTune Dual Engine Settings",
                    zhHans: "FineTune Dual Engine 设置",
                    zhHant: "FineTune Dual Engine 設定",
                    ja: "FineTune Dual Engine 設定"
                )
            )
        )
        .onReceive(NotificationCenter.default.publisher(for: .fineTuneOpenSettingsSection)) { note in
            if let raw = note.object as? String, let target = Section(rawValue: raw) {
                selection = target
            }
        }
    }
}
