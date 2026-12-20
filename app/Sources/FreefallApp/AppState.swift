import AppKit
import AVFoundation
import Combine
import FreefallClient
import FreefallCore
import os
import Security

/// One executed line and its six clocks (ms), for the popover and History.
struct Step: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case done, active, waiting, todo, failed }
    var id: String  // cmd_id
    var line: String
    var text: String  // plain words: "Typed \"Jev\""
    var status: Status
    var ok = true
    var via = ""
    var see: Double?, send: Double?, think: Double?, act: Double?, app: Double?, check: Double?
    var waitedMs: Double?  // confirmation wait inside Act
    var totalMs: Double { [see, send, think, act, app, check].compactMap { $0 }.reduce(0, +) }
}

struct TaskRecord: Identifiable, Codable, Equatable {
    /// A UUID the app assigns when it first sees the task. Older history.json
    /// records kept the brain's task id here; they still load.
    var id: String
    /// "<brain session>/<task id>": the brain numbers tasks from 1 in every
    /// session, so the raw task id is not unique. Nil in older records.
    var run: String?
    var title: String
    var state: String  // active | queued | done | stopped
    var started: Date
    var ended: Date?
    var mode: String
    var notes: [String] = []
    var steps: [Step] = []
    var duration: Double { (ended ?? Date()).timeIntervalSince(started) }
    var landed: Bool { state == "done" }
}

/// A request waiting for the brain. A string literal is a typed request.
struct PendingText: Equatable, ExpressibleByStringLiteral {
    var text: String
    var replay = false
    init(text: String, replay: Bool = false) {
        self.text = text
        self.replay = replay
    }
    init(stringLiteral value: String) { self.init(text: value) }
}

/// History bookkeeping: brain events land on the record of their own run.
enum TaskBook {
    static func run(session: String?, task: String) -> String { "\(session ?? "")/\(task)" }

    /// Applies a task update; a task first seen gets a new record (fresh
    /// UUID, start time and mode) even when an older run had the same task id.
    static func update(_ t: TaskUpdated, session: String?, mode: String, in tasks: inout [TaskRecord], now: Date = Date()) {
        let key = run(session: session, task: t.task_id)
        if let i = tasks.firstIndex(where: { $0.run == key }) {
            tasks[i].state = t.state
            tasks[i].title = t.title
            if let n = t.notes { tasks[i].notes = n }
            if t.state == "done" || t.state == "stopped" { tasks[i].ended = tasks[i].ended ?? now }
        } else {
            let ended: Date? = t.state == "done" || t.state == "stopped" ? now : nil
            tasks.insert(TaskRecord(id: UUID().uuidString, run: key, title: t.title, state: t.state, started: now, ended: ended,
                                    mode: mode, notes: t.notes ?? []), at: 0)
        }
        tasks = retainingHistory(tasks, session: session)
    }

    /// Keep the newest 200 finished records and this session's unfinished
    /// runs. An unfinished record of an earlier session (the app or the brain
    /// quit mid-task) never finishes, so it counts toward the 200 like a
    /// finished one instead of staying forever.
    static func retainingHistory(_ tasks: [TaskRecord], session: String?) -> [TaskRecord] {
        let prefix = run(session: session, task: "")
        var kept = 0
        return tasks.filter { task in
            if task.state == "active" || task.state == "queued", task.run?.hasPrefix(prefix) ?? false { return true }
            kept += 1
            return kept <= 200
        }
    }

    /// The active task of this session (never a stale record from history).
    static func activeIndex(session: String?, in tasks: [TaskRecord]) -> Int? {
        let prefix = run(session: session, task: "")
        return tasks.firstIndex { $0.state == "active" && ($0.run?.hasPrefix(prefix) ?? false) }
    }

    /// Records a finished command as a step of the active task, matching
    /// command ids within that record only.
    static func record(_ step: Step, session: String?, in tasks: inout [TaskRecord]) {
        guard let i = activeIndex(session: session, in: tasks) else { return }
        if let j = tasks[i].steps.firstIndex(where: { $0.id == step.id }) { tasks[i].steps[j] = step } else { tasks[i].steps.append(step) }
    }

    /// The step a clock report belongs to: command ids restart with each
    /// brain session, so only this session's records are searched.
    static func stepIndex(cmd: String, session: String?, in tasks: [TaskRecord]) -> (Int, Int)? {
        let prefix = run(session: session, task: "")
        for i in tasks.indices where tasks[i].run?.hasPrefix(prefix) ?? false {
            if let j = tasks[i].steps.firstIndex(where: { $0.id == cmd }) { return (i, j) }
        }
        return nil
    }
}

enum ConnectionStatus: Equatable { case off, connecting, connected, unreachable(String) }

/// The brain uses Listening between tasks even when the client microphone is closed.
struct MenuBarActivity {
    let label: BuddyState
    let microphoneOpen: Bool

    var displayLabel: BuddyState {
        guard label == .idle || label == .listening else { return label }
        return microphoneOpen ? .listening : .idle
    }

    var isActive: Bool {
        microphoneOpen || label == .thinking || label == .working || label == .waiting
    }
}

/// App-wide state. Settings persist in UserDefaults, history in Application
/// Support, API keys in the Keychain (never in files).
final class AppState: ObservableObject {
    /// Where settings persist. `--self-test` swaps in a throwaway suite before
    /// `shared` is first touched, so a test never changes the user's settings.
    /// Only the app's entry points set it. Tests pass their own store to
    /// `init(store:)` instead: tests run in parallel, and one that swapped this
    /// global changed the settings another test's AppState read.
    static var store = UserDefaults.standard
    /// Where task memory lives; `--self-test` points it at its own folder.
    static var memoryDirectory = MemoryStore.defaultDirectory
    static let shared = AppState(memory: MemoryStore(directory: memoryDirectory))

    @Published var mode: InputMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            if mode != oldValue, let active = session {
                session = nil
                active.close()
                status = .off
                // Live sends no request that would reconnect: without a new
                // session its open mic would stream to nothing.
                if live { connect() }
            }
        }
    }
    @Published var brainURL: String { didSet { defaults.set(brainURL, forKey: "brainURL") } }
    @Published var provider: String { didSet { defaults.set(provider, forKey: "provider") } }
    @Published var model: String { didSet { defaults.set(model, forKey: "model") } }
    @Published var driveConsent: Bool { didSet { defaults.set(driveConsent, forKey: "driveConsent"); if !driveConsent && mode == .drive { mode = .background } } }
    /// Ask before sending, deleting, paying or entering credentials (default
    /// on). Off: Freefall never asks. Sent to the brain in session.create.
    @Published var confirmRisky: Bool { didSet { defaults.set(confirmRisky, forKey: "confirmRisky"); captureChanged(oldValue != confirmRisky) } }
    @Published var countdown: Int {
        didSet {
            let clamped = min(30, max(1, countdown))
            if clamped != countdown {
                countdown = clamped
                return
            }
            defaults.set(countdown, forKey: "countdown")
            session?.confirmCountdown = Double(countdown)
        }
    }
    @Published var showBuddy: Bool {
        didSet {
            defaults.set(showBuddy, forKey: "showBuddy")
            syncHUDVisibility()
        }
    }
    @Published var hudStyle: HUDStyle {
        didSet {
            defaults.set(hudStyle.rawValue, forKey: "hudStyle")
            syncHUDVisibility()
        }
    }
    @Published var soundCuesOn: Bool {
        didSet {
            defaults.set(soundCuesOn, forKey: "soundCuesOn")
            soundCues.enabled = soundCuesOn
        }
    }
    @Published var osAwareness: Bool {
        didSet {
            defaults.set(osAwareness, forKey: "osAwareness")
            captureChanged(oldValue != osAwareness)
        }
    }
    /// Pending approval card mirrored across Notch HUD, Popover, and macOS Notification Center.
    @Published var pendingApproval: PendingApproval? = nil
    /// Hold background approval prompts indefinitely until the user explicitly approves or rejects.
    @Published var persistentBackgroundApprovals: Bool {
        didSet {
            defaults.set(persistentBackgroundApprovals, forKey: "persistentBackgroundApprovals")
            captureChanged(oldValue != persistentBackgroundApprovals)
        }
    }
    /// Allow background requests to queue behind an active background task.
    @Published var jobQueueEnabled: Bool {
        didSet {
            defaults.set(jobQueueEnabled, forKey: "jobQueueEnabled")
            captureChanged(oldValue != jobQueueEnabled)
        }
    }
    /// Drive & capture the dedicated Freefall Chrome browser invisibly over loopback CDP.
    @Published var cdpWorkerEnabled: Bool {
        didSet {
            defaults.set(cdpWorkerEnabled, forKey: "cdpWorkerEnabled")
            captureChanged(oldValue != cdpWorkerEnabled)
        }
    }
    /// Live status of loopback Chrome CDP on port 9222.
    @Published var chromeCDPStatus: Bool = false
    @Published var chromeLaunchError: String? = nil
    /// macOS Notification Center bridge (replaceable with a mock in tests).
    var notifications: NotificationDelivering {
        didSet { rebuildNotificationCoordinator() }
    }
    private(set) var notificationCoordinator: ApprovalNotificationCoordinator
    /// Replaceable seam for Notch HUD hover suppression in tests.
    lazy var isNotchHovered: () -> Bool = { [weak self] in
        guard let self else { return false }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { self.overlay.notch.model.isHovered }
        }
        return false
    }
    @Published var followCursor: Bool { didSet { defaults.set(followCursor, forKey: "followCursor"); overlay.model.followPointer = followCursor } }
    @Published var speed: Double { didSet { defaults.set(speed, forKey: "speed") } }
    @Published var letModelSeeFreefall: Bool { didSet { defaults.set(letModelSeeFreefall, forKey: "seeFreefall") } }
    /// Drawings (Settings > General): the model may draw on screen, sees its
    /// own drawings in the frames (on by default, so it can check them), and
    /// the companion glides at this speed.
    @Published var drawingOn: Bool {
        didSet { defaults.set(drawingOn, forKey: "drawingOn"); overlay.drawing.store.setPaused(!drawingOn) }
    }
    @Published var drawingsVisible: Bool {
        didSet {
            defaults.set(drawingsVisible, forKey: "drawingsVisible")
            overlay.drawing.setVisibleToModel(drawingsVisible)
            captureChanged(oldValue != drawingsVisible)
        }
    }
    @Published var cursorSpeed: Theme.Buddy.Speed {
        didSet { defaults.set(cursorSpeed.rawValue, forKey: "cursorSpeed"); Theme.Buddy.speed = cursorSpeed }
    }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    /// `screen` (default): the whole display goes to the model. `app`: Private
    /// mode, only `privateApp`'s windows.
    @Published var captureMode: CaptureMode { didSet { defaults.set(captureMode.rawValue, forKey: "captureMode"); captureChanged(oldValue != captureMode) } }
    @Published var privateApp: String { didSet { defaults.set(privateApp, forKey: "privateApp"); captureChanged(oldValue != privateApp && captureMode == .app) } }
    /// The companies the user accepted in the disclosure (what Freefall
    /// sends, and to whom). Stored as a set, so turning Live on or switching
    /// the model to a company not in it asks again before any frame or audio
    /// goes there.
    @Published var consent: Disclosure.Consent {
        didSet { defaults.set(consent.stored, forKey: "disclosureRecipients") }
    }
    /// Live was asked for, but its company is not accepted yet: the
    /// disclosure names it, and accepting turns Live on.
    @Published var wantsLive = false
    /// `allowLiveWithLocalSpeech` was toggled on (or voice-triggered Live tried to
    /// override local speech) before the Live provider's company was accepted.
    @Published var pendingLiveOverrideConsent = false
    private var revertingLiveOverride = false
    /// Who receives data right now (with the Live model while Live is on or asked for).
    var shownRecipients: [String] { recipients(includeLive: live || wantsLive || pendingLiveOverrideConsent) }
    /// Accepted, and the acceptance covers everyone who would receive data now.
    /// No frame is sent before this (connect() waits for it).
    var disclosureAccepted: Bool { consent.covers(shownRecipients) }
    /// Set when something wanted to connect before the disclosure was accepted.
    @Published var needsDisclosure = false
    /// Shows the disclosure window (set by the app delegate).
    var showDisclosure: () -> Void = {}

    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    /// Settings > Startup: check GitHub for a signed newer release once a day.
    /// Off by default: until it is on, or the user clicks "Check for Updates...",
    /// Freefall makes no update request. It only tells; it never downloads by itself.
    @Published var updateDaily: Bool { didSet { defaults.set(updateDaily, forKey: "updateDailyCheck") } }
    /// Set by the update controller: one line in the popover when the daily check found a release.
    @Published var updateNote: String?
    /// Told after each brain start (updates: two failures in a row offer the previous version).
    var brainHealth: (Bool) -> Void = { _ in }
    /// The popover's "Download…" on the update note (set by the app delegate).
    var openUpdate: () -> Void = {}
    /// "Voice stays on this Mac": speech-to-text on a local Whisper server (README: Voice that stays on your Mac).
    @Published var voiceLocal: Bool { didSet { defaults.set(voiceLocal, forKey: "voiceLocal") } }
    /// Spoken language, ISO 639-1 ("" = detect).
    @Published var voiceLanguage: String { didSet { defaults.set(voiceLanguage, forKey: "voiceLanguage") } }
    /// Always-On local voice listening ("alwaysListening").
    @Published var alwaysListening: Bool {
        didSet {
            defaults.set(alwaysListening, forKey: "alwaysListening")
            if alwaysListening != oldValue {
                if alwaysListening && !voiceMuted && status == .off && disclosureAccepted && !quietSessions {
                    connect()
                }
                syncMic()
                syncNotchHUD()
            }
        }
    }
    /// Ephemeral 1-click microphone mute while Always Listening is on.
    @Published var voiceMuted: Bool = false {
        didSet {
            if voiceMuted != oldValue {
                syncMic()
                syncNotchHUD()
            }
        }
    }
    /// Explicit opt-in to allow on-demand Live mode handoff even while local speech-to-text is active.
    @Published var allowLiveWithLocalSpeech: Bool {
        didSet {
            guard allowLiveWithLocalSpeech != oldValue, !revertingLiveOverride else { return }
            if allowLiveWithLocalSpeech {
                let liveRecipients = Disclosure.recipients(
                    provider: provider, model: model,
                    liveProvider: LiveProviders.forApp(liveProvider),
                    openAIKey: KeychainStore.has(account: "OPENAI_API_KEY"),
                    localBaseURL: localBaseURL,
                    voiceLocal: voiceStaysLocal,
                    allowLiveOverride: true
                )
                if !consent.covers(liveRecipients) {
                    revertingLiveOverride = true
                    allowLiveWithLocalSpeech = false
                    revertingLiveOverride = false
                    pendingLiveOverrideConsent = true
                    needsDisclosure = true
                    showDisclosure()
                    return
                }
            }
            defaults.set(allowLiveWithLocalSpeech, forKey: "allowLiveWithLocalSpeech")
            if !allowLiveWithLocalSpeech && voiceKeptLocal && live { endLive(notify: true) }
            brainSettingsChanged()
        }
    }
    /// Speak concise task-done summaries when no `say` line was spoken during the task.
    @Published var speakTaskSummaries: Bool {
        didSet {
            defaults.set(speakTaskSummaries, forKey: "speakTaskSummaries")
            session?.speakTaskDone = speakTaskSummaries
        }
    }
    /// How much pointer motion counts as "you took control" in Drive and Dry-run.
    @Published var pointerTolerance: PointerTolerance {
        didSet {
            defaults.set(pointerTolerance.rawValue, forKey: "pointerTolerance")
            if pointerTolerance != oldValue, session != nil { connect() }  // the input tap reads it at session start
        }
    }

    // Spoken replies (Settings > Voice). Applied to the next session.
    @Published var voiceOn: Bool { didSet { defaults.set(voiceOn, forKey: "voiceOn"); speechChanged() } }
    @Published var voiceEngine: SpeechSettings.Engine { didSet { defaults.set(voiceEngine.rawValue, forKey: "voiceEngine"); speechChanged() } }
    @Published var voiceName: String { didSet { defaults.set(voiceName, forKey: "voiceName"); speechChanged() } }
    @Published var voiceRate: Double { didSet { defaults.set(voiceRate, forKey: "voiceRate"); speechChanged() } }

    /// The Live model's voice plays only with Speak replies on (opt-in, off by
    /// default) and never in a quiet session.
    var liveVoice: Bool { voiceOn && !quietSessions }

    var speechSettings: SpeechSettings {
        SpeechSettings(enabled: voiceOn, engine: voiceEngine, voice: voiceName.isEmpty ? nil : voiceName, rate: voiceRate)
    }

    /// The running session keeps its engine; swap it for the new settings.
    func speechChanged() {
        session?.speakLive = liveVoice
        session?.setSpeech(
            speechSettings,
            key: { KeychainStore.read(account: "OPENAI_API_KEY") },
            geminiKey: { KeychainStore.read(account: "GEMINI_API_KEY") }
        )
    }

    /// "Play a test reply" (onboarding and Settings > Voice): one fixed line in
    /// the picked voice. No microphone, no brain. Cloud voices send only this
    /// line with their saved key; otherwise it plays on this Mac.
    static let testReplyText = "Hi, I'm Freefall. Hold the talk keys and tell me what to do."
    var testVoice: SpeechEngine?

    func playTestReply(_ text: String = AppState.testReplyText) {
        testVoice?.stop()
        var s = speechSettings
        s.enabled = true
        testVoice = Speech.make(
            s,
            openAIKey: { KeychainStore.read(account: "OPENAI_API_KEY") },
            geminiKey: { KeychainStore.read(account: "GEMINI_API_KEY") }
        )
        testVoice?.onSpeakingChanged = { [weak self] speaking in self?.handleSpeakingChanged(speaking, source: .testVoice) }
        testVoice?.speak(text)
    }

    /// Opens onboarding again (Settings > General). Set by the app delegate.
    var runOnboarding: () -> Void = {}

    /// Shortcuts, microphone and memory (one JSON value in UserDefaults).
    @Published var companion: CompanionSettings {
        didSet {
            companion.save(to: defaults)
            if companion.talk != oldValue.talk || companion.stop != oldValue.stop || companion.open != oldValue.open {
                shortcutsChanged?()
            }
            if companion.memoryEnabled != oldValue.memoryEnabled { sendMemory() }
        }
    }
    /// Set by the app delegate: re-register the global shortcuts.
    var shortcutsChanged: (() -> Void)?
    /// A shortcut another app or macOS already holds, in plain words.
    @Published var shortcutNote: String?
    /// Why the open shortcut does not work on this Mac (set when shortcuts
    /// are registered); nil when it works. Settings and onboarding show it.
    @Published var openShortcutNote: String?
    /// The open shortcut, only when it works on this Mac.
    var workingOpenShortcut: Shortcut? { openShortcutNote == nil ? companion.open : nil }
    /// Set on the launch where a saved ⌃Space was changed to ⌃⇧Space.
    @Published var talkMovedNote: String?
    /// The latest answer Freefall gave in words (Copy / Insert).
    @Published var answer: String?
    @Published var answerNote: String?
    /// The card holds what went wrong (an error, a lost connection), not an
    /// answer: it says so and offers no Insert.
    @Published var answerIsProblem = false
    /// Tries the brain again by itself after the connection drops.
    let reconnectPolicy = ReconnectPolicy()
    /// The try in progress after a drop; 0 when connected or not recovering.
    private(set) var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    let memory: MemoryStore
    let loginItem: LaunchAtLogin
    let microphones: AudioInputListing
    var pasteboard: PasteboardWriting = SystemPasteboard()

    @Published var status: ConnectionStatus = .off
    @Published var label: BuddyState = .idle
    @Published var tasks: [TaskRecord] = []
    @Published var draft = ""
    @Published var listening = false
    @Published var live = false
    @Published var liveDetail: String?
    /// The model that transcribes on this Mac (LocalSpeechModel id); "" = in the cloud.
    @Published var speechModel: String {
        didSet {
            guard speechModel != oldValue else { return }
            defaults.set(speechModel, forKey: "speechModel")
            if !speechModel.isEmpty && !allowLiveWithLocalSpeech && live { endLive(notify: true) }
            brainSettingsChanged()
        }
    }
    @Published var liveProvider: String { didSet { defaults.set(liveProvider, forKey: "liveProvider") } }
    /// One line about the brain: who runs it, or what went wrong, in plain words.
    @Published var brainNote: String?
    /// "Use my ChatGPT plan": is the user's Codex CLI there and signed in (category only).
    @Published var chatgptSignIn: ChatGPTPlan.SignIn = .unchecked
    /// Onboarding's "Signed in on this Mac": each agent CLI's own status check (category only).
    @Published var agentAccounts: [AgentCLI: AgentAccount] = [:]
    /// The onboarding page a first run left off on (`OnboardingStep.key`), so a
    /// relaunch (macOS asks to quit and reopen after Screen Recording) resumes there.
    var onboardingResumeStep: String? {
        get { defaults.string(forKey: "onboardingStep") }
        set { defaults.set(newValue, forKey: "onboardingStep") }
    }
    /// The first-run dry run: nil = not run, else what happened.
    @Published var demo: DemoState = .idle

    enum DemoState: Equatable { case idle, running, done(planned: Int, said: String), failed(String) }

    let defaults: UserDefaults
    let overlay = OverlayController()
    let brain = BrainProcess()
    let soundCues = SoundCuePlayer()
    /// Thread-safe multi-source echo suppression gate + active audio session reference.
    private struct AudioGateState: @unchecked Sendable {
        var echo = EchoGateState()
        var session: ClientSession?
        var audioSeq: UInt32 = 0
        var lastLevelDispatchAt: Double = 0
        var lastDispatchedLevel: Double = 0
    }
    private let echoGate = OSAllocatedUnfairLock(initialState: AudioGateState())
    private var lastWakeArmed = false
    var openPopoverFromHUD: () -> Void = {}
    /// Keychain read for the brain we start; `--self-test` reads nothing.
    var brainKeys: ([String]) -> [String: String] = { KeychainStore.keys(for: $0) }
    /// Is a key saved for this account (existence only); `--shot` answers without the Keychain.
    var keyIsSaved: (String) -> Bool = { AppState.keyPresence.has($0) }
    /// Remembered for a few seconds: the popover's model card asks on every redraw.
    static let keyPresence = KeyPresence(lookup: { KeychainStore.has(account: $0) })
    /// `--self-test` sessions: no screen capture (plain gray frames instead),
    /// no input tap, no Drop flight and no voice, so its dry run asks for no
    /// permission, records nothing, draws nothing on screen and stays silent.
    var quietSessions = false
    var pendingText: [PendingText] = []
    var forcedMode: InputMode?
    var session: ClientSession? {
        didSet {
            echoGate.withLock { $0.session = session }
        }
    }
    let mic = MicStreamer(chunkMs: 20)
    var confirmStarted: [String: Date] = [:]
    /// The brain session task and command ids belong to (set on connect).
    var brainSession: String?

    /// `store`: where settings persist (default: `AppState.store`, read once here).
    init(store: UserDefaults = AppState.store, memory: MemoryStore = MemoryStore(),
         loginItem: LaunchAtLogin = LaunchAtLogin(), microphones: AudioInputListing = CoreAudioInputs(),
         notifications: NotificationDelivering = SystemNotificationManager()) {
        self.defaults = store
        self.memory = memory
        self.loginItem = loginItem
        self.microphones = microphones
        self.notifications = notifications
        self.notificationCoordinator = ApprovalNotificationCoordinator(notifications: notifications)
        let d = store
        // Not ⌃Space on a Mac where macOS switches the input source on it: the
        // default, and a saved ⌃Space once (the popover says so). Sample and
        // self-test settings keep the plain default.
        var talkMoved = false
        if d === UserDefaults.standard {
            let loaded = CompanionSettings.load(from: d, symbolicHotKeys: AppState.symbolicHotKeys,
                                                keyboardSources: AppState.keyboardSources)
            companion = loaded.settings
            talkMoved = loaded.moved
        } else {
            companion = CompanionSettings.load(from: d)
        }
        mode = InputMode(rawValue: d.string(forKey: "mode") ?? "") ?? .background
        brainURL = d.string(forKey: "brainURL") ?? Freefall.defaultBrainURL
        provider = d.string(forKey: "provider") ?? "OpenAI"
        model = d.string(forKey: "model") ?? "gpt-6-luna"
        driveConsent = d.bool(forKey: "driveConsent")
        confirmRisky = d.object(forKey: "confirmRisky") as? Bool ?? true
        let storedCountdown = d.object(forKey: "countdown") as? Int ?? 10
        countdown = min(30, max(1, storedCountdown))
        showBuddy = d.object(forKey: "showBuddy") as? Bool ?? true
        hudStyle = HUDStyle(rawValue: d.string(forKey: "hudStyle") ?? "") ?? .notchOnly
        soundCuesOn = d.object(forKey: "soundCuesOn") as? Bool ?? true
        osAwareness = d.object(forKey: "osAwareness") as? Bool ?? true
        persistentBackgroundApprovals = d.object(forKey: "persistentBackgroundApprovals") as? Bool ?? true
        jobQueueEnabled = d.object(forKey: "jobQueueEnabled") as? Bool ?? true
        cdpWorkerEnabled = d.bool(forKey: "cdpWorkerEnabled")
        followCursor = d.object(forKey: "followCursor") as? Bool ?? true
        speed = d.object(forKey: "speed") as? Double ?? 0.5
        letModelSeeFreefall = d.bool(forKey: "seeFreefall")
        drawingOn = d.object(forKey: "drawingOn") as? Bool ?? true
        drawingsVisible = d.object(forKey: "drawingsVisible") as? Bool ?? true
        cursorSpeed = Theme.Buddy.Speed(rawValue: d.string(forKey: "cursorSpeed") ?? "") ?? .normal
        onboarded = d.bool(forKey: "onboarded")
        captureMode = CaptureMode(rawValue: d.string(forKey: "captureMode") ?? "") ?? .defaultMode
        privateApp = d.string(forKey: "privateApp") ?? ""
        consent = Disclosure.Consent()
        speechModel = LocalSpeechModel.named(d.string(forKey: "speechModel"))?.id ?? ""
        liveProvider = LiveProviders.forApp(d.string(forKey: "liveProvider"))
        autoStartBrain = d.object(forKey: "autoStartBrain") as? Bool ?? true
        updateDaily = d.bool(forKey: "updateDailyCheck")  // off unless turned on
        voiceLocal = d.bool(forKey: "voiceLocal")
        voiceLanguage = d.string(forKey: "voiceLanguage") ?? ""
        alwaysListening = d.bool(forKey: "alwaysListening")
        allowLiveWithLocalSpeech = d.bool(forKey: "allowLiveWithLocalSpeech")
        speakTaskSummaries = d.bool(forKey: "speakTaskSummaries")
        // Answers are written on screen; speaking them is opt-in (off until turned on).
        voiceOn = d.object(forKey: "voiceOn") as? Bool ?? false
        voiceEngine = SpeechSettings.Engine(rawValue: d.string(forKey: "voiceEngine") ?? "") ?? .system  // cloud is opt-in
        voiceName = d.string(forKey: "voiceName") ?? ""
        voiceRate = d.object(forKey: "voiceRate") as? Double ?? 0.5
        pointerTolerance = PointerTolerance(rawValue: d.string(forKey: "pointerTolerance") ?? "") ?? .standard
        tasks = HistoryStore.load()
        // Before the set existed a plain flag was stored. An old `true`
        // counts as accepted for the current recipients (Live off): turning
        // Live on, or a new company, asks again.
        consent = Disclosure.Consent.load(stored: d.stringArray(forKey: "disclosureRecipients"),
                                          legacyAccepted: d.bool(forKey: "disclosureAccepted"),
                                          legacyRecipients: { self.recipients(includeLive: false) })
        if d.object(forKey: "disclosureAccepted") != nil {
            d.set(consent.stored, forKey: "disclosureRecipients")
            d.removeObject(forKey: "disclosureAccepted")
        }
        if talkMoved { talkMovedNote = SystemShortcuts.movedNote() }
        Theme.Buddy.speed = cursorSpeed  // didSet does not run in init
        overlay.drawing.setVisibleToModel(drawingsVisible)
        if !drawingOn { overlay.drawing.store.setPaused(true) }
        soundCues.enabled = soundCuesOn
        soundCues.onSpeakingChanged = { [weak self] speaking in self?.handleSpeakingChanged(speaking, source: .soundCues) }
        syncHUDVisibility()
        syncNotchHUD()
        wireNotchHUDActions()
        rebuildNotificationCoordinator()
        notifications.requestAuthorization()
    }

    private func rebuildNotificationCoordinator() {
        let coord = ApprovalNotificationCoordinator(notifications: notifications)
        coord.isNotchHovered = { [weak self] in self?.isNotchHovered() ?? false }
        coord.isBackgroundMode = { [weak self] in self?.effectiveMode == .background }
        coord.isQuiet = { [weak self] in self?.quietSessions ?? false }
        notificationCoordinator = coord
        notifications.onApprovalAction = { [weak self] id, approved in
            DispatchQueue.main.async { self?.resolveApproval(id: id, approved: approved) }
        }
        notifications.onOpenApp = { [weak self] in
            DispatchQueue.main.async { self?.openPopoverFromHUD() }
        }
    }

    /// macOS's own shortcut table and enabled keyboards (read-only preferences).
    static var symbolicHotKeys: [String: Any]? {
        UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    }
    static var keyboardSources: Int {
        SystemShortcuts.keyboardSources(
            UserDefaults(suiteName: "com.apple.HIToolbox")?.array(forKey: "AppleEnabledInputSources") as? [[String: Any]])
    }

    var providerSpec: String { BrainLaunch.spec(provider: provider, model: model) }

    /// Voice flags for the brain we start (a brain someone else runs keeps its own).
    /// The voice is set to stay on this Mac: the Whisper server or a speech
    /// model downloaded in Settings > Voice. Live, which streams the mic, stays off
    /// unless `allowLiveWithLocalSpeech` is explicitly opted in.
    var voiceKeptLocal: Bool { voiceLocal || !speechModel.isEmpty }
    var brainArguments: [String] {
        BrainLaunch.Voice(local: voiceLocal, language: voiceLanguage, model: speechModel,
                          allowLiveOverride: allowLiveWithLocalSpeech).serveArguments
    }

    /// What the connected brain says about its speech-to-text
    /// (`session.created.voice_local`); nil before it says so or for an older brain.
    @Published var brainReportsVoiceLocal: Bool?

    /// True only when the connected brain reported that the voice stays on
    /// this Mac: what the disclosure says, and what drops the Live model's
    /// company from the recipients. The setting alone never counts.
    var voiceStaysLocal: Bool { BrainLaunch.Voice.staysLocal(brainReported: brainReportsVoiceLocal) }

    /// "Voice stays on this Mac" turned on or off: Live streams the microphone
    /// to its model, so turning it on ends Live (unless override is enabled); then restart our brain.
    func setVoiceLocal(_ on: Bool) {
        voiceLocal = on
        if on && !allowLiveWithLocalSpeech && live { endLive(notify: true) }
        brainSettingsChanged()
    }

    // MARK: - What leaves the Mac

    /// Who receives data: the model's company, the Live model's (only while
    /// Live is on), and OpenAI when its key is saved (speech-to-text and the
    /// safety check).
    func recipients(includeLive: Bool) -> [String] {
        Disclosure.recipients(provider: provider, model: model, liveProvider: includeLive ? LiveProviders.forApp(liveProvider) : nil,
                              openAIKey: KeychainStore.has(account: "OPENAI_API_KEY"), localBaseURL: localBaseURL,
                              voiceLocal: voiceStaysLocal, allowLiveOverride: allowLiveWithLocalSpeech || pendingLiveOverrideConsent)
    }

    /// Where the Local (Ollama) model runs, as the brain will read it.
    var localBaseURL: String? { brainBaseURL(vendor: "ollama") }

    /// A vendor's custom base URL as the brain will read it (environment, then
    /// its config file); nil for the company's own API. The onboarding key
    /// check sends the key there, as the brain will.
    func brainBaseURL(vendor: String) -> String? {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/freefall/config.toml")
        return Disclosure.baseURL(vendor: vendor, env: ProcessInfo.processInfo.environment,
                                  configText: try? String(contentsOf: config, encoding: .utf8))
    }

    /// Who receives per-app notes (the planner only), named like the disclosure.
    var notesRecipient: String? {
        Disclosure.notesRecipient(provider: provider, model: model, localBaseURL: localBaseURL)
    }

    var disclosureText: String {
        Disclosure.firstRun(recipients: shownRecipients, voiceLocal: voiceStaysLocal, memoryOn: companion.memoryEnabled)
    }

    /// The app Private mode shares, nil when none is picked.
    var sharedApp: String? { privateApp.isEmpty ? nil : privateApp }

    var menuBarActivity: MenuBarActivity {
        MenuBarActivity(label: status == .connected ? label : .idle,
                        microphoneOpen: listening || live || (alwaysListening && !voiceMuted && status == .connected && voiceStaysLocal))
    }

    /// The streaming indicator line, while connected.
    var sendingText: String {
        Disclosure.indicator(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                             active: menuBarActivity.isActive, voiceLocal: voiceStaysLocal)
    }

    /// Apps Private mode can share: running apps with a Dock icon, not Freefall.
    static func shareableApps() -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        let names = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .compactMap(\.localizedName)
        return Array(Set(names)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A capture change takes effect on a fresh session.
    func captureChanged(_ changed: Bool) {
        guard changed, session != nil else { return }
        connect()
    }

    func acceptDisclosure() {
        let wanted = needsDisclosure  // something tried to connect before
        let liveWanted = wantsLive
        let overrideWanted = pendingLiveOverrideConsent
        consent.accept(shownRecipients)
        needsDisclosure = false
        wantsLive = false
        pendingLiveOverrideConsent = false
        if overrideWanted {
            allowLiveWithLocalSpeech = true
        }
        if liveWanted {
            setLive(true)  // connects too when needed
        } else if !overrideWanted && (wanted || !pendingText.isEmpty || demo == .running) {
            connect()
        }
    }

    /// Shown under the disclosure when it comes back: the companies added
    /// since the user last agreed (nil on the first run).
    var disclosureNewLine: String? {
        consent.accepted == nil ? nil : Disclosure.newRecipientsLine(consent.unaccepted(shownRecipients))
    }

    var menuBarTitle: String {
        Disclosure.menuBarTitle(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                                active: menuBarActivity.isActive)
    }

    /// What the session gets: Demo forces dry run whatever the mode switch says.
    var effectiveMode: InputMode {
        BrainLaunch.effectiveMode(requested: forcedMode ?? mode, provider: provider, driveConsent: driveConsent)
    }

    /// Keychain accounts handed to the brain we start, as environment variables
    /// of that process only: the selected provider's, the Live model's, and
    /// OpenAI's (speech-to-text, safety checker). Read only for our own brain.
    var keyAccountsForBrain: [String] {
        BrainLaunch.brainKeyAccounts(provider: provider, liveProvider: LiveProviders.forApp(liveProvider))
    }

    /// What to say when the app uses a brain it did not start.
    var externalBrainNote: String {
        let account = BrainLaunch.provider(named: provider).keyAccount
        return BrainLaunch.externalBrainNote(brainURL: brainURL, provider: provider,
                                             keySaved: account.map { KeychainStore.has(account: $0) } ?? false)
    }

    /// Plain-words check before a real run: does the picked provider have a key?
    var missingKey: String? {
        let p = BrainLaunch.provider(named: provider)
        guard let account = p.keyAccount, !KeychainStore.has(account: account) else { return nil }
        return "\(p.name) needs a key. Paste it in Settings > Models."
    }

    var current: TaskRecord? { tasks.first { $0.state == "active" } }
    var queuedTasks: [TaskRecord] {
        let prefix = TaskBook.run(session: brainSession, task: "")
        return tasks.filter { $0.state == "queued" && ($0.run?.hasPrefix(prefix) ?? false) }
    }
    var recent: [TaskRecord] { Array(tasks.filter { $0.state != "active" && $0.state != "queued" }.prefix(3)) }

    /// Approve the currently pending approval from Popover or keyboard.
    func approvePending() {
        guard let id = pendingApproval?.id else { return }
        resolveApproval(id: id, approved: true)
    }

    /// Reject the currently pending approval from Popover or keyboard.
    func rejectPending() {
        guard let id = pendingApproval?.id else { return }
        resolveApproval(id: id, approved: false)
    }

    /// Resolve a pending approval across session, Popover, Notch HUD, and Notification Center.
    func resolveApproval(id: String, approved: Bool) {
        if let session {
            session.replyConfirm(id: id, approved: approved)
        } else {
            if pendingApproval?.id == id { pendingApproval = nil }
            notifications.removeDelivered(id: id)
        }
    }

    /// Dismiss a queued background task via `task.dismiss`.
    func cancelQueuedTask(id: String) {
        let brainTaskID: String
        if let rec = tasks.first(where: { $0.id == id }), let run = rec.run, let slash = run.lastIndex(of: "/") {
            brainTaskID = String(run[run.index(after: slash)...])
        } else {
            brainTaskID = id
        }
        session?.taskAction(EventType.taskDismiss, id: brainTaskID)
        if let idx = tasks.firstIndex(where: { $0.id == id && $0.state == "queued" }) {
            tasks[idx].state = "stopped"
            tasks[idx].ended = Date()
        }
    }

    /// Refresh live port-9222 Freefall Chrome CDP status off the main thread.
    func refreshChromeCDPStatus() {
        let port = CDPBridge.configuredPort()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let running = ChromeLauncher.isRunning(port: port)
            DispatchQueue.main.async {
                self?.chromeCDPStatus = running
            }
        }
    }

    /// Launch dedicated Freefall Chrome (`~/.freefall-chrome`, loopback port 9222) and enable CDP worker mode.
    func launchFreefallChrome() {
        chromeLaunchError = nil
        let port = CDPBridge.configuredPort()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let alreadyRunning = ChromeLauncher.isRunning(port: port)
            var launchErr: String? = nil
            if !alreadyRunning {
                do {
                    _ = try ChromeLauncher.launch(port: port)
                } catch {
                    launchErr = error.localizedDescription
                }
            }
            // Give Chrome a moment to open port 9222 if we just spawned it.
            var ready = alreadyRunning
            if !ready && launchErr == nil {
                for _ in 0..<15 {
                    usleep(150_000)
                    if ChromeLauncher.isRunning(port: port) {
                        ready = true
                        break
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.chromeLaunchError = launchErr
                self.chromeCDPStatus = ready
                if launchErr == nil {
                    let wasEnabled = self.cdpWorkerEnabled
                    self.cdpWorkerEnabled = true
                    if wasEnabled && ready && self.session != nil && self.session?.cdpWorker == nil {
                        self.captureChanged(true)
                    }
                }
            }
        }
    }

    // MARK: - Session

    private var connectionAttempt = UUID()

    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        reconnectWork?.cancel()  // a connect now replaces a scheduled retry
        reconnectWork = nil
        let attempt = UUID()
        connectionAttempt = attempt
        let previous = session
        session = nil
        previous?.close()
        brainReportsVoiceLocal = nil  // the next brain says for itself
        // Nothing is captured or sent before the user accepted the disclosure.
        guard disclosureAccepted else {
            status = .off
            needsDisclosure = true
            showDisclosure()
            return
        }
        guard let url = BrainLaunch.sessionURL(brainURL) else {
            let why = "Enter a valid ws:// or wss:// address in Settings > Brain."
            status = .unreachable(why)
            brainNote = why
            failPending(why)
            endLiveWithoutSession()
            return
        }
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil else {
            brainNote = brain.running ? nil : externalBrainNote  // keys are never pushed to a brain we did not start
            openSession(at: url)
            return
        }
        brainNote = brain.running ? nil : "Starting the brain"
        ensureBrain(url.absoluteString) { [weak self] outcome in
            // A newer connect() owns the session now; this completion is stale.
            guard let self, self.connectionAttempt == attempt else { return }
            if case .failed = outcome { self.brainHealth(false) } else if outcome == .started { self.brainHealth(true) }
            switch outcome {
            case .started:
                self.brainNote = nil
                self.openSession(at: url)
            case .alreadyRunning:
                self.brainNote = self.brain.running ? nil : self.externalBrainNote
                self.openSession(at: url)
            case .failed(let why):
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
                if self.reconnectAttempt > 0 { self.recover(after: why) }  // a retry that failed: the next one
            }
        }
    }

    /// Starts the brain we own (or finds one running), then calls `done` on
    /// the main queue; replaced in tests so no real brain starts.
    lazy var ensureBrain: (String, @escaping (BrainProcess.Outcome) -> Void) -> Void = { [unowned self] url, done in
        let accounts = self.keyAccountsForBrain
        let read = self.brainKeys
        self.brain.ensure(brainURL: url, providerSpec: self.providerSpec, arguments: self.brainArguments,
                          keys: { read(accounts) }, done: done)
    }

    /// No session can open (the brain did not start, for example after a
    /// mode change reconnected Live): Live turns off and closes the mic
    /// instead of showing Listening with audio going nowhere.
    private func endLiveWithoutSession() {
        guard live else { return }
        endLive(notify: false)
        overlay.model.showError("No brain to talk to: Live is off")
    }

    /// A key or the model changed: restart the brain we started so it picks them up.
    func brainSettingsChanged() {
        switch BrainLaunch.settingsChange(brainRunning: brain.running, sessionOpen: session != nil) {
        case .nothing:
            return
        case .reconnect:
            connect()  // re-apply the effective mode (Demo = dry run)
        case .restart:
            DispatchQueue.global().async { [self] in
                brain.stop()
                DispatchQueue.main.async { self.connect() }
            }
        }
    }

    /// Applies a provider or model change; replaced in tests to count calls.
    lazy var applyBrainSettings: () -> Void = { [unowned self] in self.brainSettingsChanged() }

    /// Onboarding's model cards. On Run onboarding again while connected, the
    /// running brain and session switch to the new model at once, so frames
    /// never keep going to the old company while the menu bar names the new
    /// one; on a first run nothing is connected yet and nothing else happens.
    /// ChatGPT plan restarts through `setUseChatGPTPlan`.
    func chooseModel(_ name: String) {
        if name == ChatGPTPlan.providerName { setUseChatGPTPlan(true); return }
        guard provider != name else { return }
        if name == "Demo" {
            useDemoModel()
        } else {
            provider = name
            model = BrainLaunch.provider(named: name).defaultModel
        }
        applyBrainSettings()
    }

    func failPending(_ why: String) {
        pendingText.removeAll()
        if demo == .running {
            demo = .failed(why)
            forcedMode = nil  // the next session uses the mode the user picked
        }
    }

    private func resetApprovalAndNotifications() {
        if let pending = pendingApproval {
            pendingApproval = nil
            notifications.removeDelivered(id: pending.id)
        }
        notificationCoordinator.reset()
    }

    func openSession(at url: URL) {
        let previous = session
        session = nil
        previous?.close()
        resetApprovalAndNotifications()
        var cfg = SessionConfig()
        cfg.brainURL = url
        cfg.mode = effectiveMode
        cfg.driveConsent = driveConsent
        cfg.captureMode = captureMode
        cfg.targetApp = captureMode == .app ? sharedApp : nil  // Private mode: input and capture stay in that app
        cfg.confirmations = confirmRisky
        cfg.confirmCountdown = Double(countdown)
        cfg.captureEnabled = disclosureAccepted
        cfg.pointerTolerance = pointerTolerance
        cfg.capture.includeOwnWindows = letModelSeeFreefall
        overlay.setVisibleToCapture(letModelSeeFreefall)
        cfg.drawingsVisible = drawingsVisible
        overlay.drawing.setVisibleToModel(drawingsVisible)
        cfg.speakLive = liveVoice
        cfg.speech = speechSettings
        // Read only when a cloud voice is picked; keys stay in this process.
        cfg.speechKey = { KeychainStore.read(account: "OPENAI_API_KEY") }
        cfg.geminiSpeechKey = { KeychainStore.read(account: "GEMINI_API_KEY") }
        cfg.speakTaskDone = speakTaskSummaries
        cfg.onSpeakingSourceChanged = { [weak self] source, speaking in self?.handleSpeakingChanged(speaking, source: source) }
        cfg.osAwareness = osAwareness
        cfg.cdpWorker = cdpWorkerEnabled && (cfg.mode == .background)
        cfg.persistentApprovals = persistentBackgroundApprovals && (cfg.mode == .background)
        cfg.jobQueueEnabled = jobQueueEnabled
        cfg.onDemandCapture = (cfg.captureMode == .screen && !cfg.cdpWorker && !quietSessions)
        if quietSessions {
            cfg.captureEnabled = false
            cfg.blankFrames = true
            cfg.inputTap = false
            cfg.flyToTargets = false
            cfg.speakLive = false
            cfg.speech = nil  // silent: no spoken `say`, no Keychain read for a cloud voice
            cfg.speechKey = { nil }
            cfg.geminiSpeechKey = { nil }
            cfg.speakTaskDone = false
        }
        let s = ClientSession(config: cfg, overlay: overlay)
        wire(s)
        status = .connecting
        session = s
        s.start()
    }

    /// What the app does with a session's events. Separate from opening it,
    /// so tests can drive a session that never connects anywhere.
    func wire(_ s: ClientSession) {
        s.events.connected = { [weak self, weak s] created in
            guard let self, let s, self.session === s else { return }
            self.status = .connected
            self.brainSession = created.session
            self.brainReportsVoiceLocal = created.voice_local
            self.rememberedTaskIDs.removeAll()
            self.sendMemory()  // before any queued request, so its plan gets it
            let queued = self.pendingText
            self.pendingText.removeAll()
            queued.forEach { self.session?.sendText($0.text, replay: $0.replay) }
            if self.reconnectAttempt > 0 {  // back after a drop: say so
                self.reconnectAttempt = 0
                self.notify(.reconnected, state: .done)
            }
            // A reconnect keeps Live on, unless local speech blocks it without override.
            let localBlocksLive = (self.voiceKeptLocal || self.voiceStaysLocal) && !self.allowLiveWithLocalSpeech
            if self.live && !localBlocksLive {
                s.startLive(provider: LiveProviders.forApp(self.liveProvider),
                            allowLocalOverride: self.allowLiveWithLocalSpeech)
            } else if self.live {
                self.endLive(notify: false)
            }
            self.syncMic()
            self.syncNotchHUD()
        }
        s.events.disconnected = { [weak self, weak s] why in
            // A session we closed on purpose (reconnect, demo) reports late; ignore it.
            guard let self, let s, self.session === s else { return }
            self.resetApprovalAndNotifications()
            // Only a connection that was up, or a retry, recovers by itself:
            // a session refused before it opened (Drive without Input
            // Monitoring) would only fail again.
            let lost = self.status == .connected || self.reconnectAttempt > 0
            self.status = .unreachable(why)
            self.failPending(why)
            if self.live { self.endLive(notify: false) }
            self.syncMic()
            self.syncNotchHUD()
            if lost { self.recover(after: why) }
        }
        s.events.liveState = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.liveDetail = l.error ?? l.provider.map { "\($0.split(separator: ":").last ?? "") · \(Int((l.fps ?? 1).rounded())) fps" }
            if l.on && !self.live {
                let blockedByLocal = (self.voiceKeptLocal || self.voiceStaysLocal) && !self.allowLiveWithLocalSpeech
                if blockedByLocal || !self.consent.covers(self.recipients(includeLive: true)) {
                    s.stopLive()
                    self.liveDetail = nil
                    if blockedByLocal { self.pendingLiveOverrideConsent = true }
                    self.wantsLive = true
                    self.needsDisclosure = true
                    self.showDisclosure()
                    self.syncNotchHUD()
                    return
                }
                self.live = true
                self.syncMic()
                if !self.live {
                    s.stopLive()
                    self.liveDetail = nil
                    return
                }
                if !self.quietSessions { self.soundCues.play(.liveOn) }
                self.syncNotchHUD()
                return
            }
            if !l.on && self.live { self.endLive(notify: false) }
            self.syncNotchHUD()
        }
        s.events.say = { [weak self] text in
            self?.demoSaid = text
            self?.showAnswer(text)
            self?.overlay.replyCard.show(text, isFinal: true)
        }
        s.events.liveTranscript = { [weak self, weak s] t in
            guard let self, let s, self.session === s else { return }
            if t.role == "agent" {
                let isFinal = t.final ?? false
                self.overlay.replyCard.show(t.text, isFinal: isFinal)
                if isFinal {
                    self.showAnswer(t.text)
                }
            } else if t.role == "user", t.final == true {
                self.overlay.replyCard.clearIfUnpinned()
            }
        }
        s.events.liveActivity = { [weak self, weak s] a in
            guard let self, let s, self.session === s else { return }
            if a.interrupted == true {
                self.overlay.replyCard.markInterrupted()
            } else if a.who == "user" && a.active == true {
                self.overlay.replyCard.handleUserSpeechStarted()
            }
        }
        s.events.confirm = { [weak self, weak s] _ in
            guard let self, let s, self.session === s, !self.quietSessions else { return }
            self.soundCues.play(.approvalNeeded)
        }
        s.events.confirmRequested = { [weak self, weak s] req in
            guard let self, let s, self.session === s else { return }
            self.pendingApproval = PendingApproval(from: req)
            self.notificationCoordinator.handleConfirmRequested(req)
        }
        s.events.confirmResolved = { [weak self, weak s] id, approved in
            guard let self, let s, self.session === s else { return }
            if self.pendingApproval?.id == id { self.pendingApproval = nil }
            self.notificationCoordinator.handleConfirmResolved(id: id, approved: approved)
        }
        s.events.label = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.label = BuddyState(label: l.label)
            let armed = l.wake_armed == true
            if armed && !self.lastWakeArmed && !self.quietSessions {
                self.soundCues.play(.wakeArmed)
            }
            self.lastWakeArmed = armed
            self.syncNotchHUD()
        }
        s.events.task = { [weak self, weak s] t in
            guard let self, let s, self.session === s else { return }
            let key = TaskBook.run(session: self.brainSession, task: t.task_id)
            let prevState = self.tasks.first(where: { $0.run == key })?.state
            if t.state == "done" && prevState != "done" && !self.quietSessions {
                self.soundCues.play(.taskDone)
            }
            self.taskUpdated(t)
            self.notificationCoordinator.handleTaskUpdated(t, prevState: prevState)
        }
        s.events.commandDone = { [weak self] c, out in
            if c.line.hasPrefix("type ") { self?.insertFinished(ok: out.ok, dryRun: c.mode == InputMode.dryRun.rawValue) }
            self?.commandDone(c, out)
        }
        s.events.error = { [weak self] e in
            if e.code == "insert" || e.code == "bad_event" { self?.insertFinished(ok: false, dryRun: false) }
            // The overlay shows the short line (ClientSession); when that
            // line could not say it all, the card has the whole reason.
            let n = CompanionNotice.error(code: e.code, message: e.message)
            if n.full != n.short { self?.showProblem(n.full) }
        }
        s.events.clock = { [weak self] c in self?.clock(c) }
        s.events.log = { NSLog("Freefall: %@", $0) }
    }

    /// `replay`: History's "Replay in Dry-run". The title may have been written
    /// by the model or the Live model, so the brain starts it as a model task
    /// (origin "model") and it never becomes a remembered task or preference.
    func ask(_ text: String, replay: Bool = false) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if let session, status == .connected, disclosureAccepted {
            session.sendText(t, replay: replay)  // also resumes input after a stop
        } else {
            // Sent once the session is up (the brain may take a few seconds to start).
            pendingText.append(PendingText(text: t, replay: replay))
            if status != .connecting { connect() }
        }
        draft = ""
    }

    // MARK: - First-run dry run

    var demoSaid = ""
    var demoTaskID: String?

    /// Onboarding's "Use the Demo model": the scripted model, no key, no network.
    func useDemoModel() {
        provider = "Demo"
        model = BrainLaunch.provider(named: "Demo").defaultModel
    }

    /// A safe first run: a dry-run session (nothing is posted to any app) with
    /// the picked model, or the scripted Demo model when no key is set.
    func runDemo() {
        if let missing = missingKey {
            demo = .failed(missing + " Or go back and pick the Demo model.")
            return
        }
        demo = .running
        demoInstant = false
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = ["Find the most obvious button on screen and say what it does. Dry run: do not change anything."]
        connect()
    }

    /// The first value moment, before any key: an instant command in a dry
    /// run. The brain matches "scroll down" before any model call, so it
    /// works with no model key and makes no network call.
    var demoInstant = false
    static let instantDemoText = "scroll down"

    func runInstantDemo() {
        demo = .running
        demoInstant = true
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    /// Called from task updates; finishes the demo and returns to the chosen mode.
    func demoProgress(_ t: TaskUpdated) {
        guard demo == .running else { return }
        if demoTaskID == nil { demoTaskID = t.task_id }
        guard t.task_id == demoTaskID, t.state == "done" || t.state == "stopped" else { return }
        let key = TaskBook.run(session: brainSession, task: t.task_id)
        let planned = tasks.first { $0.run == key }?.steps.count ?? 0
        demo = t.state == "done" ? .done(planned: planned, said: demoSaid)
            : .failed(t.notes?.last ?? "The dry run stopped before it finished.")
        forcedMode = nil
        connect()
    }

    func stop() {
        notificationCoordinator.manualStopInProgress = true
        pendingText.removeAll()  // a request still waiting for the brain is dropped too
        session?.userStop()
    }

    // MARK: - Live, Always Listening & Echo Suppression

    /// Update multi-source echo suppression gate whenever local TTS, Live voice, or sound cues start/finish.
    func handleSpeakingChanged(_ speaking: Bool, source: EchoSource = .speech, now: Double = CFAbsoluteTimeGetCurrent()) {
        echoGate.withLock { s in
            s.echo.setSpeaking(speaking, source: source, now: now)
        }
    }

    /// True when an incoming mic chunk should be dropped to prevent Always-On self-triggering.
    /// Never drops during Live mode (barge-in) or push-to-talk.
    func shouldDropEchoChunk(now: Double = CFAbsoluteTimeGetCurrent()) -> Bool {
        echoGate.withLock { s in
            s.echo.shouldDrop(now: now)
        }
    }

    func syncHUDVisibility() {
        overlay.model.visible = showBuddy && hudStyle.showsCursorBuddy
        let notchOn = hudStyle.showsNotch
        if Thread.isMainThread {
            MainActor.assumeIsolated { overlay.notch.model.enabled = notchOn }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.overlay.notch.model.enabled = notchOn }
            }
        }
    }

    func syncNotchHUD() {
        let isConnected = (status == .connected)
        let al = alwaysListening && voiceStaysLocal
        let muted = voiceMuted
        let isLive = live
        let ptt = listening
        let update: @MainActor () -> Void = { [weak self] in
            self?.overlay.notch.model.syncVoiceMode(
                connected: isConnected,
                alwaysListening: al,
                muted: muted,
                live: isLive,
                ptt: ptt
            )
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(update)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(update) }
        }
    }

    private func wireNotchHUDActions() {
        let wire: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.overlay.notch.model.onToggleMute = { [weak self] in
                self?.voiceMuted.toggle()
            }
            self.overlay.notch.model.onEndLive = { [weak self] in
                self?.setLive(false)
            }
            self.overlay.notch.model.onOpenPopover = { [weak self] in
                self?.openPopoverFromHUD()
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(wire)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(wire) }
        }
    }

    /// Unified microphone lifecycle manager coordinating Always Listening, PTT override,
    /// on-demand Live mode, and echo suppression.
    func syncMic() {
        let alwaysOnActive = alwaysListening && !voiceMuted && status == .connected && voiceStaysLocal && !quietSessions
        let wantsAudio = (live || listening || alwaysOnActive) && disclosureAccepted && !quietSessions

        echoGate.withLock { s in
            s.echo.alwaysListening = alwaysOnActive
            s.echo.live = live
            s.echo.listening = listening
        }

        if wantsAudio {
            mic.onLevel = { [weak self] lv in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                let dispatchInfo: (level: Double, noteSpeech: Bool)? = self.echoGate.withLock { s in
                    let echoGated = s.echo.shouldDrop(now: now)
                    let level = echoGated ? 0 : lv
                    let activeCapture = s.echo.listening || s.echo.live
                    if !activeCapture && level < 0.08 && s.lastDispatchedLevel < 0.08 {
                        return nil
                    }
                    let elapsed = now - s.lastLevelDispatchAt
                    let crossedSpeech = (level >= 0.12 && s.lastDispatchedLevel < 0.12)
                    guard elapsed >= 0.055 || crossedSpeech else { return nil }
                    s.lastLevelDispatchAt = now
                    s.lastDispatchedLevel = level
                    let noteSpeech = !echoGated && level > 0.12 && s.echo.alwaysListening && !activeCapture
                    return (level, noteSpeech)
                }
                guard let info = dispatchInfo else { return }
                if info.noteSpeech {
                    self.echoGate.withLock { $0.session }?.noteLocalVoiceSpeech()
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.overlay.model.setMicLevel(info.level)
                    MainActor.assumeIsolated { self.overlay.notch.model.feedMicLevel(info.level) }
                }
            }
            mic.onChunk = { [weak self] c in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                let target: (ClientSession, UInt32)? = self.echoGate.withLock { s in
                    guard !s.echo.shouldDrop(now: now), let active = s.session else { return nil }
                    s.audioSeq &+= 1
                    return (active, s.audioSeq)
                }
                if let (active, seq) = target {
                    active.sendAudio(c, seq: seq)
                }
            }
            mic.onVoiceProcessingChanged = { [weak self] on in
                let msg = "mic aec=\(on ? "on" : "off")"
                DispatchQueue.main.async {
                    if let session = self?.session {
                        session.events.log(msg)
                    } else {
                        NSLog("Freefall: %@", msg)
                    }
                }
            }
            mic.onFatalRouteError = { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let msg = "mic route failed: \(error.localizedDescription)"
                    if let session = self.session {
                        session.events.log(msg)
                    } else {
                        NSLog("Freefall: %@", msg)
                    }
                    self.overlay.model.showError("Microphone unavailable")
                    if self.live {
                        self.live = false
                        self.liveDetail = nil
                        self.session?.stopLive()
                    }
                    if self.listening {
                        self.listening = false
                        self.session?.endAudio()
                    }
                    self.echoGate.withLock { s in
                        s.echo.live = false
                        s.echo.listening = false
                        s.lastLevelDispatchAt = 0
                        s.lastDispatchedLevel = 0
                    }
                    self.overlay.model.setMicLevel(0)
                    MainActor.assumeIsolated { self.overlay.notch.model.resetVAD() }
                    self.syncNotchHUD()
                }
            }
            if !mic.running {
                mic.deviceID = chosenMicrophone
                do {
                    try mic.start()
                } catch {
                    overlay.model.showError("Microphone unavailable")
                    if live { live = false; liveDetail = nil }
                    if listening { listening = false }
                    syncNotchHUD()
                    return
                }
            }
        } else {
            if mic.running { mic.stop() }
            echoGate.withLock { s in
                s.lastLevelDispatchAt = 0
                s.lastDispatchedLevel = 0
            }
            overlay.model.setMicLevel(0)
            if Thread.isMainThread {
                MainActor.assumeIsolated { overlay.notch.model.resetVAD() }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.overlay.notch.model.resetVAD() }
                }
            }
        }

        if let session, status == .connected {
            session.setVoiceListen(alwaysOnActive && !live && !listening)
        }
    }

    /// Live on: the mic streams continuously to the live model, which watches
    /// the screen and acts through the same safety gate and modes.
    func setLive(_ on: Bool) {
        if on == live { return }
        if !on { wantsLive = false; endLive(notify: true); return }
        // Live streams the mic to its model: refused while the voice stays on
        // this Mac unless the user opted into on-demand Live handoff.
        if (voiceKeptLocal || voiceStaysLocal) && !allowLiveWithLocalSpeech {
            wantsLive = false
            if overlay.model.confirm == nil {
                overlay.model.showError("Voice stays on this Mac: Live is off")
            }
            return
        }
        // The Live model's company must be in what the user accepted; if it
        // is new, ask first (accepting turns Live on). No audio or frame before.
        guard consent.covers(recipients(includeLive: true)) else {
            wantsLive = true
            needsDisclosure = true
            showDisclosure()
            return
        }
        if listening { stopListening() }
        live = true
        liveDetail = "Starting"
        syncMic()
        guard live else { return }  // mic.start() may have failed
        if !quietSessions { soundCues.play(.liveOn) }
        if let session, status == .connected {
            session.startLive(provider: LiveProviders.forApp(liveProvider),
                              allowLocalOverride: allowLiveWithLocalSpeech)
        } else if status != .connecting {
            connect()
        }
        if overlay.model.confirm == nil {
            overlay.model.set(state: .listening)
        }
        syncNotchHUD()
    }

    func endLive(notify: Bool) {
        guard live else { return }
        live = false
        liveDetail = nil
        if notify { session?.stopLive() }
        if !quietSessions { soundCues.play(.liveOff) }
        syncMic()  // keeps mic running and restores setVoiceListen(true) if Always Listening is active
        if overlay.model.confirm == nil {
            overlay.model.set(state: .idle)
        }
        syncNotchHUD()
    }

    /// Push to talk: hold ⌃Space. In Live mode the mic is already open.
    func startListening() {
        session?.stopSpeaking()  // the talk shortcut silences Freefall at once
        guard !listening, !live else { return }
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        if session == nil || status != .connected { connect() }
        session?.resumeInput()
        if alwaysListening {
            session?.setVoiceListen(false)
        }
        listening = true
        syncMic()
        if listening && overlay.model.confirm == nil {
            overlay.model.set(state: .listening)
        }
        syncNotchHUD()
    }

    func stopListening() {
        guard listening, !live else { return }
        listening = false
        session?.endAudio()
        syncMic()  // stops mic, OR keeps mic open & restores setVoiceListen(true) if Always Listening is active
        if overlay.model.confirm == nil {
            overlay.model.set(state: .thinking)
        }
        syncNotchHUD()
    }

    // MARK: - Companion: microphone, answer, memory

    /// The saved microphone when it is connected; nil = system default.
    var chosenMicrophone: UInt32? {
        guard companion.microphoneUID != nil else { return nil }
        return MicrophoneChoice.resolve(uid: companion.microphoneUID, in: microphones.inputDevices())?.id
    }

    func showAnswer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, forcedMode == nil else { return }  // the first-run dry run shows its own result
        answer = t
        answerNote = nil
        answerIsProblem = false
    }

    /// What went wrong, in full, in the answer card ("What happened").
    func showProblem(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        answer = t
        answerNote = nil
        answerIsProblem = true
    }

    /// The companion says it in a few words (40 characters at most), the
    /// bubble next to it and the card say it in full.
    func notify(_ n: CompanionNotice, state: BuddyState) {
        overlay.model.set(state: state, text: n.short)
        overlay.model.say(n.full)
        showProblem(n.full)
    }

    /// The connection dropped: say so, and try again by itself on the
    /// policy's schedule. After the last try it says it gave up, and the
    /// next request (or Settings) tries again.
    func recover(after why: String) {
        guard disclosureAccepted else {
            reconnectAttempt = 0
            return
        }
        reconnectAttempt += 1
        guard let delay = reconnectPolicy.delay(before: reconnectAttempt) else {
            reconnectAttempt = 0
            notify(.gaveUp(reason: why, tries: reconnectPolicy.tries), state: .error)
            return
        }
        notify(.reconnecting(reason: why, attempt: reconnectAttempt, of: reconnectPolicy.tries), state: .error)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.reconnectAttempt > 0 else { return }
            self.connect()
        }
        reconnectWork = work
        scheduleReconnect(delay, work)
    }

    /// Runs a retry after its delay; replaced in tests so it runs at once.
    lazy var scheduleReconnect: (Double, DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func copyAnswer() {
        guard let answer else { return }
        answerNote = AnswerActions.copy(answer, to: pasteboard) ? "Copied" : "Could not copy"
    }

    /// Type the answer into the focused field of the app the user was in.
    /// The brain runs it as a `type` command through the safety gate, in the
    /// current mode (Dry run only shows it). The popover closes first so
    /// focus goes back to that app.
    func insertAnswer(after delay: TimeInterval = 0.35) {
        guard let answer else { return }
        guard let session, status == .connected else {
            answerNote = "Not connected to the brain."
            return
        }
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.session === session else { return }
            self.insertPending = session.insertAnswer(answer)
            self.answerNote = self.insertPending ? "Inserting" : "Nothing to insert"
        }
    }

    /// An Insert waits for its `type` command or for the brain's error.
    var insertPending = false

    func insertFinished(ok: Bool, dryRun: Bool) {
        guard insertPending else { return }
        insertPending = false
        answerNote = !ok ? "Insert did not run" : dryRun ? "Dry run: planned, nothing typed" : "Inserted"
    }

    /// Task ids of this session already in memory (ids restart per brain session).
    var rememberedTaskIDs = Set<String>()

    func remember(task: String) {
        memory.record(task: task)
        sendMemory()
    }

    /// The planner context for the brain: the memory when on, else "".
    var memoryContext: String { companion.memoryEnabled ? memory.context() : "" }

    func sendMemory() {
        guard status == .connected else { return }
        session?.setMemory(memoryContext)
    }

    func clearMemory() {
        try? memory.clear()
        sendMemory()
        objectWillChange.send()
    }

    // MARK: - Task bookkeeping

    func taskUpdated(_ t: TaskUpdated) {
        TaskBook.update(t, session: brainSession, mode: effectiveMode.rawValue, in: &tasks)
        // Task ids restart with each brain session; this set is cleared on connect.
        if MemoryPolicy.remembers(t, memoryOn: companion.memoryEnabled, firstRun: forcedMode != nil),
           rememberedTaskIDs.insert(t.task_id).inserted {
            remember(task: t.title)
        }
        HistoryStore.save(tasks, session: brainSession)
        demoProgress(t)
    }

    func commandDone(_ c: WireCommand, _ out: ExecOutcome) {
        var s = Step(id: c.cmd_id, line: c.line, text: Step.words(for: c.line), status: out.ok ? .done : .failed, ok: out.ok, via: out.via)
        if let w = confirmStarted.removeValue(forKey: c.cmd_id) { s.waitedMs = Date().timeIntervalSince(w) * 1000 }
        TaskBook.record(s, session: brainSession, in: &tasks)
    }

    func clock(_ c: ClockReport) {
        guard let (i, j) = TaskBook.stepIndex(cmd: c.cmd_id, session: brainSession, in: tasks) else { return }
        tasks[i].steps[j].see = c.obs
        tasks[i].steps[j].send = c.net
        tasks[i].steps[j].think = c.inf
        tasks[i].steps[j].act = c.disp
        tasks[i].steps[j].app = c.app
        tasks[i].steps[j].check = c.fb
        HistoryStore.save(tasks, session: brainSession)
    }
}

extension Step {
    /// Plain words for a command line ("click 712 116" -> "Clicked").
    static func words(for line: String) -> String {
        guard let c = CommandParser.parse(line)?.command else { return line }
        switch c {
        case .type(let t): return "Typed \"\(t)\""
        case .click: return "Clicked"
        case .double: return "Double-clicked"
        case .press(let k): return "Pressed \(k.joined(separator: "+"))"
        case .scroll: return "Scrolled"
        case .drag: return "Dragged"
        case .move: return "Moved"
        case .wait(let ms): return "Waited \(ms) ms"
        case .say(let t): return "Said \"\(t)\""
        case .done(let t): return t.isEmpty ? "Done" : t
        case .inspect: return "Looked closer"
        case .readPage(let scope): return scope == "tables" ? "Read tables" : "Read page"
        case .pressElement: return "Pressed"
        case .typeElement(_, let t): return "Typed \"\(t)\""
        case .focusElement: return "Focused"
        case .open(let name): return "Opened \(name)"
        case .media(let action, let count):
            let label: String = {
                switch action {
                case .playPause: return "Play/Pause"
                case .next: return "Next track"
                case .prev: return "Previous track"
                case .volUp: return "Volume up"
                case .volDown: return "Volume down"
                case .mute: return "Mute"
                case .brightUp: return "Brightness up"
                case .brightDown: return "Brightness down"
                }
            }()
            return count > 1 ? "\(label) ×\(count)" : label
        case .pointAt(_, _, let l), .pointElement(_, let l): return l.isEmpty ? "Pointed" : "Pointed at \"\(l)\""
        case .draw(let d): return DrawWords.done(d)
        case .clearInk: return "Cleared the drawings"
        default: return line
        }
    }
}

enum HistoryStore {
    /// Off for `--self-test`: its dry run never reads or joins the user's history.
    static var enabled = true
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Freefall")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }
    static func load() -> [TaskRecord] {
        guard enabled, let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TaskRecord].self, from: d)) ?? []
    }
    static func save(_ t: [TaskRecord], session: String?) {
        guard enabled else { return }
        if let d = try? JSONEncoder().encode(TaskBook.retainingHistory(t, session: session)) { try? d.write(to: url, options: .atomic) }
    }
}

/// Permission checks; none of these prompt.
final class PermissionsModel: ObservableObject {
    @Published var screen = CGPreflightScreenCaptureAccess()
    @Published var accessibility = AXIsProcessTrusted()
    // Microphone state lives in MicrophonePermission (FreefallClient/Audio.swift).
    private var timer: Timer?

    func poll() {
        stopPolling()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }
    /// Accessibility, Screen Recording and Microphone are all allowed (no prompt).
    static var allGranted: Bool {
        AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    static func open(_ pane: String) {
        // macOS lists an app under a privacy setting only after the app has asked for it.
        switch pane {
        case "Privacy_Microphone":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
                return
            }
        case "Privacy_ScreenCapture":
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        case "Privacy_Accessibility":
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        default: break
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}
