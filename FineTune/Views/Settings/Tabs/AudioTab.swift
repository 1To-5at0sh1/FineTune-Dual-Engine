// FineTune/Views/Settings/Tabs/AudioTab.swift
import SwiftUI

@MainActor
struct AudioTab: View {
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine
    @Bindable var deviceVolumeMonitor: DeviceVolumeMonitor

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
                    return L10n.tr(
                        "Driver not loaded · \(err)",
                        zhHans: "驱动未加载 · \(err)",
                        zhHant: "驅動未載入 · \(err)",
                        ja: "ドライバー未読み込み · \(err)"
                    )
                }
                return L10n.tr(
                    "Driver not installed · Click Install Driver to enable zero-dot per-app mixing",
                    zhHans: "驱动尚未安装 · 点击「安装驱动」即可启用零隐私圆点的应用级混音",
                    zhHant: "驅動尚未安裝 · 點擊「安裝驅動」即可啟用零隱私圓點的應用級混音",
                    ja: "ドライバー未インストール · 「ドライバーをインストール」をクリックしてください"
                )
            } else if audioEngine.isHALHardwarePassthrough {
                return L10n.tr(
                    "Direct Hardware Passthrough active · Per-app DSP paused for calls / AirPods",
                    zhHans: "硬件直通已开启 · 已暂停混音与 EQ，适用于低延迟通话或 AirPods",
                    zhHant: "硬體直通已開啟 · 已暫停混音與 EQ，適用於低延遲通話或 AirPods",
                    ja: "ハードウェアパススルー有効 · 通話や AirPods 向けにミキサーを一時停止中"
                )
            } else {
                return L10n.tr(
                    "Active · Output-only HAL + shared memory · Zero TCC permissions · Zero privacy dots",
                    zhHans: "运行中 · 纯输出虚拟声卡 + 无锁共享内存 · 零录音权限 · 零隐私圆点",
                    zhHant: "運行中 · 純輸出虛擬聲卡 + 無鎖共享記憶體 · 零錄音權限 · 零隱私圓點",
                    ja: "稼働中 · 出力専用 HAL + 共有メモリ · 録音権限不要 · プライバシードットなし"
                )
            }
        case .processTap:
            switch audioEngine.permission.status {
            case .authorized:
                return L10n.tr(
                    "Active · Driverless CoreAudio Process Tap · Shows macOS purple recording dot",
                    zhHans: "运行中 · 免驱动 CoreAudio Process Tap · 系统菜单栏会显示紫色录制圆点",
                    zhHant: "運行中 · 免驅動 CoreAudio Process Tap · 系統選單列會顯示紫色錄製圓點",
                    ja: "稼働中 · ドライバー不要 Process Tap · 紫色の録音ドットが表示されます"
                )
            case .denied:
                return L10n.tr(
                    "Permission denied · Enable FineTune Dual Engine in System Settings → Screen & System Audio Recording",
                    zhHans: "权限被拒绝 · 请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启授权",
                    zhHant: "權限被拒絕 · 請在「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」中開啟授權",
                    ja: "権限がありません · システム設定 → 画面収録とシステムオーディオ録音で許可してください"
                )
            case .unknown:
                return L10n.tr(
                    "System Audio Recording permission required to capture per-app streams",
                    zhHans: "需要授予「系统音频录制」权限才能按应用捕获音频流",
                    zhHant: "需要授予「系統音訊錄製」權限才能按應用擷取音訊流",
                    ja: "アプリ別の音声を制御するにはシステムオーディオ録音権限が必要です"
                )
            }
        }
    }

    private var engineSection: some View {
        SettingsSection(L10n.tr("Audio Engine", zhHans: "双音频引擎", zhHant: "雙音訊引擎", ja: "オーディオエンジン")) {
            SettingsRow(
                L10n.tr("Interception Backend", zhHans: "底层音频引擎", zhHant: "底層音訊引擎", ja: "音声処理バックエンド"),
                description: L10n.backendSubtitle(audioEngine.audioEngineBackend)
            ) {
                Picker("", selection: backendBinding) {
                    ForEach(AudioEngineBackend.allCases) { mode in
                        Text(L10n.backendTitle(mode)).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 225)
            }

            SettingsRowDivider()

            SettingsRow(
                L10n.tr("Backend Status", zhHans: "引擎运行状态", zhHant: "引擎運行狀態", ja: "エンジンの状態"),
                description: engineStatusSummary
            ) {
                HStack(spacing: 8) {
                    if audioEngine.audioEngineBackend == .halZeroDot {
                        Button(
                            audioEngine.halDriverManager.isDriverLoaded
                                ? L10n.tr("Repair Driver", zhHans: "修复驱动", zhHant: "修復驅動", ja: "ドライバー修復")
                                : L10n.tr("Install Driver", zhHans: "安装驱动", zhHant: "安裝驅動", ja: "ドライバーをインストール")
                        ) {
                            Task {
                                _ = await audioEngine.halDriverManager.installOrRepairDriver()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(audioEngine.halDriverManager.isBusy)

                        if audioEngine.halDriverManager.isDriverLoaded || audioEngine.halDriverManager.isDriverBundleOnDisk {
                            Button(L10n.tr("Uninstall", zhHans: "卸载驱动", zhHant: "解除安裝驅動", ja: "アンインストール")) {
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
                        Button(L10n.tr("Grant Access", zhHans: "授予权限", zhHant: "授予權限", ja: "権限を許可")) {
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
                    L10n.tr("Direct Hardware Passthrough", zhHans: "硬件直通模式", zhHant: "硬體直通模式", ja: "ハードウェアパススルー"),
                    description: L10n.tr(
                        "Temporarily bypass FineTune Audio for low-latency AirPods HFP calls or DAW work",
                        zhHans: "临时绕过虚拟声卡直连物理扬声器 / AirPods，适用于超低延迟语音会议或编曲",
                        zhHant: "臨時繞過虛擬聲卡直連物理揚聲器 / AirPods，適用於超低延遲語音會議或編曲",
                        ja: "通話や DAW 作業向けに仮想ドライバーを一時的にバイパスします"
                    )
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
        SettingsSection(L10n.tr("Volume", zhHans: "音量与听感", zhHant: "音量與聽感", ja: "音量")) {
            SettingsRow(
                L10n.tr("Default Volume", zhHans: "新应用默认音量", zhHant: "新應用預設音量", ja: "新規アプリの初期音量"),
                description: L10n.tr(
                    "Initial volume for new apps",
                    zhHans: "首次发声应用的初始默认音量百分比",
                    zhHant: "首次發聲應用的初始預設音量百分比",
                    ja: "新しく再生を始めたアプリの初期音量"
                )
            ) {
                VolumeSlider(
                    $settings.appSettings.defaultNewAppVolume,
                    range: 0.1...1.0,
                    width: 280
                )
            }
            SettingsRowDivider()
            SettingsRow(
                L10n.tr("Loudness Compensation", zhHans: "等响度补偿（ISO 226）", zhHant: "等響度補償（ISO 226）", ja: "ラウドネス補正"),
                description: L10n.tr(
                    "Boost low frequencies at low volume",
                    zhHans: "低音量聆听时自动依据人耳等响度曲线补偿低频与高频细节",
                    zhHant: "低音量聆聽時自動依據人耳等響度曲線補償低頻與高頻細節",
                    ja: "小音量時に低域と高域を自動補正して自然な聴感を保ちます"
                )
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
        SettingsSection(L10n.tr("Devices", zhHans: "设备与提示音", zhHant: "裝置與提示音", ja: "デバイス")) {
            SettingsRow(
                L10n.tr("Lock Input Device", zhHans: "锁定麦克风输入设备", zhHant: "鎖定麥克風輸入裝置", ja: "入力デバイスを固定"),
                description: L10n.tr(
                    "Prevent auto-switching when devices connect",
                    zhHans: "防止蓝牙耳机连接时系统自动抢占并切换默认麦克风",
                    zhHant: "防止藍牙耳機連線時系統自動搶佔並切換預設麥克風",
                    ja: "Bluetooth 接続時にマイクが自動で切り替わるのを防ぎます"
                )
            ) {
                Toggle("", isOn: $settings.appSettings.lockInputDevice)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                L10n.tr("System Sounds", zhHans: "系统提示音输出设备", zhHant: "系統提示音輸出裝置", ja: "システム効果音の出力先"),
                description: L10n.tr(
                    "Where alerts and effects play",
                    zhHans: "指定 macOS 通知和系统提示音播放的扬声器",
                    zhHant: "指定 macOS 通知和系統提示音播放的揚聲器",
                    ja: "通知音やシステム効果音を再生するデバイス"
                )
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
                L10n.tr("Alert Volume", zhHans: "提示音音量", zhHant: "提示音音量", ja: "通知音の音量"),
                description: L10n.tr(
                    "Volume for alerts and notifications",
                    zhHans: "调节 macOS 系统通知与警告提示音大小",
                    zhHant: "調節 macOS 系統通知與警告提示音大小",
                    ja: "macOS の通知音や警告音の音量"
                )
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
