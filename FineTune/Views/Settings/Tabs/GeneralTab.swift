// FineTune/Views/Settings/Tabs/GeneralTab.swift
import SwiftUI

@MainActor
struct GeneralTab: View {
    @Bindable var settings: SettingsManager
    let onResetAll: () -> Void

    @State private var showResetConfirmation = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                generalSection
                menuBarSection
                dataSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .confirmationDialog(
            L10n.tr(
                "Reset all settings?",
                zhHans: "确认重置所有设置？",
                zhHant: "確認重置所有設定？",
                ja: "すべての設定をリセットしますか？"
            ),
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button(
                L10n.tr("Reset", zhHans: "重置", zhHant: "重置", ja: "リセット"),
                role: .destructive
            ) {
                onResetAll()
            }
            Button(
                L10n.tr("Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル"),
                role: .cancel
            ) {}
        } message: {
            Text(
                L10n.tr(
                    "This cannot be undone.",
                    zhHans: "此操作无法撤销。",
                    zhHant: "此操作無法復原。",
                    ja: "この操作は取り消せません。"
                )
            )
        }
    }

    // MARK: - General

    private var generalSection: some View {
        SettingsSection(L10n.tr("General", zhHans: "通用", zhHant: "一般", ja: "一般")) {
            SettingsRow(
                L10n.tr("Language", zhHans: "界面语言", zhHant: "介面語言", ja: "表示言語"),
                description: L10n.tr(
                    "Interface and hover tooltip language (takes effect immediately)",
                    zhHans: "设置软件界面与鼠标悬浮提示的语言（切换后立即生效）",
                    zhHant: "設定軟體介面與滑鼠懸浮提示的語言（切換後立即生效）",
                    ja: "アプリ画面とホバー説明の表示言語（すぐに反映されます）"
                )
            ) {
                Picker("", selection: $settings.appSettings.language) {
                    ForEach(AppLanguage.allCases) { option in
                        Text(L10n.languageOptionTitle(option)).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 170)
            }
            SettingsRowDivider()
            SettingsRow(
                L10n.tr("Launch at Login", zhHans: "开机自动启动", zhHant: "登入時自動啟動", ja: "ログイン時に起動"),
                description: L10n.tr(
                    "Start FineTune Dual Engine when you log in",
                    zhHans: "登录 macOS 时自动在菜单栏启动 FineTune Dual Engine",
                    zhHant: "登入 macOS 時自動在選單列啟動 FineTune Dual Engine",
                    ja: "macOS へのログイン時に自動で起動します"
                )
            ) {
                Toggle("", isOn: $settings.appSettings.launchAtLogin)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                L10n.tr("Theme", zhHans: "外观主题", zhHant: "外觀主題", ja: "テーマ"),
                description: L10n.tr(
                    "Match macOS, or lock to Light or Dark",
                    zhHans: "跟随系统深浅色，或锁定浅色 / 深色模式",
                    zhHant: "跟隨系統深淺色，或鎖定淺色 / 深色模式",
                    ja: "macOS に合わせるか、ライト / ダークに固定します"
                )
            ) {
                ThemeTilePicker(selection: $settings.appSettings.appearance)
            }
            SettingsRowDivider()
            SettingsRow(
                L10n.tr("Device Disconnect Alerts", zhHans: "设备断开通知", zhHant: "裝置中斷連線通知", ja: "デバイス切断通知"),
                description: L10n.tr(
                    "Show notification when an audio device disconnects",
                    zhHans: "当耳机或外接音频设备断开连接时发送系统横幅提醒",
                    zhHant: "當耳機或外接音訊裝置中斷連線時發送系統橫幅提醒",
                    ja: "オーディオデバイスの切断時に通知を表示します"
                )
            ) {
                Toggle("", isOn: $settings.appSettings.showDeviceDisconnectAlerts)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        }
    }

    // MARK: - Menu Bar

    private var menuBarSection: some View {
        SettingsSection(L10n.tr("Menu Bar", zhHans: "菜单栏", zhHant: "選單列", ja: "メニューバー")) {
            SettingsRow(
                L10n.tr("Icon Style", zhHans: "图标样式", zhHant: "圖示樣式", ja: "アイコンスタイル"),
                description: L10n.tr(
                    "How FineTune Dual Engine appears in your menu bar",
                    zhHans: "选择顶部菜单栏中显示的图标风格",
                    zhHant: "選擇頂部選單列中顯示的圖示風格",
                    ja: "メニューバーに表示するアイコンを選択します"
                )
            ) {
                IconStyleSegmentedControl(selection: $settings.appSettings.menuBarIconStyle)
            }
            SettingsRowDivider()
            SettingsRow(
                L10n.tr("Popup Size", zhHans: "弹窗尺寸", zhHant: "彈窗尺寸", ja: "ポップアップサイズ"),
                description: L10n.tr(
                    "Smaller fits more on screen; larger leaves more breathing room.",
                    zhHans: "紧凑适合小屏幕容纳更多应用；宽松留有更舒适的操作间距",
                    zhHant: "緊湊適合小螢幕容納更多應用；寬鬆留有更舒適的操作間距",
                    ja: "画面サイズに合わせてポップアップの密度を調整します"
                )
            ) {
                PopupSizeTilePicker(selection: $settings.appSettings.popupSize)
            }
        }
    }

    // MARK: - Data

    private var dataSection: some View {
        SettingsSection(L10n.tr("Data", zhHans: "数据与重置", zhHant: "資料與重置", ja: "データ")) {
            SettingsRow(
                L10n.tr("Reset All Settings", zhHans: "重置所有设置", zhHant: "重置所有設定", ja: "すべての設定をリセット"),
                description: L10n.tr(
                    "Clear all volumes, EQ, and device routings",
                    zhHans: "清空所有应用的独立音量、EQ 均衡器预设与设备路由记录",
                    zhHant: "清空所有應用的獨立音量、EQ 等化器預設與裝置路由記錄",
                    ja: "音量、EQ、デバイスルーティングを初期状態に戻します"
                )
            ) {
                Button(role: .destructive) {
                    showResetConfirmation = true
                } label: {
                    Text(L10n.tr("Reset", zhHans: "重置", zhHant: "重置", ja: "リセット"))
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
            }
        }
    }
}
