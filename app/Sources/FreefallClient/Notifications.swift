import Foundation
import FreefallCore

/// Snapshot of a pending approval request shared across the Notch HUD, Popover,
/// and macOS Notification Center.
public struct PendingApproval: Equatable, Identifiable, Sendable {
    public var id: String
    public var summary: String
    public var persistent: Bool
    public var category: String?
    public var app: String?
    public var recipient: String?
    public var previewText: String?

    public init(id: String, summary: String, persistent: Bool = true,
                category: String? = nil, app: String? = nil,
                recipient: String? = nil, previewText: String? = nil)
    {
        self.id = id
        self.summary = summary
        self.persistent = persistent
        self.category = category
        self.app = app
        self.recipient = recipient
        self.previewText = previewText
    }

    public init(from req: ConfirmRequest) {
        self.id = req.confirm_id
        self.summary = req.summary
        self.persistent = (req.persistent == true) || (req.countdown_s == 0)
        self.category = req.category
        self.app = req.app
        self.recipient = req.recipient
        self.previewText = req.preview_text
    }
}

/// Abstract notification surface so `FreefallApp` can plug in `UNUserNotificationCenter`
/// while unit tests inject a deterministic mock without touching the macOS daemon.
public protocol NotificationDelivering: AnyObject {
    /// Fired when the user clicks Approve (`true`) or Reject (`false`) on a notification banner.
    var onApprovalAction: ((String, Bool) -> Void)? { get set }
    /// Fired when the user taps the notification body to open Freefall.
    var onOpenApp: (() -> Void)? { get set }

    func requestAuthorization()
    func notifyApproval(_ approval: PendingApproval)
    func notifyTaskDone(taskID: String, title: String, note: String?)
    func notifyTaskError(taskID: String, title: String, detail: String)
    func removeDelivered(id: String)
}

/// Pure event filter & bidirectional approval coordinator shared between `ClientSession`
/// and `NotificationDelivering` (used by `AppState` and directly testable in `FreefallClientTests`).
///
/// Strict notification policy — fires ONLY on:
/// 1. Approval requested (suppressed if user is already hovering the Notch HUD)
/// 2. Background job `active -> done`
/// 3. Background job `active -> stopped` with a non-manual error
public final class ApprovalNotificationCoordinator {
    public let notifications: NotificationDelivering
    public var isNotchHovered: () -> Bool = { false }
    public var isBackgroundMode: () -> Bool = { true }
    public var isQuiet: () -> Bool = { false }
    public var manualStopInProgress = false

    private var previousStates: [String: String] = [:]

    public init(notifications: NotificationDelivering) {
        self.notifications = notifications
    }

    public func reset() {
        previousStates.removeAll()
        manualStopInProgress = false
    }

    /// Handle an incoming `ConfirmRequest`: deliver a banner unless quiet or hovering Notch HUD.
    public func handleConfirmRequested(_ req: ConfirmRequest) {
        guard !isQuiet() else { return }
        if isNotchHovered() { return }
        notifications.notifyApproval(PendingApproval(from: req))
    }

    /// Handle an approval resolution from any surface: remove the delivered notification.
    public func handleConfirmResolved(id: String, approved: Bool) {
        notifications.removeDelivered(id: id)
    }

    /// Handle a `TaskUpdated` transition and emit a notification ONLY for background
    /// `active -> done` or `active -> stopped` (non-manual error).
    public func handleTaskUpdated(_ t: TaskUpdated, prevState: String? = nil) {
        let prev = prevState ?? previousStates[t.task_id]
        previousStates[t.task_id] = t.state
        if t.state == "active" {
            manualStopInProgress = false
            return
        }
        guard !isQuiet(), isBackgroundMode(), prev == "active" else { return }
        if t.state == "done" {
            let note = t.notes?.last?.trimmingCharacters(in: .whitespacesAndNewlines)
            notifications.notifyTaskDone(taskID: t.task_id, title: t.title, note: note?.isEmpty == true ? nil : note)
            return
        }
        if t.state == "stopped" {
            let wasManual = manualStopInProgress
            manualStopInProgress = false
            if Self.isNonManualError(notes: t.notes, manualStop: wasManual) {
                let detail = t.notes?.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Background task stopped unexpectedly."
                notifications.notifyTaskError(taskID: t.task_id, title: t.title, detail: detail)
            }
        }
    }

    /// True when a stopped task represents an unexpected failure rather than a user cancel/stop.
    public static func isNonManualError(notes: [String]?, manualStop: Bool) -> Bool {
        if manualStop { return false }
        guard let raw = notes?.last?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let low = raw.lowercased()
        let manualMarkers = [
            "stopped by user", "user stopped", "cancelled", "canceled",
            "user took over", "user input", "escape", "esc pressed", "dismissed",
        ]
        if manualMarkers.contains(where: { low.contains($0) }) { return false }
        return true
    }

    /// Wire a `ClientSession` bidirectionally to this coordinator's `NotificationDelivering`.
    public func bind(to session: ClientSession) {
        notifications.onApprovalAction = { [weak session] id, approved in
            DispatchQueue.main.async {
                session?.replyConfirm(id: id, approved: approved)
            }
        }
    }
}
