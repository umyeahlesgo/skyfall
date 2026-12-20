import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

private final class MockNotificationDeliverer: NotificationDelivering {
    var onApprovalAction: ((String, Bool) -> Void)?
    var onOpenApp: (() -> Void)?

    var authRequests = 0
    var approvals: [PendingApproval] = []
    var doneTasks: [(id: String, title: String, note: String?)] = []
    var errorTasks: [(id: String, title: String, detail: String)] = []
    var removedIDs: [String] = []

    func requestAuthorization() { authRequests += 1 }
    func notifyApproval(_ approval: PendingApproval) { approvals.append(approval) }
    func notifyTaskDone(taskID: String, title: String, note: String?) { doneTasks.append((taskID, title, note)) }
    func notifyTaskError(taskID: String, title: String, detail: String) { errorTasks.append((taskID, title, detail)) }
    func removeDelivered(id: String) { removedIDs.append(id) }
}

@Suite struct PersistentApprovalTests {
    @Test func frameHistoryIsStaleReturnsTrueWhenSeqEvictedPast64Frames() {
        var h = FrameHistory(staleMs: 1500, capacity: 64)
        // Empty history or nil seq never counts as stale
        #expect(!h.isStale(seq: nil, now: 100.0))
        #expect(!h.isStale(seq: 1, now: 100.0))

        // Record 70 frames (seq 1..70): frames 1..6 are evicted, oldest retained is 7
        for seq in UInt32(1)...UInt32(70) {
            h.record(seq: seq, ts: Double(seq), changedRect: [])
        }
        #expect(h.entries.count == 64)
        #expect(h.entries.first?.seq == 7)

        // Evicted seqs (< 7) MUST be reported stale even with heartbeats
        #expect(h.isStale(seq: 1, now: 71.0))
        #expect(h.isStale(seq: 6, now: 71.0, point: (100, 100)))
        // Still-retained seq with only heartbeats after it stays fresh
        #expect(!h.isStale(seq: 7, now: 71.0, point: (100, 100)))
        // Unknown future seq (> oldest) stays non-stale
        #expect(!h.isStale(seq: 999, now: 71.0))
        #expect(!h.isStale(seq: nil, now: 71.0))
    }

    @Test func confirmWaitSupportsPersistentAndPreservesLegacyCap() {
        // Legacy overload untouched (existing ClientTests contract)
        #expect(ClientSession.confirmWait(requested: 60, limit: 0) == 10)
        #expect(ClientSession.confirmWait(requested: 60, limit: 3) == 3)

        // Persistent-aware overload returns nil when persistent or requested == 0
        #expect(ClientSession.confirmWait(requested: 60, limit: 10, persistent: true) == nil)
        #expect(ClientSession.confirmWait(requested: 0, limit: 10, persistent: false) == nil)
        #expect(ClientSession.confirmWait(requested: 60, limit: 5, persistent: false) == 5)
    }

    @MainActor @Test func buddyAndNotchPersistentConfirmSurvive600SecondsWithoutAutoDeny() {
        let buddy = BuddyModel()
        var buddyReplies: [(String, Bool)] = []
        buddy.onConfirm = { id, ok in buddyReplies.append((id, ok)) }

        buddy.requestConfirm(id: "c_persist", summary: "Send quarterly report", countdown: 0,
                             persistent: true, category: "send", app: "Mail",
                             recipient: "boss@example.com", previewText: "Attached Q4 numbers.")
        let start = buddy.confirm!.start
        buddy.advance(pointer: .zero, now: start + 600.0)
        #expect(buddy.confirm?.id == "c_persist")
        #expect(buddy.confirm?.remaining(at: start + 600.0) == .infinity)
        #expect(buddyReplies.isEmpty)

        let notch = NotchHUDModel()
        var notchApproved = 0
        var notchRejected = 0
        notch.onApprove = { notchApproved += 1 }
        notch.onReject = { notchRejected += 1 }

        let req = ConfirmRequest(confirmID: "c_persist", cmdID: "cmd_1", summary: "Send quarterly report",
                                 countdown: 0, persistent: true, category: "send",
                                 app: "Mail", recipient: "boss@example.com", previewText: "Attached Q4 numbers.")
        notch.showApproval(req, countdown: 0, now: 100.0)
        notch.step(now: 700.0)
        #expect(notch.state == .approval)
        #expect(notch.approval?.id == "c_persist")
        #expect(notchApproved == 0 && notchRejected == 0)
    }

    @MainActor @Test func capabilitiesAndQueuedCountWireIntoSessionAndNotch() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.persistentApprovals = true
        cfg.jobQueueEnabled = true
        let session = ClientSession(config: cfg, overlay: overlay)
        #expect(session.capabilities.contains("confirm.persistent"))
        #expect(session.capabilities.contains("job.queue"))

        // Without overlay, confirm.persistent is not advertised
        let headless = ClientSession(config: cfg, overlay: nil)
        #expect(!headless.capabilities.contains("confirm.persistent"))
        #expect(headless.capabilities.contains("job.queue"))

        // Queued task updates drive overlay.notch.model.queuedCount
        session.handle(Envelope(type: EventType.taskUpdated, ts: 1, data: [
            "task_id": "1", "state": "active", "title": "First job", "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 2, data: [
            "task_id": "2", "state": "queued", "title": "Second job", "origin": "user",
        ]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 3, data: [
            "task_id": "3", "state": "queued", "title": "Third job", "origin": "user",
        ]))
        #expect(overlay.notch.model.queuedCount == 2)

        session.handle(Envelope(type: EventType.taskUpdated, ts: 4, data: [
            "task_id": "2", "state": "stopped", "title": "Second job", "origin": "user",
        ]))
        #expect(overlay.notch.model.queuedCount == 1)
    }

    @MainActor @Test func mockNotificationsFireStrictlyOnApprovalDoneErrorAndSupportBidirectionalDismissal() async {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .background
        cfg.persistentApprovals = true
        let session = ClientSession(config: cfg, overlay: overlay)

        let mock = MockNotificationDeliverer()
        let coord = ApprovalNotificationCoordinator(notifications: mock)
        var hoveringNotch = false
        var backgroundMode = true
        coord.isNotchHovered = { hoveringNotch }
        coord.isBackgroundMode = { backgroundMode }
        coord.bind(to: session)

        var resolvedEvents: [(String, Bool)] = []
        session.events.confirmRequested = { coord.handleConfirmRequested($0) }
        session.events.confirmResolved = { id, ok in
            resolvedEvents.append((id, ok))
            coord.handleConfirmResolved(id: id, approved: ok)
        }
        session.events.task = { coord.handleTaskUpdated($0) }

        // 1. Approval requested while NOT hovering Notch -> fires macOS notification
        let req1 = ConfirmRequest(confirmID: "cf_1", cmdID: "c1", summary: "Send Slack message",
                                  countdown: 0, persistent: true, category: "send",
                                  app: "Slack", recipient: "#general", previewText: "Deploy complete")
        session.confirm(req1)
        #expect(mock.approvals.count == 1 && mock.approvals[0].id == "cf_1")

        // Bidirectional dismissal: resolving via session (e.g. Notch/Popover) removes delivered notification
        session.replyConfirm(id: "cf_1", approved: true)
        #expect(mock.removedIDs == ["cf_1"])
        #expect(resolvedEvents.count == 1 && resolvedEvents[0] == ("cf_1", true))
        #expect(overlay.model.confirm == nil && overlay.notch.model.approval == nil)

        // 2. Approval requested while hovering Notch HUD -> suppresses redundant notification
        hoveringNotch = true
        let req2 = ConfirmRequest(confirmID: "cf_2", cmdID: "c2", summary: "Delete draft",
                                  countdown: 0, persistent: true, category: "delete")
        session.confirm(req2)
        #expect(mock.approvals.count == 1)  // still 1, suppressed!
        session.replyConfirm(id: "cf_2", approved: false)
        hoveringNotch = false

        // 3. Approve/Reject action from Notification banner forwards to session.replyConfirm
        let req3 = ConfirmRequest(confirmID: "cf_3", cmdID: "c3", summary: "Submit order",
                                  countdown: 0, persistent: true, category: "pay")
        session.confirm(req3)
        #expect(overlay.model.confirm?.id == "cf_3" && overlay.notch.model.approval?.id == "cf_3")
        mock.onApprovalAction?("cf_3", true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(overlay.model.confirm == nil && overlay.notch.model.approval == nil)
        #expect(resolvedEvents.last?.0 == "cf_3" && resolvedEvents.last?.1 == true)
        #expect(mock.removedIDs.contains("cf_3"))

        // 4. Task notifications: ONLY background active -> done and active -> stopped (non-manual error)
        // Queued / active transitions do NOT fire notifications
        coord.handleTaskUpdated(TaskUpdated(taskID: "10", state: "queued", title: "Export CSV"))
        coord.handleTaskUpdated(TaskUpdated(taskID: "10", state: "active", title: "Export CSV"))
        #expect(mock.doneTasks.isEmpty && mock.errorTasks.isEmpty)

        // Background active -> done fires done notification
        coord.handleTaskUpdated(TaskUpdated(taskID: "10", state: "done", title: "Export CSV", notes: ["Saved 42 rows"]))
        #expect(mock.doneTasks.count == 1 && mock.doneTasks[0].id == "10" && mock.doneTasks[0].note == "Saved 42 rows")

        // Background active -> stopped with real error fires error notification
        coord.handleTaskUpdated(TaskUpdated(taskID: "11", state: "active", title: "Sync CRM"))
        coord.handleTaskUpdated(TaskUpdated(taskID: "11", state: "stopped", title: "Sync CRM", notes: ["Element not found after 3 retries"]))
        #expect(mock.errorTasks.count == 1 && mock.errorTasks[0].id == "11")

        // Background active -> stopped by manual user stop does NOT fire error notification
        coord.handleTaskUpdated(TaskUpdated(taskID: "12", state: "active", title: "Manual stop test"))
        coord.manualStopInProgress = true
        coord.handleTaskUpdated(TaskUpdated(taskID: "12", state: "stopped", title: "Manual stop test", notes: ["Esc pressed"]))
        #expect(mock.errorTasks.count == 1)

        // Non-background mode (Drive/Dry-run) does NOT fire task notifications
        backgroundMode = false
        coord.handleTaskUpdated(TaskUpdated(taskID: "13", state: "active", title: "Drive task"))
        coord.handleTaskUpdated(TaskUpdated(taskID: "13", state: "done", title: "Drive task", notes: ["Finished"]))
        #expect(mock.doneTasks.count == 1)
    }

    @MainActor @Test func notchShowApprovalCountdownZeroWithNilPersistentStaysPersistentPast600Seconds() {
        let notch = NotchHUDModel()
        var approved = 0
        var rejected = 0
        notch.onApprove = { approved += 1 }
        notch.onReject = { rejected += 1 }

        // countdown_s == 0 with persistent == nil MUST be treated as persistent and never auto-deny!
        let req = ConfirmRequest(confirmID: "c_zero", cmdID: "cmd_z", summary: "Transfer funds",
                                 countdown: 0, persistent: nil, category: "pay")
        notch.showApproval(req, countdown: 0, now: 100.0)
        #expect(notch.approval?.persistent == true)
        #expect(notch.approval?.remaining(at: 750.0) == .infinity)
        notch.step(now: 750.0)
        #expect(notch.state == .approval)
        #expect(notch.approval?.id == "c_zero")
        #expect(approved == 0 && rejected == 0)
    }

    @MainActor @Test func voiceResolvedLabelWorkingClearsConfirmWithoutSpuriousRejectReply() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .background
        cfg.persistentApprovals = true
        let session = ClientSession(config: cfg, overlay: overlay)

        var sentEnvelopes: [Envelope] = []
        session.connection.sentTap = { sentEnvelopes.append($0) }

        var resolvedEvents: [(String, Bool)] = []
        session.events.confirmResolved = { id, ok in resolvedEvents.append((id, ok)) }

        // Wire overlay confirm callback just like ClientSession.start() does
        overlay.model.onConfirm = { [weak session] id, ok in
            session?.replyConfirm(id: id, approved: ok)
        }

        // Brain presents a persistent confirmation
        let req = ConfirmRequest(confirmID: "cf_voice", cmdID: "cmd_v", summary: "Send Slack message",
                                 countdown: 0, persistent: true, category: "send", app: "Slack")
        session.confirm(req)
        #expect(overlay.model.confirm?.id == "cf_voice")
        #expect(overlay.notch.model.approval?.id == "cf_voice")

        // User approves by voice -> brain resolves approval and emits LabelUpdated("Working")
        sentEnvelopes.removeAll()
        session.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: [
            "label": "Working", "detail": "Sending message",
        ]))

        // Active confirm is cleared cleanly on both BuddyModel and NotchHUDModel,
        // confirmResolved fired with approved == true, and ZERO spurious confirm.reply was sent!
        #expect(overlay.model.confirm == nil)
        #expect(overlay.notch.model.approval == nil)
        #expect(!overlay.model.suppressConfirmPill)
        #expect(resolvedEvents.count == 1 && resolvedEvents[0] == ("cf_voice", true))
        let confirmReplies = sentEnvelopes.filter { $0.type == EventType.confirmReply }
        #expect(confirmReplies.isEmpty)

        // Also verify halt(nack: .userInput) clears stale approval without emitting confirm.reply
        let req2 = ConfirmRequest(confirmID: "cf_takeover", cmdID: "cmd_t", summary: "Delete file",
                                  countdown: 0, persistent: true, category: "delete")
        session.confirm(req2)
        #expect(overlay.model.confirm?.id == "cf_takeover")
        #expect(overlay.notch.model.approval?.id == "cf_takeover")
        sentEnvelopes.removeAll()
        session.halt(nack: .userInput)
        #expect(overlay.model.confirm == nil)
        #expect(overlay.notch.model.approval == nil)
        #expect(!overlay.model.suppressConfirmPill)
        #expect(resolvedEvents.last?.0 == "cf_takeover" && resolvedEvents.last?.1 == false)
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)
    }
}
