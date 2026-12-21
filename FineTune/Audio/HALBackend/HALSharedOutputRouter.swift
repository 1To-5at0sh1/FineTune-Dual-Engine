// FineTune/Audio/HALBackend/HALSharedOutputRouter.swift
import Accelerate
import AudioToolbox
import CoreAudio
import Darwin.C
import Foundation
import os

// MARK: - Lock-Free Global Claimed PID Table (Prevents Double-Playback on System Renderer)

final class HALClaimedPIDSnapshot: @unchecked Sendable {
    static let maxPIDs = 256

    private let buffer0: UnsafeMutablePointer<Int32>
    private let buffer1: UnsafeMutablePointer<Int32>
    private nonisolated(unsafe) var count0: UInt32 = 0
    private nonisolated(unsafe) var count1: UInt32 = 0
    private nonisolated(unsafe) var activeIndex: Int32 = 0

    init() {
        buffer0 = .allocate(capacity: Self.maxPIDs)
        buffer0.initialize(repeating: 0, count: Self.maxPIDs)
        buffer1 = .allocate(capacity: Self.maxPIDs)
        buffer1.initialize(repeating: 0, count: Self.maxPIDs)
    }

    deinit {
        buffer0.deinitialize(count: Self.maxPIDs)
        buffer0.deallocate()
        buffer1.deinitialize(count: Self.maxPIDs)
        buffer1.deallocate()
    }

    /// Updates the global claimed PID set from the main thread using double-buffered atomic swap.
    func updateClaimedPIDs(_ pids: Set<pid_t>) {
        let nextIndex: Int32 = (activeIndex == 0) ? 1 : 0
        let dst = (nextIndex == 0) ? buffer0 : buffer1
        var written: Int = 0
        for pid in pids where pid > 0 {
            guard written < Self.maxPIDs else { break }
            dst[written] = Int32(pid)
            written += 1
        }
        if nextIndex == 0 {
            count0 = UInt32(written)
        } else {
            count1 = UInt32(written)
        }
        OSMemoryBarrier()
        activeIndex = nextIndex
        OSMemoryBarrier()
    }

    /// RT-safe read of the active PID buffer and count.
    @inline(__always)
    func currentBuffer() -> (ptr: UnsafePointer<Int32>, count: UInt32) {
        let idx = activeIndex
        if idx == 0 {
            return (UnsafePointer(buffer0), count0)
        } else {
            return (UnsafePointer(buffer1), count1)
        }
    }
}

// MARK: - Per-(App, PhysicalOutputDevice) RT-Safe DSP Chain

/// Owns independent ASRC readers and FineTune DSP processors (`EQProcessor`, `AutoEQProcessor`,
/// `LoudnessEqualizer`, `LoudnessCompensator`, `SoftLimiter`) for one `(App, PhysicalDevice)` pair.
/// Isolating filter delay lines per physical device guarantees glitch-free simultaneous multi-device output
/// even across heterogeneous sample rates (e.g. 48 kHz Built-In Speakers + 96 kHz USB DAC).
final class HALPerDeviceDSPChain: @unchecked Sendable {
    static let maxFrames = 4096
    static let maxSlots = Int(FT_BRIDGE_MAX_CLIENTS) // 32 per-PID slots
    static let maxAppPIDs = 32

    let appPID: pid_t
    let deviceUID: String
    private(set) var sampleRate: Double

    // Double-buffered PID list for this app (main PID + XPC/helper audio PIDs)
    private let pids0: UnsafeMutablePointer<Int32>
    private let pids1: UnsafeMutablePointer<Int32>
    private nonisolated(unsafe) var pidCount0: UInt32 = 0
    private nonisolated(unsafe) var pidCount1: UInt32 = 0
    private nonisolated(unsafe) var activePIDBuf: Int32 = 0

    // Pre-allocated RT audio buffers & 32 ASRC slot readers
    private let readersPtr: UnsafeMutablePointer<FTStreamReaderState>
    private let appMixPtr: UnsafeMutablePointer<Float>
    private let slotScratchPtr: UnsafeMutablePointer<Float>

    // Native FineTune DSP chain
    let eqProcessor: EQProcessor
    let autoEQProcessor: AutoEQProcessor
    let loudnessCompensator: LoudnessCompensator
    private nonisolated(unsafe) var loudnessEqualizer: LoudnessEqualizer?

    // Lock-free RT scalar parameters
    nonisolated(unsafe) var targetGain: Float = 1.0
    nonisolated(unsafe) var currentGain: Float = 1.0
    nonisolated(unsafe) var isMuted: Bool = false
    nonisolated(unsafe) var rampCoefficient: Float
    nonisolated(unsafe) var smoothedInputPeak: Float = 0.0
    nonisolated(unsafe) var lastRenderHostTime: UInt64 = 0
    nonisolated(unsafe) var hasRenderedAudio: Bool = false

    private let levelSmoothingFactor: Float = 0.3

    init(
        appPID: pid_t,
        associatedPIDs: [pid_t],
        deviceUID: String,
        sampleRate: Double,
        initial: TapInitialState,
        initialGain: Float,
        initiallyMuted: Bool
    ) {
        let validRate = sampleRate >= 8000.0 ? sampleRate : 48000.0
        self.appPID = appPID
        self.deviceUID = deviceUID
        self.sampleRate = validRate
        self.targetGain = initialGain
        self.currentGain = initiallyMuted ? 0.0 : initialGain
        self.isMuted = initiallyMuted
        self.rampCoefficient = 1.0 - exp(-1.0 / (Float(validRate) * 0.030))

        pids0 = .allocate(capacity: Self.maxAppPIDs)
        pids0.initialize(repeating: 0, count: Self.maxAppPIDs)
        pids1 = .allocate(capacity: Self.maxAppPIDs)
        pids1.initialize(repeating: 0, count: Self.maxAppPIDs)

        readersPtr = .allocate(capacity: Self.maxSlots)
        for i in 0..<Self.maxSlots {
            (readersPtr + i).initialize(to: FTStreamReaderState())
            ft_reader_init(readersPtr + i)
        }

        appMixPtr = .allocate(capacity: Self.maxFrames * 2)
        appMixPtr.initialize(repeating: 0, count: Self.maxFrames * 2)
        slotScratchPtr = .allocate(capacity: Self.maxFrames * 2)
        slotScratchPtr.initialize(repeating: 0, count: Self.maxFrames * 2)

        eqProcessor = EQProcessor(sampleRate: validRate)
        autoEQProcessor = AutoEQProcessor(sampleRate: validRate)
        loudnessCompensator = LoudnessCompensator(sampleRate: validRate)

        eqProcessor.updateSettings(initial.eqSettings)
        autoEQProcessor.setPreampEnabled(initial.autoEQPreampEnabled)
        autoEQProcessor.updateProfile(initial.autoEQProfile)
        if initial.loudnessCompensationEnabled {
            loudnessCompensator.updateForVolume(initial.loudnessVolume)
        }
        loudnessEqualizer = LoudnessEqualizer(
            settings: initial.loudnessEqualizerSettings,
            sampleRate: Float(validRate)
        )

        updateAssociatedPIDs(associatedPIDs)
    }

    deinit {
        pids0.deinitialize(count: Self.maxAppPIDs)
        pids0.deallocate()
        pids1.deinitialize(count: Self.maxAppPIDs)
        pids1.deallocate()
        readersPtr.deinitialize(count: Self.maxSlots)
        readersPtr.deallocate()
        appMixPtr.deinitialize(count: Self.maxFrames * 2)
        appMixPtr.deallocate()
        slotScratchPtr.deinitialize(count: Self.maxFrames * 2)
        slotScratchPtr.deallocate()
    }

    func updateAssociatedPIDs(_ pids: [pid_t]) {
        let nextIdx: Int32 = (activePIDBuf == 0) ? 1 : 0
        let dst = (nextIdx == 0) ? pids0 : pids1
        var n = 0
        for p in pids where p > 0 {
            guard n < Self.maxAppPIDs else { break }
            dst[n] = Int32(p)
            n += 1
        }
        if n == 0 && appPID > 0 {
            dst[0] = Int32(appPID)
            n = 1
        }
        if nextIdx == 0 {
            pidCount0 = UInt32(n)
        } else {
            pidCount1 = UInt32(n)
        }
        OSMemoryBarrier()
        activePIDBuf = nextIdx
        OSMemoryBarrier()
    }

    func updateSampleRateOnMain(_ newRate: Double) {
        let validRate = newRate >= 8000.0 ? newRate : 48000.0
        guard abs(validRate - sampleRate) > 0.5 else { return }
        sampleRate = validRate
        rampCoefficient = 1.0 - exp(-1.0 / (Float(validRate) * 0.030))
        eqProcessor.updateSampleRate(validRate)
        autoEQProcessor.updateSampleRate(validRate)
        loudnessCompensator.updateSampleRate(validRate)
        if let oldLeq = loudnessEqualizer {
            let replacement = LoudnessEqualizer(settings: oldLeq.currentSettings, sampleRate: Float(validRate))
            swapLoudnessEqualizer(replacement)
        }
    }

    func swapLoudnessEqualizer(_ newEqualizer: LoudnessEqualizer) {
        let old = loudnessEqualizer
        loudnessEqualizer = newEqualizer
        if let old {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                _ = old
            }
        }
    }

    /// Real-Time Safe per-app pull + DSP + mix into physical device stereo bus.
    /// Zero allocations, zero locks, zero ARC, zero ObjC messaging.
    func renderIntoStereoBus(
        shmHandle: OpaquePointer,
        targetLatencyFrames: UInt32,
        stereoMixBus: UnsafeMutablePointer<Float>,
        frameCount: UInt32
    ) {
        let frames = Int(frameCount)
        guard frames > 0 && frames <= Self.maxFrames else { return }

        let (pidPtr, pCount): (UnsafePointer<Int32>, UInt32) = (activePIDBuf == 0)
            ? (UnsafePointer(pids0), pidCount0)
            : (UnsafePointer(pids1), pidCount1)

        let slotMask = ft_shm_match_pid_slots(shmHandle, pidPtr, pCount)
        if slotMask == 0 {
            for s in 0..<Self.maxSlots {
                readersPtr[s].streaming = false
            }
            smoothedInputPeak = smoothedInputPeak * 0.75
            if smoothedInputPeak < 1e-5 { smoothedInputPeak = 0.0 }
            return
        }

        let sampleCount = frames * 2
        var anyAudio = false
        var remainingMask = slotMask

        while remainingMask != 0 {
            let s = Int(remainingMask.trailingZeroBitCount)
            remainingMask &= (remainingMask &- 1)

            let pulled = ft_shm_pull_resampled_stereo(
                shmHandle,
                UInt32(s),
                readersPtr + s,
                sampleRate,
                targetLatencyFrames,
                slotScratchPtr,
                frameCount
            )
            if pulled {
                if !anyAudio {
                    memcpy(appMixPtr, slotScratchPtr, sampleCount * MemoryLayout<Float>.size)
                    anyAudio = true
                } else {
                    vDSP_vadd(appMixPtr, 1, slotScratchPtr, 1, appMixPtr, 1, vDSP_Length(sampleCount))
                }
            }
        }

        // Reset readers for slots no longer owned by this app
        for s in 0..<Self.maxSlots where (slotMask & (1 << UInt32(s))) == 0 {
            readersPtr[s].streaming = false
        }

        if !anyAudio {
            smoothedInputPeak = smoothedInputPeak * 0.75
            if smoothedInputPeak < 1e-5 { smoothedInputPeak = 0.0 }
            return
        }

        lastRenderHostTime = mach_absolute_time()
        hasRenderedAudio = true

        // Input VU peak tracking (pre-mute, matching ProcessTapController VU behavior)
        var maxPeak: Float = 0.0
        vDSP_maxmgv(appMixPtr, 1, &maxPeak, vDSP_Length(sampleCount))
        let rawPeak = min(maxPeak, 1.0)
        smoothedInputPeak = smoothedInputPeak + levelSmoothingFactor * (rawPeak - smoothedInputPeak)

        let desiredGain: Float = isMuted ? 0.0 : targetGain
        var vol = currentGain
        let coeff = rampCoefficient

        if isMuted && vol < 1e-5 {
            currentGain = 0.0
            return
        }

        // 1. Per-sample click-free volume & boost ramp
        for f in 0..<frames {
            vol += (desiredGain - vol) * coeff
            let base = f * 2
            appMixPtr[base]     *= vol
            appMixPtr[base + 1] *= vol
        }
        currentGain = vol

        // 2. Per-app 10-band Graphic EQ
        if eqProcessor.isEnabled {
            eqProcessor.process(input: appMixPtr, output: appMixPtr, frameCount: frames)
        }

        // 3. Per-device AutoEQ headphone correction
        if autoEQProcessor.isEnabled {
            autoEQProcessor.process(input: appMixPtr, output: appMixPtr, frameCount: frames)
        }

        // 4. Real-time K-weighted Loudness Equalizer
        if let leq = loudnessEqualizer, leq.isEnabled {
            leq.process(input: UnsafePointer(appMixPtr), output: appMixPtr, frameCount: frames, channelCount: 2)
        }

        // 5. ISO 226:2023 Equal-Loudness Contour Compensation
        if loudnessCompensator.isEnabled {
            loudnessCompensator.process(input: appMixPtr, output: appMixPtr, frameCount: frames)
        }

        // 6. Asymptotic soft-knee peak limiter (protects up to 4x/+12dB boost)
        SoftLimiter.processBuffer(appMixPtr, sampleCount: sampleCount)

        // 7. Accumulate into physical device stereo master bus
        vDSP_vadd(stereoMixBus, 1, appMixPtr, 1, stereoMixBus, 1, vDSP_Length(sampleCount))
    }
}

// MARK: - Pure Output-Only AUHAL Physical Device Renderer

/// Binds directly to a single physical `AudioDeviceID` via an Output-Only `AUHAL` AudioUnit
/// (`EnableIO` Output = 1, Input = 0 -> ZERO Microphone permission & ZERO Orange Dot).
final class HALPhysicalDeviceRenderer: @unchecked Sendable {
    static let maxFrames = 4096
    static let maxChains = 64
    static let totalSHMSlots = Int(FT_BRIDGE_TOTAL_SLOTS) // 32 PID slots + 1 overflow slot

    let deviceID: AudioDeviceID
    let deviceUID: String
    let deviceName: String
    private(set) var sampleRate: Double

    /// True if this renderer should also mix unclaimed system daemons (`systemsoundserverd`) + overflow slot #32.
    nonisolated(unsafe) var rendersUnclaimedSystemAudio: Bool = false
    /// Software gain applied ONLY to unclaimed system sounds when this physical device uses `.software` volume tier.
    nonisolated(unsafe) var unclaimedSoftwareGain: Float = 1.0
    nonisolated(unsafe) var targetLatencyFrames: UInt32 = 1536 // ~32 ms @ 48 kHz

    private nonisolated(unsafe) var shmHandle: OpaquePointer
    private let hostPID: Int32
    private let claimedPIDSnapshot: HALClaimedPIDSnapshot
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "HALPhysicalDeviceRenderer")

    private let chainsTablePtr: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    private let unclaimedReadersPtr: UnsafeMutablePointer<FTStreamReaderState>
    private let unclaimedScratchPtr: UnsafeMutablePointer<Float>
    private let stereoMixBusPtr: UnsafeMutablePointer<Float>

    private var retainedChains: [ObjectIdentifier: HALPerDeviceDSPChain] = [:]
    private var audioUnit: AudioComponentInstance?
    private(set) var isRunning: Bool = false

    init?(
        deviceID: AudioDeviceID,
        deviceUID: String,
        deviceName: String,
        sampleRate: Double,
        shmHandle: OpaquePointer,
        claimedPIDSnapshot: HALClaimedPIDSnapshot
    ) {
        guard deviceID.isValid, deviceUID != HALDriverManager.virtualDeviceUID else {
            return nil
        }
        let validRate = sampleRate >= 8000.0 ? sampleRate : 48000.0
        self.deviceID = deviceID
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.sampleRate = validRate
        self.shmHandle = shmHandle
        self.hostPID = Int32(getpid())
        self.claimedPIDSnapshot = claimedPIDSnapshot

        chainsTablePtr = .allocate(capacity: Self.maxChains)
        chainsTablePtr.initialize(repeating: nil, count: Self.maxChains)

        unclaimedReadersPtr = .allocate(capacity: Self.totalSHMSlots)
        for i in 0..<Self.totalSHMSlots {
            (unclaimedReadersPtr + i).initialize(to: FTStreamReaderState())
            ft_reader_init(unclaimedReadersPtr + i)
        }

        unclaimedScratchPtr = .allocate(capacity: Self.maxFrames * 2)
        unclaimedScratchPtr.initialize(repeating: 0, count: Self.maxFrames * 2)

        stereoMixBusPtr = .allocate(capacity: Self.maxFrames * 2)
        stereoMixBusPtr.initialize(repeating: 0, count: Self.maxFrames * 2)

        guard setupOutputOnlyAUHAL() else {
            deallocateBuffers()
            return nil
        }
    }

    deinit {
        stop()
        disposeAUHAL()
        deallocateBuffers()
    }

    func updateSHMHandle(_ newHandle: OpaquePointer) {
        OSMemoryBarrier()
        shmHandle = newHandle
        OSMemoryBarrier()
    }

    private func deallocateBuffers() {
        chainsTablePtr.deinitialize(count: Self.maxChains)
        chainsTablePtr.deallocate()
        unclaimedReadersPtr.deinitialize(count: Self.totalSHMSlots)
        unclaimedReadersPtr.deallocate()
        unclaimedScratchPtr.deinitialize(count: Self.maxFrames * 2)
        unclaimedScratchPtr.deallocate()
        stereoMixBusPtr.deinitialize(count: Self.maxFrames * 2)
        stereoMixBusPtr.deallocate()
    }

    private func disposeAUHAL() {
        if let au = audioUnit {
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
    }

    // MARK: - Chain Attachment / Detachment (Main Thread, Lock-Free Pointer Table + Deferred Release)

    var attachedChainCount: Int { retainedChains.count }

    func attachChain(_ chain: HALPerDeviceDSPChain) {
        let key = ObjectIdentifier(chain)
        guard retainedChains[key] == nil else { return }
        chain.updateSampleRateOnMain(sampleRate)
        retainedChains[key] = chain

        let raw = Unmanaged.passUnretained(chain).toOpaque()
        for i in 0..<Self.maxChains where chainsTablePtr[i] == nil {
            OSMemoryBarrier()
            chainsTablePtr[i] = raw
            OSMemoryBarrier()
            return
        }
    }

    func detachChain(_ chain: HALPerDeviceDSPChain) {
        let key = ObjectIdentifier(chain)
        let raw = Unmanaged.passUnretained(chain).toOpaque()
        for i in 0..<Self.maxChains where chainsTablePtr[i] == raw {
            chainsTablePtr[i] = nil
            OSMemoryBarrier()
        }
        if let removed = retainedChains.removeValue(forKey: key) {
            // Defer ARC release by 500ms so any in-flight RT callback finishes cleanly
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                _ = removed
            }
        }
    }

    func reconfigureSampleRate(_ newRate: Double) -> Bool {
        let validRate = newRate >= 8000.0 ? newRate : 48000.0
        guard abs(validRate - sampleRate) > 0.5 else { return true }
        let wasRunning = isRunning
        stop()
        disposeAUHAL()
        sampleRate = validRate
        for chain in retainedChains.values {
            chain.updateSampleRateOnMain(validRate)
        }
        guard setupOutputOnlyAUHAL() else { return false }
        return wasRunning ? start() : true
    }

    // MARK: - Pure Output AUHAL Setup

    private func setupOutputOnlyAUHAL() -> Bool {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            logger.error("AUHAL component not found for \(self.deviceName)")
            return false
        }

        var instance: AudioComponentInstance?
        let instErr = AudioComponentInstanceNew(comp, &instance)
        guard instErr == noErr, let unit = instance else {
            logger.error("AudioComponentInstanceNew failed for \(self.deviceName): \(instErr)")
            return false
        }
        audioUnit = unit

        // 1. STRICT OUTPUT-ONLY: Enable Output (bus 0), Disable Input (bus 1) -> ZERO Orange Dot
        var enableOutput: UInt32 = 1
        var disableInput: UInt32 = 0
        let outIOErr = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &enableOutput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard outIOErr == noErr else {
            logger.error("EnableIO(Output) failed for \(self.deviceName): \(outIOErr)")
            return false
        }

        _ = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &disableInput,
            UInt32(MemoryLayout<UInt32>.size)
        )

        // 2. Bind directly to the physical hardware AudioDeviceID (bypasses virtual default!)
        var targetID = deviceID
        let devErr = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &targetID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard devErr == noErr else {
            logger.error("CurrentDevice(\(self.deviceID)) failed for \(self.deviceName): \(devErr)")
            return false
        }

        // 3. Read actual hardware rate if different from cached value
        if let actualRate = try? deviceID.readNominalSampleRate(), actualRate >= 8000.0 {
            sampleRate = actualRate
        }

        // 4. Canonical interleaved Float32 stereo format on AUHAL Input scope (bus 0)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let fmtErr = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard fmtErr == noErr else {
            logger.error("StreamFormat(\(self.sampleRate) Hz) failed for \(self.deviceName): \(fmtErr)")
            return false
        }

        // 5. Attach real-time render callback
        var cb = AURenderCallbackStruct(
            inputProc: Self.renderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let cbErr = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbErr == noErr else {
            logger.error("SetRenderCallback failed for \(self.deviceName): \(cbErr)")
            return false
        }

        let initErr = AudioUnitInitialize(unit)
        if initErr != noErr {
            logger.error("AudioUnitInitialize failed for \(self.deviceName): \(initErr)")
            return false
        }
        return true
    }

    @discardableResult
    func start() -> Bool {
        guard let unit = audioUnit else { return false }
        if isRunning { return true }
        let startErr = AudioOutputUnitStart(unit)
        if startErr != noErr {
            logger.error("AudioOutputUnitStart failed for \(self.deviceName) (\(self.deviceID)): \(startErr)")
            isRunning = false
            return false
        }
        isRunning = true
        return true
    }

    func stop() {
        guard let unit = audioUnit, isRunning else { return }
        _ = AudioOutputUnitStop(unit)
        isRunning = false
    }

    // MARK: - Real-Time Render Callback (Zero Locks, Zero Allocations, Zero ARC)

    private static let renderCallback: AURenderCallback = { (
        inRefCon,
        _,
        _,
        _,
        inNumberFrames,
        ioData
    ) -> OSStatus in
        guard let ioData else { return noErr }
        let renderer = Unmanaged<HALPhysicalDeviceRenderer>.fromOpaque(inRefCon).takeUnretainedValue()
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard !abl.isEmpty else { return noErr }

        let frames = Int(inNumberFrames)
        for buf in abl {
            if let ptr = buf.mData {
                memset(ptr, 0, Int(buf.mDataByteSize))
            }
        }
        guard frames > 0 && frames <= HALPhysicalDeviceRenderer.maxFrames else {
            return noErr
        }

        let sampleCount = frames * 2
        let mixBus = renderer.stereoMixBusPtr
        memset(mixBus, 0, sampleCount * MemoryLayout<Float>.size)

        // 1. Render all routed per-app DSP chains assigned to this physical device
        let table = renderer.chainsTablePtr
        let latency = renderer.targetLatencyFrames
        let shm = renderer.shmHandle

        for i in 0..<HALPhysicalDeviceRenderer.maxChains {
            guard let rawChain = table[i] else { continue }
            let chain = Unmanaged<HALPerDeviceDSPChain>.fromOpaque(rawChain).takeUnretainedValue()
            chain.renderIntoStereoBus(
                shmHandle: shm,
                targetLatencyFrames: latency,
                stereoMixBus: mixBus,
                frameCount: inNumberFrames
            )
        }

        // 2. If designated as system/default output, mix unclaimed daemon audio (e.g. systemsoundserverd)
        //    plus overflow_slot (#32) so macOS alert sounds, helper processes, and >32nd processes never go silent.
        if renderer.rendersUnclaimedSystemAudio {
            let (claimedPtr, claimedCount) = renderer.claimedPIDSnapshot.currentBuffer()
            let globallyClaimedMask = UInt64(ft_shm_match_pid_slots(shm, claimedPtr, claimedCount))
            let activeSlotsMask = ft_shm_active_slots_mask(shm, renderer.hostPID)
            var unclaimedMask = activeSlotsMask & ~globallyClaimedMask
            var sysGain = renderer.unclaimedSoftwareGain
            let scratch = renderer.unclaimedScratchPtr

            for s in 0..<HALPhysicalDeviceRenderer.totalSHMSlots where (unclaimedMask & (1 << UInt64(s))) == 0 {
                renderer.unclaimedReadersPtr[s].streaming = false
            }

            while unclaimedMask != 0 {
                let s = Int(unclaimedMask.trailingZeroBitCount)
                unclaimedMask &= (unclaimedMask &- 1)

                let pulled = ft_shm_pull_resampled_stereo(
                    shm,
                    UInt32(s),
                    renderer.unclaimedReadersPtr + s,
                    renderer.sampleRate,
                    latency,
                    scratch,
                    inNumberFrames
                )
                if pulled && sysGain > 1e-5 {
                    if abs(sysGain - 1.0) > 1e-4 {
                        vDSP_vsma(scratch, 1, &sysGain, mixBus, 1, mixBus, 1, vDSP_Length(sampleCount))
                    } else {
                        vDSP_vadd(mixBus, 1, scratch, 1, mixBus, 1, vDSP_Length(sampleCount))
                    }
                }
            }
        }

        // 3. Master bus soft-knee limiter (prevents multi-app summation clipping)
        SoftLimiter.processBuffer(mixBus, sampleCount: sampleCount)

        // 4. Scatter stereo mix bus to AUHAL output AudioBufferList (interleaved, planar, or mono)
        if abl.count == 1, let outRaw = abl[0].mData {
            let outPtr = outRaw.assumingMemoryBound(to: Float.self)
            let outChannels = Int(abl[0].mNumberChannels)
            if outChannels == 2 {
                memcpy(outPtr, mixBus, sampleCount * MemoryLayout<Float>.size)
            } else if outChannels > 2 {
                for f in 0..<frames {
                    outPtr[f * outChannels]     = mixBus[f * 2]
                    outPtr[f * outChannels + 1] = mixBus[f * 2 + 1]
                }
            } else if outChannels == 1 {
                for f in 0..<frames {
                    outPtr[f] = 0.5 * (mixBus[f * 2] + mixBus[f * 2 + 1])
                }
            }
        } else if abl.count >= 2, let outLRaw = abl[0].mData, let outRRaw = abl[1].mData {
            let outL = outLRaw.assumingMemoryBound(to: Float.self)
            let outR = outRRaw.assumingMemoryBound(to: Float.self)
            for f in 0..<frames {
                outL[f] = mixBus[f * 2]
                outR[f] = mixBus[f * 2 + 1]
            }
        }

        return noErr
    }
}

// MARK: - Shared HAL Output Router (Coordinates SHM Handshake, Heartbeat, Renderers & Native F10-F12)

@MainActor
final class HALSharedOutputRouter {
    private let driverManager: HALDriverManager
    private let deviceMonitor: any AudioDeviceProviding
    private let deviceVolumeMonitor: any DeviceVolumeProviding
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "HALSharedOutputRouter")

    private var shmHandle: OpaquePointer?
    private var driverHandshakeVerified: Bool = false
    private var handshakeTickCounter: UInt32 = 0
    private let claimedPIDSnapshot = HALClaimedPIDSnapshot()
    private var heartbeatTimer: Timer?
    private var renderers: [String: HALPhysicalDeviceRenderer] = [:]
    private var activeControllers: [pid_t: HALAppStreamController] = [:]

    // Native F10-F12 / Control Center volume & mute listeners on `FineTune Audio`
    private var virtualVolListener: AudioObjectPropertyListenerBlock?
    private var virtualMuteListener: AudioObjectPropertyListenerBlock?
    private var listenedVirtualID: AudioDeviceID = .unknown
    private var lastHandledVolumeSeq: UInt64 = 0
    private var suppressVirtualEchoUntil: ContinuousClock.Instant?

    /// Fired when macOS native F10-F12 / Control Center adjusts `FineTune Audio` volume/mute
    /// (allows FineTuneApp to sync menu bar icon / feedback without requiring Accessibility TCC!).
    var onNativeMasterVolumeEvent: ((_ sliderFraction: Double, _ isMuted: Bool) -> Void)?

    private(set) var isRunning: Bool = false

    init(
        driverManager: HALDriverManager,
        deviceMonitor: any AudioDeviceProviding,
        deviceVolumeMonitor: any DeviceVolumeProviding
    ) {
        self.driverManager = driverManager
        self.deviceMonitor = deviceMonitor
        self.deviceVolumeMonitor = deviceVolumeMonitor
    }

    var sharedMemoryHandle: OpaquePointer? { shmHandle }

    // MARK: - Lifecycle & 3-Tier Seatbelt SHM Handshake

    @discardableResult
    func start() -> Bool {
        if isRunning, shmHandle != nil {
            verifyDriverSHMHandshakeIfNeeded()
            reconcileRenderers()
            return true
        }

        let hostPID = Int32(getpid())
        guard let handle = negotiateAndOpenHostSHM(hostPID: hostPID) else {
            logger.error("Failed to open any Seatbelt-compatible shared memory backend (tmp/prefs/AudioIO)")
            return false
        }
        shmHandle = handle
        ft_shm_touch_heartbeat(handle, hostPID)
        lastHandledVolumeSeq = ft_shm_get_volume_change_seq(handle)
        isRunning = true

        installVirtualVolumeListeners()
        syncVirtualVolumeFromActivePhysicalDefault()
        reconcileRenderers()

        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleHeartbeatTick()
            }
        }
        if let heartbeatTimer {
            RunLoop.main.add(heartbeatTimer, forMode: .common)
        }

        let backendID = ft_shm_get_backend_id(handle)
        logger.info("HALSharedOutputRouter started (backend=\(backendID), driverMapped=\(self.driverHandshakeVerified))")
        return true
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        removeVirtualVolumeListeners()

        for renderer in renderers.values {
            renderer.stop()
        }
        renderers.removeAll()
        claimedPIDSnapshot.updateClaimedPIDs([])

        if let handle = shmHandle {
            ft_shm_close_host(handle, false)
            shmHandle = nil
        }
        driverHandshakeVerified = false
        isRunning = false
        logger.info("HALSharedOutputRouter stopped")
    }

    /// Probes Tier 1 (`/private/tmp/finetune_hal_v3.shm`), Tier 2 (`/Library/Preferences/Audio/finetune_hal_v3.shm`),
    /// and Tier 3 (`AudioIO_FineTune_v3`) in order, confirming over CoreAudio's `'ftdg'` custom property
    /// that `FineTuneHAL.driver` inside `Core-Audio-Driver-Service.helper` mapped the exact same segment.
    private func negotiateAndOpenHostSHM(hostPID: Int32) -> OpaquePointer? {
        let tiers: [UInt32] = [
            UInt32(FT_BRIDGE_BACKEND_TMP_FILE),
            UInt32(FT_BRIDGE_BACKEND_PREFS_FILE),
            UInt32(FT_BRIDGE_BACKEND_POSIX_AUDIOIO)
        ]

        let vID = driverManager.virtualDeviceID
        var firstOpenedHandle: OpaquePointer?

        for tier in tiers {
            guard let candidate = ft_shm_open_host_backend(hostPID, tier) else {
                continue
            }
            ft_shm_touch_heartbeat(candidate, hostPID)

            if !vID.isValid {
                // Driver not published yet; keep highest-priority opened segment ready
                driverHandshakeVerified = false
                return candidate
            }

            if let diag = Self.queryDriverDiagnostics(virtualDeviceID: vID) {
                if diag.mapped && diag.backend == tier {
                    if let prev = firstOpenedHandle {
                        ft_shm_close_host(prev, false)
                    }
                    driverHandshakeVerified = true
                    logger.info("Verified CoreAudio HAL SHM handshake on backend \(tier) (\(diag.raw, privacy: .public))")
                    return candidate
                }
                logger.warning("SHM tier \(tier) not mapped by driver (\(diag.raw, privacy: .public)); trying next tier")
            } else {
                // Older driver without 'ftdg' custom property: Tier 1 /private/tmp is authoritative
                driverHandshakeVerified = true
                return candidate
            }

            if firstOpenedHandle == nil {
                firstOpenedHandle = candidate
            } else {
                ft_shm_close_host(candidate, false)
            }
        }

        driverHandshakeVerified = false
        return firstOpenedHandle
    }

    private func verifyDriverSHMHandshakeIfNeeded() {
        let vID = driverManager.virtualDeviceID
        guard vID.isValid, let currentHandle = shmHandle else { return }

        let currentBackend = ft_shm_get_backend_id(currentHandle)
        guard let diag = Self.queryDriverDiagnostics(virtualDeviceID: vID) else { return }

        if diag.mapped && diag.backend == currentBackend {
            driverHandshakeVerified = true
            return
        }

        // Driver restarted or needed a fallback tier: re-negotiate and hot-swap handle on active renderers
        let hostPID = Int32(getpid())
        if let newHandle = negotiateAndOpenHostSHM(hostPID: hostPID) {
            if newHandle != currentHandle {
                for renderer in renderers.values {
                    renderer.updateSHMHandle(newHandle)
                }
                shmHandle = newHandle
                ft_shm_close_host(currentHandle, false)
            }
        }
    }

    private struct DriverDiagSnapshot {
        let raw: String
        let backend: UInt32
        let mapped: Bool
    }

    private static func queryDriverDiagnostics(virtualDeviceID: AudioDeviceID) -> DriverDiagSnapshot? {
        guard virtualDeviceID.isValid else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: AudioObjectPropertySelector(FT_BRIDGE_DIAG_SELECTOR),
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(virtualDeviceID, &addr) else { return nil }

        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(virtualDeviceID, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, let cfStr = unmanaged?.takeRetainedValue() else { return nil }
        let raw = cfStr as String

        var backend: UInt32 = 0
        var mapped = false
        for part in raw.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            if kv[0] == "backend", let b = UInt32(kv[1]) {
                backend = b
            } else if kv[0] == "mapped" {
                mapped = (kv[1] == "1")
            }
        }
        return DriverDiagSnapshot(raw: raw, backend: backend, mapped: mapped)
    }

    // MARK: - Controller & Chain Management

    func registerController(_ controller: HALAppStreamController) {
        activeControllers[controller.app.id] = controller
        reconcileRenderers()
        rebuildGlobalClaimedPIDs()
    }

    func unregisterController(_ controller: HALAppStreamController) {
        activeControllers.removeValue(forKey: controller.app.id)
        for (_, renderer) in renderers {
            for chain in controller.activeChains.values {
                renderer.detachChain(chain)
            }
        }
        rebuildGlobalClaimedPIDs()
        reconcileRenderers()
    }

    func notifyControllerPIDsChanged() {
        rebuildGlobalClaimedPIDs()
    }

    func ensureRenderer(for deviceUID: String) -> HALPhysicalDeviceRenderer? {
        guard isRunning, let handle = shmHandle else { return nil }
        guard deviceUID != HALDriverManager.virtualDeviceUID else { return nil }

        if let existing = renderers[deviceUID] {
            if !existing.isRunning {
                _ = existing.start()
            }
            return existing
        }

        guard let device = deviceMonitor.device(for: deviceUID) else {
            return nil
        }
        let nominalRate = (try? device.id.readNominalSampleRate()) ?? 48000.0
        guard let renderer = HALPhysicalDeviceRenderer(
            deviceID: device.id,
            deviceUID: device.uid,
            deviceName: device.name,
            sampleRate: nominalRate,
            shmHandle: handle,
            claimedPIDSnapshot: claimedPIDSnapshot
        ) else {
            logger.error("Failed to initialize pure-output AUHAL renderer for \(device.name) (\(deviceUID))")
            return nil
        }

        renderers[deviceUID] = renderer
        updateSystemAudioDesignation()
        _ = renderer.start()
        logger.info("Started pure-output AUHAL renderer for \(device.name) @ \(Int(renderer.sampleRate)) Hz")
        return renderer
    }

    func handlePhysicalDeviceSampleRateChanged(uid: String, newRate: Double) {
        guard let renderer = renderers[uid] else { return }
        _ = renderer.reconfigureSampleRate(newRate)
        rebuildGlobalClaimedPIDs()
    }

    func handlePhysicalDeviceDisconnected(uid: String) {
        if let renderer = renderers.removeValue(forKey: uid) {
            renderer.stop()
        }
        reconcileRenderers()
        rebuildGlobalClaimedPIDs()
    }

    /// Ensures the active default/system physical device renderer stays warm for unclaimed system sounds,
    /// and stops unused renderers that have zero attached app chains and are not the system/default speaker.
    func reconcileRenderers() {
        guard isRunning, shmHandle != nil else { return }

        let systemTargetUID = resolveUnclaimedSystemTargetUID()
        if let systemTargetUID {
            _ = ensureRenderer(for: systemTargetUID)
        }

        updateSystemAudioDesignation()

        // Prune idle renderers that have no attached app chains and aren't the system/default target
        for (uid, renderer) in Array(renderers) {
            if renderer.attachedChainCount == 0 && uid != systemTargetUID {
                renderer.stop()
                renderers.removeValue(forKey: uid)
                logger.debug("Stopped idle AUHAL renderer for \(renderer.deviceName)")
            }
        }

        rebuildGlobalClaimedPIDs()
    }

    func refreshUnclaimedSystemAudioGain() {
        updateSystemAudioDesignation()
    }

    private func resolveUnclaimedSystemTargetUID() -> String? {
        if let realVM = deviceVolumeMonitor as? DeviceVolumeMonitor,
           !realVM.isSystemFollowingDefault,
           let sysUID = realVM.systemDeviceUID,
           sysUID != HALDriverManager.virtualDeviceUID,
           deviceMonitor.device(for: sysUID) != nil {
            return sysUID
        }
        if let defUID = deviceVolumeMonitor.defaultDeviceUID,
           defUID != HALDriverManager.virtualDeviceUID,
           deviceMonitor.device(for: defUID) != nil {
            return defUID
        }
        if let realVM = deviceVolumeMonitor as? DeviceVolumeMonitor,
           let sysUID = realVM.systemDeviceUID,
           sysUID != HALDriverManager.virtualDeviceUID,
           deviceMonitor.device(for: sysUID) != nil {
            return sysUID
        }
        return deviceMonitor.outputDevices.first(where: { $0.uid != HALDriverManager.virtualDeviceUID })?.uid
    }

    private func updateSystemAudioDesignation() {
        let targetUID = resolveUnclaimedSystemTargetUID()
        for (uid, renderer) in renderers {
            let isSys = (uid == targetUID)
            renderer.rendersUnclaimedSystemAudio = isSys
            if isSys, let dev = deviceMonitor.device(for: uid) {
                renderer.unclaimedSoftwareGain = deviceVolumeMonitor.outputProcessingGain(for: dev.id)
            } else {
                renderer.unclaimedSoftwareGain = 1.0
            }
        }
    }

    private func rebuildGlobalClaimedPIDs() {
        var allPIDs = Set<pid_t>()
        for controller in activeControllers.values where !controller.activeChains.isEmpty {
            let hasActiveRenderer = controller.activeChains.keys.contains { uid in
                renderers[uid]?.isRunning == true
            }
            guard hasActiveRenderer else { continue }
            for p in controller.resolvedPIDs where p > 0 {
                allPIDs.insert(p)
            }
        }
        claimedPIDSnapshot.updateClaimedPIDs(allPIDs)
    }

    // MARK: - Heartbeat & Native F10-F12 Volume Synchronization

    private func handleHeartbeatTick() {
        guard isRunning, let handle = shmHandle else { return }
        let hostPID = Int32(getpid())
        ft_shm_touch_heartbeat(handle, hostPID)

        // Periodically verify SHM attachment (and recover automatically if coreaudiod restarted)
        handshakeTickCounter &+= 1
        if !driverHandshakeVerified || listenedVirtualID != driverManager.virtualDeviceID || (handshakeTickCounter % 20 == 0) {
            verifyDriverSHMHandshakeIfNeeded()
        }

        // Refresh helper PIDs on active controllers in case an app spawned a new WebKit/Chrome audio helper
        var pidsChanged = false
        for controller in activeControllers.values {
            if controller.refreshResolvedPIDsIfNeeded() {
                pidsChanged = true
            }
        }
        if pidsChanged {
            rebuildGlobalClaimedPIDs()
        }

        if listenedVirtualID != driverManager.virtualDeviceID {
            installVirtualVolumeListeners()
            syncVirtualVolumeFromActivePhysicalDefault()
        }

        checkVirtualVolumeChangeFromDriver()
    }

    private func installVirtualVolumeListeners() {
        removeVirtualVolumeListeners()
        let vID = driverManager.virtualDeviceID
        guard vID.isValid else { return }

        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let vBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.checkVirtualVolumeChangeFromDriver()
            }
        }
        if AudioObjectAddPropertyListenerBlock(vID, &volAddr, .main, vBlock) == noErr {
            virtualVolListener = vBlock
        }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let mBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.checkVirtualVolumeChangeFromDriver()
            }
        }
        if AudioObjectAddPropertyListenerBlock(vID, &muteAddr, .main, mBlock) == noErr {
            virtualMuteListener = mBlock
        }
        listenedVirtualID = vID
    }

    private func removeVirtualVolumeListeners() {
        guard listenedVirtualID.isValid else { return }
        if let vBlock = virtualVolListener {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listenedVirtualID, &volAddr, .main, vBlock)
            virtualVolListener = nil
        }
        if let mBlock = virtualMuteListener {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listenedVirtualID, &muteAddr, .main, mBlock)
            virtualMuteListener = nil
        }
        listenedVirtualID = .unknown
    }

    /// Forwards native macOS F10/F11/F12 or Control Center volume changes on `FineTune Audio`
    /// straight to the active physical speaker (supporting Hardware, DDC monitor, and Software tiers!).
    private func checkVirtualVolumeChangeFromDriver() {
        guard let handle = shmHandle else { return }
        let seq = ft_shm_get_volume_change_seq(handle)
        guard seq != lastHandledVolumeSeq else { return }
        lastHandledVolumeSeq = seq

        if let until = suppressVirtualEchoUntil, ContinuousClock.now < until {
            return
        }

        let targetPhysicalID = deviceVolumeMonitor.defaultDeviceID
        guard targetPhysicalID.isValid, targetPhysicalID != driverManager.virtualDeviceID else { return }

        let newScalar = Double(max(0.0, min(1.0, ft_shm_get_master_volume(handle))))
        let newMuted = ft_shm_get_master_muted(handle)
        let tier = deviceVolumeMonitor.outputVolumeBackend(for: targetPhysicalID)
        let mappedGain = VolumeMapping.systemGain(forSliderFraction: newScalar, tier: tier)

        let currentMuted = deviceVolumeMonitor.muteStates[targetPhysicalID] ?? false
        if currentMuted != newMuted {
            deviceVolumeMonitor.setMute(for: targetPhysicalID, to: newMuted)
        }
        if !newMuted {
            deviceVolumeMonitor.setVolume(for: targetPhysicalID, to: mappedGain)
        }
        updateSystemAudioDesignation()
        onNativeMasterVolumeEvent?(newScalar, newMuted)
    }

    /// Mirrors FineTune's physical default device volume/mute back onto `FineTune Audio`
    /// so macOS Control Center and the next native F10-F12 step remain synchronized.
    func syncVirtualVolumeFromActivePhysicalDefault() {
        let vID = driverManager.virtualDeviceID
        let physID = deviceVolumeMonitor.defaultDeviceID
        guard vID.isValid, physID.isValid, physID != vID else { return }

        let tier = deviceVolumeMonitor.outputVolumeBackend(for: physID)
        let rawGain = deviceVolumeMonitor.volumes[physID] ?? 1.0
        let muted = deviceVolumeMonitor.muteStates[physID] ?? false
        let sliderFraction = Float(VolumeMapping.sliderFraction(forSystemGain: rawGain, tier: tier))

        suppressVirtualEchoUntil = ContinuousClock.now + .milliseconds(160)
        _ = vID.setOutputVolumeScalar(sliderFraction)
        _ = vID.setMuteState(muted)
        if let handle = shmHandle {
            lastHandledVolumeSeq = ft_shm_get_volume_change_seq(handle)
        }
    }
}
