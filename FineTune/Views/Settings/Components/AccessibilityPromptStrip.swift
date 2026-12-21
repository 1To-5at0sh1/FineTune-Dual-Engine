// FineTune/Views/Settings/Components/AccessibilityPromptStrip.swift
import SwiftUI

@MainActor
struct AccessibilityPromptStrip: View {
    @Bindable var accessibility: AccessibilityPermissionService

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingGrantedFlourish = false
    @State private var flourishTask: Task<Void, Never>?

    private static let flourishDuration: Duration = .milliseconds(1200)

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: showingGrantedFlourish ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                .font(.system(size: 12, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
                .frame(width: 28, alignment: .center)
                .contentTransition(.symbolEffect(.replace))

            Text(message)
                .font(DesignTokens.Typography.rowDescription)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: DesignTokens.Spacing.xs)

            if showingGrantedFlourish {
                grantedPill
            } else {
                Button(action: { accessibility.requestAccess() }) {
                    HStack(spacing: 3) {
                        Text(L10n.tr("Grant", zhHans: "去授权", zhHant: "前往授權", ja: "許可する"))
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 9, weight: .medium))
                    }
                    .font(DesignTokens.Typography.pickerText)
                    .foregroundStyle(DesignTokens.Colors.accentPrimary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(
            reduceMotion ? .linear(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.85),
            value: showingGrantedFlourish
        )
        .onChange(of: accessibility.isTrustedCached) { oldValue, newValue in
            if !oldValue, newValue { triggerGrantedFlourish() }
        }
    }

    @ViewBuilder
    private var grantedPill: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(DesignTokens.Colors.vuGreen)
                .frame(width: 5, height: 5)
            Text(L10n.tr("Granted", zhHans: "已授权", zhHant: "已授權", ja: "許可済み"))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(DesignTokens.Colors.glassFill))
    }

    private var iconColor: Color {
        showingGrantedFlourish ? DesignTokens.Colors.vuGreen : DesignTokens.Colors.accentPrimary
    }

    private var message: String {
        showingGrantedFlourish
            ? L10n.tr(
                "Access granted — volume keys now control FineTune Dual Engine.",
                zhHans: "辅助功能已授权 — 键盘音量键现已由 FineTune Dual Engine 接管。",
                zhHant: "輔助使用已授權 — 鍵盤音量鍵現已由 FineTune Dual Engine 接管。",
                ja: "権限が許可されました — メディアキーで音量を制御できます。"
            )
            : L10n.tr(
                "FineTune Dual Engine needs Accessibility to intercept F10 / F11 / F12.",
                zhHans: "需授予「辅助功能」权限以接管 F10 / F11 / F12 音量键与自定义 HUD。",
                zhHant: "需授予「輔助使用」權限以接管 F10 / F11 / F12 音量鍵與自訂 HUD。",
                ja: "F10 / F11 / F12 キーを制御するにはアクセシビリティ権限が必要です。"
            )
    }

    private func triggerGrantedFlourish() {
        flourishTask?.cancel()
        showingGrantedFlourish = true
        flourishTask = Task { @MainActor in
            try? await Task.sleep(for: Self.flourishDuration)
            guard !Task.isCancelled else { return }
            showingGrantedFlourish = false
        }
    }
}
