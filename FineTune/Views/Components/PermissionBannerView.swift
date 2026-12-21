// FineTune/Views/Components/PermissionBannerView.swift
import AppKit
import SwiftUI

struct PermissionBannerView: View {
    let permission: AudioRecordingPermission

    var body: some View {
        HStack {
            Spacer()
            VStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "speaker.slash")
                    .font(.title)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)

                Text(L10n.tr("Audio capture access required (Process Tap mode)", zhHans: "Process Tap 模式需要系统音频录制权限", zhHant: "Process Tap 模式需要系統音訊錄製權限", ja: "システムオーディオ録音権限が必要です"))
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)

                if permission.status == .denied {
                    Text(L10n.tr("Enable in System Settings → Privacy & Security → Screen & System Audio Recording", zhHans: "请前往「系统设置 → 隐私与安全性 → 录屏与系统录音」开启授权", zhHant: "請前往「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」開啟授權", ja: "システム設定 → プライバシーとセキュリティ → 画面収録とシステムオーディオ録音で許可してください"))
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .multilineTextAlignment(.center)
                }

                actionButton
            }
            Spacer()
        }
        .padding(.vertical, DesignTokens.Spacing.xl)
    }

    @ViewBuilder
    private var actionButton: some View {
        if permission.status == .denied {
            Button(L10n.tr("Open System Settings", zhHans: "打开系统设置", zhHant: "打開系統設定", ja: "システム設定を開く")) {
                openSystemAudioSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else {
            Button(L10n.tr("Grant Access", zhHans: "授予权限", zhHant: "授予權限", ja: "権限を許可")) {
                permission.request()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func openSystemAudioSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Zero-Dot HAL Driver Onboarding Banner

@MainActor
struct HALDriverSetupBannerView: View {
    @Bindable var audioEngine: AudioEngine

    var body: some View {
        HStack {
            Spacer()
            VStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.title2)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)

                Text(L10n.tr("Zero-Dot HAL Audio Driver Required", zhHans: "需要安装 Zero-Dot 零圆点音频驱动", zhHant: "需要安裝 Zero-Dot 零圓點音訊驅動", ja: "Zero-Dot HAL ドライバーが必要です"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Text(L10n.tr("Installs Output-Only FineTuneHAL.driver into /Library/Audio/Plug-Ins/HAL.\nZero recording permissions · Zero purple or orange menu-bar privacy dots.", zhHans: "将纯输出虚拟声卡安装至 /Library/Audio/Plug-Ins/HAL。\n零录音权限弹窗 · 永不触发菜单栏紫色或橙色隐私圆点。", zhHant: "將純輸出虛擬聲卡安裝至 /Library/Audio/Plug-Ins/HAL。\n零錄音權限彈窗 · 永不觸發選單列紫色或橙色隱私圓點。", ja: "出力専用ドライバーをインストールします。\n録音権限不要 · プライバシードットは一切表示されません。"))
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .multilineTextAlignment(.center)

                if let errorMsg = audioEngine.halDriverManager.lastErrorMessage {
                    Text(errorMsg)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                }

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        Task {
                            _ = await audioEngine.halDriverManager.installOrRepairDriver()
                        }
                    } label: {
                        if audioEngine.halDriverManager.isBusy {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(L10n.tr("Installing…", zhHans: "正在安装…", zhHant: "正在安裝…", ja: "インストール中…"))
                            }
                        } else {
                            Text(L10n.tr("Install Zero-Dot Driver", zhHans: "一键安装零圆点驱动", zhHant: "一鍵安裝零圓點驅動", ja: "ドライバーをインストール"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(audioEngine.halDriverManager.isBusy)

                    Button(L10n.tr("Use Process Tap Instead", zhHans: "改用免驱动模式", zhHant: "改用免驅動模式", ja: "Process Tap を使用")) {
                        audioEngine.setAudioEngineBackend(.processTap)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(audioEngine.halDriverManager.isBusy)
                }
            }
            Spacer()
        }
        .padding(.vertical, DesignTokens.Spacing.lg)
    }
}

// MARK: - Direct Hardware Passthrough Active Banner

@MainActor
struct HALHardwarePassthroughBannerView: View {
    @Bindable var audioEngine: AudioEngine

    var body: some View {
        HStack {
            Spacer()
            VStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.title2)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)

                Text(L10n.tr("Direct Hardware Passthrough Active", zhHans: "硬件直通模式已开启", zhHant: "硬體直通模式已開啟", ja: "ハードウェアパススルー有効"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Text(L10n.tr("Audio outputs directly to hardware for ultra-low-latency calls or AirPods HFP.", zhHans: "当前音频直通物理扬声器 / AirPods，适用于超低延迟语音通话。", zhHant: "目前音訊直通物理揚聲器 / AirPods，適用於超低延遲語音通話。", ja: "低遅延通話向けにハードウェアへ直接出力しています。"))
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .multilineTextAlignment(.center)

                Button(L10n.tr("Resume Zero-Dot Per-App Mixing", zhHans: "恢复独立音量与 EQ 混音", zhHant: "恢復獨立音量與 EQ 混音", ja: "アプリ別ミキサーを再開")) {
                    audioEngine.setHALHardwarePassthrough(false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Spacer()
        }
        .padding(.vertical, DesignTokens.Spacing.lg)
    }
}
