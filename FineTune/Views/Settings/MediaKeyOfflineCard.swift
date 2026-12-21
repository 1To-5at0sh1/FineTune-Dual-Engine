// FineTune/Views/Settings/MediaKeyOfflineCard.swift
import SwiftUI

@MainActor
struct MediaKeyOfflineCard: View {
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 18, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color(nsColor: .systemOrange))
                .frame(width: DesignTokens.Dimensions.settingsIconWidth, alignment: .center)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
                    Text(L10n.tr("Media keys offline", zhHans: "音量键监听已离线", zhHant: "音量鍵監聽已離線", ja: "メディアキーが一時停止中"))
                        .font(DesignTokens.Typography.rowNameBold)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Spacer(minLength: DesignTokens.Spacing.xs)
                }

                Text(
                    L10n.tr(
                        "The system disabled FineTune Dual Engine's event tap — usually after sleep/wake. Click Retry to restore it.",
                        zhHans: "系统在休眠唤醒后暂停了按键监听通道，点击「重试」即可立即恢复。",
                        zhHant: "系統在睡眠喚醒後暫停了按鍵監聽通道，點擊「重試」即可立即恢復。",
                        ja: "スリープ復帰後などにイベントタップが無効化されました。「再試行」で復元できます。"
                    )
                )
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

                Button(action: onRetry) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .medium))
                        Text(L10n.tr("Retry", zhHans: "重试", zhHant: "重試", ja: "再試行"))
                    }
                    .font(DesignTokens.Typography.pickerText)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                }
                .buttonStyle(.plain)
                .glassButtonStyle()
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .fill(.ultraThinMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(Color(nsColor: .systemOrange).opacity(0.35), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }
}
