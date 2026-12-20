import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import Foundation
import os

/// Snapshot of a Core Audio output device used for echo-cancellation routing.
public struct OutputDeviceInfo: Equatable, Sendable {
    public let id: AudioDeviceID
    public let transportType: UInt32
    public let dataSource: UInt32
    public let name: String

    public init(id: AudioDeviceID, transportType: UInt32, dataSource: UInt32, name: String) {
        self.id = id
        self.transportType = transportType
        self.dataSource = dataSource
        self.name = name
    }
}

/// Inspects the macOS default output route to decide when speaker acoustic echo
/// cancellation (`VoiceProcessingIO`) should be active.
public enum AudioOutputRoute {
    /// FourCC `'hdpn'` — built-in 3.5mm headphone jack data source.
    public static let builtInHeadphonesDataSource: UInt32 = 0x6864706e
    /// FourCC `'ispk'` — built-in Mac speakers data source.
    public static let builtInSpeakersDataSource: UInt32 = 0x6973706b

    private static let headphoneNameKeywords: [String] = [
        "headphone",
        "airpods",
        "earpods",
        "headset",
        "earbuds",
        "buds",
        "beats",
        "wh-1000",
        "wf-1000",
        "quietcomfort",
        "qc35",
        "qc45",
        "bose nc",
    ]

    public static func needsEchoCancellation(for info: OutputDeviceInfo?) -> Bool {
        guard let info else { return false }
        // Never kick AirPods or Bluetooth headphones into low-quality HFP call mode.
        if info.transportType == kAudioDeviceTransportTypeBluetooth ||
           info.transportType == kAudioDeviceTransportTypeBluetoothLE {
            return false
        }
        // Do not fight virtual, aggregate, auto-aggregate, or AirPlay audio drivers
        // (BlackHole, Loopback, AirPlay ~2s latency breaks VPIO aggregate init).
        if info.transportType == kAudioDeviceTransportTypeVirtual ||
           info.transportType == kAudioDeviceTransportTypeAggregate ||
           info.transportType == kAudioDeviceTransportTypeAutoAggregate ||
           info.transportType == kAudioDeviceTransportTypeAirPlay {
            return false
        }
        // Built-in 3.5mm headphone jack on the Mac audio device.
        if info.transportType == kAudioDeviceTransportTypeBuiltIn &&
           info.dataSource == builtInHeadphonesDataSource {
            return false
        }
        let lower = info.name.lowercased()
        if headphoneNameKeywords.contains(where: { lower.contains($0) }) {
            return false
        }
        return true
    }

    public static func currentDefaultOutput() -> OutputDeviceInfo? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }

        let transportType = readUInt32(
            deviceID: deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
        let dataSource = readUInt32(
            deviceID: deviceID,
            selector: kAudioDevicePropertyDataSource,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0
        let name = readString(
            deviceID: deviceID,
            selector: kAudioObjectPropertyName,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? ""

        return OutputDeviceInfo(
            id: deviceID,
            transportType: transportType,
            dataSource: dataSource,
            name: name
        )
    }

    public static func currentDefaultInputID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    public static func defaultOutputNeedsEchoCancellation() -> Bool {
        needsEchoCancellation(for: currentDefaultOutput())
    }

    private static func readUInt32(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func readString(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr,
              let v = value else {
            return nil
        }
        return v.takeRetainedValue() as String
    }
}

/// Converts any PCM buffer to 24 kHz mono 16-bit little-endian samples.
public final class PCMConverter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    let converter: AVAudioConverter
    public var inputFormat: AVAudioFormat { converter.inputFormat }

    public init?(from input: AVAudioFormat) {
        guard let c = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        // A discrete or >2-channel microphone layout (e.g. Apple Silicon
        // VoiceProcessingIO formats) has no standard speaker positions for a
        // mono downmix, so Core Audio may return full buffers of zeros.
        // Take the first input channel, leaving standard mono/stereo layouts unchanged.
        if input.channelCount > 2 ||
           (input.channelCount > 1 &&
            input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount)) {
            c.channelMap = [0]
        }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Collects samples and emits fixed-size chunks (default 40 ms at 24 kHz).
public struct PCMChunker {
    public let samplesPerChunk: Int
    var pending: [Int16] = []

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks are 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    /// Little-endian PCM16 chunks ready to send.
    public mutating func push(_ samples: [Int16]) -> [Data] {
        pending += samples
        var out: [Data] = []
        while pending.count >= samplesPerChunk {
            let chunk = pending.prefix(samplesPerChunk)
            pending.removeFirst(samplesPerChunk)
            out.append(Self.littleEndian(Array(chunk)))
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Self.littleEndian(pending)
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        #if _endian(little)
        return s.withUnsafeBytes { Data($0) }
        #else
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
        #endif
    }
}

/// RMS level in 0...1 (dBFS -50...0 mapped linearly), drives the listening rings.
public enum AudioLevel {
    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s { let f = Double(v) / 32768; sum += f * f }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func level(_ s: [Int16]) -> Double {
        let r = rms(s)
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }
}

/// Request access without opening an audio stream.
@MainActor
public final class MicrophonePermission: ObservableObject {
    @Published public private(set) var status: AVAuthorizationStatus
    @Published public private(set) var requesting = false
    private let readStatus: () -> AVAuthorizationStatus
    private let request: () async -> Bool

    public convenience init() {
        self.init(readStatus: { MicStreamer.permission },
                  request: { await AVCaptureDevice.requestAccess(for: .audio) })
    }

    init(readStatus: @escaping () -> AVAuthorizationStatus, request: @escaping () async -> Bool) {
        self.readStatus = readStatus
        self.request = request
        status = readStatus()
    }

    public func refresh() {
        let current = readStatus()
        if current != status { status = current }
    }

    public func resolve(openSettings: () -> Void) async {
        guard !requesting else { return }
        refresh()
        guard status == .notDetermined else {
            openSettings()
            return
        }
        requesting = true
        defer { requesting = false }
        _ = await request()
        refresh()
    }
}

/// Microphone -> 24 kHz mono PCM16 chunks. Starting it opens the mic (and may
/// prompt for permission); nothing starts it until the user holds the talk key.
public final class MicStreamer {
    enum RouteChangeSource {
        case routeChange
        case configChange
        case retry
    }

    private struct Pipeline {
        var converter: PCMConverter?
        var chunker: PCMChunker
        var tapAccept = false
    }

    private struct Callbacks {
        var onChunk: ((Data) -> Void)?
        var onLevel: ((Double) -> Void)?
        var onVoiceProcessingChanged: ((Bool) -> Void)?
        var onFatalRouteError: ((Error) -> Void)?
    }

    private struct LifecycleState {
        var running = false
        var generation: UInt64 = 0
        var voiceProcessingActive = false
        var pendingRouteWork: DispatchWorkItem?
        var pendingRouteSource: RouteChangeSource = .routeChange
        var echoCancellationEnabled = true
        var shouldEnableVoiceProcessing: () -> Bool = { AudioOutputRoute.defaultOutputNeedsEchoCancellation() }
        var deviceID: UInt32?
        var lastOutputDeviceID: AudioDeviceID?
        var vpCircuitBroken = false
        var rapidVPConfigRestartTimes: [Double] = []
        var rapidNonVPConfigRestartTimes: [Double] = []
        var lastEngineStartAt: Double = 0
        var routeRetryCount = 0
    }

    var engine = AVAudioEngine()
    private var silentDownlinkPlayer: AVAudioPlayerNode?
    private let engineQueue = DispatchQueue(label: "freefall.audio.engine")
    /// Serializes all tap conversion/chunking/emission and `stop()` flush so
    /// callbacks never race ARC, `audioSeq`, or `endAudio()`. Never touches `AVAudioEngine`.
    private let emitQueue = DispatchQueue(label: "freefall.audio.emit")
    /// Serial off-engine queue for lifecycle notifications (`onVoiceProcessingChanged`,
    /// `onFatalRouteError`) so user callbacks never run on `engineQueue`.
    private let callbackQueue = DispatchQueue(label: "freefall.audio.callbacks")
    private let callbacks = OSAllocatedUnfairLock(initialState: Callbacks())
    private let lifecycle = OSAllocatedUnfairLock(initialState: LifecycleState())
    private var pipeline: Pipeline

    // Owned strictly by `engineQueue` (and `deinit` once no references remain).
    private var tapInstalled = false

    // Protected by `listenerLock`. Lock order: `listenerLock` -> `lifecycle` (never reversed).
    // CoreAudio HAL callbacks ONLY touch `lifecycle` and NEVER acquire `listenerLock`,
    // avoiding AB-BA deadlocks during `AudioObjectRemovePropertyListener`.
    private let listenerLock = NSLock()
    private var defaultOutputListenerInstalled = false
    private var watchedOutputDeviceID: AudioDeviceID?
    private var configObserver: NSObjectProtocol?

    // Internal test hooks (never set in production).
    var routeChangeDebounceMs: Int = 350
    var routeRetryDelaysMs: [Int] = [500, 1000]
    var configCircuitBreakerWindowSeconds: Double = 3.0
    var engineRestartHandler: ((_ wantVP: Bool, _ stillValid: () -> Bool) -> (ok: Bool, vpActive: Bool)?)?
    var isEngineRunningCheck: (() -> Bool)?
    var defaultInputIDProvider: () -> AudioDeviceID? = { AudioOutputRoute.currentDefaultInputID() }
    var currentOutputIDProvider: () -> AudioDeviceID? = { AudioOutputRoute.currentDefaultOutput()?.id }
    var monotonicNow: () -> Double = { ProcessInfo.processInfo.systemUptime }

    public var onChunk: ((Data) -> Void)? {
        get { callbacks.withLock { $0.onChunk } }
        set { callbacks.withLock { $0.onChunk = newValue } }
    }
    public var onLevel: ((Double) -> Void)? {
        get { callbacks.withLock { $0.onLevel } }
        set { callbacks.withLock { $0.onLevel = newValue } }
    }
    public var onVoiceProcessingChanged: ((Bool) -> Void)? {
        get { callbacks.withLock { $0.onVoiceProcessingChanged } }
        set { callbacks.withLock { $0.onVoiceProcessingChanged = newValue } }
    }
    public var onFatalRouteError: ((Error) -> Void)? {
        get { callbacks.withLock { $0.onFatalRouteError } }
        set { callbacks.withLock { $0.onFatalRouteError = newValue } }
    }

    public var echoCancellationEnabled: Bool {
        get { lifecycle.withLock { $0.echoCancellationEnabled } }
        set { lifecycle.withLock { $0.echoCancellationEnabled = newValue } }
    }
    public var shouldEnableVoiceProcessing: () -> Bool {
        get { lifecycle.withLock { $0.shouldEnableVoiceProcessing } }
        set { lifecycle.withLock { $0.shouldEnableVoiceProcessing = newValue } }
    }
    public var voiceProcessingActive: Bool {
        lifecycle.withLock { $0.voiceProcessingActive }
    }
    public var running: Bool {
        lifecycle.withLock { $0.running }
    }
    /// Core Audio device to open; nil = the system default input.
    public var deviceID: UInt32? {
        get { lifecycle.withLock { $0.deviceID } }
        set { lifecycle.withLock { $0.deviceID = newValue } }
    }

    let samplesPerChunk: Int

    public init(chunkMs: Int = 40) {
        let chunker = PCMChunker(chunkMs: chunkMs)
        self.samplesPerChunk = chunker.samplesPerChunk
        self.pipeline = Pipeline(converter: nil, chunker: chunker, tapAccept: false)
    }

    deinit {
        lifecycle.withLock { s in
            s.running = false
            s.generation &+= 1
            s.voiceProcessingActive = false
            s.pendingRouteWork?.cancel()
            s.pendingRouteWork = nil
        }
        // C1: Synchronously unregister CoreAudio C listeners before `deinit` exits so
        // HAL can never invoke `halPropertyListener` with a dangling `clientData` pointer.
        removeListenersLocked()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        silentDownlinkPlayer?.stop()
        silentDownlinkPlayer = nil
        if engine.isRunning {
            engine.stop()
        }
    }

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Fail-soft helper: tries `wantVP == true` first and falls back once to
    /// `wantVP == false` on any non-cancellation error so the mic never fails to open.
    static func startWithFailSoftFallback<T>(
        wantVP: Bool,
        start: (Bool) throws -> T
    ) throws -> (result: T, vpActive: Bool) {
        guard wantVP else {
            return (try start(false), false)
        }
        do {
            return (try start(true), true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (try start(false), false)
        }
    }

    /// Resolves whether VoiceProcessingIO should be requested, forcing AUHAL (`false`)
    /// when the user explicitly chose a non-default microphone or the VP circuit breaker tripped.
    func resolvedWantVP(
        enabled: Bool,
        predicate: () -> Bool,
        customDeviceID: UInt32?,
        vpCircuitBroken: Bool
    ) -> Bool {
        guard enabled, !vpCircuitBroken else { return false }
        if let custom = customDeviceID, custom != defaultInputIDProvider() {
            return false
        }
        return predicate()
    }

    public func start() throws {
        // Serialize against any previous async stop teardown and route restarts.
        let startedVP: Bool? = try engineQueue.sync {
            guard !lifecycle.withLock({ $0.running }) else { return nil }
            // H4: Defensively tear down any lingering engine/tap/listeners from a racing stop().
            teardownEngineLocked()

            let now = monotonicNow()
            let currentOutputID = currentOutputIDProvider()
            let (gen, enabled, predicate, customDeviceID) = lifecycle.withLock { s -> (UInt64, Bool, () -> Bool, UInt32?) in
                s.generation &+= 1
                s.pendingRouteWork?.cancel()
                s.pendingRouteWork = nil
                s.vpCircuitBroken = false
                s.rapidVPConfigRestartTimes.removeAll()
                s.rapidNonVPConfigRestartTimes.removeAll()
                s.routeRetryCount = 0
                return (s.generation, s.echoCancellationEnabled, s.shouldEnableVoiceProcessing, s.deviceID)
            }
            let wantVP = resolvedWantVP(
                enabled: enabled,
                predicate: predicate,
                customDeviceID: customDeviceID,
                vpCircuitBroken: false
            )

            let ((newEngine, newPlayer), vpActive) = try Self.startWithFailSoftFallback(wantVP: wantVP) { useVP in
                try startFreshEngine(wantVP: useVP, deviceID: customDeviceID, checkStillValid: { true })
            }

            self.engine = newEngine
            self.silentDownlinkPlayer = newPlayer
            self.tapInstalled = true
            lifecycle.withLock { s in
                s.running = true
                s.voiceProcessingActive = vpActive
                s.lastOutputDeviceID = currentOutputID
                s.lastEngineStartAt = now
            }
            installRouteListeners(for: newEngine, generation: gen)
            return vpActive
        }
        // M2: Invoke callback off `engineQueue` after `engineQueue.sync` returns.
        if let vpActive = startedVP {
            notifyVoiceProcessingChangedSync(vpActive)
        }
    }

    public func stop() {
        let shouldStop = lifecycle.withLock { s -> Bool in
            guard s.running else { return false }
            s.running = false
            s.generation &+= 1
            s.voiceProcessingActive = false
            s.pendingRouteWork?.cancel()
            s.pendingRouteWork = nil
            s.lastOutputDeviceID = nil
            s.vpCircuitBroken = false
            s.rapidVPConfigRestartTimes.removeAll()
            s.rapidNonVPConfigRestartTimes.removeAll()
            s.routeRetryCount = 0
            return true
        }
        guard shouldStop else { return }
        // C1: Remove CoreAudio listeners synchronously before stop() returns.
        removeListenersLocked()
        stopTapAndFlush()
        engineQueue.async { [self] in
            // Defensive: if start() already ran, do not tear down the new session.
            guard lifecycle.withLock({ !$0.running }) else { return }
            teardownEngineLocked()
        }
    }

    /// Tears down listeners, tap, and running engine. Must be called on `engineQueue`.
    private func teardownEngineLocked() {
        removeListenersLocked()
        emitQueue.sync { pipeline.tapAccept = false }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        silentDownlinkPlayer?.stop()
        silentDownlinkPlayer = nil
        if engine.isRunning {
            engine.stop()
        }
    }

    private func startFreshEngine(
        wantVP: Bool,
        deviceID: UInt32?,
        checkStillValid: () -> Bool
    ) throws -> (AVAudioEngine, AVAudioPlayerNode?) {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        var silentPlayer: AVAudioPlayerNode?

        if wantVP {
            // Attach a muted player node to mainMixerNode BEFORE enabling VoiceProcessingIO so
            // VPIO's downlink bus receives valid silent sample timestamps instead of faulting
            // with ProcessDownlinkAudio Error 560541551 ('!tim') at 100 Hz.
            let player = AVAudioPlayerNode()
            eng.attach(player)
            eng.connect(player, to: eng.mainMixerNode, format: nil)
            eng.mainMixerNode.outputVolume = 0
            silentPlayer = player

            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false,
                duckingLevel: .min
            )
            input.isVoiceProcessingBypassed = false
            input.isVoiceProcessingAGCEnabled = true
        }

        if var id = deviceID, let unit = input.audioUnit {
            // Apply custom device AFTER setVoiceProcessingEnabled so VP does not overwrite it.
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &id,
                UInt32(MemoryLayout<UInt32>.size)
            )
            // C2: Under VoiceProcessingIO, treat device-binding rejection as an error so
            // fail-soft fallback retries cleanly with AUHAL (`wantVP = false`).
            if wantVP && status != noErr {
                eng.stop()
                throw NSError(
                    domain: "Freefall.MicStreamer",
                    code: Int(status),
                    userInfo: [
                        NSLocalizedDescriptionKey: "VoiceProcessingIO rejected custom input device \(id) (OSStatus \(status))",
                    ]
                )
            }
        }

        // H2 & H5: Prime the audio graph before validating format / installing tap.
        eng.prepare()

        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            eng.stop()
            throw NSError(
                domain: "Freefall.MicStreamer",
                code: -1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Invalid audio input format (sampleRate=\(fmt.sampleRate), channels=\(fmt.channelCount))",
                ]
            )
        }

        var aborted = false
        emitQueue.sync {
            guard checkStillValid() else {
                aborted = true
                return
            }
            // H2: Clear converter so the first tap buffer builds an exact-matching converter.
            pipeline.converter = nil
            pipeline.tapAccept = true
        }
        if aborted {
            eng.stop()
            throw CancellationError()
        }

        // H2: Pass `format: nil` so tap matches the live hardware/VPIO bus format without NSException.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, _ in
            self?.handleTap(buf)
        }
        do {
            try eng.start()
            silentPlayer?.play()
        } catch {
            // Left in place, this tap makes any retry fail with an uncaught exception.
            emitQueue.sync { pipeline.tapAccept = false }
            input.removeTap(onBus: 0)
            silentPlayer?.stop()
            eng.stop()
            throw error
        }
        return (eng, silentPlayer)
    }

    private func notifyVoiceProcessingChangedSync(_ active: Bool) {
        let cb = callbacks.withLock { $0.onVoiceProcessingChanged }
        cb?(active)
    }

    private func notifyVoiceProcessingChangedAsync(_ active: Bool) {
        callbackQueue.async { [weak self] in
            guard let self else { return }
            let cb = self.callbacks.withLock { $0.onVoiceProcessingChanged }
            cb?(active)
        }
    }

    private func notifyFatalRouteErrorAsync(_ error: Error) {
        callbackQueue.async { [weak self] in
            guard let self else { return }
            let cb = self.callbacks.withLock { $0.onFatalRouteError }
            cb?(error)
        }
    }

    // MARK: - Live Output-Route & Configuration Listeners

    private static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static var dataSourceAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static let halPropertyListener: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        guard let clientData else { return noErr }
        let streamer = Unmanaged<MicStreamer>.fromOpaque(clientData).takeUnretainedValue()
        streamer.scheduleRouteChangeFromHAL()
        return noErr
    }

    /// Invoked synchronously on CoreAudio's HAL thread while `AudioObjectRemovePropertyListener`
    /// has not yet returned. Never blocks `engineQueue` or acquires `listenerLock`.
    private func scheduleRouteChangeFromHAL() {
        let gen: UInt64? = lifecycle.withLock { s in
            guard s.running else { return nil }
            return s.generation
        }
        guard let gen else { return }
        engineQueue.async { [weak self] in
            self?.scheduleRouteChange(expectedGeneration: gen, source: .routeChange)
        }
    }

    private func installRouteListeners(for eng: AVAudioEngine, generation: UInt64) {
        listenerLock.lock()
        defer { listenerLock.unlock() }

        removeListenersAlreadyLocked()

        guard lifecycle.withLock({ $0.running && $0.generation == generation }) else { return }

        // 1. Default output device changes on system object (C function-pointer API, zero block leak).
        var defaultOutAddr = Self.defaultOutputAddress
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        if AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            Self.halPropertyListener,
            clientData
        ) == noErr {
            defaultOutputListenerInstalled = true
        }

        // 2. Output data source changes on current default output device (e.g. 3.5mm jack plug/unplug).
        rebindDataSourceListenerAlreadyLocked(generation: generation)

        // 3. AVAudioEngine configuration changes.
        installConfigObserverAlreadyLocked(for: eng, generation: generation)
    }

    private func rebindDataSourceListener(generation: UInt64) {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        rebindDataSourceListenerAlreadyLocked(generation: generation)
    }

    private func rebindDataSourceListenerAlreadyLocked(generation: UInt64) {
        guard lifecycle.withLock({ $0.running && $0.generation == generation }) else {
            removeDataSourceListenerAlreadyLocked()
            return
        }
        let currentID = currentOutputIDProvider()
        if currentID == watchedOutputDeviceID && watchedOutputDeviceID != nil {
            return
        }
        removeDataSourceListenerAlreadyLocked()
        guard let id = currentID, id != AudioObjectID(kAudioObjectUnknown) else { return }

        var dsAddr = Self.dataSourceAddress
        guard AudioObjectHasProperty(id, &dsAddr) else { return }

        let clientData = Unmanaged.passUnretained(self).toOpaque()
        if AudioObjectAddPropertyListener(id, &dsAddr, Self.halPropertyListener, clientData) == noErr {
            watchedOutputDeviceID = id
        }
    }

    private func removeDataSourceListenerAlreadyLocked() {
        if let id = watchedOutputDeviceID {
            var dsAddr = Self.dataSourceAddress
            let clientData = Unmanaged.passUnretained(self).toOpaque()
            _ = AudioObjectRemovePropertyListener(id, &dsAddr, Self.halPropertyListener, clientData)
            watchedOutputDeviceID = nil
        }
    }

    private func installConfigObserver(for eng: AVAudioEngine, generation: UInt64) {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        installConfigObserverAlreadyLocked(for: eng, generation: generation)
    }

    private func installConfigObserverAlreadyLocked(for eng: AVAudioEngine, generation: UInt64) {
        removeConfigObserverAlreadyLocked()
        guard lifecycle.withLock({ $0.running && $0.generation == generation }) else { return }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRouteChange(expectedGeneration: generation, source: .configChange)
        }
    }

    private func removeConfigObserver() {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        removeConfigObserverAlreadyLocked()
    }

    private func removeConfigObserverAlreadyLocked() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
    }

    private func removeListenersLocked() {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        removeListenersAlreadyLocked()
    }

    private func removeListenersAlreadyLocked() {
        if defaultOutputListenerInstalled {
            var defaultOutAddr = Self.defaultOutputAddress
            let clientData = Unmanaged.passUnretained(self).toOpaque()
            _ = AudioObjectRemovePropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultOutAddr,
                Self.halPropertyListener,
                clientData
            )
            defaultOutputListenerInstalled = false
        }
        removeDataSourceListenerAlreadyLocked()
        removeConfigObserverAlreadyLocked()
    }

    /// Schedules a debounced route/configuration re-evaluation for `expectedGeneration`.
    /// Safe to call from any thread; cancelled immediately by `stop()` or a newer event.
    func scheduleRouteChange(expectedGeneration: UInt64, source: RouteChangeSource = .routeChange) {
        let debounceMs = routeChangeDebounceMs
        let effectiveSource: RouteChangeSource? = lifecycle.withLock { s in
            guard s.running, s.generation == expectedGeneration else { return nil }
            // Never downgrade a pending HAL route change into a config change during coalescing.
            let merged: RouteChangeSource = (s.pendingRouteWork != nil && s.pendingRouteSource == .routeChange) ? .routeChange : source
            return merged
        }
        guard let effectiveSource else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.performRouteRestart(expectedGeneration: expectedGeneration, source: effectiveSource)
        }
        let scheduled = lifecycle.withLock { s -> Bool in
            guard s.running, s.generation == expectedGeneration else { return false }
            s.pendingRouteWork?.cancel()
            s.pendingRouteWork = work
            s.pendingRouteSource = effectiveSource
            return true
        }
        guard scheduled else { return }
        engineQueue.asyncAfter(deadline: .now() + .milliseconds(debounceMs), execute: work)
    }

    func performRouteRestart(expectedGeneration: UInt64, source: RouteChangeSource = .routeChange) {
        let now = monotonicNow()
        let currentOutputID = currentOutputIDProvider()

        struct RestartSnapshot {
            let enabled: Bool
            let predicate: () -> Bool
            let oldVP: Bool
            let deviceID: UInt32?
            let lastOutputDeviceID: AudioDeviceID?
            let vpCircuitBroken: Bool
            let lastEngineStartAt: Double
        }

        let snapshot: RestartSnapshot? = lifecycle.withLock { s in
            s.pendingRouteWork = nil
            guard s.running, s.generation == expectedGeneration else { return nil }
            if source != .retry {
                s.routeRetryCount = 0
            }
            return RestartSnapshot(
                enabled: s.echoCancellationEnabled,
                predicate: s.shouldEnableVoiceProcessing,
                oldVP: s.voiceProcessingActive,
                deviceID: s.deviceID,
                lastOutputDeviceID: s.lastOutputDeviceID,
                vpCircuitBroken: s.vpCircuitBroken,
                lastEngineStartAt: s.lastEngineStartAt
            )
        }
        guard let snapshot else { return }

        let outputDeviceChanged = (currentOutputID != snapshot.lastOutputDeviceID)
        var vpCircuitBroken = snapshot.vpCircuitBroken

        if outputDeviceChanged {
            // Output device changed: reset VP circuit breaker and rapid config-restart counters.
            vpCircuitBroken = false
            lifecycle.withLock { s in
                guard s.running, s.generation == expectedGeneration else { return }
                s.vpCircuitBroken = false
                s.rapidVPConfigRestartTimes.removeAll()
                s.rapidNonVPConfigRestartTimes.removeAll()
            }
        } else if now - snapshot.lastEngineStartAt > configCircuitBreakerWindowSeconds {
            // Engine ran stably past the window: reset rapid restart counters.
            lifecycle.withLock { s in
                guard s.running, s.generation == expectedGeneration else { return }
                s.rapidVPConfigRestartTimes.removeAll()
                s.rapidNonVPConfigRestartTimes.removeAll()
            }
        }

        var wantVP = resolvedWantVP(
            enabled: snapshot.enabled,
            predicate: snapshot.predicate,
            customDeviceID: snapshot.deviceID,
            vpCircuitBroken: vpCircuitBroken
        )

        let stillValid: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.lifecycle.withLock { $0.running && $0.generation == expectedGeneration }
        }
        guard stillValid() else { return }

        if engineRestartHandler == nil {
            // Re-bind DataSource listener whenever the default output device ID changed.
            rebindDataSourceListener(generation: expectedGeneration)
        }

        let engineRunning = isEngineRunningCheck?() ?? engine.isRunning
        // M1: Also restart when switching between two speaker devices with VP enabled so
        // VPIO re-binds its AEC reference to the newly active speakers.
        let needRestart = (wantVP != snapshot.oldVP) || !engineRunning || (wantVP && outputDeviceChanged)
        guard needRestart else {
            lifecycle.withLock { s in
                guard s.running, s.generation == expectedGeneration else { return }
                s.lastOutputDeviceID = currentOutputID
            }
            return
        }

        // H3: Circuit breaker for rapid consecutive AVAudioEngineConfigurationChange restarts.
        if source == .configChange && !outputDeviceChanged {
            let window = configCircuitBreakerWindowSeconds
            let initialWantVP = wantVP
            let breaker: (vpTripped: Bool, nonVPTripped: Bool) = lifecycle.withLock { s in
                guard s.running, s.generation == expectedGeneration else { return (false, false) }
                if initialWantVP {
                    s.rapidVPConfigRestartTimes = s.rapidVPConfigRestartTimes.filter { now - $0 <= window }
                    s.rapidVPConfigRestartTimes.append(now)
                    if s.rapidVPConfigRestartTimes.count >= 2 {
                        s.vpCircuitBroken = true
                        s.rapidVPConfigRestartTimes.removeAll()
                        return (true, false)
                    }
                    return (false, false)
                } else {
                    s.rapidNonVPConfigRestartTimes = s.rapidNonVPConfigRestartTimes.filter { now - $0 <= window }
                    s.rapidNonVPConfigRestartTimes.append(now)
                    return (false, s.rapidNonVPConfigRestartTimes.count > 3)
                }
            }
            if breaker.vpTripped {
                vpCircuitBroken = true
                wantVP = false
            }
            if breaker.nonVPTripped {
                let err = NSError(
                    domain: "Freefall.MicStreamer",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Audio engine configuration changed repeatedly"]
                )
                failRouteFatallyLocked(error: err, expectedGeneration: expectedGeneration)
                return
            }
        }

        // Test seam path (exercises debounce, generation guard, M1, H1, H3, C2 without hardware).
        if let handler = engineRestartHandler {
            guard let outcome = handler(wantVP, stillValid) else { return }
            if !outcome.ok {
                let err = NSError(
                    domain: "Freefall.MicStreamer",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Simulated route restart failure"]
                )
                handleRouteRestartFailureLocked(error: err, expectedGeneration: expectedGeneration)
                return
            }
            let committed = lifecycle.withLock { s -> Bool in
                guard s.running, s.generation == expectedGeneration else { return false }
                s.voiceProcessingActive = outcome.vpActive
                s.lastOutputDeviceID = currentOutputID
                s.lastEngineStartAt = monotonicNow()
                s.routeRetryCount = 0
                return true
            }
            if committed && outcome.vpActive != snapshot.oldVP {
                notifyVoiceProcessingChangedAsync(outcome.vpActive)
            }
            return
        }

        // Seamlessly swap engine while preserving `pipeline.chunker`.
        removeConfigObserver()
        let oldEngine = self.engine
        emitQueue.sync { pipeline.tapAccept = false }
        if tapInstalled {
            oldEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        silentDownlinkPlayer?.stop()
        silentDownlinkPlayer = nil
        if oldEngine.isRunning {
            oldEngine.stop()
        }

        guard stillValid() else { return }

        do {
            let ((newEngine, newPlayer), vpActive) = try Self.startWithFailSoftFallback(wantVP: wantVP) { useVP in
                try startFreshEngine(wantVP: useVP, deviceID: snapshot.deviceID, checkStillValid: stillValid)
            }
            let committed = lifecycle.withLock { s -> Bool in
                guard s.running, s.generation == expectedGeneration else { return false }
                s.voiceProcessingActive = vpActive
                s.lastOutputDeviceID = currentOutputID
                s.lastEngineStartAt = monotonicNow()
                s.routeRetryCount = 0
                return true
            }
            if committed {
                self.engine = newEngine
                self.silentDownlinkPlayer = newPlayer
                self.tapInstalled = true
                installConfigObserver(for: newEngine, generation: expectedGeneration)
                if vpActive != snapshot.oldVP {
                    notifyVoiceProcessingChangedAsync(vpActive)
                }
            } else {
                // `stop()` raced right after `eng.start()` — tear down immediately.
                emitQueue.sync { pipeline.tapAccept = false }
                newEngine.inputNode.removeTap(onBus: 0)
                newPlayer?.stop()
                newEngine.stop()
            }
        } catch is CancellationError {
            return
        } catch {
            handleRouteRestartFailureLocked(error: error, expectedGeneration: expectedGeneration)
        }
    }

    private func handleRouteRestartFailureLocked(error: Error, expectedGeneration: UInt64) {
        let retryDelayMs: Int? = lifecycle.withLock { s in
            guard s.running, s.generation == expectedGeneration else { return nil }
            guard s.routeRetryCount < routeRetryDelaysMs.count else { return nil }
            let delay = routeRetryDelaysMs[s.routeRetryCount]
            s.routeRetryCount += 1
            return delay
        }
        if let delayMs = retryDelayMs {
            let work = DispatchWorkItem { [weak self] in
                self?.performRouteRestart(expectedGeneration: expectedGeneration, source: .retry)
            }
            let scheduled = lifecycle.withLock { s -> Bool in
                guard s.running, s.generation == expectedGeneration else { return false }
                s.pendingRouteWork?.cancel()
                s.pendingRouteWork = work
                s.pendingRouteSource = .retry
                return true
            }
            if scheduled {
                engineQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
            }
            return
        }
        failRouteFatallyLocked(error: error, expectedGeneration: expectedGeneration)
    }

    private func failRouteFatallyLocked(error: Error, expectedGeneration: UInt64) {
        let transition: (didFail: Bool, prevVP: Bool) = lifecycle.withLock { s in
            guard s.running, s.generation == expectedGeneration else { return (false, false) }
            let prevVP = s.voiceProcessingActive
            s.running = false
            s.generation &+= 1
            s.voiceProcessingActive = false
            s.pendingRouteWork?.cancel()
            s.pendingRouteWork = nil
            s.lastOutputDeviceID = nil
            s.vpCircuitBroken = false
            s.rapidVPConfigRestartTimes.removeAll()
            s.rapidNonVPConfigRestartTimes.removeAll()
            s.routeRetryCount = 0
            return (true, prevVP)
        }
        guard transition.didFail else { return }
        teardownEngineLocked()
        if transition.prevVP {
            notifyVoiceProcessingChangedAsync(false)
        }
        notifyFatalRouteErrorAsync(error)
    }

    // MARK: - Testing Helpers

    /// Simulates a running streamer state without opening audio hardware.
    func simulateRunningForTesting(vpActive: Bool, outputDeviceID: AudioDeviceID? = nil) -> UInt64 {
        let now = monotonicNow()
        let resolvedOutputID = outputDeviceID ?? currentOutputIDProvider()
        return lifecycle.withLock { s in
            s.generation &+= 1
            s.running = true
            s.voiceProcessingActive = vpActive
            s.lastOutputDeviceID = resolvedOutputID
            s.lastEngineStartAt = now
            s.vpCircuitBroken = false
            s.rapidVPConfigRestartTimes.removeAll()
            s.rapidNonVPConfigRestartTimes.removeAll()
            s.routeRetryCount = 0
            return s.generation
        }
    }

    var hasPendingRouteWorkForTesting: Bool {
        lifecycle.withLock { $0.pendingRouteWork != nil }
    }

    var vpCircuitBrokenForTesting: Bool {
        lifecycle.withLock { $0.vpCircuitBroken }
    }

    func flushEngineQueueForTesting() {
        engineQueue.sync {}
        callbackQueue.sync {}
    }

    /// Testable synchronous gate+flush used by `stop()`.
    func stopTapAndFlush() {
        emitQueue.sync {
            pipeline.tapAccept = false
            let tail = pipeline.chunker.flush()
            if let tail {
                let cb = callbacks.withLock { $0.onChunk }
                cb?(tail)
            }
        }
    }

    /// Testable gate enabler (allows unit tests to exercise `handleTap` without hardware).
    func setTapAcceptForTesting(_ accept: Bool) {
        emitQueue.sync { pipeline.tapAccept = accept }
    }

    func handleTap(_ buf: AVAudioPCMBuffer) {
        emitQueue.sync {
            guard pipeline.tapAccept else { return }
            if pipeline.converter?.inputFormat != buf.format {
                pipeline.converter = PCMConverter(from: buf.format)
            }
            guard let samples = pipeline.converter?.convert(buf), !samples.isEmpty else { return }
            let level = AudioLevel.level(samples)
            let chunks = pipeline.chunker.push(samples)
            let (levelCB, chunkCB) = callbacks.withLock { ($0.onLevel, $0.onChunk) }
            levelCB?(level)
            for c in chunks { chunkCB?(c) }
        }
    }

    /// Public so tests can feed generated buffers without a microphone.
    public func handle(_ buf: AVAudioPCMBuffer) {
        emitQueue.sync {
            if pipeline.converter?.inputFormat != buf.format {
                pipeline.converter = PCMConverter(from: buf.format)
            }
            guard let samples = pipeline.converter?.convert(buf), !samples.isEmpty else { return }
            let level = AudioLevel.level(samples)
            let chunks = pipeline.chunker.push(samples)
            let (levelCB, chunkCB) = callbacks.withLock { ($0.onLevel, $0.onChunk) }
            levelCB?(level)
            for c in chunks { chunkCB?(c) }
        }
    }
}
