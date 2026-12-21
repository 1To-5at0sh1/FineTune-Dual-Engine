// FineTune/Views/Settings/Tabs/AudioTab.swift
import SwiftUI

@MainActor
struct AudioTab: View {
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine
    @Bindable var deviceVolumeMonitor: DeviceVolumeMonitor

    /// Memoized sorted output devices for the system-sounds picker.
    @State private var sortedOutputDevices: [AudioDevice] = []

    private var unifiedLoudnessToggleBinding: Binding<Bool> {
        Binding(
            get: {
                settings.appSettings.loudnessCompensationEnabled
                    && settings.appSettings.loudnessEqualizationEnabled
            },
            set: { isEnabled in
                settings.appSettings.setUnifiedLoudnessEnabled(isEnabled)
            }
        )
    }

    private var backendBinding: Binding<AudioEngineBackend> {
        Binding(
            get: { audioEngine.audioEngineBackend },
            set: { newBackend in
                audioEngine.setAudioEngineBackend(newBackend)
            }
        )
    }

    private var passthroughBinding: Binding<Bool> {
        Binding(
            get: { audioEngine.isHALHardwarePassthrough },
            set: { enabled in
                audioEngine.setHALHardwarePassthrough(enabled)
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                engineSection
                volumeSection
                devicesSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onAppear { updateSortedDevices() }
        .onChange(of: audioEngine.outputDevices) { _, _ in updateSortedDevices() }
        .onChange(of: settings.appSettings.lockInputDevice) { oldValue, newValue in
            if !oldValue && newValue {
                audioEngine.handleInputLockEnabled()
            }
        }
        .onChange(of: settings.appSettings.loudnessCompensationEnabled) { _, newValue in
            audioEngine.setLoudnessCompensationEnabled(newValue)
        }
        .onChange(of: settings.appSettings.loudnessEqualizationEnabled) { _, newValue in
            audioEngine.setLoudnessEqualizationEnabled(newValue)
        }
    }

    // MARK: - Dual Audio Engine Switch

    private var engineStatusSummary: String {
        switch audioEngine.audioEngineBackend {
        case .halZeroDot:
            if !audioEngine.halDriverManager.isDriverLoaded {
                if let err = audioEngine.halDriverManager.lastErrorMessage {
                    return "Driver not loaded · \(err)"
                }
                return "Driver not installed · Click Install Driver to enable zero-dot per-app mixing"
            } else if audioEngine.isHALHardwarePassthrough {
                return "Direct Hardware Passthrough active · Per-app DSP paused for calls / AirPods"
            } else {
                return "Active · Output-only HAL + shared memory · Zero TCC permissions · Zero privacy dots"
            }
        case .processTap:
            switch audioEngine.permission.status {
            case .authorized:
                return "Active · Driverless CoreAudio Process Tap · Shows macOS purple recording dot"
            case .denied:
                return "Permission denied · Enable FineTune Dual Engine in System Settings → Screen & System Audio Recording"
            case .unknown:
                return "System Audio Recording permission required to capture per-app streams"
            }
        }
    }

    private var engineSection: some View {
        SettingsSection("Audio Engine") {
            SettingsRow(
                "Interception Backend",
                description: audioEngine.audioEngineBackend.subtitle
            ) {
                Picker("", selection: backendBinding) {
                    ForEach(AudioEngineBackend.allCases) { mode in
                        Text(mode.description).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 210)
            }

            SettingsRowDivider()

            SettingsRow(
                "Backend Status",
                description: engineStatusSummary
            ) {
                HStack(spacing: 8) {
                    if audioEngine.audioEngineBackend == .halZeroDot {
                        Button(audioEngine.halDriverManager.isDriverLoaded ? "Repair Driver" : "Install Driver") {
                            Task {
                                _ = await audioEngine.halDriverManager.installOrRepairDriver()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(audioEngine.halDriverManager.isBusy)

                        if audioEngine.halDriverManager.isDriverLoaded || audioEngine.halDriverManager.isDriverBundleOnDisk {
                            Button("Uninstall") {
                                Task {
                                    audioEngine.setHALHardwarePassthrough(false)
                                    _ = await audioEngine.halDriverManager.uninstallDriver()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(audioEngine.halDriverManager.isBusy)
                        }
                    } else if audioEngine.permission.status != .authorized {
                        Button("Grant Access") {
                            audioEngine.permission.request()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            if audioEngine.audioEngineBackend == .halZeroDot && audioEngine.halDriverManager.isDriverLoaded {
                SettingsRowDivider()
                SettingsRow(
                    "Direct Hardware Passthrough",
                    description: "Temporarily bypass FineTune Audio for low-latency AirPods HFP calls or DAW work"
                ) {
                    Toggle("", isOn: passthroughBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
            }
        }
    }

    // MARK: - Volume

    private var volumeSection: some View {
        SettingsSection("Volume") {
            SettingsRow(
                "Default Volume",
                description: "Initial volume for new apps"
            ) {
                VolumeSlider(
                    $settings.appSettings.defaultNewAppVolume,
                    range: 0.1...1.0,
                    width: 280
                )
            }
            SettingsRowDivider()
            SettingsRow(
                "Loudness Compensation",
                description: "Boost low frequencies at low volume"
            ) {
                Toggle("", isOn: unifiedLoudnessToggleBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        }
    }

    // MARK: - Devices

    private var devicesSection: some View {
        SettingsSection("Devices") {
            SettingsRow(
                "Lock Input Device",
                description: "Prevent auto-switching when devices connect"
            ) {
                Toggle("", isOn: $settings.appSettings.lockInputDevice)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "System Sounds",
                description: "Where alerts and effects play"
            ) {
                SystemSoundsDevicePicker(
                    devices: sortedOutputDevices,
                    deviceIconOverrides: audioEngine.settingsManager.deviceIconOverrides,
                    selectedDeviceUID: deviceVolumeMonitor.systemDeviceUID,
                    defaultDeviceUID: deviceVolumeMonitor.defaultDeviceUID,
                    isFollowingDefault: deviceVolumeMonitor.isSystemFollowingDefault,
                    onDeviceSelected: { deviceUID in
                        if let device = sortedOutputDevices.first(where: { $0.uid == deviceUID }) {
                            deviceVolumeMonitor.setSystemDeviceExplicit(device.id)
                        }
                    },
                    onSelectFollowDefault: {
                        deviceVolumeMonitor.setSystemFollowDefault()
                    }
                )
            }
            SettingsRowDivider()
            SettingsRow(
                "Alert Volume",
                description: "Volume for alerts and notifications"
            ) {
                VolumeSlider(
                    Binding(
                        get: { deviceVolumeMonitor.alertVolume },
                        set: { deviceVolumeMonitor.setAlertVolume($0) }
                    ),
                    range: 0...1,
                    width: 280
                )
            }
            .task {
                // No CoreAudio listener for alert volume — must poll via AppleScript.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    deviceVolumeMonitor.refreshAlertVolume()
                }
            }
        }
    }

    private func updateSortedDevices() {
        sortedOutputDevices = audioEngine.prioritySortedOutputDevices
    }
}
