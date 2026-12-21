// FineTune/Views/Settings/Tabs/ShortcutsTab.swift
import SwiftUI
import KeyboardShortcuts

@MainActor
struct ShortcutsTab: View {
    @Bindable var settings: SettingsManager
    @Bindable var accessibility: AccessibilityPermissionService
    @Bindable var mediaKeyStatus: MediaKeyStatus
    let mediaKeyMonitor: MediaKeyMonitor
    let shortcutsRegistry: ShortcutsRegistry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                volumeSection
                mediaKeysSection
                hotkeysSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onChange(of: settings.appSettings.mediaKeyControlEnabled) { _, _ in
            mediaKeyMonitor.reconcile()
        }
    }

    // MARK: - Volume

    private var volumeSection: some View {
        SettingsSection(L10n.tr("Volume", zhHans: "调节步长", zhHant: "調節步長", ja: "音量ステップ")) {
            SettingsRow(
                L10n.tr("Volume Step", zhHans: "按键音量步长", zhHant: "按鍵音量步長", ja: "音量変化幅"),
                description: L10n.tr(
                    "How much each keypress changes the volume. Applies to media keys, configured hotkeys, and arrow-key nav in the popup.",
                    zhHans: "每次按键调节的音量幅度，同时适用于键盘音量键、全局快捷键和弹窗方向键。",
                    zhHant: "每次按鍵調節的音量幅度，同時適用於鍵盤音量鍵、全域快捷鍵和彈窗方向鍵。",
                    ja: "メディアキー、ショートカット、矢印キー操作時の1回あたりの音量変化幅。"
                )
            ) {
                Picker("", selection: $settings.appSettings.volumeHotkeyStep) {
                    ForEach(VolumeHotkeyStep.allCases) { step in
                        Text(L10n.volumeStepTitle(step)).tag(step)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    // MARK: - Media Keys

    private var mediaKeysSection: some View {
        SettingsSection(L10n.tr("Media Keys", zhHans: "键盘媒体音量键", zhHant: "鍵盤媒體音量鍵", ja: "メディアキー")) {
            SettingsRow(
                L10n.tr("Media Keys Control", zhHans: "接管 F10 / F11 / F12 音量键", zhHant: "接管 F10 / F11 / F12 音量鍵", ja: "メディアキーで音量を制御"),
                description: L10n.tr(
                    "Use F11/F12 (or volume keys) to control FineTune Dual Engine",
                    zhHans: "使用键盘音量键直接控制默认输出设备并显示自定义音量 HUD（支持外接显示器 DDC）",
                    zhHant: "使用鍵盤音量鍵直接控制預設輸出裝置並顯示自訂音量 HUD（支援外接顯示器 DDC）",
                    ja: "F10〜F12 キーで出力音量を制御しカスタム HUD を表示します"
                )
            ) {
                Toggle("", isOn: $settings.appSettings.mediaKeyControlEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }

            if !accessibility.isTrustedCached {
                SettingsRowDivider()
                AccessibilityPromptStrip(accessibility: accessibility)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }

            if mediaKeyStatus.isOffline {
                SettingsRowDivider()
                MediaKeyOfflineCard {
                    mediaKeyMonitor.reconcile()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            if settings.appSettings.mediaKeyControlEnabled && accessibility.isTrustedCached {
                SettingsRowDivider()
                SettingsRow(
                    L10n.tr("HUD Style", zhHans: "音量 HUD 样式", zhHant: "音量 HUD 樣式", ja: "HUD スタイル"),
                    description: L10n.tr(
                        "How the volume indicator appears",
                        zhHans: "选择按音量键时的屏幕提示外观（Tahoe 胶囊或经典居中方框）",
                        zhHant: "選擇按音量鍵時的螢幕提示外觀（Tahoe 膠囊或經典置中方框）",
                        ja: "音量変更時のオンスクリーン表示スタイル"
                    )
                ) {
                    HUDStyleSegmentedControl(selection: $settings.appSettings.hudStyle)
                }
            }
        }
    }

    // MARK: - Hotkeys

    private var hotkeysSection: some View {
        SettingsSection(L10n.tr("Hotkeys", zhHans: "全局快捷键", zhHant: "全域快捷鍵", ja: "グローバルホットキー")) {
            ForEach(Array(ShortcutAction.allCases.enumerated()), id: \.element) { index, action in
                if index > 0 { SettingsRowDivider() }
                SettingsRow(
                    L10n.shortcutTitle(action),
                    description: L10n.shortcutDescription(action)
                ) {
                    KeyboardShortcuts.Recorder(
                        for: shortcutsRegistry.name(for: action),
                        onChange: shortcutsRegistry.recordCallback(for: action)
                    )
                }
            }
        }
    }
}
