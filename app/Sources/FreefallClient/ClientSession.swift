import AppKit
import Foundation
import FreefallCore
import os

public struct SessionConfig {
    public var brainURL = URL(string: Freefall.defaultBrainURL)!
    /// Background (acting, pointer untouched) by default; Dry-run on request.
    public var mode: InputMode = .background
    public var driveConsent = false
    public var targetApp: String?
    /// `screen` (default): stream the whole display. `app`: Private mode.
    public var captureMode: CaptureMode = .defaultMode
    /// Ask before sending, deleting, paying or entering credentials. Off: never ask.
    public var confirmations = true
    /// How long the confirmation pill waits before answering no. The brain's
    /// countdown is a backstop (it keeps the request open longer); Settings
    /// picks this shorter one. 10 matches the old hard cap.
    public var confirmCountdown: Double = 10
    public var capture = CaptureOptions()
    /// Private mode with a target app: frames, element tables, AX answers and
    /// the reported frontmost app stay limited to that app.
    public var isPrivate: Bool { captureMode.guardsFrames(targetApp: targetApp) }
    public var captureEnabled = true
    /// Without an overlay (freefall-client), confirmations are answered by this policy.
    public var autoConfirm: Bool? = nil
    public var staleMs: Double = 1500
    /// The companion flies to each pointer or element action. It flies
    /// alongside the action: the action never waits for it to land.
    public var flyToTargets = true
    /// Stop a running command when the user touches the mouse or keyboard.
    /// nil = by mode: on for drive and dry-run, off for background (the user
    /// keeps working while Freefall acts inside another app; Esc twice still
    /// stops everything).
    public var interruptOnUserInput: Bool? = nil
    /// Guide never acts, so the user's own clicks (following the pointer)
    /// never stop it.
    public var interruptsOnInput: Bool { interruptOnUserInput ?? (mode != .background && mode != .guide) }
    /// How much pointer motion counts as a takeover (Settings > Safety).
    /// Applies in Drive and Dry-run; Background keeps Standard.
    public var pointerTolerance: PointerTolerance = .standard
    public var takeoverTolerance: PointerTolerance { pointerTolerance.effective(for: mode) }
    /// Live mode: play the agent's voice (brain -> client PCM). Off for freefall-client.
    public var speakLive = false
    /// Spoken `say` lines (Settings > Voice). nil = silent (freefall-client default).
    public var speech: SpeechSettings?
    /// The OpenAI key for the optional cloud voice, read only when it is picked.
    public var speechKey: () -> String? = { nil }
    /// The Gemini key for the optional Gemini TTS voice, read only when it is picked.
    public var geminiSpeechKey: () -> String? = { nil }
    /// Speak a concise summary when a task completes and no `say` line was spoken during it.
    public var speakTaskDone = false
    /// Fired when local TTS or Live voice playback starts (`true`) or stops (`false`), for echo suppression.
    public var onSpeakingChanged: ((Bool) -> Void)? = nil
    /// Source-tagged variant of `onSpeakingChanged` (`.speech` vs `.liveVoice`) for multi-source echo suppression.
    public var onSpeakingSourceChanged: ((EchoSource, Bool) -> Void)? = nil
    /// Include running app visibility and loopback CDP tab hosts in `client.state` (omitted in Private mode).
    public var osAwareness = true
    /// Install the listen-only takeover tap. Drive always installs it; only
    /// the app's `--self-test` (a dry run) turns it off, so the test never
    /// asks for Input Monitoring.
    public var inputTap = true
    /// With capture off: send a plain gray frame twice a second instead of
    /// the screen. Only the app's `--self-test` uses it, with the scripted
    /// Demo model (which never looks at the frame), so the test proves the
    /// brain and the session without recording anything.
    public var blankFrames = false
    /// The model sees its own drawings in the frames (Settings > Drawings,
    /// on by default). Full-screen capture only: Private mode frames never
    /// hold the drawing layer.
    public var drawingsVisible = true
    /// Full invisible Chrome CDP worker (captures, reads DOM & drives a pinned Chrome tab via CDP).
    public var cdpWorker = false
    /// Optional tab ID / URL / title hint for pinning the initial CDP tab.
    public var cdpTab: String? = nil
    /// Hold background approval requests until the user explicitly responds (no auto-deny countdown).
    public var persistentApprovals = false
    /// Allow background tasks to queue behind an active background task.
    public var jobQueueEnabled = false
    /// Keep ScreenCaptureKit released while idle in full-screen mode (prevents
    /// macOS DRM blackouts on Prime Video / Netflix / Apple TV+ while idle),
    /// spinning up capture on demand when woken, running a task, or entering Live.
    public var onDemandCapture = false
    public init() {}
}

/// Where Guide showed something, in global points (for logs and tests).
public struct GuideMark: Equatable, Sendable {
    public var kind: String  // point | clear | a draw shape (box, circle, arrow, step, answer...)
    public var point: CGPoint?
    public var rect: CGRect?
    public var label: String?
    public init(kind: String, point: CGPoint? = nil, rect: CGRect? = nil, label: String? = nil) {
        self.kind = kind
        self.point = point
        self.rect = rect
        self.label = label
    }
}

/// What the UI (or freefall-client) hears about. All callbacks run on the main queue.
public struct SessionEvents {
    public var log: (String) -> Void = { _ in }
    public var connected: (SessionCreated) -> Void = { _ in }
    public var disconnected: (String) -> Void = { _ in }
    public var label: (LabelUpdated) -> Void = { _ in }
    public var task: (TaskUpdated) -> Void = { _ in }
    public var clock: (ClockReport) -> Void = { _ in }
    public var say: (String) -> Void = { _ in }
    public var error: (ErrorEvent) -> Void = { _ in }
    public var commandDone: (WireCommand, ExecOutcome) -> Void = { _, _ in }
    public var safety: (SafetyEvent, Bool) -> Void = { _, _ in }  // (event, finished)
    public var frame: (CapturedFrame) -> Void = { _ in }
    public var liveState: (LiveState) -> Void = { _ in }
    public var liveTranscript: (LiveTranscript) -> Void = { _ in }
    public var liveActivity: (LiveActivity) -> Void = { _ in }
    public var axQuery: (AXQuery, Int, Double) -> Void = { _, _, _ in }  // (query, elements, ms)
    /// A point or ink line was shown on the overlay.
    public var guide: (GuideMark) -> Void = { _ in }
    /// A confirmation / approval request arrived from the brain.
    public var confirm: (ConfirmRequest) -> Void = { _ in }
    /// Fired whenever an approval request is presented (for persistent approval UI & notifications).
    public var confirmRequested: (ConfirmRequest) -> Void = { _ in }
    /// Fired once when an approval request is resolved (approved or rejected) from any surface.
    public var confirmResolved: (String, Bool) -> Void = { _, _ in }
    public init() {}
}

/// The client half of PROTOCOL.md: streams frames up, runs commands down,
/// acknowledges every line, NACKs on user input, releases held input on stop.
public final class ClientSession {
    public let config: SessionConfig
    /// Pill timeout, copied from `config` so Settings can change it on the
    /// session that is already open.
    public var confirmCountdown: Double
    /// Live voice playback, copied from `config` so turning spoken replies off
    /// in Settings silences the session that is already open.
    public var speakLive: Bool { didSet { if oldValue, !speakLive { voice.stop() } } }
    /// Speak concise task-done summaries when no `say` line was spoken during the task.
    public var speakTaskDone: Bool
    public var events = SessionEvents()
    public let clock = SessionClock()
    public let executor: Executor
    public let connection: BrainConnection
    public let overlay: OverlayController?
    private let sessionIDLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    public private(set) var sessionID: String? {
        get { sessionIDLock.withLock { $0 } }
        set { sessionIDLock.withLock { $0 = newValue } }
    }
    public private(set) var busy = false
    public private(set) var stopped = false
    private var planning = false
    private var takeoverPending = false
    var acceptsTakeover: Bool {
        config.interruptsOnInput && !takeoverPending && !stopped &&
            (planning || busy || !executor.held.isEmpty)
    }
    var capturer: FrameProducer?
    /// Active invisible Chrome CDP worker, when `config.cdpWorker` is enabled in background mode and a verified Chromium owns the CDP port.
    public var cdpWorker: CDPWorker? {
        didSet {
            executor.cdpWorker = (config.mode == .background) ? cdpWorker : nil
            simulation.cdpWorker = cdpWorker
        }
    }
    private var cdpCapturer: CDPCapturer? { capturer as? CDPCapturer }
    private var activeConfirmID: String?
    private var hasActiveConfirm: Bool {
        activeConfirmID != nil || overlay?.model.confirm != nil
    }
    private var taskStates: [String: String] = [:]
    var tap: UserInputTap?
    var history: FrameHistory
    var frames: [UInt32: Mapping] = [:]
    var latest: Mapping?
    /// Runs dry-run commands. Internal so tests can read what it recorded.
    let simulation = Executor(mode: .dryRun)
    /// Changes on every stop. A command checks it on the executor queue right
    /// before it runs, and `halt` changes it before it waits on that queue,
    /// so a command still queued when the user stops never posts input.
    private let generationLock = OSAllocatedUnfairLock<UUID>(initialState: UUID())
    private var generation: UUID {
        get { generationLock.withLock { $0 } }
        set { generationLock.withLock { $0 = newValue } }
    }
    /// Thread-safe mirror of the bound capture PID for `OSContextMonitor` and `Executor`.
    private let boundPIDLock = OSAllocatedUnfairLock<pid_t?>(initialState: nil)

    func currentBoundPID() -> pid_t? {
        boundPIDLock.withLock { $0 }
    }

    private func updateBoundPID(_ pid: pid_t?) {
        boundPIDLock.withLock { $0 = pid }
    }

    func backend(for command: WireCommand) -> Executor? {
        guard !stopped else { return nil }
        if command.mode == InputMode.dryRun.rawValue { return simulation }
        guard command.mode == config.mode.rawValue,
              config.mode != .drive || config.driveConsent else { return nil }
        return executor
    }

    var queue: [WireCommand] = []
    var inFlight: WireCommand?
    let work = DispatchQueue(label: "freefall.exec")
    let axWork = DispatchQueue(label: "freefall.ax.query", qos: .userInitiated)
    let axRefreshWork = DispatchQueue(label: "freefall.ax.refresh", qos: .utility)
    public private(set) var live: LiveState?
    lazy var voice = VoicePlayer()
    var lastState: ClientState?
    var lastFocus: (role: String, title: String, context: String)?
    var lastFocusAfter: String?  // the last command run when `lastFocus` was read
    var lastRanCmd: String?  // cmd_id of the last command this client finished
    var readingFocus = false
    var pendingStatePublish = false
    var stateTimer: Timer?

    /// Speaks `say` lines; nil = silent. Replaceable (tests use a fake).
    public var speaker: SpeechEngine?
    /// OS situational awareness monitor (`running_apps` + `cdp_tabs`), strict Private-mode isolation.
    public let osContext = OSContextMonitor()
    /// Whether `say` already spoke during the current task (suppresses duplicate `done` summary).
    private var saidInCurrentTask = false
    private var activeTaskID: String?
    /// Air-gapped client-side latch authorizing a single explicit cross-app `open`/`media`
    /// command within 8 s of direct user text/voice input (including Always-Listening speech).
    public static let userExplicitTTL: Double = 8.0
    private struct UserExplicitLatch: Sendable {
        var pendingAt: Double?
        var voiceListenActive = false
        var lastLocalVoiceSpeechAt: Double?
    }
    private let userExplicitLock = OSAllocatedUnfairLock(initialState: UserExplicitLatch())

    /// For a drawing at a point: the window under it (the drawing follows it)
    /// and the password fields of the app to check (frames only). Tests
    /// replace it so they never read the real screen.
    public var drawLookup: (_ at: CGPoint, _ pid: pid_t?, _ window: Bool) -> (window: (id: UInt32, origin: CGPoint, pid: pid_t)?, fields: [CGRect]) = { p, pid, window in
        let win = window ? DrawOverlayController.window(at: p) : nil
        let owner = pid ?? win?.pid
        return (win, owner.map { SecureFields.rects(pid: $0) } ?? [])
    }

    public init(config: SessionConfig, overlay: OverlayController? = nil) {
        self.config = config
        confirmCountdown = config.confirmCountdown
        speakLive = config.speakLive
        speakTaskDone = config.speakTaskDone
        self.overlay = overlay
        executor = Executor(mode: config.mode, targetApp: config.targetApp, clock: clock)
        executor.cdp = (config.mode == .background) ? CDPBridge.shared : nil
        executor.restrictClicksToTarget = config.captureMode.restrictsClicks(targetApp: config.targetApp)
        simulation.targetApp = config.targetApp  // element commands check the target even in dry-run
        connection = BrainConnection(url: config.brainURL)
        history = FrameHistory(staleMs: config.staleMs)
        let browser: () -> URL? = { [weak self] in
            guard let self, let target = self.config.targetApp else { return nil }
            let bound = self.capturer?.bound
            guard !self.config.isPrivate || bound != nil,
                  let bundle = AXSearch.app(target: target, bound: bound)?.bundleURL?.standardizedFileURL else { return nil }
            // Only an app registered for both web schemes, never an arbitrary URL handler.
            for scheme in ["https", "http"] {
                guard let sample = URL(string: "\(scheme)://example.com"),
                      NSWorkspace.shared.urlsForApplications(toOpen: sample).contains(where: { $0.standardizedFileURL == bundle })
                else { return nil }
            }
            return bundle
        }
        executor.targetBrowser = browser
        simulation.targetBrowser = browser
        executor.boundTargetPID = { [weak self] in self?.currentBoundPID() }
        simulation.boundTargetPID = { [weak self] in self?.currentBoundPID() }
        if config.cdpWorker && config.mode == .background {
            let port = CDPBridge.configuredPort()
            if let pid = Self.resolveCDPOwnerPID(targetApp: config.targetApp, port: port) {
                let worker = CDPWorker(ownerPID: pid, port: port, clock: clock)
                self.cdpWorker = worker
                executor.cdpWorker = worker
                simulation.cdpWorker = worker
            }
        }
        if let s = config.speech { setSpeech(s, key: config.speechKey, geminiKey: config.geminiSpeechKey) }
    }

    /// Resolve the Chromium PID owning the loopback CDP listening socket on `port`.
    /// Checks ALL running instances matching `targetApp` (so personal Chrome never shadows
    /// dedicated Freefall Chrome), falling back to `ChromeLauncher.findRunningPID(port:)`
    /// when `targetApp` is nil or names a Chromium browser.
    static func resolveCDPOwnerPID(targetApp: String?, port: Int) -> pid_t? {
        guard (1...65535).contains(port) else { return nil }
        guard let raw = targetApp?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ChromeLauncher.findRunningPID(port: port)
        }
        if let explicitPID = Int32(raw) {
            return CDPBridge.processOwnsListeningPort(pid: explicitPID, port: port) ? explicitPID : nil
        }
        let q = raw.lowercased()
        let matching = NSWorkspace.shared.runningApplications.filter { app in
            app.bundleIdentifier?.lowercased() == q
                || app.localizedName?.lowercased() == q
                || app.executableURL?.lastPathComponent.lowercased() == q
        }
        for app in matching {
            let pid = app.processIdentifier
            if pid > 0, CDPBridge.processOwnsListeningPort(pid: pid, port: port) {
                return pid
            }
        }
        let chromiumNames = ["google chrome", "chrome", "chromium", "brave", "microsoft edge", "edge", "arc", "vivaldi", "opera", "dia", "comet", "sigmaos"]
        let isChromiumTarget = AXNode.isChromiumBundle(raw)
            || matching.contains(where: { AXNode.isChromiumBundle($0.bundleIdentifier) })
            || chromiumNames.contains(where: { q == $0 || q.contains($0) })
        if isChromiumTarget {
            return ChromeLauncher.findRunningPID(port: port)
        }
        return nil
    }

    /// Swap the voice (Settings > Voice changed): stops the old one first.
    public func setSpeech(_ settings: SpeechSettings?, key: () -> String?, geminiKey: (() -> String?)? = nil) {
        speaker?.stop()
        let gKey = geminiKey ?? config.geminiSpeechKey
        speaker = settings.flatMap { Speech.make($0, openAIKey: key, geminiKey: gKey) }
        let onChange = config.onSpeakingChanged
        let onSource = config.onSpeakingSourceChanged
        if onChange != nil || onSource != nil {
            speaker?.onSpeakingChanged = { speaking in
                onSource?(.speech, speaking)
                onChange?(speaking)
            }
        }
        if let cloud = speaker as? OpenAISpeech {
            cloud.onError = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        }
        if let gemini = speaker as? GeminiSpeech {
            gemini.onError = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        }
    }

    /// Silence now (talk shortcut, Esc). Queued lines are dropped too.
    public func stopSpeaking() { speaker?.stop() }

    /// One Esc: stop talking, dismiss Reply Card (even if pinned), and wipe the drawings (the brain hears it).
    /// Esc twice still stops everything.
    func escapePressed() {
        stopSpeaking()
        overlay?.model.clearInk()
        overlay?.replyCard.dismiss()
        overlay?.drawing.store.clear(byUser: true)
    }

    /// What this client tells the brain it can do.
    var capabilities: [String] {
        var c = Freefall.capabilities
        if overlay != nil {
            c.append("draw")
            if config.drawingsVisible && config.captureMode == .screen && !config.isPrivate { c.append("draw.visible") }
        }
        if cdpWorker != nil {
            c.append("read_page")
        }
        if config.persistentApprovals && overlay != nil {
            c.append("confirm.persistent")
        }
        if config.jobQueueEnabled {
            c.append("job.queue")
        }
        if usesOnDemandCapture {
            c.append("capture.on_demand")
        }
        return c
    }

    // MARK: - Lifecycle

    public func start() {
        KeyboardLayout.shared.warmUp()
        connection.onOpen = { [weak self] in self?.opened() }
        connection.onEvent = { [weak self] in self?.handle($0) }
        connection.onMedia = { [weak self] m in
            guard let self, m.kind == .voice, self.speakLive, !self.stopped else { return }
            self.voice.play(m.payload)
        }
        connection.onClose = { [weak self] why in
            self?.clearActiveConfirm(approved: false)
            self?.events.disconnected(why)
            self?.close()
        }
        // Connect only after the takeover tap is installed in drive mode.
        if config.inputTap || config.mode == .drive {
            let t = UserInputTap(clock: clock)
            t.tolerance = config.takeoverTolerance
            t.agentBusy = { [weak self] in self?.acceptsTakeover ?? false }
            t.onDecision = { [weak self] d, _ in
                DispatchQueue.main.async { self?.userInput(d) }
            }
            t.onEscape = { [weak self] in
                DispatchQueue.main.async { self?.escapePressed() }
            }
            if !t.start() {
                if config.mode == .drive {
                    events.disconnected("Drive requires Input Monitoring")
                    return
                }
                events.log("input tap unavailable; user takeover detection is off")
            }
            tap = t
        } else {
            events.log("input tap off for this session")
        }
        connection.connect()
        let onChange = config.onSpeakingChanged
        let onSource = config.onSpeakingSourceChanged
        if onChange != nil || onSource != nil {
            voice.onSpeakingChanged = { speaking in
                onSource?(.liveVoice, speaking)
                onChange?(speaking)
            }
        }
        overlay?.model.onStop = { [weak self] in self?.userStop() }
        overlay?.model.onConfirm = { [weak self] id, ok in
            self?.replyConfirm(id: id, approved: ok)
        }
        onMain { [weak self] in
            guard let self, let notch = self.overlay?.notch.model else { return }
            notch.onApprove = { [weak self] in
                guard let self else { return }
                if let id = self.activeConfirmID ?? self.overlay?.model.confirm?.id {
                    self.replyConfirm(id: id, approved: true)
                }
            }
            notch.onReject = { [weak self] in
                guard let self else { return }
                if let id = self.activeConfirmID ?? self.overlay?.model.confirm?.id {
                    self.replyConfirm(id: id, approved: false)
                }
            }
            notch.onStop = { [weak self] in self?.userStop() }
        }
        overlay?.drawing.store.onEvent = { [weak self] e in
            guard let self, !self.stopped else { return }
            self.send(EventType.drawEvent, e)
        }
        installCrashRelease()
    }

    private func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    public func close() {
        stopped = true
        connection.onEvent = nil
        connection.onOpen = nil
        connection.onClose = nil
        halt(nack: nil)
        speaker?.stop()
        voice.stop()
        clearActiveConfirm(approved: false)
        if overlay?.model.state == .waiting {
            overlay?.model.set(state: .idle)
        }
        taskStates.removeAll()
        onMain { [weak self] in
            self?.overlay?.notch.model.queuedCount = 0
        }
        osContext.stop()
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        capturing = true  // no more retries
        capturer?.stop()
        updateBoundPID(nil)
        cdpWorker?.detach()
        tap?.stop()
        stateTimer?.invalidate()
        blankTimer?.invalidate()
        idleCaptureReleaseWork?.cancel()
        idleCaptureReleaseWork = nil
        wakeArmExpiryWork?.cancel()
        wakeArmExpiryWork = nil
        elementsThrottleWork?.cancel()
        elementsThrottleWork = nil
        postActionStateWork?.cancel()
        postActionStateWork = nil
        pendingStatePublish = false
        pendingElements = nil
        webAXRetryWork?.cancel()
        webAXRetryWork = nil
        connection.close()
    }

    func opened() {
        let displays = Displays.all().map(Displays.info)
        let create = SessionCreate(displays: displays, mode: config.mode, inputBackend: executor.inputBackend, targetApp: config.targetApp,
                                   capture: config.captureMode, confirmations: config.confirmations, capabilities: capabilities,
                                   osAwareness: config.osAwareness)
        var data = (try? JSONValue.from(create)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.sessionCreate, ts: clock.now(), data: data))
        events.log("connected to brain, mode \(config.mode.rawValue)")
        if config.osAwareness && !(config.captureMode == .app && config.targetApp == nil) {
            osContext.isPrivateMode = (config.captureMode == .app)
            osContext.boundPIDProvider = { [weak self] in
                guard let self, self.config.isPrivate else { return nil }
                return self.currentBoundPID()
            }
            osContext.onChange = { [weak self] in
                self?.publishState()
            }
            osContext.start()
        }
        if config.captureEnabled {
            if !usesOnDemandCapture {
                startCapture()
            } else {
                events.log("capture: on-demand idle (DRM-safe until woken)")
            }
        } else if config.blankFrames {
            startBlankFrames()
        }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.publishState() }
    }

    private var idleCaptureReleaseWork: DispatchWorkItem?
    private var wakeArmExpiryWork: DispatchWorkItem?
    private var wakeArmed = false
    private let lastFrameSeqLock = OSAllocatedUnfairLock<UInt32>(initialState: 0)
    static let idleCaptureReleaseDelay: TimeInterval = 5.0
    /// Test hooks (nil in production).
    var isConnectionOpenOverride: (() -> Bool)?
    var idleCaptureReleaseDelayOverride: TimeInterval?
    var makeScreenCapturer: ((CaptureOptions, SessionClock, UInt32, @escaping (CapturedFrame) -> Void) -> FrameProducer)?

    private var isConnectedForCapture: Bool {
        isConnectionOpenOverride?() ?? connection.isOpen
    }

    var usesOnDemandCapture: Bool {
        config.onDemandCapture && config.captureEnabled && config.captureMode == .screen && cdpWorker == nil
    }

    /// Spin up ScreenCaptureKit immediately when a wake phrase, task, PTT, or Live session starts.
    func ensureCaptureActive() {
        idleCaptureReleaseWork?.cancel()
        idleCaptureReleaseWork = nil
        guard usesOnDemandCapture, !stopped, isConnectedForCapture else { return }
        if let existing = capturer {
            if capturing && !existing.isStopped { return }
            existing.stop()
            capturer = nil
            updateBoundPID(nil)
        }
        capturing = false
        events.log("capture: starting on demand")
        startCapture()
    }

    /// Release ScreenCaptureKit immediately (e.g. when the user hits Stop / Esc×2).
    private func releaseCaptureNow(reason: String) {
        idleCaptureReleaseWork?.cancel()
        idleCaptureReleaseWork = nil
        wakeArmExpiryWork?.cancel()
        wakeArmExpiryWork = nil
        wakeArmed = false
        guard usesOnDemandCapture, let active = capturer else { return }
        active.stop()
        capturer = nil
        capturing = false
        updateBoundPID(nil)
        events.log("capture: released (\(reason))")
    }

    /// Release ScreenCaptureKit after a short quiet period so macOS DRM video
    /// (Prime Video, Netflix, Apple TV+) never blacks out while Freefall is idle.
    func scheduleIdleCaptureRelease() {
        guard usesOnDemandCapture, capturer != nil else { return }
        idleCaptureReleaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isConnectedForCapture,
                  self.live == nil, !self.busy, !self.planning, !self.wakeArmed,
                  self.activeConfirmID == nil, self.activeTaskID == nil,
                  !self.taskStates.values.contains("queued"),
                  self.capturer != nil
            else { return }
            self.capturer?.stop()
            self.capturer = nil
            self.capturing = false
            self.updateBoundPID(nil)
            self.events.log("capture: released while idle (DRM-safe)")
        }
        idleCaptureReleaseWork = work
        let delay = idleCaptureReleaseDelayOverride ?? Self.idleCaptureReleaseDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func startCapture() {
        if config.mode == .background, let worker = cdpWorker {
            let c = CDPCapturer(worker: worker, options: configCapture(), clock: clock, tabHint: config.cdpTab) { [weak self] f in
                self?.handleCapturedFrame(f)
            }
            c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
            c.onError = { [weak self] e in
                DispatchQueue.main.async {
                    self?.events.log(e)
                    if e.contains("target app exited") || e.contains("capture stopped:") {
                        self?.capturing = false
                        self?.capturer = nil
                        self?.updateBoundPID(nil)
                    }
                }
            }
            capturer = c
            capturing = true
            Task {
                do {
                    try await c.start()
                    self.updateBoundPID(c.bound?.pid ?? worker.ownerPID)
                } catch {
                    await MainActor.run {
                        self.captureStartFailed(c, error: error, permitted: true)
                    }
                }
            }
            return
        }
        let initialSeq = lastFrameSeqLock.withLock { $0 }
        if let factory = makeScreenCapturer {
            weak var ref: AnyObject?
            let c = factory(configCapture(), clock, initialSeq) { [weak self] f in
                guard let src = ref as? FrameProducer, !src.isStopped else { return }
                self?.handleCapturedFrame(f)
            }
            ref = c
            c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
            c.onError = { [weak self] e in
                DispatchQueue.main.async {
                    self?.events.log(e)
                    if e.contains("target app exited") || e.contains("capture stopped:") {
                        self?.capturing = false
                        self?.capturer = nil
                        self?.updateBoundPID(nil)
                    }
                }
            }
            capturer = c
            capturing = true
            Task {
                do {
                    try await c.start()
                    self.updateBoundPID(c.bound?.pid)
                } catch {
                    await MainActor.run {
                        self.captureStartFailed(c, error: error, permitted: ScreenCapturer.hasPermission)
                    }
                }
            }
            watchTargetApp()
            return
        }
        weak var ref: ScreenCapturer?
        let c = ScreenCapturer(options: configCapture(), clock: clock, initialSeq: initialSeq) { [weak self] f in
            guard let src = ref, !src.isStopped else { return }
            self?.handleCapturedFrame(f)
        }
        ref = c
        c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        c.onError = { [weak self] e in
            DispatchQueue.main.async {
                self?.events.log(e)
                if e.contains("target app exited") {
                    self?.capturing = false
                    self?.updateBoundPID(nil)
                }
            }
        }
        capturer = c
        capturing = true
        Task {
            do {
                try await c.start()
                self.updateBoundPID(c.bound?.pid)
            } catch {
                await MainActor.run {
                    self.captureStartFailed(c, error: error, permitted: ScreenCapturer.hasPermission)
                }
            }
        }
        watchTargetApp()
    }

    private var lastCaptureFailure: String?

    /// The socket can be healthy even when capture never produced a frame.
    /// Keep system error text and private app names out of the overlay.
    func captureStartFailed(_ source: FrameProducer, error: Error, permitted: Bool) {
        guard capturer === source, !source.isStopped else { return }
        capturing = false
        updateBoundPID(nil)
        if usesOnDemandCapture {
            source.stop()
            capturer = nil
        }
        let cause = error as NSError
        let targetApp = (source as? ScreenCapturer)?.options.targetApp ?? config.targetApp
        let message: String
        if !permitted {
            message = "Check Screen Recording permission"
        } else if cause.domain == "Freefall", cause.code == 2 {
            if source is CDPCapturer {
                message = "Freefall Chrome tab unavailable"
            } else {
                message = targetApp == nil ? "Choose an app to share" : "Show the shared app's window"
            }
        } else {
            message = "Screen capture failed. Try reconnecting."
        }
        events.log("capture failed: \(cause.domain) (\(cause.code))")
        // Launching any app can trigger a retry in Private mode.
        guard lastCaptureFailure != message else { return }
        lastCaptureFailure = message
        if !hasActiveConfirm {
            overlay?.model.showError(message)
        }
        events.error(ErrorEvent(code: "capture_start", message: message))
    }

    /// False when target-app capture refused (app not on screen yet) or the
    /// bound process exited.
    var capturing = false
    var appObservers: [NSObjectProtocol] = []

    /// Private mode: when the target app launches (or relaunches) after the
    /// session started, or the user switches Space, try capture again. Each
    /// start() binds to the new process instance (pid + start time) from scratch.
    func watchTargetApp() {
        guard config.isPrivate, appObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let retry: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.connection.isOpen, !self.capturing else { return }
                self.capturer?.stop()
                self.events.log("capture: retrying target app")
                self.startCapture()
            }
        }
        appObservers = [
            ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: retry),
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: retry),
        ]
    }

    func configCapture() -> CaptureOptions {
        var o = config.capture
        if o.targetApp == nil { o.targetApp = config.targetApp }
        o.mode = config.captureMode
        // Screen mode: the display the user is working on (the pointer's).
        if o.mode == .screen, let d = Displays.containing(Displays.pointer) { o.displayID = d.id }
        return o
    }

    // MARK: - Outgoing

    func send<T: Encodable>(_ type: String, _ payload: T) {
        guard let data = try? JSONValue.from(payload) else { return }
        connection.send(Envelope(type: type, session: sessionID, ts: clock.now(), data: data))
    }

    public func resumeInput() {
        stopped = false
        tap?.resetKillSwitch()
    }

    // MARK: - Air-gapped user-explicit latch

    func armUserExplicit() {
        let now = clock.now()
        userExplicitLock.withLock { $0.pendingAt = now }
    }

    func clearUserExplicit() {
        userExplicitLock.withLock {
            $0.pendingAt = nil
            $0.lastLocalVoiceSpeechAt = nil
        }
    }

    /// Record real non-echo local microphone speech while Always Listening (`voice.listen`) is active.
    public func noteLocalVoiceSpeech() {
        let now = clock.now()
        userExplicitLock.withLock { s in
            guard s.voiceListenActive else { return }
            s.lastLocalVoiceSpeechAt = now
        }
    }

    func consumeUserExplicit() -> Bool {
        let now = clock.now()
        return userExplicitLock.withLock { s in
            let pending = s.pendingAt
            let speech = s.voiceListenActive ? s.lastLocalVoiceSpeechAt : nil
            s.pendingAt = nil
            s.lastLocalVoiceSpeechAt = nil
            if let at = pending, (now - at) <= Self.userExplicitTTL { return true }
            if let at = speech, (now - at) <= Self.userExplicitTTL { return true }
            return false
        }
    }

    /// `replay: true` (History's replay) asks the brain to start it as a
    /// model task: the title may be model text, so it is never remembered.
    public func sendText(_ text: String, replay: Bool = false) {
        resumeInput()
        ensureCaptureActive()
        saidInCurrentTask = false
        if !replay { armUserExplicit() } else { clearUserExplicit() }
        send(EventType.inputTextAppend, InputTextAppend(text: text, replay: replay ? true : nil))
    }

    public func sendAudio(_ chunk: Data, seq: UInt32) {
        connection.send(media: MediaFrame(kind: .pcm16, ts: clock.now(), seq: seq, payload: chunk))
    }

    /// Push to talk released. Carries the pointer at that moment, so a spoken
    /// "click" (an instant command) lands where the user points. Typed text
    /// carries none: the pointer is then on the popover, not on the app.
    public func endAudio() {
        ensureCaptureActive()
        saidInCurrentTask = false
        armUserExplicit()
        let p = Displays.pointer
        send(EventType.inputAudioEnd, ["pointer": ClientState.Point(x: Double(p.x).rounded(), y: Double(p.y).rounded())])
    }

    /// Toggle Always-On local voice listening on the brain (`voice.listen`).
    public func setVoiceListen(_ on: Bool) {
        userExplicitLock.withLock { s in
            s.voiceListenActive = on
            if !on { s.lastLocalVoiceSpeechAt = nil }
        }
        send(EventType.voiceListen, VoiceListen(on: on))
    }

    public func taskAction(_ type: String, id: String) { send(type, ["task_id": id]) }

    /// Planner context from the local memory ("" clears it on the brain).
    public func setMemory(_ text: String) {
        send(EventType.memorySet, ["text": text.prefixScalars(WireLimits.memoryChars)])  // the brain refuses longer
    }

    /// Ask the brain to type `text` into the focused field. It runs as a
    /// `type` command through the safety gate in the session's mode, and
    /// comes back down as a normal command. False when there is nothing to type.
    @discardableResult
    public func insertAnswer(_ text: String) -> Bool {
        guard let t = AnswerText.forInsert(text) else { return false }
        resumeInput()
        insertPending = true
        send(EventType.answerInsert, ["text": t])
        return true
    }

    /// Set while an Insert waits for its `type` line (the brain refuses an
    /// Insert while anything else runs, so the next `type` is the Insert's).
    var insertPending = false

    /// Tests replace this; the app asks macOS which app is frontmost.
    var targetFrontmostCheck: (() -> Bool)?

    func targetFrontmost() -> Bool {
        if let check = targetFrontmostCheck { return check() }
        guard let t = config.targetApp, let pid = Apps.find(t)?.processIdentifier else { return false }
        return Apps.frontmost?.processIdentifier == pid
    }

    /// Private mode: Insert types only into the shared app. Background mode
    /// already types into that app's process alone; Drive types into the
    /// frontmost app, so there the shared app must be frontmost. Nil = allowed.
    static func insertRefusal(mode: InputMode, targetApp: String?, targetFrontmost: Bool) -> String? {
        guard let app = targetApp, !app.isEmpty, mode == .drive, !targetFrontmost else { return nil }
        return "off_target_app: Private mode inserts only into \(app); switch to it and try again"
    }

    /// Start the always-on live session (voice + screen). Audio then goes to
    /// the live model continuously via `sendAudio`; no `endAudio` needed.
    public func startLive(provider: String? = nil, allowLocalOverride: Bool = false) {
        stopped = false
        tap?.resetKillSwitch()
        ensureCaptureActive()
        send(EventType.liveStart, LiveStart(provider: provider, speak: speakLive,
                                            allowLocalOverride: allowLocalOverride ? true : nil))
    }

    public func stopLive() {
        live = nil
        planning = false
        send(EventType.liveStop, [String: String]())
        voice.stop()
        scheduleIdleCaptureRelease()
    }

    func answerAX(_ q: AXQuery) {
        if let worker = cdpWorker {
            let mapping = latest
            let t0 = Date()
            axWork.async { [weak self] in
                let res = worker.extractElements(mapping: mapping)
                let els = res.entries.map(\.info)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.send(EventType.axResult, AXResult(queryID: q.query_id, app: self.config.targetApp ?? "Google Chrome",
                                                           elements: els, windows: nil,
                                                           frame: mapping.map { [$0.shotW, $0.shotH] }))
                    self.events.axQuery(q, els.count, Date().timeIntervalSince(t0) * 1000)
                }
            }
            return
        }
        // A session with a target app answers about that target only (in
        // Private mode, the process the capture is bound to); the query's own
        // `app` is ignored.
        let target = config.targetApp ?? q.app
        let bound = config.isPrivate ? capturer?.bound : nil
        let mapping = latest
        let t0 = Date()
        axWork.async { [weak self] in
            let app = AXSearch.app(target: target, bound: bound)
            var res = AXSearch.collectWithRetry(of: app, mapping: mapping, limit: 300, maxNodes: 4000, synthesizeLabels: true)
            if (res.emptyWebArea && !res.populatedWebArea) || (res.needsWebAXRetry && res.items.isEmpty) {
                usleep(220_000)
                guard let self, !self.stopped else { return }
                res = AXSearch.collectWithRetry(of: app, mapping: mapping, limit: 300, maxNodes: 4000, synthesizeLabels: true)
            }
            let name = res.name
            let els = res.items.map(\.info)
            let wins = AXSearch.windowRects(of: app, mapping: mapping)
            DispatchQueue.main.async {
                guard let self else { return }
                self.send(EventType.axResult, AXResult(queryID: q.query_id, app: name, elements: els, windows: wins,
                                                          frame: mapping.map { [$0.shotW, $0.shotH] }))
                self.events.axQuery(q, els.count, Date().timeIntervalSince(t0) * 1000)
                self.scheduleIdleCaptureRelease()
            }
        }
    }

    var blankTimer: Timer?

    /// Gray frames shaped like the main display (no pixels from the screen).
    /// With no active display (screen locked and asleep, or a headless
    /// machine) they take a fixed 1440 x 900 point shape instead.
    func startBlankFrames() {
        let display = Displays.all().first
            ?? DisplayGeometry(id: CGMainDisplayID(), x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let map = Displays.mapping(for: display)
        guard let jpeg = Self.grayJPEG(width: map.shotW, height: map.shotH) else { return }
        var seq: UInt32 = 0
        let tick = { [weak self] in
            guard let self, !self.stopped else { return }
            seq &+= 1
            self.sendFrame(CapturedFrame(jpeg: jpeg, seq: seq, ts: self.clock.now(), width: map.shotW, height: map.shotH,
                                         display: display))
        }
        tick()
        blankTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in tick() }
    }

    static func grayJPEG(width: Int, height: Int) -> Data? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func nextMonotonicSeq(_ candidate: UInt32) -> UInt32 {
        lastFrameSeqLock.withLock { last in
            let assigned = candidate > last ? candidate : (last &+ 1)
            last = assigned
            return assigned
        }
    }

    /// Capture-queue fast path: enqueue state recording ahead of socket send so
    /// `frames[f.seq]` and `history` are always recorded before any brain reply
    /// arrives on main, while still pushing JPEG + metadata off the main thread.
    func handleCapturedFrame(_ f: CapturedFrame) {
        guard connection.isOpen else { return }
        var frame = f
        frame.seq = nextMonotonicSeq(f.seq)
        let assigned = frame
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.recordFrame(assigned)
        }
        connection.send(media: MediaFrame(kind: .jpeg, ts: assigned.ts, seq: assigned.seq, payload: assigned.jpeg))
        if let data = try? JSONValue.from(assigned.meta) {
            connection.send(Envelope(type: EventType.mediaFrameMeta, session: sessionID, ts: clock.now(), data: data))
        }
    }

    func sendFrame(_ f: CapturedFrame) {
        guard connection.isOpen else { return }
        var frame = f
        frame.seq = nextMonotonicSeq(f.seq)
        connection.send(media: MediaFrame(kind: .jpeg, ts: frame.ts, seq: frame.seq, payload: frame.jpeg))
        send(EventType.mediaFrameMeta, frame.meta)
        recordFrame(frame)
    }

    private func recordFrame(_ f: CapturedFrame) {
        guard !stopped else { return }
        lastCaptureFailure = nil
        if let pid = capturer?.bound?.pid {
            updateBoundPID(pid)
        }
        history.record(seq: f.seq, ts: f.ts, changedRect: f.changedRect)
        frames[f.seq] = f.mapping
        if frames.count > 64, let oldest = frames.keys.min() { frames[oldest] = nil }
        latest = f.mapping
        events.frame(f)
        let isHeartbeat = (f.changedRect?.isEmpty == true)
        refreshElements(seq: f.seq, mapping: f.mapping, isHeartbeat: isHeartbeat)
    }

    // MARK: element tables (ax.elements)

    var tables = ElementTableStore<ElementRef>()
    var lastTable: (id: String, entries: [ElementEntry<ElementRef>], size: [Int])?
    var readingElements = false
    var pendingElements: (seq: UInt32, mapping: Mapping)?
    var elementsDirty = false
    var lastElementsRefresh: Double = -.infinity
    var elementsThrottleWork: DispatchWorkItem?
    var postActionStateWork: DispatchWorkItem?
    var webAXRetryWork: DispatchWorkItem?
    static let elementsThrottleInterval: Double = 0.25
    static let heartbeatRefreshInterval: Double = 2.5
    static let webAXRetryDelay: Double = 0.3
    public private(set) var elementReads: [Double] = []  // ms per table read, for logs and benches

    /// After each frame, read the target app's element table for it and send
    /// it when it changed (else a short `unchanged` note, so the brain knows
    /// the table it has still holds for this frame). Only with a target app:
    /// the table holds that app's elements and nothing else (in Private mode,
    /// of the process instance the capture is bound to). One read at a time;
    /// the newest frame waiting goes next.
    func refreshElements(seq: UInt32, mapping: Mapping, isHeartbeat: Bool = false, isWebAXRetry: Bool = false) {
        guard (config.targetApp != nil || cdpWorker != nil), !stopped else { return }
        let bound = capturer?.bound
        if config.isPrivate && bound == nil && cdpWorker == nil { return }
        let size = [mapping.shotW, mapping.shotH]
        let now = clock.now()
        if isHeartbeat && !elementsDirty && !readingElements && pendingElements == nil
            && (now - lastElementsRefresh) < Self.heartbeatRefreshInterval,
            let last = lastTable, last.size == size
        {
            if connection.isOpen {
                send(EventType.axElements, AXElements(table: last.id, frameSeq: seq, frame: size, elements: nil, unchanged: true))
            }
            return
        }
        if readingElements {
            pendingElements = (seq, mapping)
            return
        }
        let elapsed = now - lastElementsRefresh
        if !elementsDirty && lastTable != nil && elapsed < Self.elementsThrottleInterval {
            pendingElements = (seq, mapping)
            if elementsThrottleWork == nil {
                let delay = max(0.01, Self.elementsThrottleInterval - elapsed)
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.elementsThrottleWork = nil
                    guard !self.stopped, let next = self.pendingElements, !self.readingElements else { return }
                    self.pendingElements = nil
                    self.refreshElements(seq: next.seq, mapping: next.mapping, isHeartbeat: false)
                }
                elementsThrottleWork = item
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
            return
        }
        elementsThrottleWork?.cancel()
        elementsThrottleWork = nil
        postActionStateWork?.cancel()
        postActionStateWork = nil
        pendingElements = nil
        webAXRetryWork?.cancel()
        webAXRetryWork = nil
        elementsDirty = false
        lastElementsRefresh = now
        readingElements = true
        let target = config.targetApp
        let worker = cdpWorker
        axRefreshWork.async { [weak self] in
            let t0 = Date()
            let entries: [ElementEntry<ElementRef>]
            let truncated: Bool
            let needsWebAXRetry: Bool
            if let worker {
                let cdpRes = worker.extractElements(mapping: mapping)
                entries = cdpRes.entries
                truncated = cdpRes.truncated
                needsWebAXRetry = false
            } else {
                let app = AXSearch.app(target: target, bound: bound)
                let res = ElementReader.tableWithMeta(of: app, mapping: mapping)
                entries = res.entries.map {
                    ElementEntry(info: $0.info, actionable: $0.actionable, snapshot: $0.snapshot, ref: .ax($0.ref))
                }
                truncated = res.truncated
                needsWebAXRetry = res.needsWebAXRetry
            }
            let ms = Date().timeIntervalSince(t0) * 1000
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingElements = false
                guard !self.stopped else { return }
                self.elementReads.append(ms)
                if self.elementReads.count > 200 { self.elementReads.removeFirst(100) }
                self.publishTable(seq: seq, mapping: mapping, entries: entries, truncated: truncated)
                if let next = self.pendingElements {
                    self.pendingElements = nil
                    self.refreshElements(seq: next.seq, mapping: next.mapping, isHeartbeat: false)
                } else if needsWebAXRetry && !isWebAXRetry {
                    let retry = DispatchWorkItem { [weak self] in
                        guard let self, !self.stopped else { return }
                        self.webAXRetryWork = nil
                        self.elementsDirty = true
                        self.refreshElements(seq: seq, mapping: mapping, isHeartbeat: false, isWebAXRetry: true)
                    }
                    self.webAXRetryWork = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.webAXRetryDelay, execute: retry)
                }
            }
        }
    }

    func publishTable(seq: UInt32, mapping: Mapping, entries: [ElementEntry<AXNode>], truncated: Bool) {
        let wrapped = entries.map {
            ElementEntry<ElementRef>(info: $0.info, actionable: $0.actionable, snapshot: $0.snapshot, ref: .ax($0.ref))
        }
        publishTable(seq: seq, mapping: mapping, entries: wrapped, truncated: truncated)
    }

    func publishTable(seq: UInt32, mapping: Mapping, entries: [ElementEntry<ElementRef>], truncated: Bool) {
        guard connection.isOpen else { return }
        let size = [mapping.shotW, mapping.shotH]
        if let last = lastTable, last.size == size, ElementOrdering.sameTable(last.entries, entries) {
            send(EventType.axElements, AXElements(table: last.id, frameSeq: seq, frame: size, elements: nil, unchanged: true))
            return
        }
        let id = tables.add(entries)
        lastTable = (id, entries, size)
        send(EventType.axElements, AXElements(table: id, frameSeq: seq, frame: size, elements: entries.map(\.info),
                                              truncated: truncated ? true : nil))
    }

    /// The frontmost app name the brain may see (it goes into the planner's
    /// context): in Private mode only the target's own name, never another
    /// app's; on the whole screen, whichever app is in front.
    static func reportedFrontmost(name: String?, pid: pid_t?, hasTarget: Bool, targetPID: pid_t?) -> String? {
        guard hasTarget else { return name }
        guard let pid, let targetPID, pid == targetPID else { return nil }
        return name
    }

    func publishState() {
        guard !stopped else { return }
        if busy {
            pendingStatePublish = true
            return
        }
        pendingStatePublish = false
        let front = Apps.frontmost
        let p = Displays.pointer
        let targetPID = config.targetApp.flatMap { t in capturer?.bound?.pid ?? ScreenCapturer.targetProcess(t)?.processIdentifier }
        let frontName = Self.reportedFrontmost(name: front?.localizedName, pid: front?.processIdentifier,
                                               hasTarget: config.isPrivate, targetPID: targetPID)
        let isIdleForFocusPoll = (live == nil && !busy && !planning && !wakeArmed && activeTaskID == nil)
        // What Space or Return would press, for the brain's safety gate: read
        // only from the app AX may read (the target, else the frontmost app),
        // off the main thread so an app that hangs cannot stall the client;
        // the next report carries it.
        // Each read carries the last command that had run when it started
        // (`after_cmd`): the brain discards a read that a later focus-moving
        // command may have made stale, however late the read arrives.
        if let worker = cdpWorker, !readingFocus {
            readingFocus = true
            let after = lastRanCmd
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let f = worker.readFocus()
                DispatchQueue.main.async {
                    self?.lastFocus = f
                    self?.lastFocusAfter = after
                    self?.readingFocus = false
                }
            }
        } else if !isIdleForFocusPoll, AXPermission.trusted, !readingFocus {
            readingFocus = true
            let app = AXSearch.app(target: config.targetApp, bound: capturer?.bound)
            let after = lastRanCmd
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let f = AXSearch.focus(of: app)
                DispatchQueue.main.async {
                    self?.lastFocus = f
                    self?.lastFocusAfter = after
                    self?.readingFocus = false
                }
            }
        }
        let focus = lastFocus
        let osSnap: OSContextMonitor.Snapshot = config.osAwareness
            ? osContext.snapshot(isPrivate: config.captureMode == .app, boundPID: config.isPrivate ? capturer?.bound?.pid : nil)
            : OSContextMonitor.Snapshot()
        let s = ClientState(held: executor.held.names, frontmostApp: frontName, pointerX: p.x.rounded(), pointerY: p.y.rounded(),
                            axFocus: focus.map { ($0.role, $0.title) }, focusContext: focus?.context,
                            focusAfterCmd: lastFocusAfter,
                            runningApps: osSnap.runningApps, cdpTabs: osSnap.cdpTabs)
        // Only on change, and the pointer only coarsely, to keep traffic low.
        var coarse = s
        coarse.pointer = .init(x: (p.x / 50).rounded() * 50, y: (p.y / 50).rounded() * 50)
        guard coarse != lastState else { return }
        lastState = coarse
        var data = (try? JSONValue.from(s)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.clientState, session: sessionID, ts: clock.now(), data: data))
    }

    // MARK: - Incoming

    func handle(_ env: Envelope) {
        switch env.type {
        case EventType.sessionCreated:
            if let c = try? env.payload(SessionCreated.self) {
                sessionID = c.session
                events.connected(c)
            }
        case EventType.labelUpdated:
            if let l = try? env.payload(LabelUpdated.self) {
                // The first response can take seconds. A confirmation
                // is waiting for the user to click or type.
                planning = l.label == "Thinking" || l.label == "Working"
                wakeArmExpiryWork?.cancel()
                wakeArmExpiryWork = nil
                wakeArmed = (l.wake_armed == true)
                if wakeArmed {
                    resumeInput()
                    let ttl = (l.followup_s ?? 10.0) > 0 ? (l.followup_s ?? 10.0) : 10.0
                    let disarm = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.wakeArmExpiryWork = nil
                        self.wakeArmed = false
                        self.scheduleIdleCaptureRelease()
                    }
                    wakeArmExpiryWork = disarm
                    DispatchQueue.main.asyncAfter(deadline: .now() + ttl, execute: disarm)
                }
                if planning || wakeArmed || l.label == "Waiting" || l.label == "Waiting for you" {
                    ensureCaptureActive()
                } else {
                    scheduleIdleCaptureRelease()
                }
                if l.label != "Waiting" && l.label != "Waiting for you" && hasActiveConfirm {
                    clearActiveConfirm(approved: l.label == "Working")
                }
                if l.label == "Paused" || l.label == "Listening" {
                    takeoverPending = false
                    halt(nack: nil)
                }
                overlay?.model.setLabel(l.label, detail: l.detail)
                onMain { [weak self] in self?.overlay?.notch.model.applyLabel(l) }
                events.label(l)
            }
        case EventType.commands:
            guard !takeoverPending else { return }  // old commands may still be in flight
            ensureCaptureActive()
            if let c = try? env.payload(CommandsEvent.self) {
                queue += c.cmds.map { var w = $0; if w.frame_seq == nil { w.frame_seq = c.frame_seq }; return w }
                pump()
            }
        case EventType.safetyStarted, EventType.safetyFinished:
            if let s = try? env.payload(SafetyEvent.self) {
                if env.type == EventType.safetyStarted { preview(s) }
                events.safety(s, env.type == EventType.safetyFinished)
                // Blocked, or allowed and then not sent after all (stale target,
                // repeat guard): no click comes, so the Drop goes back now.
                if s.outcome == "block" || s.withdrawn == true { overlay?.model.cancelPreview() }
                if s.outcome == "block" { overlay?.model.showError(s.reason ?? "Blocked for safety") }  // showError fits it in 40
            }
        case EventType.confirmRequest:
            guard !takeoverPending else { return }
            if let r = try? env.payload(ConfirmRequest.self) { confirm(r) }
        case EventType.inkDraw:
            if let i = try? env.payload(InkDraw.self) { ink(i) }
        case EventType.say:
            if let s = try? env.payload(SayEvent.self) { say(s.text) }
        case EventType.taskUpdated:
            if let t = try? env.payload(TaskUpdated.self) {
                if t.origin != "user" { clearUserExplicit() }
                taskStates[t.task_id] = t.state
                let queued = taskStates.values.filter { $0 == "queued" }.count
                onMain { [weak self] in
                    self?.overlay?.notch.model.queuedCount = queued
                }
                if t.state == "active" {
                    if t.origin == "user" {
                        resumeInput()
                    }
                    if activeTaskID != t.task_id {
                        activeTaskID = t.task_id
                        saidInCurrentTask = false
                        ensureCaptureActive()
                    } else if t.origin == "user" {
                        ensureCaptureActive()
                    }
                }
                if t.state == "done" || t.state == "stopped" {
                    if t.state == "done" {
                        if overlay?.model.state != .error && !hasActiveConfirm {
                            overlay?.model.set(state: .done)
                        }
                        if speakTaskDone && !saidInCurrentTask && live == nil && !stopped,
                           let summary = Self.doneSpeechSummary(for: t)
                        {
                            saidInCurrentTask = true
                            speaker?.speak(summary)
                        }
                    }
                    if activeTaskID == t.task_id { activeTaskID = nil }
                    scheduleIdleCaptureRelease()
                }
                events.task(t)
            }
        case EventType.axQuery:
            ensureCaptureActive()
            if let q = try? env.payload(AXQuery.self) { answerAX(q) }
        case EventType.liveState:
            if let l = try? env.payload(LiveState.self) {
                let wasLive = (live != nil)
                live = l.on ? l : nil
                if l.on {
                    ensureCaptureActive()
                } else {
                    planning = false
                    voice.stop()
                    if wasLive && hasActiveConfirm {
                        clearActiveConfirm(approved: false)
                    }
                    scheduleIdleCaptureRelease()
                }
                if !hasActiveConfirm {
                    overlay?.model.set(state: l.on ? .listening : .idle)
                    if let e = l.error { overlay?.model.showError(e) }
                }
                events.liveState(l)
            }
        case EventType.liveTranscript:
            if let t = try? env.payload(LiveTranscript.self) {
                if t.role == "user" {
                    overlay?.model.transcript(t.text)
                    onMain { [weak self] in self?.overlay?.notch.model.setTranscript(t.text) }
                } else {
                    overlay?.model.say(t.text)
                }
                events.liveTranscript(t)
            }
        case EventType.liveActivity:
            if let a = try? env.payload(LiveActivity.self) {
                if a.interrupted == true { voice.flush() }
                if a.who == "user", a.active, !busy, !hasActiveConfirm {
                    overlay?.model.set(state: .listening)
                }
                events.liveActivity(a)
            }
        case EventType.clockReport:
            if let c = try? env.payload(ClockReport.self) { events.clock(c) }
        case EventType.error:
            if let e = try? env.payload(ErrorEvent.self) {
                if e.code == "insert" || e.code == "bad_event" { insertPending = false }  // that Insert will not come down
                // A plain line that fits; the app puts the whole reason in the answer card.
                if !hasActiveConfirm {
                    overlay?.model.showError(CompanionNotice.error(code: e.code, message: e.message).short)
                }
                events.error(e)
                scheduleIdleCaptureRelease()
            }
        default:
            events.log("unhandled event \(env.type)")
        }
    }

    /// The gate is deciding a line that acts at a point: fly the Drop there
    /// now, so the user sees where it will act before the decision lands.
    /// Feedback only: nothing is posted until the line itself arrives, and
    /// the preview lands with no click ripple. A block, a declined or timed
    /// out confirmation, a withdrawn line or Stop takes it back
    /// (`BuddyModel.cancelPreview`).
    func preview(_ s: SafetyEvent) {
        guard !takeoverPending, !stopped, config.flyToTargets, let o = overlay,
              let p = Self.previewPoint(s, mapping: s.frame_seq.flatMap { frames[$0] } ?? latest) else { return }
        o.model.preview(to: p)
    }

    /// The global point a `computer.safety.started` target names, or nil.
    static func previewPoint(_ s: SafetyEvent, mapping: Mapping?) -> CGPoint? {
        guard let t = s.target, let m = mapping, t.x.isFinite, t.y.isFinite else { return nil }
        let g = m.toGlobal(t.x, t.y)
        return CGPoint(x: g.x, y: g.y)
    }

    /// The pill waits the shorter of the brain's countdown and Settings.
    /// A missing or nonsense value falls back to the 10 s cap.
    static func confirmWait(requested: Double, limit: Double) -> Double {
        let cap = limit.isFinite && limit > 0 ? limit : 10
        let asked = requested.isFinite && requested > 0 ? requested : cap
        return min(asked, cap)
    }

    /// Persistent-aware countdown helper: returns `nil` when `persistent == true`
    /// or `requested == 0` (no auto-deny timer).
    static func confirmWait(requested: Double, limit: Double, persistent: Bool) -> Double? {
        if persistent || requested == 0 { return nil }
        return confirmWait(requested: requested, limit: limit)
    }

    /// Clear local approval UI and notify listeners WITHOUT sending a duplicate wire `confirm.reply`
    /// (used when the brain already resolved the confirmation via voice, or when halting/closing).
    private func clearActiveConfirm(approved: Bool) {
        let id = activeConfirmID ?? overlay?.model.confirm?.id
        activeConfirmID = nil
        overlay?.model.clearConfirmSilently()
        onMain { [weak self] in
            self?.overlay?.notch.model.clearApproval()
            self?.overlay?.model.suppressConfirmPill = false
        }
        if let id {
            events.confirmResolved(id, approved)
        }
        if !approved {
            scheduleIdleCaptureRelease()
        }
    }

    /// Resolve a pending confirmation from any surface (Notch HUD, cursor pill,
    /// Popover card, or macOS notification action) without duplicate replies.
    public func replyConfirm(id: String, approved: Bool) {
        guard activeConfirmID == id || overlay?.model.confirm?.id == id else { return }
        if activeConfirmID == id { activeConfirmID = nil }
        if let o = overlay {
            if o.model.confirm?.id == id {
                o.model.confirm = nil
                if !approved { o.model.cancelPreview() }
                o.model.set(state: approved ? .working : .idle)
            }
            onMain {
                if o.notch.model.approval?.id == id {
                    o.notch.model.clearApproval()
                }
                o.model.suppressConfirmPill = o.notch.isShowingApproval
            }
        }
        send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: approved))
        events.confirmResolved(id, approved)
        if !approved {
            scheduleIdleCaptureRelease()
        }
    }

    /// Concise spoken summary for a completed task, or `nil` for silent instant/generic completions.
    static func doneSpeechSummary(for t: TaskUpdated) -> String? {
        if let rawNote = t.notes?.last?.trimmingCharacters(in: .whitespacesAndNewlines), !rawNote.isEmpty {
            let low = rawNote.lowercased()
            if low == "done" || low.hasPrefix("instant: ") { return nil }
            return String(rawNote.prefix(160))
        }
        let title = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = title.lowercased()
        if title.isEmpty || low == "done" || low.hasPrefix("instant: ") { return nil }
        return String(title.prefix(160))
    }

    func confirm(_ r: ConfirmRequest) {
        activeConfirmID = r.confirm_id
        events.confirm(r)
        events.confirmRequested(r)
        if let o = overlay {
            let isPersistent = (r.persistent == true) || (r.countdown_s == 0)
            let wait = Self.confirmWait(requested: r.countdown_s, limit: confirmCountdown, persistent: isPersistent) ?? 0
            o.model.requestConfirm(id: r.confirm_id, summary: r.summary, countdown: wait,
                                   persistent: isPersistent, category: r.category,
                                   app: r.app, recipient: r.recipient, previewText: r.preview_text)
            onMain {
                if o.notch.model.enabled {
                    o.notch.model.showApproval(r, countdown: wait)
                }
                o.model.suppressConfirmPill = o.notch.isShowingApproval
            }
        } else {
            let ok = config.autoConfirm ?? false
            activeConfirmID = nil
            events.log("confirmation \(ok ? "approved" : "denied") by --confirm policy")
            send(EventType.confirmReply, ConfirmReply(confirmID: r.confirm_id, approved: ok))
            events.confirmResolved(r.confirm_id, ok)
            if !ok {
                scheduleIdleCaptureRelease()
            }
        }
    }

    func ink(_ i: InkDraw) {
        guard let o = overlay, let m = latest else { return }
        let x = i.params["x"]?.double ?? 0, y = i.params["y"]?.double ?? 0
        let w = i.params["w"]?.double ?? i.params["r"].map { ($0.double ?? 10) * 2 } ?? 40
        let h = i.params["h"]?.double ?? w
        let a = m.toGlobal(x, y), b = m.toGlobal(x + w, y + h)
        let color = Theme.Palette.canopy
        o.model.draw(.init(shape: i.shape, rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), color: color,
                           until: BuddyModel.now + Double(i.ttl_ms ?? 1200) / 1000, text: i.params["text"]?.string,
                           clip: inkClip(m)))
    }

    /// A `say` line: the bubble, and the voice unless Live is talking itself.
    func say(_ text: String) {
        saidInCurrentTask = true
        overlay?.model.say(text)
        if live == nil, !stopped { speaker?.speak(text) }
        events.say(text)
    }

    /// Where ink may land: the target app's windows (the process the capture
    /// is bound to), else the frame's area. Global points.
    func inkClip(_ m: Mapping?) -> [CGRect]? {
        if config.targetApp != nil {
            guard let pid = capturer?.bound?.pid else { return m.map { [Self.area($0)] } ?? [] }
            return ScreenCapturer.windowBounds(pid: pid).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        }
        return m.map { [Self.area($0)] }
    }

    static func area(_ m: Mapping) -> CGRect {
        CGRect(x: m.display.x, y: m.display.y, width: m.display.widthPt, height: m.display.heightPt)
    }

    /// Point and draw lines: what they show, in global points (pure, testable).
    /// `area`: the element's frame for `#N` lines; `bounds`: its display.
    static func mark(for c: Command, mapping m: Mapping?, area: CGRect? = nil, at center: CGPoint? = nil,
                     bounds: CGRect? = nil) -> GuideMark? {
        func g(_ x: Int, _ y: Int) -> CGPoint? { m.map { let p = $0.toGlobal(Double(x), Double(y)); return CGPoint(x: p.x, y: p.y) } }
        switch c {
        case .pointAt(let x, let y, let label):
            guard let p = g(x, y) else { return nil }
            return GuideMark(kind: "point", point: p, rect: CGRect(origin: p, size: .zero), label: label)
        case .pointElement(_, let label):
            guard let p = center else { return nil }
            return GuideMark(kind: "point", point: p, rect: area ?? CGRect(origin: p, size: .zero), label: label)
        case .draw(let d):
            guard let place = DrawGeometry.place(d, mapping: m, element: d.element != nil ? area : nil, bounds: bounds) else {
                return d.shape == .answer || d.shape == .erase ? GuideMark(kind: d.shape.rawValue, label: d.text ?? d.id) : nil
            }
            let point = d.shape == .arrow || d.shape == .line ? place.points.last : place.anchor
            return GuideMark(kind: d.shape.rawValue, point: point, rect: place.rect, label: d.text)
        case .clearInk:
            return GuideMark(kind: "clear")
        default:
            return nil
        }
    }

    /// Show a point or `clear`. The overlay flies, the real pointer never moves.
    /// Draw lines go through `runDraw`, which can refuse them.
    func show(_ c: Command, mapping: Mapping?, outcome out: ExecOutcome) {
        guard let mark = Self.mark(for: c, mapping: mapping, area: out.area, at: out.cursor) else { return }
        events.guide(mark)
        guard let o = overlay else { return }
        let store = o.drawing.store
        let now = BuddyModel.now
        switch mark.kind {
        case "clear":
            o.model.clearInk()
            store.clear(byUser: false)
        case "point":
            guard let p = mark.point else { return }
            o.model.point(to: p)
            var below = p.y + 34  // under the companion, which lands on the point
            if let r = mark.rect, r.width > 2, r.height > 2 {  // an element: outline it too
                try? store.add(DrawItem(spec: DrawSpec(shape: .box), place: DrawPlacement(rect: r.insetBy(dx: -4, dy: -4)), start: now))
                below = max(below, r.maxY + 8)
            }
            if let label = mark.label, !label.isEmpty {
                try? store.add(DrawItem(spec: DrawSpec(shape: .label, text: label),
                                        place: DrawPlacement(rect: CGRect(origin: p, size: .zero), anchor: CGPoint(x: p.x, y: below)),
                                        start: now))
            }
        default:
            break
        }
    }

    /// A draw line: place it, check it (drawing paused, password fields,
    /// limits), show it, then acknowledge. A refusal is an ordinary error
    /// (draw_secure_field, draw_limit, draw_paused); the brain only tells the
    /// model, the run goes on.
    func runDraw(_ cmd: WireCommand, _ spec: DrawSpec, mapping: Mapping?, element: (node: AXNode, frame: CGRect)?, ticket: UUID) {
        func done(_ out: ExecOutcome) { if generation == ticket { finish(cmd, out) } }
        guard let o = overlay else {
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        let store = o.drawing.store
        if spec.shape == .erase {
            if let name = spec.id {
                store.erase(name: name)
            } else if let place = DrawGeometry.place(spec, mapping: mapping) {
                store.erase(touching: place.rect)
            }
            events.guide(GuideMark(kind: "erase", label: spec.id))
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        let pointer = Displays.pointer
        let displays = Displays.all()
        var guess = pointer
        if let e = element {
            guess = CGPoint(x: e.frame.midX, y: e.frame.midY)
        } else if let m = mapping, spec.nums.count >= 2 {
            let g = m.toGlobal(Double(spec.nums[0]), Double(spec.nums[1]))
            guess = CGPoint(x: g.x, y: g.y)
        }
        let bounds = OverlayGeometry.display(for: guess, in: displays).map(OverlayGeometry.frame(of:))
        let placed = DrawGeometry.place(spec, mapping: mapping, element: element?.frame, bounds: bounds)
            ?? (spec.shape == .answer ? DrawPlacement(rect: CGRect(origin: pointer, size: .zero), anchor: pointer) : nil)
        guard let place = placed else {
            done(ExecOutcome(ok: false, error: "no_frame_mapping", via: "none"))
            return
        }
        if store.paused {
            done(ExecOutcome(ok: false, error: "draw_paused: the user turned drawing off", via: "none"))
            return
        }
        let target = config.targetApp
        let free = spec.shape == .answer && spec.nums.isEmpty && element == nil
        let center = CGPoint(x: place.rect.midX, y: place.rect.midY)
        axWork.async { [weak self] in
            // The window it sits on (it follows that window), and that app's
            // password fields: frames only, never values, never sent.
            guard let self else { return }
            let pid = target.flatMap { Apps.find($0)?.processIdentifier } ?? element?.node.pid
            let found = free ? (window: nil, fields: []) : self.drawLookup(center, pid, element == nil)
            let win = found.window
            let covers = SecureFields.covers(place, shape: spec.shape, fields: found.fields)
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if covers {
                    done(ExecOutcome(ok: false, error: "draw_secure_field: never drawn over a password field", via: "none"))
                    return
                }
                var start = BuddyModel.now
                var drawTime = 0.45
                if spec.shape.isInk || spec.shape == .stroke {
                    let speed = Double(spec.speed ?? (spec.shape == .marker ? 900 : spec.shape == .stroke ? 1400 : 700))
                    drawTime = Polyline.duration(place.points, speed: speed)
                    if spec.shape.isInk { start += o.model.trace(place.points, duration: drawTime) }
                }
                let item = DrawItem(spec: spec, place: place, start: start, drawTime: drawTime, window: win?.id,
                                    onElement: element != nil)
                do {
                    try store.add(item, element: element?.node)
                } catch DrawError.limit(let why) {
                    done(ExecOutcome(ok: false, error: why, via: "none"))
                    return
                } catch {
                    done(ExecOutcome(ok: false, error: "draw_limit", via: "none"))
                    return
                }
                if let w = win { o.drawing.anchor(window: w.id, origin: w.origin) }
                self.events.guide(GuideMark(kind: spec.shape.rawValue,
                                            point: spec.shape == .arrow || spec.shape == .line ? place.points.last : place.anchor,
                                            rect: place.rect, label: spec.text))
                done(ExecOutcome(ok: true, via: "overlay", postedAt: self.clock.now(), cursor: place.anchor))
            }
        }
    }

    // MARK: - Commands

    /// Run queued commands one at a time; acknowledge each.
    func pump() {
        guard inFlight == nil, !queue.isEmpty else { return }
        let cmd = queue.removeFirst()
        inFlight = cmd
        busy = true
        // An Insert's `type` line, checked before any backend is picked.
        if insertPending, case .type? = CommandParser.parse(cmd.line)?.command {
            insertPending = false
            let mode = cmd.mode.flatMap(InputMode.init(rawValue:)) ?? config.mode
            if let refusal = Self.insertRefusal(mode: mode, targetApp: config.targetApp, targetFrontmost: targetFrontmost()) {
                finish(cmd, ExecOutcome(ok: false, error: refusal, via: "none"))
                return
            }
        }
        guard let backend = backend(for: cmd) else {
            finish(cmd, ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
            return
        }
        let ticket = generation
        let mapping = cmd.frame_seq.flatMap { frames[$0] } ?? latest
        let parsed = CommandParser.parse(cmd.line, width: mapping?.shotW, height: mapping?.shotH)
        guard let p = parsed, let command = p.command else {
            var reason = "unparsed"
            if case .rejected(let r)? = parsed?.result { reason = r }
            finish(cmd, ExecOutcome(ok: false, error: "bad_command: \(reason)", via: "none"))
            return
        }
        if command.element != nil {
            clearUserExplicit()
            runElement(cmd, command, backend: backend, ticket: ticket)
            return
        }
        if case .copyRegion = command {
            clearUserExplicit()
            // No screen point to act on, so no stale check: the picture is the
            // frame region the model chose, cut by the brain.
            finish(cmd, backend.copyPicture(cmd.image.flatMap { Data(base64Encoded: $0.png) }))
            return
        }
        if let pt = command.point, history.isStale(seq: cmd.frame_seq, now: clock.now(), point: pt) {
            clearUserExplicit()
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        // Never block the serial input queue (and therefore Stop) on a wait.
        if case .wait(let ms) = command {
            clearUserExplicit()
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                guard let self, self.generation == ticket else { return }
                self.finish(cmd, ExecOutcome(ok: true, via: "noop", postedAt: self.clock.now()))
            }
            return
        }
        if command.isShow {
            clearUserExplicit()
            // Point and ink: the executor checks the mode (and posts nothing),
            // then the overlay shows it; the ack does not wait for the flight.
            let out = backend.execute(command, mapping: mapping)
            if out.ok, case .draw(let d) = command {
                runDraw(cmd, d, mapping: mapping, element: nil, ticket: ticket)
                return
            }
            if out.ok { show(command, mapping: mapping, outcome: out) }
            finish(cmd, out)
            return
        }
        // Dual-latch: only authorize userExplicit when BOTH the brain flagged `user_explicit: true`
        // AND the client has an active, unconsumed user-input latch (< 8 s). Any other command clears the latch.
        let isExplicitEligible: Bool
        switch command {
        case .open, .media:
            isExplicitEligible = (cmd.user_explicit == true)
        default:
            isExplicitEligible = false
        }
        let allowUserExplicit: Bool
        if isExplicitEligible {
            allowUserExplicit = consumeUserExplicit()
        } else {
            clearUserExplicit()
            allowUserExplicit = false
        }
        // The action runs now; the Drop flies to the target alongside it.
        if let pt = command.point, let m = mapping, let o = overlay, config.flyToTargets {
            let g = m.toGlobal(Double(pt.x), Double(pt.y))
            let isClick: Bool
            switch command {
            case .click, .double: isClick = true
            default: isClick = false
            }
            let immediateRipple = isClick && backend.mode == .drive
            o.model.fly(to: CGPoint(x: g.x, y: g.y), ripple: true, snappy: true, immediateRipple: immediateRipple)
        }
        work.async { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            let cgPoster = backend.poster as? CGEventPoster
            let cancelCheck: () -> Bool = { [weak self] in self?.generation != ticket }
            cgPoster?.shouldCancel = cancelCheck
            backend.shouldCancel = cancelCheck
            defer {
                cgPoster?.shouldCancel = { false }
                backend.shouldCancel = { false }
            }
            let out = backend.execute(command, mapping: mapping, userExplicit: allowUserExplicit)
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                self.finish(cmd, out)
            }
        }
    }

    /// What the brain gets for one command: `error` and `observed` only,
    /// never `localNote`.
    /// `press #N` and friends: resolve N in the table the brain named, then
    /// re-read and act on the executor's queue (never on the main thread).
    func runElement(_ cmd: WireCommand, _ command: Command, backend: Executor, ticket: UUID) {
        guard let ref = cmd.element, ref.n == command.element, let entry = tables.lookup(table: ref.table, n: ref.n) else {
            // An unknown or dropped table: the brain replans on a newer one.
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        let mapping = latest
        if let o = overlay, let c = entry.snapshot.center, config.flyToTargets, !command.isShow {
            let isDrivePress: Bool
            if case .pressElement = command, backend.mode == .drive { isDrivePress = true } else { isDrivePress = false }
            o.model.fly(to: CGPoint(x: c.x, y: c.y), ripple: true, snappy: true, immediateRipple: isDrivePress)
        }
        work.async { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            let cgPoster = backend.poster as? CGEventPoster
            let cancelCheck: () -> Bool = { [weak self] in self?.generation != ticket }
            cgPoster?.shouldCancel = cancelCheck
            backend.shouldCancel = cancelCheck
            defer {
                cgPoster?.shouldCancel = { false }
                backend.shouldCancel = { false }
            }
            let out: ExecOutcome
            var drawNode: AXNode? = nil
            switch entry.ref {
            case .ax(let node):
                drawNode = node
                out = backend.executeElement(command, node: node, expected: entry.snapshot, mapping: mapping,
                                             axOnly: cmd.ax_only == true)
            case .cdp(let targetID, let tableID, let n):
                if let worker = self.cdpWorker {
                    out = worker.executeElement(command, targetID: targetID, tableID: tableID, n: n,
                                                expected: entry.snapshot, mapping: mapping,
                                                axOnly: cmd.ax_only == true, mode: backend.mode)
                } else {
                    out = ExecOutcome(ok: false, error: "no_target_app", via: "none")
                }
            }
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if out.ok, case .draw(let d) = command, let area = out.area, let node = drawNode {
                    self.runDraw(cmd, d, mapping: mapping, element: (node, area), ticket: ticket)
                    return
                }
                if out.ok, command.isShow { self.show(command, mapping: mapping, outcome: out) }
                self.finish(cmd, out)
            }
        }
    }

    func commandResult(_ cmd: WireCommand, _ out: ExecOutcome) -> CommandResult {
        var obs = out.observedJSON
        if case .object(var o) = obs, !out.planned.isEmpty, config.mode == .dryRun {
            o["planned"] = .array(out.planned.prefix(12).map { .string($0.describe) })
            obs = .object(o)
        }
        return CommandResult(cmdID: cmd.cmd_id, ok: out.ok, at: out.postedAt ?? clock.now(), error: out.error, observed: obs)
    }

    /// How soon after a mutating action to refresh `osContext` (open tabs, running apps,
    /// frontmost app, focused AX element) so the brain always sees what changed right after
    /// every move without waiting for the 8 s idle timer.
    static func postActionStateRefreshDelay(for cmd: Command) -> TimeInterval? {
        switch cmd {
        case .tab, .open:
            return 0.08
        case .press(let keys):
            let lowered = Set(keys.map { $0.lowercased() })
            let hasMod = lowered.contains("cmd") || lowered.contains("command")
                || lowered.contains("ctrl") || lowered.contains("control")
                || lowered.contains("meta") || lowered.contains("super")
            if hasMod || lowered.contains("return") || lowered.contains("enter") || lowered.contains("escape") {
                return 0.14
            }
            return nil
        case .click, .double, .pressElement:
            return 0.22
        default:
            return nil
        }
    }

    private func schedulePostActionStateRefresh(delay: TimeInterval) {
        postActionStateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, self.connection.isOpen else { return }
            self.postActionStateWork = nil
            let bound = self.config.isPrivate ? self.currentBoundPID() : nil
            self.osContext.refreshAsync(boundPID: bound) { [weak self] in
                DispatchQueue.main.async {
                    self?.publishState()
                }
            }
        }
        postActionStateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func finish(_ cmd: WireCommand, _ out: ExecOutcome) {
        guard inFlight?.cmd_id == cmd.cmd_id else { return }  // NACKed meanwhile
        inFlight = nil
        busy = !queue.isEmpty
        lastRanCmd = cmd.cmd_id
        let parsedCmd = CommandParser.parse(cmd.line)?.command
        if out.ok && out.via != "noop" && out.via != "overlay" && out.via != "dry-run" && out.via != "ax-read" && out.via != "cdp-read" {
            capturer?.markActionPosted()
            elementsDirty = true
            if let cdpCap = cdpCapturer {
                let isNav = parsedCmd.map { CDPWorker.isNavigationCommand($0) } ?? false
                cdpCap.captureAfterSettle(after: out.postedAt ?? clock.now(), isNavigation: isNav)
            }
            if config.osAwareness, let parsedCmd, let delay = Self.postActionStateRefreshDelay(for: parsedCmd) {
                schedulePostActionStateRefresh(delay: delay)
            }
        }
        // Flush any state update that arrived while busy (or after wait/open/tab) before
        // sending command.results so the planner's next turn sees fresh frontmost/running apps.
        // While more commands remain queued (`busy == true`), latch `pendingStatePublish` so
        // the flush runs as soon as the batch drains.
        let isWaitOpenOrTab: Bool
        if let parsedCmd {
            switch parsedCmd {
            case .wait, .open, .tab:
                isWaitOpenOrTab = true
            default:
                isWaitOpenOrTab = false
            }
        } else {
            isWaitOpenOrTab = false
        }
        let wantsStateFlush = pendingStatePublish || isWaitOpenOrTab
        if busy {
            pendingStatePublish = wantsStateFlush
        } else if wantsStateFlush {
            publishState()
        }
        send(EventType.commandResults, CommandResults(results: [commandResult(cmd, out)]))
        // The local note may name another app: log and show it, never send it.
        // While the model may see Freefall the pill can land in a frame, so
        // it then shows the error without the name.
        if let note = out.localNote {
            events.log("cmd \(cmd.cmd_id): \(note)")
            if let o = overlay { o.model.showError(o.visibleToCapture ? "Blocked by another app" : note) }
        }
        events.commandDone(cmd, out)
        if !queue.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.pump() }
        } else if !busy {
            scheduleIdleCaptureRelease()
        }
    }

    // MARK: - Stop paths

    func userInput(_ d: InputArbiter.Decision) {
        switch d {
        case .ignore: return
        case .interrupt: halt(nack: .userInput)
        case .killAll:
            halt(nack: .escape)
            stopped = true
            releaseCaptureNow(reason: "stopped")
            overlay?.model.set(state: .paused, text: "Stopped")
        }
    }

    public func userStop() {
        stopped = true
        halt(nack: .escape)
        releaseCaptureNow(reason: "stopped")
        overlay?.model.set(state: .paused, text: "Stopped")
    }

    /// Cancel pending work, release held input, tell the brain.
    func halt(nack scope: NackScope?) {
        let interruptPlan = scope == .userInput && config.interruptsOnInput && planning && !takeoverPending
        planning = false
        overlay?.model.cancelPreview()  // nothing previewed runs after a stop
        let ids = ([inFlight] + queue.map { Optional($0) }).compactMap { $0?.cmd_id }
        queue.removeAll()
        insertPending = false
        if scope == .escape || scope == .userInput {
            clearActiveConfirm(approved: false)
        }
        if scope == .escape {
            voice.flush()
            escapePressed()
        }
        clearUserExplicit()
        inFlight = nil
        busy = false
        generation = UUID()
        let released = work.sync {
            simulation.releaseAll()
            return executor.releaseAll()
        }
        guard let scope else { return }
        if interruptPlan || !ids.isEmpty || scope == .escape || !released.isEmpty {
            if scope == .userInput { takeoverPending = true }
            send(EventType.inputNack, InputNack(scope: scope, cmdIDs: ids, released: released))
            events.log("nack \(scope.rawValue) cmds=\(ids) released=\(released)")
        }
    }

    /// Release held keys and buttons if the process dies with them down.
    func installCrashRelease() {
        ClientSession.current = self
        atexit { ClientSession.current?.executor.releaseAll() }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                ClientSession.current?.executor.releaseAll()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    nonisolated(unsafe) static weak var current: ClientSession?
}
