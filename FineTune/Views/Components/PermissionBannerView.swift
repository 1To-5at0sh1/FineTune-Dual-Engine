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

                Text("Audio capture access required (Process Tap mode)")
                    .font(.callout)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)

                if permission.status == .denied {
                    Text("Enable in System Settings \u{2192} Privacy & Security \u{2192} Screen & System Audio Recording")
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
            Button("Open System Settings") {
                openSystemAudioSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else {
            Button("Grant Access") {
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

                Text("Zero-Dot HAL Audio Driver Required")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Text("Installs Output-Only FineTuneHAL.driver into /Library/Audio/Plug-Ins/HAL.\nZero recording permissions · Zero purple or orange menu-bar privacy dots.")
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
                                Text("Installing…")
                            }
                        } else {
                            Text("Install Zero-Dot Driver")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(audioEngine.halDriverManager.isBusy)

                    Button("Use Process Tap Instead") {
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

                Text("Direct Hardware Passthrough Active")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Text("Audio outputs directly to hardware for ultra-low-latency calls or AirPods HFP.")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .multilineTextAlignment(.center)

                Button("Resume Zero-Dot Per-App Mixing") {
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
