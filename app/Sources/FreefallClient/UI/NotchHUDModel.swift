import Combine
import CoreGraphics
import Foundation
import FreefallCore

/// Observable state machine for the Skydive-style top-bar Notch HUD.
/// Implements 6 active states (`.muted`, `.localIdle`, `.listening`, `.working`,
/// `.approval`, `.live`) plus `.off`, a local 40 ms VAD speech-spike detector,
/// tier badges, a 10 s follow-up arc, and persistent Approval Cards.
@MainActor
public final class NotchHUDModel: ObservableObject {
    public enum HUDState: String, Equatable, CaseIterable, Sendable {
        case off
        case muted
        case localIdle
        case listening
        case working
        case approval
        case live
    }

    public enum ModelTier: String, Equatable, CaseIterable, Sendable {
        case local = "LOCAL · $0"
        case flash = "FLASH"
        case hydrogen = "HYDROGEN"
        case liveCloud = "LIVE · CLOUD"

        /// Concise badge label for compact notch ears (`FLASH` / `H4` / `LIVE` / `LOCAL`).
        public var shortLabel: String {
            switch self {
            case .local: return "LOCAL"
            case .flash: return "FLASH"
            case .hydrogen: return "H4"
            case .liveCloud: return "LIVE"
            }
        }

        public static func parse(_ raw: String?) -> ModelTier? {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty else {
                return nil
            }
            switch s {
            case "local", "instant", "local_stt", "local-stt", "free":
                return .local
            case "flash", "fast", "lite", "flash_lite", "flash-lite":
                return .flash
            case "hydrogen", "pro", "deep", "planner", "heavy":
                return .hydrogen
            case "live", "live_cloud", "live-cloud", "realtime", "gemini-live":
                return .liveCloud
            default:
                if s.contains("live") { return .liveCloud }
                if s.contains("flash") || s.contains("lite") { return .flash }
                if s.contains("hydrogen") || s.contains("pro") { return .hydrogen }
                if s.contains("local") || s.contains("instant") { return .local }
                return nil
            }
        }
    }

    public struct ApprovalCard: Equatable, Sendable {
        public var id: String
        public var summary: String
        public var persistent: Bool
        public var total: Double
        public var start: Double
        public var category: String?
        public var app: String?
        public var recipient: String?
        public var previewText: String?

        public init(id: String, summary: String, persistent: Bool = false, total: Double = 10,
                    start: Double = 0, category: String? = nil, app: String? = nil,
                    recipient: String? = nil, previewText: String? = nil)
        {
            self.id = id
            self.summary = summary
            self.persistent = persistent
            self.total = max(1, total)
            self.start = start
            self.category = category
            self.app = app
            self.recipient = recipient
            self.previewText = previewText
        }

        /// Remaining countdown seconds; `.infinity` when `persistent == true` (never auto-denies).
        public func remaining(at now: Double) -> Double {
            if persistent { return .infinity }
            return max(0, total - max(0, now - start))
        }
    }

    // MARK: - Published UI state

    @Published public var enabled: Bool = true {
        didSet { reconcileState() }
    }
    @Published public private(set) var state: HUDState = .off
    @Published public var statusText: String = ""
    @Published public var detailText: String = ""
    @Published public var targetApp: String?
    @Published public var tier: ModelTier = .local
    @Published public var wakeArmed: Bool = false {
        didSet { reconcileState() }
    }
    @Published public var followupRemaining: Double = 0
    @Published public var followupTotal: Double = 10.0
    @Published public var micLevel: Double = 0
    @Published public private(set) var speechSpiking: Bool = false
    @Published public private(set) var approval: ApprovalCard?
    @Published public var lastTranscript: String = ""
    @Published public var queuedCount: Int = 0
    @Published public var isHovered: Bool = false
    @Published public var presentation: NotchGeometry.Presentation = .floatingCapsule
    @Published public var notchWidth: CGFloat = 0
    @Published public var notchHeight: CGFloat = 32
    @Published public var time: Double = 0

    /// Exact interactive bounds in local panel coordinates, updated by `NotchHUDView`.
    public var hitRectLocal: CGRect?

    // MARK: - Action callbacks

    public var onApprove: (() -> Void)?
    public var onReject: (() -> Void)?
    public var onStop: (() -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onEndLive: (() -> Void)?
    public var onOpenPopover: (() -> Void)?

    // MARK: - Voice / session inputs

    public private(set) var connected: Bool = false
    public private(set) var alwaysListening: Bool = false
    public private(set) var muted: Bool = false
    public private(set) var liveActive: Bool = false
    public private(set) var pttActive: Bool = false
    private var brainWorking: Bool = false
    private var followupDeadline: Double?

    // MARK: - Local 40 ms VAD speech spike detector

    public var vadThreshold: Double = 0.18
    public static let vadSpikeDuration: Double = 0.04
    public static let vadReleaseDuration: Double = 0.25
    private var rawMicLevel: Double = 0
    private var speechAboveSince: Double?
    private var lastSpeechAt: Double = -.infinity

    public init() {}

    private var rendersWaveform: Bool {
        switch state {
        case .listening, .live:
            return true
        case .localIdle:
            return speechSpiking
        default:
            return false
        }
    }

    private var needsTimeAnimation: Bool {
        guard enabled else { return false }
        switch state {
        case .listening, .working, .live:
            return true
        case .localIdle:
            return speechSpiking
        case .approval:
            return approval.map { !$0.persistent } ?? false
        case .off, .muted:
            return false
        }
    }

    /// Feed normalized microphone RMS level (`0...1`) into the local 40 ms VAD detector.
    public func feedMicLevel(_ level: Double, now: Double = BuddyModel.now) {
        let clamped = min(1, max(0, level))
        rawMicLevel = clamped
        if clamped >= vadThreshold {
            if speechAboveSince == nil { speechAboveSince = now }
            if let since = speechAboveSince, now - since >= Self.vadSpikeDuration {
                if !speechSpiking { speechSpiking = true }
                lastSpeechAt = now
            }
        } else {
            speechAboveSince = nil
            if speechSpiking, now - lastSpeechAt >= Self.vadReleaseDuration {
                speechSpiking = false
            }
        }
        if rendersWaveform {
            if abs(clamped - micLevel) >= 0.015 {
                micLevel = clamped
            }
        } else if micLevel != 0 {
            micLevel = 0
        }
    }

    public func resetVAD() {
        rawMicLevel = 0
        if micLevel != 0 { micLevel = 0 }
        speechAboveSince = nil
        lastSpeechAt = -.infinity
        if speechSpiking { speechSpiking = false }
    }

    /// Synchronize high-level voice & session modes from `AppState`.
    public func syncVoiceMode(connected: Bool, alwaysListening: Bool, muted: Bool, live: Bool, ptt: Bool) {
        self.connected = connected
        self.alwaysListening = alwaysListening
        self.muted = muted
        self.liveActive = live
        self.pttActive = ptt
        if live { tier = .liveCloud }
        reconcileState()
    }

    /// Apply a `computer.label.updated` wire payload from the brain.
    public func applyLabel(_ label: LabelUpdated, now: Double = BuddyModel.now) {
        if let parsedTier = ModelTier.parse(label.model_tier) {
            tier = parsedTier
        }
        if let armed = label.wake_armed {
            wakeArmed = armed
        }
        if let app = label.target_app {
            targetApp = app.isEmpty ? nil : app
        }
        if let fs = label.followup_s {
            if fs > 0 {
                followupTotal = max(fs, followupTotal > 0 ? followupTotal : 10.0)
                followupDeadline = now + fs
                followupRemaining = fs
            } else {
                followupDeadline = nil
                followupRemaining = 0
            }
        }

        switch label.known {
        case .thinking, .working:
            brainWorking = true
            statusText = label.label
            detailText = label.detail ?? ""
        case .listening:
            brainWorking = false
            statusText = "Listening"
            detailText = label.detail ?? ""
        case .waiting:
            brainWorking = false
            statusText = "Approval needed"
            detailText = label.detail ?? ""
        case .paused:
            brainWorking = false
            statusText = "Paused"
            detailText = label.detail ?? ""
        case .idle:
            brainWorking = false
            statusText = ""
            detailText = ""
        }
        reconcileState()
    }

    public func setTranscript(_ text: String) {
        lastTranscript = text
    }

    /// Show a confirmation / approval card in the Notch HUD.
    public func showApproval(_ req: ConfirmRequest, countdown: Double, now: Double = BuddyModel.now) {
        let isPersistent = (req.persistent == true) || (req.countdown_s == 0) || (countdown <= 0)
        let card = ApprovalCard(
            id: req.confirm_id,
            summary: req.summary,
            persistent: isPersistent,
            total: max(1, countdown),
            start: now,
            category: req.category,
            app: req.app,
            recipient: req.recipient,
            previewText: req.preview_text
        )
        approval = card
        statusText = req.summary
        reconcileState()
    }

    /// Answer the active approval card (via button click or voice).
    public func answerApproval(_ approved: Bool) {
        guard approval != nil else { return }
        approval = nil
        if approved {
            onApprove?()
        } else {
            onReject?()
        }
        reconcileState()
    }

    /// Clear any active approval card without firing an answer callback (e.g. answered elsewhere).
    public func clearApproval() {
        guard approval != nil else { return }
        approval = nil
        reconcileState()
    }

    /// Advance timers (60 Hz from `OverlayController` or deterministic timestamp in tests).
    public func step(now: Double) {
        if needsTimeAnimation, abs(now - time) >= 0.05 {
            time = now
        }
        if let deadline = followupDeadline {
            let rem = max(0, deadline - now)
            if rem <= 0 {
                followupDeadline = nil
                if followupRemaining != 0 { followupRemaining = 0 }
            } else if abs(rem - followupRemaining) >= 0.05 {
                followupRemaining = rem
            }
        }
        if speechSpiking, rawMicLevel < vadThreshold, now - lastSpeechAt >= Self.vadReleaseDuration {
            speechSpiking = false
            if !rendersWaveform && micLevel != 0 {
                micLevel = 0
            }
        }
        // Only auto-deny non-persistent approvals when the Notch HUD is enabled.
        // Persistent approvals NEVER auto-deny.
        if enabled, let card = approval, !card.persistent, card.remaining(at: now) <= 0 {
            answerApproval(false)
        }
    }

    /// Recompute `state` deterministically from priority rules.
    public func reconcileState() {
        let next: HUDState
        if !enabled {
            next = .off
        } else if approval != nil {
            next = .approval
        } else if liveActive {
            next = .live
        } else if pttActive {
            next = .listening
        } else if brainWorking {
            next = .working
        } else if connected && alwaysListening && muted {
            next = .muted
        } else if connected && alwaysListening {
            next = wakeArmed ? .listening : .localIdle
        } else {
            next = .off
        }
        if next != state {
            state = next
            hitRectLocal = nil
            if !rendersWaveform && micLevel != 0 {
                micLevel = 0
            }
        }
    }

    /// Desired panel size for the current state and display presentation.
    public var preferredContentSize: CGSize {
        let idleH: CGFloat = presentation == .notched ? max(30, notchHeight) : 26
        let activeH: CGFloat = presentation == .notched ? max(32, notchHeight) : 30
        switch state {
        case .off:
            return .zero
        case .muted, .localIdle:
            return presentation == .notched
                ? CGSize(width: notchWidth + 52, height: idleH)
                : CGSize(width: 64, height: idleH)
        case .listening:
            let extra: CGFloat = followupRemaining > 0 ? 116 : 96
            return presentation == .notched
                ? CGSize(width: notchWidth + extra, height: activeH)
                : CGSize(width: followupRemaining > 0 ? 124 : 104, height: activeH)
        case .working:
            return presentation == .notched
                ? CGSize(width: max(notchWidth + 206, 316), height: activeH)
                : CGSize(width: 230, height: activeH)
        case .live:
            return presentation == .notched
                ? CGSize(width: max(notchWidth + 168, 276), height: activeH)
                : CGSize(width: 192, height: activeH)
        case .approval:
            let width = max(notchWidth + 190, 368)
            let summaryLen = approval?.summary.count ?? 0
            let summaryH: CGFloat = summaryLen > 34 ? 46 : 24
            let hasRecipient = !(approval?.recipient?.isEmpty ?? true)
            let recipientH: CGFloat = hasRecipient ? 22 : 0
            let previewLen = approval?.previewText?.count ?? 0
            let previewH: CGFloat = previewLen > 0 ? (previewLen > 64 ? 88 : 66) : 0
            let notchTop: CGFloat = presentation == .notched ? max(24, notchHeight) : 12
            // Header (22) + vertical spacings (42) + action row (32) + bottom padding (14) + safety margin (24) = 134
            let cardH = notchTop + 134 + summaryH + recipientH + previewH
            return CGSize(width: width, height: cardH)
        }
    }

    /// Follow-up progress fraction `0...1` for the 10 s circular arc.
    public var followupProgress: Double {
        guard followupTotal > 0, followupRemaining > 0 else { return 0 }
        return min(1, max(0, followupRemaining / followupTotal))
    }
}
