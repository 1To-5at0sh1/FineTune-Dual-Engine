// FineTune/Audio/HALBackend/HALAppStreamController.swift
import AudioToolbox
import CoreAudio
import Foundation
import os

/// Zero-TCC-Permission per-app audio controller conforming to `ProcessTapControlling`.
/// Drives per-app volume, 4x boost, mute, 10-band EQ, AutoEQ, Loudness Equalizer,
/// ISO 226 Loudness Compensator, SoftLimiter, VU meters, and single/multi-device output
/// over POSIX shared memory (`FineTuneHAL.driver`) without `AudioHardwareCreateProcessTap`.
@MainActor
final class HALAppStreamController: ProcessTapControlling {
    let app: AudioApp

    private weak var router: HALSharedOutputRouter?
    private weak var deviceMonitor: (any AudioDeviceProviding)?
    private weak var deviceVolumeMonitor: (any DeviceVolumeProviding)?
    private let autoEQResolver: ((String) -> AutoEQProfile?)?
    private let logger: Logger

    private(set) var currentDeviceUIDs: [String]
    var currentDeviceUID: String? { currentDeviceUIDs.first }
    let tapSourceDeviceUID: String? = nil

    private(set) var activeChains: [String: HALPerDeviceDSPChain] = [:]
    private(set) var resolvedPIDs: [pid_t] = []

    private var _volume: Float = 1.0
    private var _isMuted: Bool = false
    private var _currentDeviceVolume: Float = 1.0
    private var _isDeviceMuted: Bool = false

    private var latestEQSettings: EQSettings = .flat
    private var latestAutoEQProfile: AutoEQProfile?
    private var latestAutoEQPreampEnabled: Bool = true
    private var latestLoudnessVolume: Float = 1.0
    private var latestLoudnessCompensationEnabled: Bool = false
    private var latestLoudnessEqualizerSettings: LoudnessEqualizerSettings = LoudnessEqualizerSettings()

    private var isActivated: Bool = false

    private static let hostTimeNanosScale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1.0 }
        return Double(info.numer) / Double(info.denom)
    }()

    init(
        app: AudioApp,
        targetDeviceUIDs: [String],
        router: HALSharedOutputRouter,
        deviceMonitor: (any AudioDeviceProviding)?,
        deviceVolumeMonitor: (any DeviceVolumeProviding)?,
        autoEQResolver: ((String) -> AutoEQProfile?)? = nil
    ) {
        self.app = app
        self.currentDeviceUIDs = targetDeviceUIDs
        self.router = router
        self.deviceMonitor = deviceMonitor
        self.deviceVolumeMonitor = deviceVolumeMonitor
        self.autoEQResolver = autoEQResolver
        self.logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "HALAppStream-\(app.name)")
        self.resolvedPIDs = Self.extractPIDs(from: app)
    }

    // MARK: - ProcessTapControlling Properties

    var volume: Float {
        get { _volume }
        set {
            _volume = newValue
            syncGainToChains()
        }
    }

    var isMuted: Bool {
        get { _isMuted }
        set {
            _isMuted = newValue
            for chain in activeChains.values {
                chain.isMuted = newValue
            }
        }
    }

    var currentDeviceVolume: Float {
        get { _currentDeviceVolume }
        set {
            _currentDeviceVolume = newValue
            if currentDeviceUIDs.count > 1 {
                syncGainToChains()
            }
        }
    }

    var isDeviceMuted: Bool {
        get { _isDeviceMuted }
        set {
            _isDeviceMuted = newValue
            if currentDeviceUIDs.count > 1 {
                syncGainToChains()
            }
        }
    }

    var audioLevel: Float {
        var peak: Float = 0.0
        for chain in activeChains.values {
            if chain.smoothedInputPeak > peak {
                peak = chain.smoothedInputPeak
            }
        }
        return peak
    }

    // MARK: - Lifecycle

    func activate(initial: TapInitialState) throws {
        guard !isActivated else { return }
        guard let router else { return }

        latestEQSettings = initial.eqSettings
        latestAutoEQProfile = initial.autoEQProfile
        latestAutoEQPreampEnabled = initial.autoEQPreampEnabled
        latestLoudnessVolume = initial.loudnessVolume
        latestLoudnessCompensationEnabled = initial.loudnessCompensationEnabled
        latestLoudnessEqualizerSettings = initial.loudnessEqualizerSettings

        _ = router.start()
        rebuildChainsForCurrentDevices()
        isActivated = true
        router.registerController(self)
        logger.debug("Activated Zero-Dot HAL stream for \(self.app.name)")
    }

    func invalidate() {
        guard isActivated else { return }
        isActivated = false
        router?.unregisterController(self)
        activeChains.removeAll()
    }

    func invalidateAsync() async {
        invalidate()
    }

    // MARK: - DSP Updates

    func updateEQSettings(_ settings: EQSettings) {
        latestEQSettings = settings
        for chain in activeChains.values {
            chain.eqProcessor.updateSettings(settings)
        }
    }

    func updateAutoEQProfile(_ profile: AutoEQProfile?) {
        latestAutoEQProfile = profile
        if currentDeviceUIDs.count <= 1 {
            for chain in activeChains.values {
                chain.autoEQProcessor.updateProfile(profile)
            }
        } else {
            for (uid, chain) in activeChains {
                let perDeviceProfile = autoEQResolver?(uid) ?? (uid == currentDeviceUID ? profile : nil)
                chain.autoEQProcessor.updateProfile(perDeviceProfile)
            }
        }
    }

    func setAutoEQPreampEnabled(_ enabled: Bool) {
        latestAutoEQPreampEnabled = enabled
        for chain in activeChains.values {
            chain.autoEQProcessor.setPreampEnabled(enabled)
        }
    }

    func updateLoudnessCompensation(volume: Float, enabled: Bool) {
        latestLoudnessVolume = volume
        latestLoudnessCompensationEnabled = enabled
        for chain in activeChains.values {
            if enabled {
                chain.loudnessCompensator.updateForVolume(volume)
            } else {
                chain.loudnessCompensator.setEnabled(false)
                chain.loudnessCompensator.swapSetup(nil)
            }
        }
    }

    func updateLoudnessEqualization(_ settings: LoudnessEqualizerSettings) {
        latestLoudnessEqualizerSettings = settings
        for chain in activeChains.values {
            let replacement = LoudnessEqualizer(settings: settings, sampleRate: Float(chain.sampleRate))
            chain.swapLoudnessEqualizer(replacement)
        }
    }

    // MARK: - Device Routing & Multi-Output Fan-Out

    func switchDevice(
        to newDeviceUID: String,
        preferredTapSourceDeviceUID: String?,
        sourceDeviceDead: Bool
    ) async throws {
        try await updateDevices(
            to: [newDeviceUID],
            preferredTapSourceDeviceUID: preferredTapSourceDeviceUID,
            sourceDeviceDead: sourceDeviceDead
        )
    }

    func updateDevices(
        to newDeviceUIDs: [String],
        preferredTapSourceDeviceUID: String?,
        sourceDeviceDead: Bool
    ) async throws {
        let filtered = newDeviceUIDs.filter { $0 != HALDriverManager.virtualDeviceUID }
        guard !filtered.isEmpty else { return }
        guard filtered != currentDeviceUIDs else { return }

        currentDeviceUIDs = filtered
        guard isActivated else { return }
        rebuildChainsForCurrentDevices()
        router?.reconcileRenderers()
    }

    func hasRecentAudioCallback(within seconds: Double) -> Bool {
        let now = mach_absolute_time()
        let thresholdNanos = seconds * 1_000_000_000.0
        for chain in activeChains.values {
            let last = chain.lastRenderHostTime
            if last != 0 && Double(now &- last) * Self.hostTimeNanosScale <= thresholdNanos {
                return true
            }
        }
        return false
    }

    func isHealthCheckEligible(minActiveSeconds: Double) -> Bool {
        // Shared-memory rings do not suffer from dead CoreAudio ProcessTap aggregates;
        // returning false prevents unnecessary recreation while an app's audio session is paused.
        false
    }

    func refreshTapSource(_ preferredDeviceUID: String?) async throws {
        // No-op: HAL shared-memory slots capture per-PID output independent of stream tap source.
    }

    func recreateForOutputRateChange() async throws {
        guard isActivated, let router else { return }
        for uid in currentDeviceUIDs {
            if let dev = deviceMonitor?.device(for: uid),
               let newRate = try? dev.id.readNominalSampleRate() {
                router.handlePhysicalDeviceSampleRateChanged(uid: uid, newRate: newRate)
            }
        }
    }

    // MARK: - Internal Helpers

    @discardableResult
    func refreshResolvedPIDsIfNeeded() -> Bool {
        let latest = Self.extractPIDs(from: app)
        guard Set(latest) != Set(resolvedPIDs) else { return false }
        resolvedPIDs = latest
        for chain in activeChains.values {
            chain.updateAssociatedPIDs(latest)
        }
        return true
    }

    private static func extractPIDs(from app: AudioApp) -> [pid_t] {
        var set = Set<pid_t>()
        if app.id > 0 {
            set.insert(app.id)
        }
        for objID in app.processObjectIDs {
            if let pid = try? objID.readProcessPID(), pid > 0 {
                set.insert(pid)
            }
        }
        return Array(set).sorted()
    }

    private func effectiveChainGain(for deviceUID: String) -> Float {
        // When routed to a single device, AudioEngine.effectiveVolume() already folds in
        // `.software` tier device gain. When routed to multiple devices simultaneously,
        // apply each individual target device's `.software` gain per chain.
        guard currentDeviceUIDs.count > 1,
              let dev = deviceMonitor?.device(for: deviceUID),
              let dvm = deviceVolumeMonitor,
              dvm.outputVolumeBackend(for: dev.id) == .software else {
            return _volume
        }
        return _volume * dvm.outputProcessingGain(for: dev.id)
    }

    private func syncGainToChains() {
        for (uid, chain) in activeChains {
            chain.targetGain = effectiveChainGain(for: uid)
        }
    }

    private func rebuildChainsForCurrentDevices() {
        guard let router else { return }
        let targetSet = Set(currentDeviceUIDs)

        // Detach chains for removed devices
        for (uid, oldChain) in Array(activeChains) where !targetSet.contains(uid) {
            if let renderer = router.ensureRenderer(for: uid) {
                renderer.detachChain(oldChain)
            }
            activeChains.removeValue(forKey: uid)
        }

        // Attach chains for newly added devices
        for uid in currentDeviceUIDs where activeChains[uid] == nil {
            guard let renderer = router.ensureRenderer(for: uid) else { continue }
            let resolvedAutoEQ: AutoEQProfile? = (currentDeviceUIDs.count <= 1)
                ? latestAutoEQProfile
                : (autoEQResolver?(uid) ?? (uid == currentDeviceUID ? latestAutoEQProfile : nil))

            let state = TapInitialState(
                eqSettings: latestEQSettings,
                autoEQProfile: resolvedAutoEQ,
                autoEQPreampEnabled: latestAutoEQPreampEnabled,
                loudnessVolume: latestLoudnessVolume,
                loudnessCompensationEnabled: latestLoudnessCompensationEnabled,
                loudnessEqualizerSettings: latestLoudnessEqualizerSettings
            )
            let chain = HALPerDeviceDSPChain(
                appPID: app.id,
                associatedPIDs: resolvedPIDs,
                deviceUID: uid,
                sampleRate: renderer.sampleRate,
                initial: state,
                initialGain: effectiveChainGain(for: uid),
                initiallyMuted: _isMuted
            )
            renderer.attachChain(chain)
            activeChains[uid] = chain
        }

        syncGainToChains()
    }
}
