import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

private final class AppMockNotifications: NotificationDelivering {
    var onApprovalAction: ((String, Bool) -> Void)?
    var onOpenApp: (() -> Void)?
    var approvals: [PendingApproval] = []
    var doneCount = 0
    var errorCount = 0
    var removed: [String] = []

    func requestAuthorization() {}
    func notifyApproval(_ approval: PendingApproval) { approvals.append(approval) }
    func notifyTaskDone(taskID: String, title: String, note: String?) { doneCount += 1 }
    func notifyTaskError(taskID: String, title: String, detail: String) { errorCount += 1 }
    func removeDelivered(id: String) { removed.append(id) }
}

@Suite struct PersistentApprovalAppTests {
    @Test func systemNotificationManagerBundleGuardPreventsCrashInSwiftPMTests() {
        #expect(!SystemNotificationManager.isRunningInAppBundle)
        let mgr = SystemNotificationManager()
        mgr.requestAuthorization()
        mgr.notifyApproval(PendingApproval(id: "c1", summary: "Send email"))
        mgr.notifyTaskDone(taskID: "1", title: "Job", note: "Done")
        mgr.notifyTaskError(taskID: "2", title: "Job", detail: "Failed")
        mgr.removeDelivered(id: "c1")
    }

    @Test func statusIconAmberApprovalBadgeDisablesTemplate() {
        #expect(StatusIcon.image(running: false, needsApproval: false).isTemplate)
        #expect(!StatusIcon.image(running: false, needsApproval: true).isTemplate)
        #expect(!StatusIcon.image(running: true, needsApproval: true).isTemplate)
    }

    @MainActor @Test func appStateWiresPendingApprovalQueuedTasksAndNotifications() {
        let suite = UserDefaults(suiteName: "freefall.test.\(UUID().uuidString)")!
        let mock = AppMockNotifications()
        let state = AppState(store: suite, notifications: mock)
        state.mode = .background
        state.provider = "OpenAI"
        state.brainSession = "s_test"
        state.isNotchHovered = { false }

        #expect(state.persistentBackgroundApprovals == true)
        #expect(state.jobQueueEnabled == true)
        #expect(state.cdpWorkerEnabled == false)

        let session = ClientSession(config: SessionConfig(), overlay: state.overlay)
        state.session = session
        state.wire(session)

        // Confirm request sets pendingApproval and notifies
        let req = ConfirmRequest(confirmID: "cf_app", cmdID: "c1", summary: "Send invoice",
                                 countdown: 0, persistent: true, category: "send",
                                 app: "Mail", recipient: "billing@example.com", previewText: "Invoice #42")
        session.confirm(req)
        #expect(state.pendingApproval?.id == "cf_app")
        #expect(mock.approvals.count == 1)

        // Approve from Popover clears pendingApproval and dismisses notification
        state.approvePending()
        #expect(state.pendingApproval == nil)
        #expect(mock.removed == ["cf_app"])

        // Queued tasks tracked and dismissable
        session.events.task(TaskUpdated(taskID: "1", state: "active", title: "Active job", origin: "user"))
        session.events.task(TaskUpdated(taskID: "2", state: "queued", title: "Queued job", origin: "user"))
        #expect(state.queuedTasks.count == 1 && state.queuedTasks[0].title == "Queued job")
        let queuedID = state.queuedTasks[0].id
        state.cancelQueuedTask(id: queuedID)
        #expect(state.queuedTasks.isEmpty)

        // Active -> done fires completion notification in background mode
        session.events.task(TaskUpdated(taskID: "1", state: "done", title: "Active job", notes: ["All done"], origin: "user"))
        #expect(mock.doneCount == 1)
    }
}
