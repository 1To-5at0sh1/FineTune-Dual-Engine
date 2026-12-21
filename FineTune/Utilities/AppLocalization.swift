// FineTune/Utilities/AppLocalization.swift
import Foundation
import Observation

// MARK: - App Language Selection (Persisted in AppSettings)

nonisolated enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"

    var id: String { rawValue }

    /// Resolved concrete UI language (never `.system`).
    static func resolveSystemLanguage() -> AppLanguage {
        for identifier in Locale.preferredLanguages {
            let lower = identifier.lowercased()
            if lower.hasPrefix("zh-hant")
                || lower.contains("-hk")
                || lower.contains("-mo")
                || lower.contains("-tw") {
                return .zhHant
            }
            if lower.hasPrefix("zh") {
                return .zhHans
            }
            if lower.hasPrefix("ja") {
                return .ja
            }
            if lower.hasPrefix("en") {
                return .en
            }
        }
        return .en
    }
}

// MARK: - Reactive Observation Store (Callable from Any Isolation Domain)

@Observable
final class LocalizationStore: @unchecked Sendable {
    static let shared = LocalizationStore()

    var selectedLanguage: AppLanguage = .system
    private var localeChangeEpoch: Int = 0

    var resolvedLanguage: AppLanguage {
        _ = localeChangeEpoch
        if selectedLanguage == .system {
            return AppLanguage.resolveSystemLanguage()
        }
        return selectedLanguage
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            LocalizationStore.shared.localeChangeEpoch &+= 1
        }
    }
}

// MARK: - Compile-Time Verified Localization Helper

enum L10n {
    static var active: AppLanguage {
        LocalizationStore.shared.resolvedLanguage
    }

    /// Returns the localized string for the active app language (or resolved system language).
    /// Reads `LocalizationStore.shared.resolvedLanguage` (`@Observable`), so every SwiftUI view
    /// calling `L10n.tr(...)` re-renders automatically when the user switches languages.
    static func tr(
        _ en: String,
        zhHans: String,
        zhHant: String? = nil,
        ja: String? = nil
    ) -> String {
        switch LocalizationStore.shared.resolvedLanguage {
        case .en, .system:
            return en
        case .zhHans:
            return zhHans
        case .zhHant:
            return zhHant ?? zhHans
        case .ja:
            return ja ?? en
        }
    }

    static func languageOptionTitle(_ option: AppLanguage) -> String {
        switch option {
        case .system:
            return tr(
                "Follow System",
                zhHans: "跟随系统语言",
                zhHant: "跟隨系統語言",
                ja: "システム設定に従う"
            )
        case .zhHans:
            return "简体中文"
        case .zhHant:
            return "繁體中文"
        case .en:
            return "English"
        case .ja:
            return "日本語"
        }
    }

    // MARK: - Settings Enum Display Helpers

    static func backendTitle(_ backend: AudioEngineBackend) -> String {
        switch backend {
        case .halZeroDot:
            return tr(
                "Zero-Dot HAL Driver",
                zhHans: "Zero-Dot 零圆点 HAL 驱动",
                zhHant: "Zero-Dot 零圓點 HAL 驅動",
                ja: "Zero-Dot HAL ドライバー"
            )
        case .processTap:
            return tr(
                "Process Tap (Driverless)",
                zhHans: "Process Tap（免驱动模式）",
                zhHant: "Process Tap（免驅動模式）",
                ja: "Process Tap（ドライバー不要）"
            )
        }
    }

    static func backendSubtitle(_ backend: AudioEngineBackend) -> String {
        switch backend {
        case .halZeroDot:
            return tr(
                "Output-only virtual driver · Zero TCC permissions · No purple or orange privacy dots",
                zhHans: "纯输出虚拟声卡驱动 · 零录音权限弹窗 · 永不触发菜单栏紫点或橙点",
                zhHant: "純輸出虛擬聲卡驅動 · 零錄音權限彈窗 · 永不觸發選單列紫點或橙點",
                ja: "出力専用仮想ドライバー · 権限プロンプトなし · プライバシーインジケーター非表示"
            )
        case .processTap:
            return tr(
                "No driver install · Requires System Audio Recording permission · Shows purple menu-bar dot",
                zhHans: "无需安装驱动 · 需授予系统音频录制权限 · 播放时会显示菜单栏紫色圆点",
                zhHant: "無需安裝驅動 · 需授予系統音訊錄製權限 · 播放時會顯示選單列紫色圓點",
                ja: "ドライバー不要 · システム音声録音権限が必要 · 紫色のドットが表示されます"
            )
        }
    }

    static func appearanceTitle(_ pref: AppearancePreference) -> String {
        switch pref {
        case .system:
            return tr("System", zhHans: "跟随系统", zhHant: "跟隨系統", ja: "システム")
        case .light:
            return tr("Light", zhHans: "浅色", zhHant: "淺色", ja: "ライト")
        case .dark:
            return tr("Dark", zhHans: "深色", zhHant: "深色", ja: "ダーク")
        }
    }

    static func popupSizeTitle(_ size: MenuBarPopupSize) -> String {
        switch size {
        case .compact:
            return tr("Compact", zhHans: "紧凑", zhHant: "緊湊", ja: "コンパクト")
        case .comfortable:
            return tr("Comfortable", zhHans: "适中", zhHant: "適中", ja: "標準")
        case .spacious:
            return tr("Spacious", zhHans: "宽松", zhHant: "寬鬆", ja: "ゆったり")
        }
    }

    static func volumeStepTitle(_ step: VolumeHotkeyStep) -> String {
        switch step {
        case .coarse:
            return tr("Coarse (12.5%)", zhHans: "大步长 (12.5%)", zhHant: "大步長 (12.5%)", ja: "粗い (12.5%)")
        case .normal:
            return tr("Normal (6.25%)", zhHans: "标准 (6.25%)", zhHant: "標準 (6.25%)", ja: "標準 (6.25%)")
        case .fine:
            return tr("Fine (3.13%)", zhHans: "精细 (3.13%)", zhHant: "精細 (3.13%)", ja: "細かい (3.13%)")
        case .extraFine:
            return tr("Extra-Fine (1.56%)", zhHans: "超精细 (1.56%)", zhHant: "超精細 (1.56%)", ja: "極細 (1.56%)")
        }
    }

    static func iconStyleTitle(_ style: MenuBarIconStyle) -> String {
        switch style {
        case .default:
            return tr("Default Icon", zhHans: "默认图标", zhHant: "預設圖示", ja: "デフォルト")
        case .speaker:
            return tr("Dynamic Speaker", zhHans: "动态扬声器", zhHant: "動態揚聲器", ja: "スピーカー")
        case .device:
            return tr("Active Device", zhHans: "当前设备图标", zhHant: "目前裝置圖示", ja: "現在のデバイス")
        case .waveform:
            return tr("Waveform", zhHans: "音频波形", zhHant: "音訊波形", ja: "波形")
        case .equalizer:
            return tr("Equalizer", zhHans: "均衡器滑块", zhHant: "等化器滑桿", ja: "イコライザー")
        }
    }

    static func shortcutTitle(_ action: ShortcutAction) -> String {
        switch action {
        case .togglePopup:
            return tr("Toggle FineTune Popup", zhHans: "打开 / 关闭菜单栏弹窗", zhHant: "打開 / 關閉選單列彈窗", ja: "ポップアップの表示切替")
        case .targetAppVolumeUp:
            return tr("App Volume Up", zhHans: "调高当前发声应用音量", zhHant: "調高目前發聲應用音量", ja: "アプリの音量を上げる")
        case .targetAppVolumeDown:
            return tr("App Volume Down", zhHans: "调低当前发声应用音量", zhHant: "調低目前發聲應用音量", ja: "アプリの音量を下げる")
        case .targetAppMuteToggle:
            return tr("App Mute", zhHans: "静音 / 取消静音发声应用", zhHant: "靜音 / 取消靜音發聲應用", ja: "アプリのミュート切替")
        }
    }

    static func shortcutDescription(_ action: ShortcutAction) -> String {
        switch action {
        case .togglePopup:
            return tr("Show or hide the menu bar popup", zhHans: "在任意界面快速唤起或收起菜单栏控制面板", zhHant: "在任意介面快速喚起或收起選單列控制面板", ja: "メニューバーのポップアップを表示または非表示にします")
        case .targetAppVolumeUp:
            return tr("Raise volume for the app playing audio", zhHans: "优先调高正在播放声音的应用音量（无声音时控制前台应用）", zhHant: "優先調高正在播放聲音的應用音量（無聲音時控制前景應用）", ja: "再生中のアプリの音量を上げます")
        case .targetAppVolumeDown:
            return tr("Lower volume for the app playing audio", zhHans: "优先调低正在播放声音的应用音量（无声音时控制前台应用）", zhHant: "優先調低正在播放聲音的應用音量（無聲音時控制前景應用）", ja: "再生中のアプリの音量を下げます")
        case .targetAppMuteToggle:
            return tr("Mute or unmute the app playing audio", zhHans: "一键静音或恢复正在播放声音的应用", zhHant: "一鍵靜音或恢復正在播放聲音的應用", ja: "再生中のアプリのミュートを切り替えます")
        }
    }

    static func eqCategoryTitle(_ cat: EQPreset.Category) -> String {
        switch cat {
        case .utility:
            return tr("Utility", zhHans: "基础调节", zhHant: "基礎調節", ja: "ユーティリティ")
        case .speech:
            return tr("Speech", zhHans: "人声与播客", zhHant: "人聲與播客", ja: "スピーチ")
        case .listening:
            return tr("Listening", zhHans: "听感优化", zhHant: "聽感最佳化", ja: "リスニング")
        case .music:
            return tr("Music", zhHans: "音乐风格", zhHant: "音樂風格", ja: "ミュージック")
        case .media:
            return tr("Media", zhHans: "影音娱乐", zhHant: "影音娛樂", ja: "メディア")
        }
    }

    static func eqPresetTitle(_ preset: EQPreset) -> String {
        switch preset {
        case .flat: return tr("Flat", zhHans: "原声平直", zhHant: "原聲平直", ja: "フラット")
        case .bassBoost: return tr("Bass Boost", zhHans: "低音增强", zhHant: "低音增強", ja: "バスブースト")
        case .bassCut: return tr("Bass Cut", zhHans: "低音削减", zhHant: "低音削減", ja: "バスカット")
        case .trebleBoost: return tr("Treble Boost", zhHans: "高音增强", zhHant: "高音增強", ja: "トレブルブースト")
        case .vocalClarity: return tr("Vocal Clarity", zhHans: "人声清晰", zhHant: "人聲清晰", ja: "ボーカル明瞭化")
        case .podcast: return tr("Podcast", zhHans: "播客对谈", zhHant: "播客對談", ja: "ポッドキャスト")
        case .spokenWord: return tr("Spoken Word", zhHans: "有声书 / 讲座", zhHant: "有聲書 / 講座", ja: "スポークンワード")
        case .loudness: return tr("Loudness", zhHans: "等响度增强", zhHant: "等響度增強", ja: "ラウドネス")
        case .lateNight: return tr("Late Night", zhHans: "深夜模式", zhHant: "深夜模式", ja: "レイトナイト")
        case .smallSpeakers: return tr("Small Speakers", zhHans: "笔记本扬声器优化", zhHant: "筆電揚聲器最佳化", ja: "小型スピーカー")
        case .rock: return tr("Rock", zhHans: "摇滚", zhHant: "搖滾", ja: "ロック")
        case .pop: return tr("Pop", zhHans: "流行", zhHant: "流行", ja: "ポップ")
        case .electronic: return tr("Electronic", zhHans: "电子", zhHant: "電子", ja: "エレクトロニック")
        case .jazz: return tr("Jazz", zhHans: "爵士", zhHant: "爵士", ja: "ジャズ")
        case .classical: return tr("Classical", zhHans: "古典", zhHant: "古典", ja: "クラシック")
        case .hipHop: return tr("Hip-Hop", zhHans: "嘻哈", zhHant: "嘻哈", ja: "ヒップホップ")
        case .rnb: return "R&B"
        case .deep: return tr("Deep", zhHans: "深沉氛围", zhHant: "深沉氛圍", ja: "ディープ")
        case .acoustic: return tr("Acoustic", zhHans: "原声吉他", zhHant: "原聲吉他", ja: "アコースティック")
        case .movie: return tr("Movie", zhHans: "电影影院", zhHant: "電影劇院", ja: "ムービー")
        }
    }
}
