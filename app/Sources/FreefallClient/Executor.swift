import AppKit
import ApplicationServices
import Foundation
import FreefallCore

/// What happened when one command ran.
public struct ExecOutcome: Sendable {
    public var ok: Bool
    public var error: String?
    /// How it was done: "ax-press", "ax-focus", "ax-insert", "ax-value", "ax-confirm", "pid-events",
    /// "hid-events", "dry-run", "virtual", "noop".
    public var via: String
    /// Session-clock time when the OS event (or AX call) was issued.
    public var postedAt: Double?
    /// AX read-back and other facts for `computer.command.results.observed`.
    public var observed: [String: String]
    /// The OS events this command maps to (always filled, also in dry-run).
    public var planned: [OSEvent]
    /// Global point the companion should fly to, if any.
    public var cursor: CGPoint?
    /// For the user only (client log, pill), never sent to the brain: may
    /// name other apps, e.g. "Blocked by Slack".
    public var localNote: String?
    /// `point #N`: the element's frame now (global points), for the overlay.
    /// Local only, never sent.
    public var area: CGRect?

    public init(ok: Bool, error: String? = nil, via: String, postedAt: Double? = nil, observed: [String: String] = [:],
                planned: [OSEvent] = [], cursor: CGPoint? = nil)
    {
        self.ok = ok
        self.error = error
        self.via = via
        self.postedAt = postedAt
        self.observed = observed
        self.planned = planned
        self.cursor = cursor
    }

    public var observedJSON: JSONValue {
        var o: [String: JSONValue] = ["via": .string(via)]
        for (k, v) in observed { o[k] = .string(v) }
        return .object(o)
    }
}

/// Runs parsed commands in one of three modes.
///
/// * dry-run: plans OS events, posts nothing.
/// * background: AX first (press, focus, insert text, confirm), else
///   `CGEventPostToPid` to the target app; the real pointer never moves.
/// * drive: real `CGEventPost` to the HID stream (moves the pointer).
///
/// Tracks held keys and buttons and releases them on stop, NACK or crash.
/// Every posted event carries `Freefall.eventTag`.
public final class Executor {
    public var mode: InputMode
    /// App name or bundle id to aim background input at; nil = the app under the point.
    public var targetApp: String?
    public let poster: EventPoster
    public let clock: SessionClock
    public private(set) var held = HeldState()
    /// Where the last posted pointer event went, and where the held mouse
    /// button went down (global points). A stop lets go there, not over
    /// whatever the pointer was dragged onto.
    var lastPoint: CGPoint?
    public private(set) var pressedAt: CGPoint?
    /// Our own pid, never targeted.
    let ownPID = ProcessInfo.processInfo.processIdentifier
    /// Where the last pid-targeted command went (keyboard follows the last click).
    public private(set) var lastPID: pid_t?
    /// Background mode tries AX before events. Off = always CGEventPostToPid.
    public var preferAX = true
    /// OS events actually posted (not planned), for proofs and tests.
    public private(set) var postedCount = 0
    /// Element focused by the last background click, used by `type`.
    var lastFocused: AXNode?
    /// Only the next command can use a verified background Cmd+A.
    private(set) var selectedAll: SelectedAll?
    /// Drive mode with a target app refuses clicks that would land on another
    /// app's window. Sessions set this from the capture mode: on in Private
    /// mode, off when the whole screen is shared (the agent may act on any window).
    public var restrictClicksToTarget = true
    /// Drive mode with a target app: every on-screen window that can take the
    /// click now, front to back, marked when the target owns it; nil when the
    /// target is not running. Replaceable in tests.
    public lazy var windowStack: () -> [StackedWindow]? = { [unowned self] in
        guard let name = self.targetApp, let pid = Apps.find(name)?.processIdentifier else { return nil }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let own = OwnWindows.snapshot()
        return Self.clickStack(info, target: pid, own: self.ownPID, ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
    }

    /// The windows a HID click can land on, front to back, from
    /// CGWindowListCopyWindowInfo rows (already front to back, all layers):
    /// floating panels, banners, the Dock, menus and popovers count like any
    /// window, so another app's on top of the target blocks the point. Rows
    /// with alpha 0 are dropped. Freefall's own windows are dropped only when
    /// they ignore mouse events (`ownClickThrough`, by window number), and
    /// the parts of those that still take clicks (`ownTakingClicks`, Quartz
    /// global points) go on top as blocking.
    static func clickStack(_ info: [[String: Any]], target pid: pid_t, own: pid_t,
                           ownClickThrough: Set<Int>, ownTakingClicks: [CGRect]) -> [StackedWindow] {
        var out = ownTakingClicks.map {
            StackedWindow(x: Double($0.minX), y: Double($0.minY), w: Double($0.width), h: Double($0.height), isTarget: false, owner: "Freefall")
        }
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if owner == own, let n = (w[kCGWindowNumber as String] as? NSNumber)?.intValue, ownClickThrough.contains(n) { continue }
            out.append(StackedWindow(x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), w: Double(b["Width"] ?? 0), h: Double(b["Height"] ?? 0),
                                     isTarget: owner == pid && owner != own, owner: w[kCGWindowOwnerName as String] as? String))
        }
        return out
    }
    /// The `off_target_window` error line for the brain, plus a note for the
    /// user only. Another app's name never goes to the brain or a model: the
    /// error says just "blocked by another app's window", and the owner's name
    /// (kCGWindowOwnerName; "Window Server" for the menu bar) goes into the
    /// local note for the client log and the pill.
    static func offTarget(app: String, blocker: StackedWindow?) -> (error: String, localNote: String?) {
        guard let blocker else {
            return ("off_target_window: that point is not on a visible part of \(app)'s windows (a gap or the border "
                + "around them); aim inside a visible part of the app", nil)
        }
        let name = blocker.owner.flatMap { $0.isEmpty ? nil : $0 }
        return ("off_target_window: blocked by another app's window", name.map { "Blocked by \($0)" } ?? "Blocked by another window")
    }

    /// The real pointer (Quartz points), where a press without a point lands.
    public var pointerLocation: () -> (x: Double, y: Double) = {
        let p = CGEvent(source: nil)?.location ?? .zero
        return (Double(p.x), Double(p.y))
    }

    /// The frontmost app's pid: where drive-mode key events land.
    public var frontmostPID: () -> pid_t? = { Apps.frontmost?.processIdentifier }
    /// Lightweight (<15 ms) post-action probe for Drive mode (`click` / `double` / `type`):
    /// reads frontmost app name and focused element role/title (never secure field values).
    /// Replaceable in tests.
    public var driveProbe: () -> (frontmost: String?, focusedRole: String?, focusedTitle: String?, isEditable: Bool?) = {
        let front = Apps.frontmost
        let frontName = front?.localizedName
        guard AXPermission.trusted, let pid = front?.processIdentifier else {
            return (frontName, nil, nil, nil)
        }
        let app = AXNode.application(pid: pid)
        app.setMessagingTimeout(0.015)
        guard let f = app.focused else {
            return (frontName, nil, nil, nil)
        }
        f.setMessagingTimeout(0.015)
        let a = f.attrs([
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
            kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute, "AXEditable",
        ])
        let rawRole = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
        let subrole = AXNode.extractString(a[kAXSubroleAttribute]) ?? ""
        if AXSearch.isSecure(role: rawRole, subrole: subrole) {
            return (frontName, "AXSecureTextField", nil, true)
        }
        let title = ElementContext.name(
            title: AXNode.extractString(a[kAXTitleAttribute]) ?? "",
            label: AXNode.extractString(a[kAXDescriptionAttribute]) ?? "",
            placeholder: AXNode.extractString(a["AXPlaceholderValue"]) ?? "",
            help: AXNode.extractString(a[kAXHelpAttribute]) ?? ""
        )
        let editable: Bool?
        if rawRole.isEmpty {
            editable = nil
        } else if AXNode.textRoles.contains(rawRole) {
            editable = true
        } else if rawRole == "AXGroup" || rawRole == "AXWebArea" {
            if let ed = AXNode.extractBool(a["AXEditable"]) {
                editable = ed
            } else {
                editable = f.isSettable(kAXSelectedTextAttribute) || f.isSettable(kAXValueAttribute)
            }
        } else {
            editable = false
        }
        return (frontName, rawRole.nilIfEmpty, title.nilIfEmpty, editable)
    }
    /// How long drive mode waits for the target to come forward after a click.
    public var frontmostWait: Double = 0.5
    /// Optional Chrome DevTools Protocol bridge for background Chromium input.
    public var cdp: CDPBridge? = nil
    /// Full invisible CDP worker (pinned tab + DOM elements + `read_page`).
    public var cdpWorker: CDPWorker? = nil
    /// Optional bound process PID for Private/target-bound sessions (set by `ClientSession`).
    public var boundTargetPID: () -> pid_t? = { nil }
    /// How long `axType` polls `AXValue` after an AX write returns success, so
    /// asynchronous AX trees (Chromium/Electron `contenteditable`) settle before
    /// falling back to key events (which would otherwise insert a duplicate copy).
    public var axTypeSettleTimeout: Double = 0.07
    var axTypeSleep: (useconds_t) -> Void = { usleep($0) }
    /// Replaceable sleep hook for Drive inter-command settles, Mission Control exit,
    /// and post-`open` Space-switch settle.
    var driveSettleSleep: (useconds_t) -> Void = { usleep($0) }
    /// Cooperative cancellation hook (wired by `ClientSession` alongside `CGEventPoster.shouldCancel`).
    public var shouldCancel: () -> Bool = { false }
    static let settleSleepSliceUs: useconds_t = 10_000           // 10 ms cooperative cancel slice
    static let spaceSwitchPollStepUs: useconds_t = 50_000        // 50 ms poll step
    static let spaceSwitchMaxSteps: Int = 15                     // 750 ms max poll
    static let spaceSwitchCompositingSettleUs: useconds_t = 120_000  // 120 ms WindowServer settle
    /// Replaceable post-`open` Space-switch settle hook for Drive mode. Defaults to polling
    /// `hasOnScreenWindows(pid)` every 50 ms (up to 750 ms, in 10 ms cancellable chunks)
    /// plus a 120 ms WindowServer compositing settle once on-screen.
    lazy var spaceSwitchSettle: (_ pid: pid_t) -> Void = { [unowned self] pid in
        self.defaultSpaceSwitchSettle(pid: pid)
    }

    private func isCancelled() -> Bool {
        if shouldCancel() { return true }
        if let cg = poster as? CGEventPoster, cg.shouldCancel() { return true }
        return false
    }

    /// Sleeps up to `totalUs` microseconds in <= 10 ms chunks via `driveSettleSleep`,
    /// checking cooperative cancellation before each chunk so `halt()` never stalls.
    @discardableResult
    func cancellableSettleSleep(totalUs: useconds_t) -> Bool {
        var remaining = totalUs
        while remaining > 0 {
            if isCancelled() { return false }
            let chunk = min(remaining, Self.settleSleepSliceUs)
            driveSettleSleep(chunk)
            remaining -= chunk
        }
        return !isCancelled()
    }

    func defaultSpaceSwitchSettle(pid: pid_t) {
        if isCancelled() { return }
        var onScreen = hasOnScreenWindows(pid)
        var steps = 0
        while !onScreen && steps < Self.spaceSwitchMaxSteps {
            if isCancelled() { return }
            if frontmostPID() == pid && !hasAnyLayerZeroWindows(pid) { return }
            guard cancellableSettleSleep(totalUs: Self.spaceSwitchPollStepUs) else { return }
            steps += 1
            if isCancelled() { return }
            onScreen = hasOnScreenWindows(pid)
        }
        if onScreen && !isCancelled() {
            cancellableSettleSleep(totalUs: Self.spaceSwitchCompositingSettleUs)
        }
    }
    private var lastDriveClickAt: Double?
    private var lastDriveTypeAt: Double?
    /// Timestamp (session clock) of the most recent `press ctrl+up`/`ctrl+down` posted in Drive mode,
    /// toggled on repeat trigger and cleared on `escape`/`return`/`enter`/`tab`, `click`/`double`/`type`/`scroll`/`drag`/`tab`,
    /// `releaseAll()`, or after `open` exits Mission Control.
    var lastMissionControlTriggerAt: Double?
    static let missionControlTriggerTTL: Double = 5.0

    public init(mode: InputMode, targetApp: String? = nil, poster: EventPoster? = nil, clock: SessionClock = SessionClock()) {
        self.mode = mode
        self.targetApp = targetApp
        // Dry-run and Guide never get a poster that can reach the OS.
        self.poster = poster ?? (mode == .dryRun || mode == .guide ? RecordingPoster() : CGEventPoster())
        self.clock = clock
    }

    public var inputBackend: String {
        switch mode {
        case .dryRun, .guide: return "none"
        case .background: return "ax+pid"
        case .drive: return "cgevent"
        }
    }

    /// Guide mode's refusal, for every command that is not guide-safe.
    public static let guideRefusal = "guide_mode: Guide never acts; point, circle or say instead"

    // MARK: - Target resolution

    public func targetPID(at point: CGPoint?) -> pid_t? {
        if let name = targetApp {
            return Apps.find(name)?.processIdentifier
        }
        if let p = point, let pid = Apps.pidAt(p, excluding: [ownPID]) { return pid }
        if let last = lastPID { return last }
        if let f = Apps.frontmost?.processIdentifier, f != ownPID { return f }
        return nil
    }

    // MARK: - Execute

    public func execute(_ cmd: Command, mapping: Mapping?, userExplicit: Bool = false) -> ExecOutcome {
        let selection = selectedAll
        selectedAll = nil
        // Guide never acts: refused before planning, so nothing is posted or held.
        if mode == .guide && !cmd.isGuideSafe {
            return ExecOutcome(ok: false, error: Self.guideRefusal, via: "none")
        }
        if cmd.element != nil {  // only executeElement acts on table ids
            return ExecOutcome(ok: false, error: "bad_command: element commands need an element table", via: "none")
        }
        if case .readPage(let scope) = cmd {
            if let worker = cdpWorker {
                return worker.readPage(scope: scope)
            }
            if mode == .dryRun {
                return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["scope": scope])
            }
            return ExecOutcome(ok: false, error: "cdp_worker_required: read_page requires an active CDP browser worker", via: "none")
        }
        if case .open(let name) = cmd { return open(name, userExplicit: userExplicit) }
        if case .media(let action, let count) = cmd { return media(action, count: count, userExplicit: userExplicit) }
        if case .tab(let action, let query, let all, let count) = cmd { return tab(action, query: query, all: all, count: count) }
        // The picture travels with the wire command; the session calls copyPicture.
        if case .copyRegion = cmd { return copyPicture(nil) }
        var planHeld = held
        let planned: [OSEvent]
        do {
            planned = try EventPlanner.plan(cmd, mapping: mapping, held: &planHeld)
        } catch {
            return ExecOutcome(ok: false, error: "no_frame_mapping", via: "none")
        }
        let cursor: CGPoint? = cmd.point.flatMap { p in
            mapping.map { m in let g = m.toGlobal(Double(p.x), Double(p.y)); return CGPoint(x: g.x, y: g.y) }
        }
        if cmd.isShow {  // points and ink: the overlay draws them, in every mode
            return ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), cursor: cursor)
        }
        switch mode {
        case .guide:
            // Only guide-safe commands get here, and they plan no input
            // (a wait plans a sleep, which the session runs off this queue).
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), cursor: cursor)
        case .dryRun:
            held = planHeld
            for e in planned { try? poster.post(e, to: .system) }
            return ExecOutcome(ok: true, via: cmd.isMutating || cursor != nil ? "dry-run" : "noop", postedAt: clock.now(),
                               planned: planned, cursor: cursor)
        case .drive:
            // A release without a point (`release_mouse`) always goes through.
            if targetApp != nil, restrictClicksToTarget, planned.contains(where: { $0.kind == .mouseDown || $0.kind == .scroll || ($0.kind == .mouseUp && $0.x != nil) }) {
                // HID events land on the frontmost window under the point:
                // refuse any where that is not the target app's.
                guard let stack = windowStack() else {
                    return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                }
                if let off = CaptureSource.offTarget(planned, stack: stack, pointer: pointerLocation()) {
                    let msg = Self.offTarget(app: targetApp ?? "the target app", blocker: off.blocker)
                    var out = ExecOutcome(ok: false, error: msg.error, via: "none", planned: planned, cursor: cursor)
                    out.localNote = msg.localNote
                    return out
                }
            }
            let t = clock.now()
            let cgPoster = poster as? CGEventPoster
            if case .type = cmd, let clickAt = lastDriveClickAt, (t - clickAt) >= 0, (t - clickAt) <= 0.3 {
                driveSettleSleep(35_000)
            } else if case .press(let keys) = cmd, keys.count == 1,
                      (keys[0] == "return" || keys[0] == "enter"),
                      let typeAt = lastDriveTypeAt, (t - typeAt) >= 0, (t - typeAt) <= 0.3
            {
                driveSettleSleep(25_000)
            }
            if case .type(let fullText) = cmd, let cgPoster {
                let cadence = Self.driveTypeCadence(forLength: fullText.count)
                cgPoster.driveTypeDelayUs = cadence.charDelayUs
                cgPoster.driveTypeChunkDelayUs = cadence.chunkDelayUs
            }
            defer {
                cgPoster?.driveTypeDelayUs = 0
                cgPoster?.driveTypeChunkDelayUs = 0
            }
            do {
                try postAll(planned, to: .system)
            } catch {
                return ExecOutcome(ok: false, error: "\(error)", via: "hid-events", planned: planned, cursor: cursor)
            }
            let finishedAt = clock.now()
            switch cmd {
            case .click, .double:
                lastDriveClickAt = finishedAt
                lastDriveTypeAt = nil
                lastMissionControlTriggerAt = nil
            case .type:
                lastDriveTypeAt = finishedAt
                lastDriveClickAt = nil
                lastMissionControlTriggerAt = nil
            case .scroll, .drag:
                lastDriveClickAt = nil
                lastDriveTypeAt = nil
                lastMissionControlTriggerAt = nil
            case .press(let keys):
                lastDriveClickAt = nil
                lastDriveTypeAt = nil
                if Self.isMissionControlTrigger(keys) {
                    lastMissionControlTriggerAt = hasRecentMissionControlTrigger(now: finishedAt) ? nil : finishedAt
                } else if keys.contains(where: {
                    let k = $0.lowercased()
                    return k == "escape" || k == "esc" || k == "return" || k == "enter" || k == "tab"
                }) {
                    lastMissionControlTriggerAt = nil
                }
            default:
                lastDriveClickAt = nil
                lastDriveTypeAt = nil
            }
            let obs = driveObserved(for: cmd)
            return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "hid-events", postedAt: t, observed: obs, planned: planned, cursor: cursor)
        case .background:
            return background(cmd, planned: planned, planHeld: planHeld, cursor: cursor, mapping: mapping, selection: selection)
        }
    }

    /// Visible, smooth Drive-mode typing cadence (char-by-char at all lengths so Electron never drops chunks):
    /// - 1..120 chars: 1 char at a time @ 14 ms/char (~71 cps, crisp letter-by-letter).
    /// - 121..300 chars: 1 char at a time @ 6 ms/char (~166 cps, fast visible flow).
    /// - 301..500 chars: 1 char at a time @ 5 ms/char (~200 cps, silky bounded flow).
    /// - >500 chars: 1 char at a time @ 2 ms/char (500 cps char-by-char so Electron never drops 20-char chunks).
    public static func driveTypeCadence(forLength n: Int) -> (charDelayUs: useconds_t, chunkDelayUs: useconds_t) {
        if n <= 120 {
            return (charDelayUs: 14_000, chunkDelayUs: 0)
        } else if n <= 300 {
            return (charDelayUs: 6_000, chunkDelayUs: 0)
        } else if n <= 500 {
            return (charDelayUs: 5_000, chunkDelayUs: 0)
        } else {
            return (charDelayUs: 2_000, chunkDelayUs: 0)
        }
    }

    func driveObserved(for cmd: Command) -> [String: String] {
        switch cmd {
        case .click, .double, .type: break
        default: return [:]
        }
        let probe = driveProbe()
        var obs: [String: String] = [:]
        let allowFront: Bool
        if let target = targetApp, restrictClicksToTarget {
            allowFront = probe.frontmost?.lowercased() == target.lowercased()
        } else {
            allowFront = true
        }
        if allowFront, let front = probe.frontmost, !front.isEmpty {
            obs["frontmost"] = front
        }
        if allowFront, let role = probe.focusedRole, !role.isEmpty {
            obs["focused_role"] = role
        }
        if allowFront, let title = probe.focusedTitle, !title.isEmpty, probe.focusedRole != "AXSecureTextField" {
            obs["focused_title"] = title
        }
        if allowFront, case .type = cmd, probe.isEditable == false {
            obs["warning"] = "no_editable_focus"
        }
        return obs
    }

    func postAll(_ evs: [OSEvent], to target: PostTarget) throws {
        do {
            for e in evs {
                try poster.post(e, to: target)
                if e.kind != .sleep { postedCount += 1 }
                let at = e.x.flatMap { x in e.y.map { CGPoint(x: x, y: $0) } }
                // Track only events actually posted, including partial chords and drags.
                switch e.kind {
                case .keyDown:
                    if let key = e.key, !held.keys.contains(key) { held.keys.append(key) }
                case .keyUp: held.keys.removeAll { $0 == e.key }
                case .mouseDown:
                    held.button = e.button
                    pressedAt = at ?? lastPoint  // `hold mouse` goes down where the last move left the pointer
                case .mouseUp:
                    held.button = nil
                    pressedAt = nil
                default: break
                }
                if let at { lastPoint = at }
            }
        } catch {
            releaseAll()
            throw error
        }
    }

    func background(_ cmd: Command, planned: [OSEvent], planHeld: HeldState, cursor: CGPoint?,
                    mapping: Mapping?, selection: SelectedAll?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor) }

        switch cmd {
        case .say, .done, .note, .taskAdd, .taskActivate, .taskDone:
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .wait(let ms):
            usleep(useconds_t(max(0, ms)) * 1000)
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .inspect:
            if let worker = cdpWorker {
                guard worker.verifyOwnership() else { return fail("no_target_app") }
                var obs: [String: String] = [:]
                if let focus = worker.readFocus() {
                    obs["role"] = focus.role
                    if !focus.title.isEmpty { obs["title"] = focus.title }
                    if !focus.context.isEmpty { obs["context"] = focus.context }
                }
                return ExecOutcome(ok: true, via: obs.isEmpty ? "noop" : "cdp-read", postedAt: clock.now(), observed: obs, planned: planned, cursor: cursor)
            }
            guard let p = cursor, let pid = targetPID(at: p) else { return fail("no_target_app") }
            AXNode.enableWebAccessibility(pid: pid)
            let node = AXNode.application(pid: pid).element(at: p)
            return ExecOutcome(ok: true, via: "ax-read", postedAt: clock.now(), observed: node?.summary ?? [:], planned: planned, cursor: cursor)
        default:
            break
        }

        // When an invisible CDP worker is active, NEVER fall through to OS AX or
        // CGEventPostToPid — fail closed on lost ownership or unsupported commands.
        if let worker = cdpWorker {
            guard worker.verifyOwnership() else { return fail("no_target_app") }
            guard var out = worker.execute(cmd, mapping: mapping, held: held) else {
                return fail("cdp_unsupported_command")
            }
            out.planned = planned
            return out
        }

        guard let pid = targetPID(at: cursor) else { return fail("no_target_app") }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        if let selection, case .type(let text) = cmd {
            return replaceSelection(selection, text: text, pid: pid, requested: nil, planned: planned)
        }
        AXNode.enableWebAccessibility(pid: pid)
        let app = AXNode.application(pid: pid)

        // Fail-soft Chrome DevTools Protocol dispatch for background Chromium browsers.
        if let cdp, AXNode.isChromiumBrowser(pid: pid),
           var out = cdp.execute(cmd, app: app, cursor: cursor, held: held, mapping: mapping, clock: clock)
        {
            out.planned = planned
            return out
        }

        // AX first.
        switch preferAX ? cmd : .wait(ms: 0) {
        case .click(_, _, let button, let count) where button == .left && count == 1:
            if let p = cursor, let hit = app.elementOrDeepest(at: p) {
                if let out = axClick(hit, planned: planned, cursor: p) { return out }
            }
        case .type(let text):
            if let out = axType(text, app: app, planned: planned) { return out }
        case .press(let keys) where Self.isSelectAll(keys, held: planHeld):
            if let node = app.focused, node.pid == pid, node.isEditable, !node.isSecure {
                guard let process = ProcessIdentity.of(pid) else { return fail("stale_target") }
                return selectAll(field: AXTextField(node), pid: pid, planned: planned) { requested in
                    guard ProcessIdentity.stillBound(process, current: ProcessIdentity.of(pid)),
                          let focused = app.focused, focused.pid == pid, CFEqual(focused.element, node.element),
                          focused.isEditable, !focused.isSecure, focused.enabled else { return false }
                    return requested.map { CFEqual($0.element, focused.element) } ?? true
                }
            }
        case .press(let keys) where keys.count == 1:
            if let out = axPress(keys[0], app: app, planned: planned) { return out }
        default:
            break
        }

        // Fallback: events to the process; the real pointer stays put.
        let t = clock.now()
        do {
            try postAll(planned, to: .process(pid))
        } catch {
            return fail("\(error)")
        }
        var observed: [String: String] = ["pid": String(pid)]
        if let f = app.focused { observed.merge(f.summary.mapValues { $0 }, uniquingKeysWith: { a, _ in a }) }
        return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "pid-events", postedAt: t, observed: observed, planned: planned, cursor: cursor)
    }

    static func canAXPress(role: String, frame: CGRect?, actions: [String]) -> Bool {
        guard role != "AXStaticText", role != "AXWindow", role != "AXWebArea", role != "AXApplication",
              actions.contains(kAXPressAction)
        else { return false }
        if AXNode.pressRoles.contains(role) { return true }
        if role == "AXGroup", let f = frame, f.width > 0, f.height > 0, f.width <= 600, f.height <= 240 {
            return true
        }
        return false
    }

    /// Walk up parents briefly to capture enclosing dialog/sheet context for safety checks.
    static func dialogContext(for node: AXNode) -> String? {
        let parentKeys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXParentAttribute]
        var cursor = node.parent
        var depth = 0
        while let p = cursor, depth < 12 {
            depth += 1
            p.setMessagingTimeout(0.15)
            let a = p.attrs(parentKeys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            if role == "AXApplication" { break }
            let subrole = AXNode.extractString(a[kAXSubroleAttribute]) ?? ""
            let title = AXNode.extractString(a[kAXTitleAttribute]) ?? ""
            let label = AXNode.extractString(a[kAXDescriptionAttribute]) ?? ""
            let own = title.isEmpty ? label : title
            if ElementContext.isDialog(role: role, subrole: subrole, title: own) {
                return AXSearch.dialogText(p, title: own).nilIfEmpty ?? own.nilIfEmpty
            }
            cursor = AXNode.extractNode(a[kAXParentAttribute])
        }
        return nil
    }

    /// Press a button-like element, or focus a text/editable element.
    func axClick(_ hit: AXNode, planned: [OSEvent], cursor: CGPoint) -> ExecOutcome? {
        // Collect up to 10 ancestors from the hit leaf upward.
        var chain: [(node: AXNode, role: String)] = []
        var cur: AXNode? = hit
        for _ in 0..<10 {
            guard let n = cur else { break }
            let r = n.role
            if r == "AXWindow" || r == "AXWebArea" || r == "AXApplication" { break }
            chain.append((n, r))
            cur = n.parent
        }

        // Pass 1 (leaf -> parent): honor the nearest semantic control.
        // Explicit pressable controls (AXTab, AXRadioButton, AXButton, AXLink,
        // AXMenuItem, AXCheckBox, ...) must be pressed BEFORE focusing an outer
        // editable AXGroup (e.g. Chromium's tab strip or editor toolbar). Conversely,
        // an AXStaticText inside a contenteditable AXGroup hits the editable
        // ancestor first and focuses it.
        for (n, role) in chain {
            if !n.isEditable(role: role), AXNode.pressRoles.contains(role), n.actions.contains(kAXPressAction) {
                n.setMessagingTimeout(2.0)
                let t = clock.now()
                guard n.perform(kAXPressAction) else { return nil }
                var obs = n.summary
                if let ctx = Self.dialogContext(for: n) { obs["context"] = ctx }
                return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: obs, planned: planned, cursor: cursor)
            }
            if n.isEditable(role: role) {
                n.setMessagingTimeout(2.0)
                let t = clock.now()
                if n.set(kAXFocusedAttribute, kCFBooleanTrue) {
                    lastFocused = n
                    var obs = n.summary
                    obs["focused"] = String(AXNode.application(pid: n.pid).focused.map { CFEqual($0.element, n.element) } ?? false)
                    if let ctx = Self.dialogContext(for: n) { obs["context"] = ctx }
                    return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: obs, planned: planned, cursor: cursor)
                }
                if n.actions.contains(kAXPressAction), n.perform(kAXPressAction) {
                    lastFocused = n
                    var obs = n.summary
                    if let ctx = Self.dialogContext(for: n) { obs["context"] = ctx }
                    return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: obs, planned: planned, cursor: cursor)
                }
                return nil
            }
        }

        // Pass 2: press bounded clickable AXGroups when no semantic control or editable node matched.
        for (n, role) in chain {
            let actions = n.actions
            guard Self.canAXPress(role: role, frame: role == "AXGroup" ? n.frame : nil, actions: actions) else { continue }
            n.setMessagingTimeout(2.0)
            let t = clock.now()
            guard n.perform(kAXPressAction) else { return nil }
            var obs = n.summary
            if let ctx = Self.dialogContext(for: n) { obs["context"] = ctx }
            return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: obs, planned: planned, cursor: cursor)
        }
        return nil
    }

    /// Testable seam for `axType`: wraps the AX attributes of one focused text field.
    struct AXTextField {
        var isSecure: Bool
        var readValue: () -> String?
        var isSettable: (String) -> Bool
        var set: (String, String) -> Bool
        var summary: () -> [String: String]
        var readRange: () -> NSRange? = { nil }
        var setRange: (NSRange) -> Bool = { _ in false }

        init(_ node: AXNode) {
            isSecure = node.isSecure
            readValue = { node.value }
            isSettable = { node.isSettable($0) }
            set = {
                node.setMessagingTimeout(2.0)
                return node.set($0, $1 as CFString)
            }
            summary = { node.summary }
            readRange = {
                guard let raw = node.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
                var r = CFRange()
                guard AXValueGetValue(raw as! AXValue, .cfRange, &r) else { return nil }
                return NSRange(location: r.location, length: r.length)
            }
            setRange = { range in
                var r = CFRange(location: range.location, length: range.length)
                guard let value = AXValueCreate(.cfRange, &r) else { return false }
                node.setMessagingTimeout(2.0)
                return node.set(kAXSelectedTextRangeAttribute, value)
            }
        }

        init(isSecure: Bool = false, readValue: @escaping () -> String?, isSettable: @escaping (String) -> Bool,
             set: @escaping (String, String) -> Bool, summary: @escaping () -> [String: String] = { ["role": "AXTextArea"] })
        {
            self.isSecure = isSecure
            self.readValue = readValue
            self.isSettable = isSettable
            self.set = set
            self.summary = summary
        }
    }

    struct SelectedAll {
        let pid: pid_t
        let field: AXTextField
        let matchesFocus: (AXNode?) -> Bool
        let range: NSRange
        let valueHash: Int  // detect edits without retaining the field's text
    }

    static func isSelectAll(_ keys: [String], held: HeldState) -> Bool {
        held.isEmpty && keys.count == 2 && keys.contains("a") && (keys.contains("cmd") || keys.contains("rightcmd"))
    }

    /// A background app can ignore posted shortcuts. Verify the selection
    /// in the field before acknowledging Cmd+A.
    func selectAll(field: AXTextField, pid: pid_t, planned: [OSEvent], matchesFocus: @escaping (AXNode?) -> Bool) -> ExecOutcome {
        selectedAll = nil
        let t = clock.now()
        guard !field.isSecure, matchesFocus(nil), let value = field.readValue() else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let range = NSRange(location: 0, length: value.utf16.count)
        guard field.isSettable(kAXSelectedTextRangeAttribute), field.setRange(range), field.readRange() == range else {
            return ExecOutcome(ok: false, error: "selection_unverified", via: "none")
        }
        selectedAll = SelectedAll(pid: pid, field: field, matchesFocus: matchesFocus, range: range, valueHash: value.hashValue)
        return ExecOutcome(ok: true, via: "ax-select-all", postedAt: t, planned: planned)
    }

    /// Refocusing can collapse the selection. Replace in place and check the
    /// whole result, even when the original text already matched.
    func replaceSelection(_ selection: SelectedAll, text: String, pid: pid_t, requested: AXNode?, planned: [OSEvent]) -> ExecOutcome {
        let field = selection.field
        guard mode == .background, preferAX, held.isEmpty, selection.pid == pid, selection.matchesFocus(requested),
              let value = field.readValue(), value.utf16.count == selection.range.length,
              value.hashValue == selection.valueHash, field.readRange() == selection.range else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let t = clock.now()
        let expected = Self.normalizeAXText(text)
        guard let attribute = [kAXSelectedTextAttribute, kAXValueAttribute].first(where: field.isSettable),
              field.set(attribute, text), waitForAXValue(field, matching: { Self.normalizeAXText($0) == expected }) != nil else {
            // An ambiguous write must never be retried as an append.
            return ExecOutcome(ok: false, error: "replacement_unverified", via: "none")
        }
        return ExecOutcome(ok: true, via: attribute == kAXSelectedTextAttribute ? "ax-insert" : "ax-value",
                           postedAt: t, observed: field.summary(), planned: planned)
    }

    static func normalizeAXText(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    static func occurrenceCount(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = haystack.startIndex
        while let range = haystack.range(of: needle, range: start..<haystack.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }

    /// True when `after` reflects inserting `text` into `before`, allowing
    /// editor normalization (e.g. Electron/Chromium `contenteditable` reporting
    /// `"\n"` when empty and `text + "\n"` after insert, or NBSP spaces).
    static func didAXInsert(_ text: String, before: String, after: String, requireCountIncrease: Bool) -> Bool {
        let normText = normalizeAXText(text)
        guard !normText.isEmpty else { return false }
        let normBefore = normalizeAXText(before)
        let normAfter = normalizeAXText(after)
        guard normAfter != normBefore, normAfter.contains(normText) else { return false }
        if requireCountIncrease && normBefore.contains(normText) {
            return occurrenceCount(of: normText, in: normAfter) > occurrenceCount(of: normText, in: normBefore)
        }
        return true
    }

    func waitForAXInsert(_ text: String, before: String, field: AXTextField, requireCountIncrease: Bool) -> String? {
        waitForAXValue(field) { Self.didAXInsert(text, before: before, after: $0, requireCountIncrease: requireCountIncrease) }
    }

    func waitForAXValue(_ field: AXTextField, matching accept: (String) -> Bool) -> String? {
        let budgetUs = max(0, Int((axTypeSettleTimeout * 1_000_000).rounded()))
        let schedule: [Int] = [2_000, 4_000, 8_000, 16_000, 20_000]
        var elapsedUs = 0
        var stepIndex = 0
        while true {
            if let after = field.readValue(), accept(after) { return after }
            let remainingUs = budgetUs - elapsedUs
            guard remainingUs > 0 else { return nil }
            let stepUs = min(remainingUs, schedule[min(stepIndex, schedule.count - 1)])
            axTypeSleep(useconds_t(stepUs))
            elapsedUs += stepUs
            stepIndex += 1
        }
    }

    /// Insert text into the focused text/editable element of the app.
    func axType(_ text: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        let candidates = [app.focused, lastFocused].compactMap { $0 }.filter { $0.isEditable && $0.pid == app.pid }
        guard let node = candidates.first else { return nil }
        return axType(text, field: AXTextField(node), planned: planned)
    }

    func axType(_ text: String, field: AXTextField, planned: [OSEvent]) -> ExecOutcome? {
        guard !text.isEmpty else { return nil }
        let before = field.isSecure ? "" : (field.readValue() ?? "")
        let t = clock.now()
        // 1) Replace the selection (inserts at the caret, like typing).
        if field.isSettable(kAXSelectedTextAttribute), field.set(kAXSelectedTextAttribute, text) {
            if field.isSecure {
                return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: field.summary(), planned: planned)
            }
            if let after = waitForAXInsert(text, before: before, field: field, requireCountIncrease: false) {
                var obs = field.summary()
                obs["value"] = after
                return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: obs, planned: planned)
            }
        }
        // 2) Set the whole value. Empty Chromium/Electron `contenteditable`
        // fields report `"\n"` as their empty-block sentinel; drop it so we do
        // not prepend a stray leading newline/space before the dictated text.
        let nextValue = (before == "\n" || before == "\r\n") && !text.hasPrefix("\n") ? text : before + text
        if field.isSettable(kAXValueAttribute), field.set(kAXValueAttribute, nextValue) {
            if field.isSecure {
                return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: field.summary(), planned: planned)
            }
            if let after = waitForAXInsert(text, before: before, field: field, requireCountIncrease: true) {
                var obs = field.summary()
                obs["value"] = after
                return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: obs, planned: planned)
            }
        }
        return nil
    }

    /// Return confirms and Escape cancels the focused element when it supports it.
    func axPress(_ key: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard let f = app.focused else { return nil }
        let action: String
        switch key {
        case "return": action = kAXConfirmAction
        case "escape": action = kAXCancelAction
        default: return nil
        }
        guard f.actions.contains(action) else { return nil }
        f.setMessagingTimeout(2.0)
        let t = clock.now()
        guard f.perform(action) else { return nil }
        return ExecOutcome(ok: true, via: "ax-confirm", postedAt: t, observed: f.summary, planned: planned)
    }

    // MARK: - open "name"

    /// Name -> app or folder on this Mac (OpenTarget), else a running app by
    /// name or bundle id. Replaceable in tests.
    public var resolveOpen: (String) -> OpenTarget? = { name in
        let fm = FileManager.default
        let isFolder: (String) -> Bool = { p in
            var dir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: p)
        }
        if let t = OpenTarget.resolve(name, home: fm.homeDirectoryForCurrentUser.path, isFolder: isFolder,
                                      list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] }) {
            return t
        }
        if !name.hasPrefix("/"), !name.hasPrefix("~"), let url = Apps.find(name)?.bundleURL { return .app(path: url.path) }
        return nil
    }

    /// Opens the app (NSWorkspace) or the folder (in Finder). `activate`:
    /// bring it forward (drive); background opens without taking focus.
    /// Returns an error string or nil. Replaceable in tests.
    public var performOpen: (OpenTarget, Bool) -> String? = { target, activate in
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let done = DispatchSemaphore(value: 0)
        var failed = false
        switch target {
        case .link(let url, let browser):
            if let browser {
                ws.open([url], withApplicationAt: browser, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            } else {
                ws.open(url, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            }
        case .app(let path):
            ws.openApplication(at: URL(fileURLWithPath: path), configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
        case .folder(let path):
            // Finder, never the folder's default handler: a folder only ever shows in Finder.
            guard let finder = ws.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return "open_failed" }
            ws.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: finder, configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
        }
        if done.wait(timeout: .now() + 5) == .timedOut { return "open_timeout" }
        return failed ? "open_failed" : nil
    }

    /// Set by the session. Missing capture identity must never select a default browser.
    public var targetBrowser: () -> URL? = { nil }
    public var defaultHandler: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    /// Returns the frontmost app's bundle URL when the frontmost app is a known browser. Replaceable in tests.
    public var frontmostBrowser: () -> URL? = {
        guard let front = Apps.frontmost, AXNode.isBrowserBundle(front.bundleIdentifier) else { return nil }
        return front.bundleURL?.standardizedFileURL
    }
    /// Returns true when `appURL` is a known web browser (prevents Universal Links hijacking e.g. `x.com` -> `X.app`).
    public var isBrowserApp: (URL) -> Bool = { appURL in
        let std = appURL.standardizedFileURL
        if let bid = Bundle(url: std)?.bundleIdentifier, AXNode.isBrowserBundle(bid) {
            return true
        }
        for scheme in ["https", "http"] {
            guard let sample = URL(string: "\(scheme)://example.com"),
                  NSWorkspace.shared.urlsForApplications(toOpen: sample).contains(where: { $0.standardizedFileURL == std })
            else { return false }
        }
        return true
    }

    /// Unhides a hidden app, unminimizes any minimized AX windows, raises them,
    /// and optionally activates the app. Returns `true` if at least one window
    /// existed or was restored, `false` when the app had 0 windows (caller may
    /// issue a reopen). Replaceable in tests.
    public var unminimizeApp: (_ pid: pid_t, _ activate: Bool) -> Bool = { pid, activate in
        guard pid > 0, let running = NSRunningApplication(processIdentifier: pid) else { return false }
        if running.isHidden { running.unhide() }
        var sawWindow = false
        if AXPermission.trusted {
            let deadline = CFAbsoluteTimeGetCurrent() + 0.5
            let root = AXNode.application(pid: pid)
            root.setMessagingTimeout(0.25)
            for w in root.windows.prefix(16) {
                if CFAbsoluteTimeGetCurrent() >= deadline { break }
                sawWindow = true
                w.setMessagingTimeout(0.25)
                if AXNode.extractBool(w.attr(kAXMinimizedAttribute)) == true {
                    _ = w.set(kAXMinimizedAttribute, kCFBooleanFalse)
                }
                if CFAbsoluteTimeGetCurrent() >= deadline { break }
                _ = w.perform(kAXRaiseAction)
            }
        }
        if activate { _ = running.activate() }
        return sawWindow
    }

    /// True when `pid` currently has at least one on-screen normal window. Replaceable in tests.
    public var hasOnScreenWindows: (_ pid: pid_t) -> Bool = { pid in
        guard pid > 0,
              let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return info.contains { w in
            (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0
        }
    }

    /// True when `pid` has at least one normal (layer 0) window on any Space. Replaceable in tests.
    public var hasAnyLayerZeroWindows: (_ pid: pid_t) -> Bool = { pid in
        guard pid > 0,
              let info = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return info.contains { w in
            (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
        }
    }

    /// True when `pid` is a regular app (excludes menu-bar accessories and background agents). Replaceable in tests.
    public var isRegularApp: (_ pid: pid_t) -> Bool = { pid in
        NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
    }

    /// True when macOS Mission Control / Exposé overlay is active on screen.
    /// Checks for a `Dock` Mission Control backdrop, top Spaces Bar, or named
    /// Mission Control / Exposé window (distinct from the normal bottom/left/right Dock).
    /// Replaceable in tests.
    public var isMissionControlActive: () -> Bool = {
        Executor.detectMissionControl(
            windows: CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [],
            mainDisplaySize: CGDisplayBounds(CGMainDisplayID()).size
        )
    }

    /// True when a key chord triggers macOS Mission Control (`ctrl+up`) or App Exposé (`ctrl+down`).
    static func isMissionControlTrigger(_ keys: [String]) -> Bool {
        let lowered = Set(keys.map { $0.lowercased() })
        let hasControl = lowered.contains("control") || lowered.contains("rightcontrol") || lowered.contains("ctrl")
        return hasControl && lowered.count == 2 && (lowered.contains("up") || lowered.contains("down"))
    }

    private func hasRecentMissionControlTrigger(now: Double) -> Bool {
        guard let at = lastMissionControlTriggerAt else { return false }
        let elapsed = now - at
        return elapsed >= 0 && elapsed <= Self.missionControlTriggerTTL
    }

    /// Pure Mission Control / Spaces Bar / Exposé classifier (testable without live WindowServer state).
    static func detectMissionControl(windows: [[String: Any]], mainDisplaySize: CGSize) -> Bool {
        guard mainDisplaySize.width > 0, mainDisplaySize.height > 0 else { return false }
        let minW = mainDisplaySize.width * 0.80
        let minH = mainDisplaySize.height * 0.50
        return windows.contains { w in
            guard (w[kCGWindowOwnerName as String] as? String) == "Dock" else { return false }
            if let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 {
                return false
            }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let name = (w[kCGWindowName as String] as? String)?.lowercased() ?? ""
            let bounds = w[kCGWindowBounds as String] as? [String: CGFloat]
            if !name.isEmpty, layer >= 0 {
                if name.contains("mission control") || name.contains("expose") || name.contains("exposé") || name.contains("spaces bar") {
                    if let b = bounds {
                        guard (b["Width"] ?? 0) > 1 && (b["Height"] ?? 0) > 1 else { return false }
                    }
                    return true
                }
            }
            guard layer >= 18, let b = bounds else { return false }
            let y = b["Y"] ?? 0
            let width = b["Width"] ?? 0
            let height = b["Height"] ?? 0
            // (a1) Full-screen Mission Control / Exposé backdrop
            if width >= minW && height >= minH {
                return true
            }
            // (a2) Top Spaces Bar (wide Dock overlay pinned to top edge; never matches bottom/left/right or upper-monitor Dock)
            if name != "dock" && width >= minW && height >= 80 && y >= -2 && y <= 44 {
                return true
            }
            return false
        }
    }

    /// With a target app, `open` may only bring that app forward.
    func isTargetApp(_ path: String) -> Bool {
        guard let t = targetApp?.lowercased() else { return true }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let running = Apps.find(t)?.bundleURL?.standardizedFileURL, running == url { return true }
        if url.deletingPathExtension().lastPathComponent.lowercased() == t { return true }
        return Bundle(url: url)?.bundleIdentifier?.lowercased() == t
    }

    /// `open "name"`: no input events. Dry-run resolves and reports only.
    /// Background opens without bringing anything forward; drive brings it
    /// forward. A session with a target app opens only that app unless
    /// `userExplicit` (air-gapped cross-app latch) is true. What the brain gets
    /// back is the kind (app or folder), never another app's name.
    func open(_ name: String, userExplicit: Bool = false) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        // execute() refuses this first in Guide; kept here too so no path opens an app.
        if mode == .guide { return fail(Self.guideRefusal) }
        // Route http/https navigation directly into the pinned CDP tab when a CDP worker is attached.
        if (mode == .background || mode == .drive), let worker = cdpWorker,
           let url = try? OpenTarget.linkURL(name),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https"
        {
            let out = worker.openURL(url)
            if out.ok && mode == .drive && !hasOnScreenWindows(worker.ownerPID) {
                _ = unminimizeApp(worker.ownerPID, true)
            }
            return out
        }
        let target: OpenTarget
        do {
            if let url = try OpenTarget.linkURL(name) {
                var browser: URL?
                if targetApp != nil && !userExplicit {
                    guard url.scheme?.lowercased() != "mailto", let app = targetBrowser() else {
                        return fail("off_target_app")
                    }
                    browser = app
                }
                // Browser-pinned `open "http(s)://..."`: explicitly pass a browser bundle URL
                // so macOS Universal Links never hijack web URLs (e.g. `https://x.com` -> `X.app`).
                if browser == nil,
                   let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https"
                {
                    if let front = frontmostBrowser() {
                        browser = front
                    } else if let handler = defaultHandler(url), isBrowserApp(handler) {
                        browser = handler
                    } else if let generic = URL(string: "https://example.com"),
                              let fallback = defaultHandler(generic), isBrowserApp(fallback)
                    {
                        browser = fallback
                    }
                }
                target = .link(url: url, browser: browser)
            } else {
                guard let resolved = resolveOpen(name) else { return fail("open_not_found") }
                target = resolved
            }
        } catch let error as OpenTarget.LinkError {
            return fail(error.rawValue)
        } catch {
            return fail("open_invalid_url")
        }
        let kind: String
        switch target {
        case .link(let url, _):
            kind = url.scheme?.lowercased() == "mailto" ? "draft" : "url"
        case .app(let path):
            kind = "app"
            if !userExplicit && !isTargetApp(path) { return fail("off_target_app") }
        case .folder:
            kind = "folder"
            if !userExplicit && targetApp != nil { return fail("off_target_app") }
        }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["open": kind])
        }
        // When a loopback CDP bridge is active and the verified CDP Chromium browser is frontmost,
        // navigate directly via CDP Page.navigate instead of spawning a duplicate tab through Workspace.
        if (mode == .drive || mode == .background),
           case .link(let url, let browser) = target,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let bridge = cdp,
           let frontPID = frontmostPID(), frontPID > 0,
           (browser == nil || runningPID(browser!.path) == frontPID),
           let nav = bridge.navigate(url: url, ownerPID: frontPID, clock: clock)
        {
            if (userExplicit || mode == .drive) && !hasOnScreenWindows(frontPID) {
                _ = unminimizeApp(frontPID, true)
            }
            if mode == .background && held.isEmpty { lastPID = frontPID }
            return nav
        }
        let mcCheckAt = clock.now()
        let shouldActivate = userExplicit || mode == .drive
        if mode == .drive && shouldActivate && (isMissionControlActive() || hasRecentMissionControlTrigger(now: mcCheckAt)) {
            lastMissionControlTriggerAt = nil
            var tmpHeld = HeldState()
            if let escEvents = try? EventPlanner.plan(.press(keys: ["escape"]), mapping: nil, held: &tmpHeld) {
                try? postAll(escEvents, to: .system)
                driveSettleSleep(120_000)
            }
        }
        let wasOnScreen: Bool = {
            guard mode == .drive && shouldActivate else { return true }
            let preOpenPID: pid_t?
            switch target {
            case .app(let path):
                preOpenPID = runningPID(path)
            case .link(let url, let browser):
                preOpenPID = (browser ?? defaultHandler(url)).flatMap { runningPID($0.path) }
            case .folder:
                preOpenPID = nil
            }
            return preOpenPID.map { hasOnScreenWindows($0) } ?? false
        }()
        if isCancelled() { return fail("cancelled") }
        if let err = performOpen(target, shouldActivate) { return fail(err) }

        var settlePID: pid_t?
        switch target {
        case .app(let path):
            if let pid = runningPID(path) {
                settlePID = pid
                if userExplicit || mode == .drive {
                    let raised = unminimizeApp(pid, true)
                    if !raised && !hasOnScreenWindows(pid) {
                        if isCancelled() { return fail("cancelled") }
                        // Reopen fallback: app was running with 0 windows; ask Workspace again to materialize one.
                        _ = performOpen(target, true)
                    }
                } else if mode == .background && !hasOnScreenWindows(pid) {
                    _ = unminimizeApp(pid, false)
                }
            }
        case .link(let url, let browser):
            if let handlerPath = (browser ?? defaultHandler(url))?.path, let pid = runningPID(handlerPath) {
                settlePID = pid
                if !hasOnScreenWindows(pid) {
                    _ = unminimizeApp(pid, userExplicit || mode == .drive)
                }
            }
        case .folder:
            break
        }

        if mode == .drive && shouldActivate && !wasOnScreen, let pid = settlePID, isRegularApp(pid) {
            spaceSwitchSettle(pid)
        }

        // Background opens without bringing the app forward, so nothing says
        // where the next keys go: a `press cmd+l` straight after `open
        // "Safari"` came back as no_target_app, or went to the app used before.
        // The app just opened is now the one that receives pointless commands
        // (keys, typing) until a click names another.
        if mode == .background, held.isEmpty {
            switch target {
            case .app(let path):
                if let pid = runningPID(path) { lastPID = pid }
            case .link(let url, let browser):
                // A following key must not go to the app used before the link.
                lastPID = (browser ?? defaultHandler(url)).flatMap { runningPID($0.path) }
            case .folder: break
            }
        }
        return ExecOutcome(ok: true, via: "workspace", postedAt: clock.now(), observed: ["open": kind])
    }

    // MARK: - media <action> [count]

    /// Posts system-defined macOS hardware media/volume/brightness HID events.
    /// Refused in Guide; recorded in Dry-run; refused with `off_target_app` in
    /// Private mode unless `userExplicit == true`.
    public func media(_ action: MediaAction, count: Int = 1, userExplicit: Bool = false) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        if mode == .guide { return fail(Self.guideRefusal) }
        let clamped = max(1, min(10, count))
        if mode == .dryRun {
            try? poster.postMediaKey(action, count: clamped)
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(),
                               observed: ["media": action.rawValue, "count": String(clamped)])
        }
        if targetApp != nil && restrictClicksToTarget && !userExplicit {
            return fail("off_target_app")
        }
        let t = clock.now()
        do {
            try poster.postMediaKey(action, count: clamped)
            postedCount += clamped
        } catch {
            return ExecOutcome(ok: false, error: "\(error)", via: "media-hid")
        }
        return ExecOutcome(ok: true, via: "media-hid", postedAt: t,
                           observed: ["media": action.rawValue, "count": String(clamped)])
    }

    // MARK: - tab switch|close "<query>" [all]

    /// Testable seam for `tab` execution. When nil, runs CDP first (if verified loopback
    /// CDP Chrome is frontmost/running) and falls back to the shallow AX Tab-Strip walk.
    public var performTab: ((_ action: TabAction, _ query: String, _ all: Bool, _ count: Int?) -> ExecOutcome)?

    /// Switch or close browser tabs by 1-based index or case-insensitive title/host substring.
    /// Refused in Guide; reported without side effects in Dry-run.
    public func tab(_ action: TabAction, query: String, all: Bool = false, count: Int? = nil) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        if mode == .guide { return fail(Self.guideRefusal) }
        if mode == .dryRun {
            var obs: [String: String] = ["tab": action.rawValue, "query": query]
            if all { obs["all"] = "true" }
            if let count { obs["count"] = String(count) }
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: obs)
        }
        lastMissionControlTriggerAt = nil
        if let hook = performTab {
            return hook(action, query, all, count)
        }
        // When an invisible CDP worker is attached, dispatch strictly to that worker's
        // verified Chromium process and fail closed (never fall through to frontmost/AX).
        if let worker = cdpWorker {
            guard worker.verifyOwnership() else { return fail("no_target_app") }
            let workerBridge: CDPBridge
            if let existing = cdp, existing.port == worker.port, existing.transport === worker.transport {
                workerBridge = existing
            } else {
                let b = CDPBridge(transport: worker.transport, port: worker.port)
                b.ownsListeningPort = worker.ownsListeningPort
                workerBridge = b
            }
            return workerBridge.tabAction(action, query: query, all: all, count: count, ownerPID: worker.ownerPID, clock: clock)
                ?? fail("tab_strip_unavailable")
        }
        let bridge = cdp ?? CDPBridge.shared
        // Private/target-bound session: only ever touch the bound/target app's PID.
        if let target = targetApp {
            let pid: pid_t
            let bundleID: String?
            if let bound = boundTargetPID(), bound > 0 {
                pid = bound
                bundleID = NSRunningApplication(processIdentifier: bound)?.bundleIdentifier
            } else if let app = Apps.find(target) {
                pid = app.processIdentifier
                bundleID = app.bundleIdentifier
            } else {
                return fail("no_target_app")
            }
            if let out = bridge.tabAction(action, query: query, all: all, count: count, ownerPID: pid, clock: clock) {
                return out
            }
            if AXNode.isBrowserBundle(bundleID) {
                return axTabAction(action, query: query, all: all, count: count, pid: pid)
            }
            return fail("no_browser")
        }
        // Unbound session: try frontmost app first (CDP, then AX if it is a browser).
        if let frontPID = frontmostPID(), frontPID > 0 {
            if let out = bridge.tabAction(action, query: query, all: all, count: count, ownerPID: frontPID, clock: clock) {
                return out
            }
            let frontBundle = NSRunningApplication(processIdentifier: frontPID)?.bundleIdentifier
            if AXNode.isBrowserBundle(frontBundle) {
                return axTabAction(action, query: query, all: all, count: count, pid: frontPID)
            }
        }
        // If frontmost app is not a browser, fall back to a running verified loopback CDP Chromium.
        for app in NSWorkspace.shared.runningApplications where AXNode.isChromiumBundle(app.bundleIdentifier) {
            let pid = app.processIdentifier
            if let out = bridge.tabAction(action, query: query, all: all, count: count, ownerPID: pid, clock: clock) {
                return out
            }
        }
        return fail("no_browser")
    }

    private func axTabAction(_ action: TabAction, query: String, all: Bool, count: Int? = nil, pid: pid_t) -> ExecOutcome {
        let t = clock.now()
        let probed = BrowserTabStrip.probe(pid: pid, limit: 40, timeout: 0.25)
        guard !probed.isEmpty else {
            return ExecOutcome(ok: false, error: "tab_strip_unavailable", via: "ax-tab", postedAt: t,
                               observed: ["tab": action.rawValue, "query": query])
        }
        let pairs = probed.map { (info: $0.info, value: $0.node) }

        func closeTabNode(_ node: AXNode) -> Bool {
            var closeBtn = BrowserTabStrip.findCloseButton(in: node)
            var activated = false
            if closeBtn == nil {
                // Chrome hides AXCloseButton on narrow inactive tabs; activating the tab materializes it.
                node.setMessagingTimeout(0.5)
                if node.perform(kAXPressAction) {
                    activated = true
                    usleep(30_000)
                    closeBtn = BrowserTabStrip.findCloseButton(in: node)
                }
            }
            if let btn = closeBtn {
                btn.setMessagingTimeout(0.5)
                if btn.perform(kAXPressAction) {
                    return true
                }
            }
            // Last-resort fallback in Drive mode when the browser is frontmost: post tagged Cmd+W.
            if mode == .drive && frontmostPID() == pid {
                if !activated {
                    node.setMessagingTimeout(0.5)
                    if node.perform(kAXPressAction) {
                        usleep(30_000)
                    } else {
                        return false
                    }
                }
                var tmpHeld = HeldState()
                if let evs = try? EventPlanner.plan(.press(keys: ["cmd", "w"]), mapping: nil, held: &tmpHeld),
                   (try? postAll(evs, to: .system)) != nil
                {
                    return true
                }
            }
            return false
        }

        switch action {
        case .switchTab:
            let matches = BrowserTabStrip.matchTabs(pairs, query: query, all: false)
            guard let match = matches.first else {
                return ExecOutcome(ok: false, error: "tab_not_found", via: "ax-tab", postedAt: t,
                                   observed: ["tab": action.rawValue, "query": query])
            }
            match.value.setMessagingTimeout(0.5)
            guard match.value.perform(kAXPressAction) else {
                return ExecOutcome(ok: false, error: "tab_switch_failed", via: "ax-tab", postedAt: t)
            }
            return ExecOutcome(ok: true, via: "ax-tab", postedAt: t, observed: [
                "tab": "switch",
                "index": String(match.info.index),
                "title": String(match.info.title.prefix(80)),
            ])
        case .close:
            // Close right-to-left (highest index first) so tab indices never shift mid-batch.
            let ordered: [(info: ClientState.CDPTabInfo, value: AXNode)]
            switch BrowserTabStrip.planClose(pairs, query: query, all: all, count: count) {
            case .notFound:
                return ExecOutcome(ok: false, error: "tab_not_found", via: "ax-tab", postedAt: t,
                                   observed: ["tab": action.rawValue, "query": query])
            case .lastTabProtected:
                return ExecOutcome(ok: false, error: "last_tab_protected", via: "ax-tab", postedAt: t,
                                   observed: ["tab": "close", "query": query])
            case .close(let list):
                ordered = list
            }
            var closed = 0
            for (idx, match) in ordered.enumerated() {
                if closeTabNode(match.value) {
                    closed += 1
                    if ordered.count > 1 && idx + 1 < ordered.count {
                        usleep(35_000)
                    }
                }
            }
            guard closed > 0 else {
                return ExecOutcome(ok: false, error: "tab_close_failed", via: "ax-tab", postedAt: t)
            }
            return ExecOutcome(ok: true, via: "ax-tab", postedAt: t, observed: [
                "tab": "close",
                "closed": String(closed),
            ])
        case .keep:
            let plan = BrowserTabStrip.matchKeepTabs(pairs, query: query)
            guard !plan.kept.isEmpty else {
                return ExecOutcome(ok: false, error: "tab_not_found", via: "ax-tab", postedAt: t,
                                   observed: ["tab": action.rawValue, "query": query])
            }
            if plan.toClose.isEmpty {
                return ExecOutcome(ok: true, via: "ax-tab", postedAt: t, observed: [
                    "tab": "keep",
                    "closed": "0",
                    "kept": String(plan.kept.count),
                ])
            }
            var closed = 0
            for (idx, match) in plan.toClose.enumerated() {
                if closeTabNode(match.value) {
                    closed += 1
                    if idx + 1 < plan.toClose.count {
                        usleep(35_000)
                    }
                }
            }
            guard closed > 0 else {
                return ExecOutcome(ok: false, error: "tab_close_failed", via: "ax-tab", postedAt: t)
            }
            return ExecOutcome(ok: true, via: "ax-tab", postedAt: t, observed: [
                "tab": "keep",
                "closed": String(closed),
                "kept": String(plan.kept.count),
            ])
        }
    }

    // MARK: - copy X Y W H

    /// Largest picture accepted for the clipboard (a full 1280 px frame as PNG is well under this).
    public static let maxClipboardPNG = 12 * 1024 * 1024

    /// Puts PNG data on the general pasteboard. Replaceable in tests.
    public var writeClipboard: (Data) -> Bool = { png in
        guard NSImage(data: png) != nil else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setData(png, forType: .png)
    }

    /// `copy X Y W H`: the picture the brain sent with the command goes to the
    /// clipboard. No input events. Dry-run reports only; Guide refuses.
    public func copyPicture(_ png: Data?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        if mode == .guide { return fail(Self.guideRefusal) }
        guard let png, !png.isEmpty, png.count <= Self.maxClipboardPNG,
              png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return fail("bad_command: copy came without a picture") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["copied": "picture"])
        }
        let t = clock.now()
        guard writeClipboard(png) else { return fail("copy_failed") }
        return ExecOutcome(ok: true, via: "clipboard", postedAt: t, observed: ["copied": "picture"])
    }

    /// The running process for an app bundle path. Replaceable in tests.
    public var runningPID: (String) -> pid_t? = { path in
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url }?.processIdentifier
    }

    // MARK: element commands (press #N, type #N "...", focus #N)

    /// Act on an element of an `ax.elements` table. Refuses an element that
    /// is not in the target app (`off_target_element`) and one whose role,
    /// name or frame changed since the table was sent (`stale_target`).
    /// Dry-run only re-reads it. Otherwise the AX action comes first; when the
    /// element has none, the command falls back to a click or typed keys at
    /// the element (the same path, and checks, as pixel commands).
    /// `axOnly` (the brain's fast safety path): never fall back to a click or
    /// typed keys at the element's centre when AX focus or press fails;
    /// refuse with `ax_focus_failed` instead, so the brain checks the line
    /// the normal way before it is sent again.
    public func executeElement(_ cmd: Command, node: AXNode, expected: ElementSnapshot, mapping: Mapping?,
                               axOnly: Bool = false) -> ExecOutcome {
        let selection = selectedAll
        selectedAll = nil
        func fail(_ why: String, _ detail: String? = nil) -> ExecOutcome {
            ExecOutcome(ok: false, error: why, via: "none", observed: detail.map { ["detail": $0] } ?? [:])
        }
        if mode == .guide && !cmd.isGuideSafe { return fail(Self.guideRefusal) }
        guard let name = targetApp, let pid = Apps.find(name)?.processIdentifier else { return fail("no_target_app") }
        guard expected.pid == pid, node.pid == pid else { return fail("off_target_element") }
        AXNode.enableWebAccessibility(pid: pid)
        let now = ElementReader.snapshot(node)
        if let why = ElementCheck.changed(expected, now) { return fail("stale_target", why) }
        guard let now else { return fail("stale_target", "element gone") }
        let center = now.center.map { CGPoint(x: $0.x, y: $0.y) }
        if cmd.isShow {
            // Re-read and checked like any element line; then only shown.
            var out = ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), observed: node.summary, cursor: center)
            if now.frame.count == 4 { out.area = CGRect(x: now.frame[0], y: now.frame[1], width: now.frame[2], height: now.frame[3]) }
            return out
        }
        if case .focusElement = cmd {} else if !now.enabled { return fail("element_disabled") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: node.summary, cursor: center)
        }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        let app = AXNode.application(pid: pid)
        let t = clock.now()

        func focus() -> Bool {
            node.setMessagingTimeout(2.0)
            guard node.set(kAXFocusedAttribute, kCFBooleanTrue) else { return false }
            lastFocused = node
            return true
        }
        // The pixel path at the element's centre, for elements without the AX action.
        func atCenter(_ c: Command) -> ExecOutcome {
            if axOnly { return Self.axFocusFailed }
            guard let p = center, let m = mapping, let shot = m.toShot(Double(p.x), Double(p.y)) else {
                return fail("no_frame_mapping")
            }
            switch c {
            case .click: return execute(.click(x: shot.x, y: shot.y, button: .left, count: 1), mapping: m)
            default: return execute(c, mapping: m)
            }
        }

        switch cmd {
        case .pressElement:
            if node.isEditable {
                if focus() { return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center) }
                node.setMessagingTimeout(2.0)
                if node.actions.contains(kAXPressAction), node.perform(kAXPressAction) {
                    lastFocused = node
                    return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: node.summary, cursor: center)
                }
            } else {
                node.setMessagingTimeout(2.0)
                if node.actions.contains(kAXPressAction), node.perform(kAXPressAction) {
                    return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: node.summary, cursor: center)
                }
            }
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .focusElement:
            if focus() { return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center) }
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .typeElement(_, let text):
            if let selection {
                var out = replaceSelection(selection, text: text, pid: pid, requested: node, planned: [])
                if out.ok { out.cursor = center }
                return out
            }
            var out = typeIntoElement(text, pid: pid, mapping: mapping, focus: focus, axOnly: axOnly,
                                      axInsert: { self.axType(text, app: app, planned: []) },
                                      clickCenter: { atCenter(.click(x: 0, y: 0, button: .left, count: 1)) })
            if out.ok { out.cursor = center }
            return out
        default:
            return fail("bad_command: not an element command")
        }
    }

    /// `type #N`: focus the field (or click it), insert the text through AX,
    /// else fall back to key events. In drive mode key events go to the
    /// system, that is to the frontmost app, and AX focus does not bring the
    /// target forward, so the fallback runs only while the target is
    /// frontmost: if it is not, the element's centre is clicked (the pixel
    /// path, with its window checks) and the target must then be frontmost,
    /// otherwise nothing is typed (`off_target_element`). Background mode
    /// posts keys to the target's pid, so it needs no such check.
    /// `axOnly`: no click at the centre; a field that refuses AX focus, or a
    /// drive-mode target that is not frontmost, refuses with `ax_focus_failed`.
    static let axFocusFailed = ExecOutcome(ok: false, error: "ax_focus_failed", via: "none",
                                           observed: ["detail": "the field refused AX focus; nothing was clicked or typed"])

    func typeIntoElement(_ text: String, pid: pid_t, mapping: Mapping?, focus: () -> Bool, axOnly: Bool = false,
                         axInsert: () -> ExecOutcome?, clickCenter: () -> ExecOutcome) -> ExecOutcome {
        var clicked = false
        if !focus() {
            if axOnly { return Self.axFocusFailed }
            let c = clickCenter()
            guard c.ok else { return c }
            clicked = true
        }
        if mode != .drive, let out = axInsert() { return out }
        if mode == .drive && frontmostPID() != pid {
            if !clicked {
                if axOnly { return Self.axFocusFailed }
                let c = clickCenter()
                guard c.ok else { return c }
            }
            guard waitFrontmost(pid) else {
                return ExecOutcome(ok: false, error: "off_target_element", via: "none",
                                   observed: ["detail": "target app is not frontmost; keys would reach another app"])
            }
        }
        let prevPreferAX = preferAX
        preferAX = false
        defer { preferAX = prevPreferAX }
        return execute(.type(text: text), mapping: mapping)  // keys to the focused field
    }

    func waitFrontmost(_ pid: pid_t) -> Bool {
        let deadline = Date().addingTimeInterval(frontmostWait)
        while true {
            if frontmostPID() == pid { return true }
            if Date() >= deadline { return false }
            usleep(20_000)
        }
    }

    // MARK: - Stop

    /// Release every held key and button. Returns the names released
    /// (for `computer.input.nack.released`).
    @discardableResult
    public func releaseAll() -> [String] {
        selectedAll = nil
        lastMissionControlTriggerAt = nil
        let names = held.names
        guard !names.isEmpty else { return [] }
        // Esc twice, a takeover, a closed connection or a crash: the button
        // goes back to where it went down before it is let go.
        let evs = EventPlanner.releaseAll(&held, at: pressedAt.map { (x: Double($0.x), y: Double($0.y)) })
        pressedAt = nil
        switch mode {
        case .dryRun, .guide: break
        case .drive: for e in evs { try? poster.post(e, to: .system) }
        case .background:
            if let pid = lastPID { for e in evs { try? poster.post(e, to: .process(pid)) } }
        }
        return names
    }
}
