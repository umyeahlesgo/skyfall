import Foundation
import FreefallClient
import os
import UserNotifications

/// macOS Notification Center bridge with a strict `.app` bundle guard so
/// SwiftPM test binaries and headless CLI runs NEVER crash touching `UNUserNotificationCenter`.
final class SystemNotificationManager: NSObject, NotificationDelivering, UNUserNotificationCenterDelegate {
    static let approvalCategoryID = "FREEFALL_APPROVAL"
    static let jobCategoryID = "FREEFALL_JOB"
    static let approveActionID = "FREEFALL_APPROVE"
    static let rejectActionID = "FREEFALL_REJECT"

    private struct CallbackState {
        var onApprovalAction: ((String, Bool) -> Void)?
        var onOpenApp: (() -> Void)?
        var configured = false
    }

    private let callbackLock = OSAllocatedUnfairLock(initialState: CallbackState())

    var onApprovalAction: ((String, Bool) -> Void)? {
        get { callbackLock.withLock { $0.onApprovalAction } }
        set { callbackLock.withLock { $0.onApprovalAction = newValue } }
    }

    var onOpenApp: (() -> Void)? {
        get { callbackLock.withLock { $0.onOpenApp } }
        set { callbackLock.withLock { $0.onOpenApp = newValue } }
    }

    /// `UNUserNotificationCenter.current()` throws an uncatchable NSException if invoked
    /// outside a signed/packaged `.app` bundle (e.g. `swift test` or `freefall-client`).
    static var isRunningInAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private var center: UNUserNotificationCenter? {
        guard Self.isRunningInAppBundle else { return nil }
        return UNUserNotificationCenter.current()
    }

    override init() {
        super.init()
        configureIfBundled()
    }

    private func configureIfBundled() {
        guard let center else { return }
        let shouldConfigure = callbackLock.withLock { s -> Bool in
            guard !s.configured else { return false }
            s.configured = true
            return true
        }
        guard shouldConfigure else { return }
        center.delegate = self

        // Non-activating actions (`options: []` / `[.destructive]`) resolve approvals
        // without stealing focus from whatever the user is currently working in.
        let approve = UNNotificationAction(
            identifier: Self.approveActionID,
            title: "Approve",
            options: []
        )
        let reject = UNNotificationAction(
            identifier: Self.rejectActionID,
            title: "Reject",
            options: [.destructive]
        )
        let approvalCategory = UNNotificationCategory(
            identifier: Self.approvalCategoryID,
            actions: [approve, reject],
            intentIdentifiers: [],
            options: []
        )
        let jobCategory = UNNotificationCategory(
            identifier: Self.jobCategoryID,
            actions: [],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([approvalCategory, jobCategory])
    }

    func requestAuthorization() {
        configureIfBundled()
        center?.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func notifyApproval(_ approval: PendingApproval) {
        configureIfBundled()
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = approval.app.map { "\($0) — Approval Needed" } ?? "Approval Needed"
        if let recipient = approval.recipient, !recipient.isEmpty {
            content.subtitle = "To: \(recipient)"
        }
        content.body = (approval.previewText?.isEmpty == false)
            ? "\(approval.summary)\n\u{201C}\(approval.previewText!)\u{201D}"
            : approval.summary
        content.sound = .default
        content.categoryIdentifier = Self.approvalCategoryID
        content.userInfo = ["confirm_id": approval.id]

        let req = UNNotificationRequest(identifier: Self.approvalNotificationID(approval.id), content: content, trigger: nil)
        center.add(req)
    }

    func notifyTaskDone(taskID: String, title: String, note: String?) {
        configureIfBundled()
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "Task Completed"
        content.subtitle = title
        content.body = note ?? "Finished in the background."
        content.categoryIdentifier = Self.jobCategoryID
        content.userInfo = ["task_id": taskID]

        let req = UNNotificationRequest(identifier: "job.done.\(taskID)", content: content, trigger: nil)
        center.add(req)
    }

    func notifyTaskError(taskID: String, title: String, detail: String) {
        configureIfBundled()
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "Task Needs Attention"
        content.subtitle = title
        content.body = detail
        content.sound = .default
        content.categoryIdentifier = Self.jobCategoryID
        content.userInfo = ["task_id": taskID]

        let req = UNNotificationRequest(identifier: "job.error.\(taskID)", content: content, trigger: nil)
        center.add(req)
    }

    func removeDelivered(id: String) {
        guard let center else { return }
        let ids = [id, Self.approvalNotificationID(id)]
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    static func approvalNotificationID(_ confirmID: String) -> String {
        "approval.\(confirmID)"
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void)
    {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void)
    {
        let (approvalHandler, openHandler) = callbackLock.withLock { ($0.onApprovalAction, $0.onOpenApp) }
        let info = response.notification.request.content.userInfo
        if let confirmID = info["confirm_id"] as? String {
            switch response.actionIdentifier {
            case Self.approveActionID:
                approvalHandler?(confirmID, true)
                completionHandler()
                return
            case Self.rejectActionID:
                approvalHandler?(confirmID, false)
                completionHandler()
                return
            default:
                break
            }
        }
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            openHandler?()
        }
        completionHandler()
    }
}
