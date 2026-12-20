import CoreGraphics
import Foundation
import FreefallCore
import os

/// Tracks CDP page load, XHR/Fetch/Document network requests (capped at 1.5 s each),
/// and isolated-world 40 ms DOM quiet signals (`__ffDomSettled`) to know when a
/// browser tab has finished rendering after an action or navigation.
public final class CDPSettle {
    public static let requestCapSeconds: Double = 1.5
    public static let frameCapSeconds: Double = 5.0
    public static let maxTrackedRequests: Int = 256
    public static let maxTrackedFrames: Int = 128
    public static let domQuietMs: Int = 40

    private struct State {
        var loadingFrames: [String: Double] = [:]
        var inflightRequests: [String: Double] = [:]
        var domSettledAt: Double = -.infinity
        var lastActivityAt: Double = -.infinity
        var waiters: [(id: UUID, sem: DispatchSemaphore)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let now: () -> Double

    var waiterCount: Int { state.withLock { $0.waiters.count } }
    var loadingFrameCount: Int { state.withLock { $0.loadingFrames.count } }
    var inflightRequestCount: Int { state.withLock { $0.inflightRequests.count } }

    public init(now: @escaping () -> Double = { CFAbsoluteTimeGetCurrent() }) {
        self.now = now
    }

    private static func prune(_ s: inout State, at t: Double) {
        s.loadingFrames = s.loadingFrames.filter { (t - $0.value) < Self.frameCapSeconds }
        s.inflightRequests = s.inflightRequests.filter { (t - $0.value) < Self.requestCapSeconds }
    }

    public func reset() {
        let waiters = state.withLock { s -> [DispatchSemaphore] in
            s.loadingFrames.removeAll()
            s.inflightRequests.removeAll()
            s.domSettledAt = -.infinity
            s.lastActivityAt = -.infinity
            let w = s.waiters.map(\.sem)
            s.waiters.removeAll()
            return w
        }
        for sem in waiters { sem.signal() }
    }

    /// Feed a raw CDP event `(method, params)`.
    public func handleEvent(method: String, params: [String: Any]) {
        let t = now()
        let waiters: [DispatchSemaphore] = state.withLock { s in
            var notify = false
            switch method {
            case "Page.frameStartedLoading":
                if let fid = params["frameId"] as? String, !fid.isEmpty {
                    Self.prune(&s, at: t)
                    if s.loadingFrames.count >= Self.maxTrackedFrames, s.loadingFrames[fid] == nil,
                       let oldest = s.loadingFrames.min(by: { $0.value < $1.value })?.key
                    {
                        s.loadingFrames.removeValue(forKey: oldest)
                    }
                    s.loadingFrames[fid] = t
                    s.lastActivityAt = t
                }
            case "Page.frameStoppedLoading", "Page.frameDetached":
                if let fid = params["frameId"] as? String {
                    s.loadingFrames.removeValue(forKey: fid)
                }
                s.lastActivityAt = t
                notify = true
            case "Page.loadEventFired":
                s.loadingFrames.removeAll()
                s.lastActivityAt = t
                notify = true
            case "Network.requestWillBeSent":
                let reqType = (params["type"] as? String) ?? ""
                if (reqType == "Document" || reqType == "XHR" || reqType == "Fetch"),
                   let reqID = params["requestId"] as? String, !reqID.isEmpty
                {
                    Self.prune(&s, at: t)
                    if s.inflightRequests.count >= Self.maxTrackedRequests, s.inflightRequests[reqID] == nil,
                       let oldest = s.inflightRequests.min(by: { $0.value < $1.value })?.key
                    {
                        s.inflightRequests.removeValue(forKey: oldest)
                    }
                    s.inflightRequests[reqID] = t
                    s.lastActivityAt = t
                }
            case "Network.loadingFinished", "Network.loadingFailed":
                if let reqID = params["requestId"] as? String {
                    s.inflightRequests.removeValue(forKey: reqID)
                }
                s.lastActivityAt = t
                notify = true
            case "Runtime.bindingCalled":
                if (params["name"] as? String) == "__ffDomSettled" {
                    s.domSettledAt = t
                    notify = true
                }
            default:
                break
            }
            if notify {
                let w = s.waiters.map(\.sem)
                s.waiters.removeAll()
                return w
            }
            return []
        }
        for sem in waiters { sem.signal() }
    }

    /// True when no frame is loading (within the 5 s cap) and no tracked request is active within the 1.5 s cap.
    public func isNetworkAndFrameIdle(at timestamp: Double? = nil) -> Bool {
        let t = timestamp ?? now()
        return state.withLock { s in
            Self.prune(&s, at: t)
            return s.loadingFrames.isEmpty && s.inflightRequests.isEmpty
        }
    }

    /// True when frames & network are idle and either `__ffDomSettled` fired after `after`,
    /// or `quietFallback` elapsed since `after` with no active loads.
    public func isSettled(after: Double, at timestamp: Double? = nil, quietFallback: Double = 0.12) -> Bool {
        let t = timestamp ?? now()
        return state.withLock { s in
            Self.prune(&s, at: t)
            if !s.loadingFrames.isEmpty { return false }
            if !s.inflightRequests.isEmpty { return false }
            if s.domSettledAt >= after { return true }
            let sinceRef = max(after, s.lastActivityAt)
            return (t - sinceRef) >= quietFallback
        }
    }

    /// Block the calling worker thread until the page settles or `timeout` expires.
    /// Returns `true` if settled cleanly before the deadline.
    @discardableResult
    public func waitForSettle(after: Double, isNavigation: Bool = false,
                              timeout: TimeInterval? = nil,
                              quietFallback: Double? = nil) -> Bool
    {
        let budget = timeout ?? (isNavigation ? 2.5 : 0.6)
        let quiet = quietFallback ?? (isNavigation ? 0.25 : 0.08)
        let deadline = now() + max(0.01, budget)
        while true {
            let t = now()
            if isSettled(after: after, at: t, quietFallback: quiet) { return true }
            let remaining = deadline - t
            if remaining <= 0 { return false }
            let id = UUID()
            let sem = DispatchSemaphore(value: 0)
            state.withLock { $0.waiters.append((id: id, sem: sem)) }
            let step = min(remaining, 0.04)
            _ = sem.wait(timeout: .now() + step)
            state.withLock { $0.waiters.removeAll { $0.id == id } }
        }
    }
}

/// Full invisible Chrome DevTools Protocol worker bound to a pinned browser tab
/// owned by a verified Chromium process (`ProcessIdentity` + listening port).
public final class CDPWorker {
    public static let isolatedWorldName = "freefall"
    public static let readPageMaxChars = 6_000

    public struct ViewportMetrics: Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var clientWidth: Double
        public var clientHeight: Double
        public init(width: Double, height: Double, clientWidth: Double, clientHeight: Double) {
            self.width = width
            self.height = height
            self.clientWidth = clientWidth
            self.clientHeight = clientHeight
        }
    }

    private struct State {
        var pinnedTargetID: String?
        var pinnedWSURL: URL?
        var isolatedContextID: Int?
        var boundProcess: ProcessIdentity?
        var tableCounter: Int = 0
        var lastViewport: (width: Double, height: Double) = (1280, 800)
        var attached = false
        var needsPageInit = false
        var pageInitializing = false
        var lastPageGeneration: UInt64 = 0
    }

    public let transport: CDPTransport
    public let port: Int
    public let ownerPID: pid_t
    public let clock: SessionClock
    public let settle: CDPSettle

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Injectable verification seams for unit testing.
    public var ownsListeningPort: (_ pid: pid_t, _ port: Int) -> Bool
    public var processIdentityOf: (_ pid: pid_t) -> ProcessIdentity?

    public var pinnedTargetID: String? { state.withLock { $0.pinnedTargetID } }
    public var pinnedWSURL: URL? { state.withLock { $0.pinnedWSURL } }
    public var boundProcess: ProcessIdentity? { state.withLock { $0.boundProcess } }
    public var isolatedContextID: Int? { state.withLock { $0.isolatedContextID } }

    public init(ownerPID: pid_t,
                port: Int = CDPBridge.configuredPort(),
                transport: CDPTransport = URLSessionCDPTransport(),
                clock: SessionClock = SessionClock(),
                settle: CDPSettle = CDPSettle())
    {
        self.ownerPID = ownerPID
        self.port = port
        self.transport = transport
        self.clock = clock
        self.settle = settle
        self.ownsListeningPort = { pid, p in CDPBridge.processOwnsListeningPort(pid: pid, port: p) }
        self.processIdentityOf = { pid in ProcessIdentity.of(pid) }
    }

    deinit {
        transport.setEventHandler(nil)
        transport.setDisconnectHandler(nil)
    }

    // MARK: - Ownership & Tab Lifecycle

    /// Strict verification that `ownerPID` is still the exact same process instance
    /// AND still owns the loopback listening socket on `port`.
    @discardableResult
    public func verifyOwnership() -> Bool {
        guard ownerPID > 0, (1...65535).contains(port) else { return false }
        guard let current = processIdentityOf(ownerPID) else { return false }
        if let bound = state.withLock({ $0.boundProcess }) {
            guard ProcessIdentity.stillBound(bound, current: current) else { return false }
            return ownsListeningPort(ownerPID, port)
        }
        guard ownsListeningPort(ownerPID, port) else { return false }
        guard let confirmed = processIdentityOf(ownerPID),
              ProcessIdentity.stillBound(current, current: confirmed)
        else { return false }
        return state.withLock { s in
            if let existing = s.boundProcess {
                return ProcessIdentity.stillBound(existing, current: confirmed)
            }
            s.boundProcess = confirmed
            return true
        }
    }

    /// List loopback-validated, port-pinned page targets (excluding DevTools).
    public func listPageTargets() -> [CDPTarget] {
        guard verifyOwnership(), let targets = transport.listTargets(port: port, timeout: 0.4) else { return [] }
        return targets.filter { t in
            t.type == "page"
                && !t.url.hasPrefix("devtools://")
                && t.webSocketDebuggerUrl.flatMap { CDPBridge.loopbackWebSocketURL($0, port: port) } != nil
        }
    }

    /// Attach to (and pin) a page target. Keeps existing pinned tab if still open,
    /// otherwise matches `tabHint` (id, URL, or title) or selects the first page tab.
    @discardableResult
    public func attach(tabHint: String? = nil) -> Bool {
        guard verifyOwnership() else { return false }
        let pages = listPageTargets()
        guard !pages.isEmpty else { return false }

        let existingID = state.withLock { $0.pinnedTargetID }
        let chosen: CDPTarget
        if let existingID, let found = pages.first(where: { $0.id == existingID }) {
            chosen = found
        } else if let hint = tabHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty,
                  let matched = pages.first(where: {
                      $0.id == hint
                          || $0.url.localizedCaseInsensitiveContains(hint)
                          || $0.title.localizedCaseInsensitiveContains(hint)
                  })
        {
            chosen = matched
        } else {
            chosen = pages[0]
        }

        guard let wsRaw = chosen.webSocketDebuggerUrl,
              let wsURL = CDPBridge.loopbackWebSocketURL(wsRaw, port: port)
        else { return false }

        let targetChanged = state.withLock { s -> Bool in
            let changed = (s.pinnedTargetID != chosen.id || s.pinnedWSURL != wsURL || !s.attached || s.needsPageInit)
            s.pinnedTargetID = chosen.id
            s.pinnedWSURL = wsURL
            if changed {
                s.isolatedContextID = nil
                s.needsPageInit = true
            }
            s.attached = true
            return changed
        }

        transport.setEventHandler { [weak self] method, params in
            self?.handleEvent(method: method, params: params)
        }
        transport.setDisconnectHandler { [weak self] url in
            self?.handleDisconnect(wsURL: url)
        }

        if targetChanged {
            initializePageDomains(wsURL: wsURL)
            _ = ensureIsolatedWorld(forceRecreate: true)
        }
        return true
    }

    public func detach() {
        transport.setEventHandler(nil)
        transport.setDisconnectHandler(nil)
        state.withLock { s in
            s.attached = false
            s.isolatedContextID = nil
            s.needsPageInit = false
            s.lastPageGeneration = 0
        }
        transport.close()
    }

    func handleDisconnect(wsURL: URL) {
        state.withLock { s in
            if s.pinnedWSURL == wsURL {
                s.isolatedContextID = nil
                s.needsPageInit = true
            }
        }
    }

    private func initializePageDomains(wsURL: URL) {
        let shouldRun = state.withLock { s -> Bool in
            if s.pageInitializing { return false }
            s.pageInitializing = true
            s.isolatedContextID = nil
            return true
        }
        guard shouldRun else { return }
        defer { state.withLock { $0.pageInitializing = false } }

        _ = rawSendPage(wsURL: wsURL, "Page.enable", [:])
        _ = rawSendPage(wsURL: wsURL, "Network.enable", [:])
        _ = rawSendPage(wsURL: wsURL, "Runtime.enable", [:])
        _ = rawSendPage(wsURL: wsURL, "Emulation.setFocusEmulationEnabled", ["enabled": true])
        _ = rawSendPage(wsURL: wsURL, "Runtime.addBinding", [
            "name": "__ffDomSettled",
            "executionContextName": Self.isolatedWorldName,
        ])
        let gen = transport.connectionGeneration(for: wsURL)
        state.withLock { s in
            if s.pinnedWSURL == wsURL {
                s.lastPageGeneration = gen
                s.needsPageInit = false
            }
        }
    }

    func handleEvent(method: String, params: [String: Any]) {
        settle.handleEvent(method: method, params: params)
        switch method {
        case "Page.frameNavigated":
            // Top-level navigation destroys the old isolated world; invalidate so we recreate cleanly.
            if let frame = params["frame"] as? [String: Any], frame["parentId"] == nil {
                state.withLock { $0.isolatedContextID = nil }
            }
        case "Runtime.executionContextDestroyed":
            if let destroyed = params["executionContextId"] as? Int {
                state.withLock { s in
                    if s.isolatedContextID == destroyed { s.isolatedContextID = nil }
                }
            }
        case "Runtime.executionContextsCleared":
            state.withLock { $0.isolatedContextID = nil }
        default:
            break
        }
    }

    // MARK: - Low-level RPC & Isolated World

    @discardableResult
    private func rawSendPage(wsURL: URL, _ method: String, _ params: [String: Any], timeout: TimeInterval = 1.0) -> [String: Any]? {
        transport.send(wsURL: wsURL, method: method, params: params, timeout: timeout)
    }

    @discardableResult
    public func sendPage(_ method: String, _ params: [String: Any], timeout: TimeInterval = 1.0) -> [String: Any]? {
        guard verifyOwnership() else { return nil }
        if state.withLock({ $0.pinnedWSURL }) == nil {
            guard attach() else { return nil }
        }
        guard let wsURL = state.withLock({ $0.pinnedWSURL }) else { return nil }
        let curGen = transport.connectionGeneration(for: wsURL)
        let needsInit = state.withLock { s -> Bool in
            if s.pageInitializing { return false }
            if s.needsPageInit { return true }
            if curGen != 0 && s.lastPageGeneration != 0 && curGen != s.lastPageGeneration {
                s.isolatedContextID = nil
                s.needsPageInit = true
                return true
            }
            return false
        }
        if needsInit {
            initializePageDomains(wsURL: wsURL)
        }
        let res = rawSendPage(wsURL: wsURL, method, params, timeout: timeout)
        let afterGen = transport.connectionGeneration(for: wsURL)
        let reconnectedDuringSend = state.withLock { s -> Bool in
            guard s.pinnedWSURL == wsURL, !s.pageInitializing else { return false }
            if afterGen != 0 && s.lastPageGeneration != 0 && afterGen != s.lastPageGeneration {
                s.isolatedContextID = nil
                s.needsPageInit = true
                return true
            }
            if s.lastPageGeneration == 0 && afterGen != 0 {
                s.lastPageGeneration = afterGen
            }
            return false
        }
        if reconnectedDuringSend {
            initializePageDomains(wsURL: wsURL)
        }
        return res
    }

    @discardableResult
    func sendBrowser(_ method: String, _ params: [String: Any], timeout: TimeInterval = 1.0) -> [String: Any]? {
        guard verifyOwnership() else { return nil }
        let browserWS = transport.browserWebSocketURL(port: port)
        let targetWS = browserWS ?? state.withLock({ $0.pinnedWSURL })
        guard let wsURL = targetWS else { return nil }
        return transport.send(wsURL: wsURL, method: method, params: params, timeout: timeout)
    }

    /// Create (or reuse) the `"freefall"` isolated world on the main frame and install the 40 ms MutationObserver.
    public func ensureIsolatedWorld(forceRecreate: Bool = false) -> Int? {
        if !forceRecreate, let existing = state.withLock({ $0.isolatedContextID }) {
            return existing
        }
        var frameID: String?
        if let tree = sendPage("Page.getFrameTree", [:]),
           let ft = tree["frameTree"] as? [String: Any],
           let frame = ft["frame"] as? [String: Any],
           let fid = frame["id"] as? String, !fid.isEmpty
        {
            frameID = fid
        } else {
            frameID = state.withLock { $0.pinnedTargetID }
        }
        guard let fid = frameID else { return nil }
        guard let res = sendPage("Page.createIsolatedWorld", [
            "frameId": fid,
            "worldName": Self.isolatedWorldName,
            "grantUniveralAccess": false,
        ]), let ctxID = res["executionContextId"] as? Int else {
            return nil
        }
        state.withLock { $0.isolatedContextID = ctxID }
        // Install 40 ms quiet MutationObserver in isolated world.
        _ = evalIsolated(Self.mutationObserverJS, contextID: ctxID)
        return ctxID
    }

    /// Evaluate JavaScript strictly inside the isolated world (`contextId`), returning the decoded `result.value`.
    /// Fails closed (`nil`) if the isolated world cannot be created — NEVER evaluates in the webpage's main world.
    public func evalIsolated(_ expression: String, contextID: Int? = nil, timeout: TimeInterval = 1.5) -> Any? {
        guard let ctx = contextID ?? ensureIsolatedWorld() else { return nil }
        var params: [String: Any] = [
            "expression": expression,
            "contextId": ctx,
            "returnByValue": true,
            "awaitPromise": false,
        ]
        guard let res = sendPage("Runtime.evaluate", params, timeout: timeout) else { return nil }
        if res["exceptionDetails"] != nil {
            // If context went stale, retry once with a fresh isolated world.
            if contextID == nil, let fresh = ensureIsolatedWorld(forceRecreate: true) {
                params["contextId"] = fresh
                if let retry = sendPage("Runtime.evaluate", params, timeout: timeout),
                   retry["exceptionDetails"] == nil,
                   let obj = retry["result"] as? [String: Any]
                {
                    return obj["value"]
                }
            }
            return nil
        }
        guard let obj = res["result"] as? [String: Any] else { return nil }
        return obj["value"]
    }

    // MARK: - Viewport & Screenshot Helpers

    public func viewportMetrics() -> ViewportMetrics? {
        guard let dict = evalIsolated(Self.viewportMetricsJS) as? [String: Any] else { return nil }
        let w = (dict["innerWidth"] as? NSNumber)?.doubleValue ?? 0
        let h = (dict["innerHeight"] as? NSNumber)?.doubleValue ?? 0
        let cw = (dict["clientWidth"] as? NSNumber)?.doubleValue ?? w
        let ch = (dict["clientHeight"] as? NSNumber)?.doubleValue ?? h
        if cw > 0 && ch > 0 {
            state.withLock { $0.lastViewport = (cw, ch) }
        }
        return ViewportMetrics(width: w, height: h, clientWidth: cw, clientHeight: ch)
    }

    public func setFocusEmulation(_ enabled: Bool) {
        _ = sendPage("Emulation.setFocusEmulationEnabled", ["enabled": enabled])
    }

    public func setDeviceMetricsOverride(width: Int = 1280, height: Int = 800) {
        _ = sendPage("Emulation.setDeviceMetricsOverride", [
            "width": width,
            "height": height,
            "deviceScaleFactor": 1,
            "mobile": false,
        ])
        state.withLock { $0.lastViewport = (Double(width), Double(height)) }
    }

    public func captureScreenshot(quality: Int = 60, cssWidth: Double, cssHeight: Double, scale: Double) -> Data? {
        let params: [String: Any] = [
            "format": "jpeg",
            "quality": max(1, min(100, quality)),
            "fromSurface": true,
            "clip": [
                "x": 0,
                "y": 0,
                "width": cssWidth,
                "height": cssHeight,
                "scale": scale,
            ],
        ]
        guard let res = sendPage("Page.captureScreenshot", params, timeout: 2.0),
              let b64 = res["data"] as? String,
              let data = Data(base64Encoded: b64)
        else { return nil }
        return data
    }

    // MARK: - DOM #N Extraction (`ax.elements`)

    /// Extract visible, non-sensitive interactive elements from the pinned tab, storing WeakRefs
    /// inside the isolated world keyed by a unique `tableID`.
    public func extractElements(mapping: Mapping?, limit: Int = ElementOrdering.defaultLimit)
        -> (entries: [ElementEntry<ElementRef>], truncated: Bool)
    {
        guard verifyOwnership() else { return ([], false) }
        if state.withLock({ $0.pinnedTargetID }) == nil {
            guard attach() else { return ([], false) }
        }
        guard let targetID = state.withLock({ $0.pinnedTargetID }) else { return ([], false) }
        let tableID = state.withLock { s -> String in
            s.tableCounter += 1
            return "cdp_t\(s.tableCounter)"
        }
        let maxCollect = max(limit * 2, 240)
        let js = Self.extractElementsJS(tableID: tableID, limit: maxCollect)
        guard let raw = evalIsolated(js) as? [String: Any],
              let items = raw["elements"] as? [[String: Any]]
        else { return ([], false) }

        let jsTruncated = (raw["truncated"] as? Bool) ?? false
        let pid = ownerPID
        var collected: [ElementEntry<ElementRef>] = []
        collected.reserveCapacity(items.count)

        for item in items {
            guard let domIdx = (item["domIndex"] as? NSNumber)?.intValue,
                  let role = item["role"] as? String, !role.isEmpty,
                  let rx = (item["x"] as? NSNumber)?.doubleValue,
                  let ry = (item["y"] as? NSNumber)?.doubleValue,
                  let rw = (item["w"] as? NSNumber)?.doubleValue,
                  let rh = (item["h"] as? NSNumber)?.doubleValue,
                  rw > 0, rh > 0
            else { continue }

            let title = (item["title"] as? String)?.nilIfEmpty
            let label = (item["label"] as? String)?.nilIfEmpty
            let placeholder = (item["placeholder"] as? String)?.nilIfEmpty
            let elemID = (item["id"] as? String)?.nilIfEmpty
            let value = (item["value"] as? String)?.nilIfEmpty
            let enabled = (item["enabled"] as? Bool) ?? true
            let actionable = (item["actionable"] as? Bool) ?? true
            let help = (item["help"] as? String)?.nilIfEmpty
            let ancestor = (item["ancestor"] as? String)?.nilIfEmpty
            let dialog = (item["dialog"] as? String)?.nilIfEmpty

            let shotX: Int
            let shotY: Int
            let shotW: Int
            let shotH: Int
            if let m = mapping {
                let topLeft = m.toShot(rx, ry)
                let botRight = m.toShot(rx + rw, ry + rh)
                if let tl = topLeft, let br = botRight {
                    shotX = tl.x
                    shotY = tl.y
                    shotW = max(1, br.x - tl.x)
                    shotH = max(1, br.y - tl.y)
                } else {
                    let sx = Double(m.shotW) / max(1.0, m.display.widthPt)
                    let sy = Double(m.shotH) / max(1.0, m.display.heightPt)
                    shotX = Int((rx * sx).rounded())
                    shotY = Int((ry * sy).rounded())
                    shotW = max(1, Int((rw * sx).rounded()))
                    shotH = max(1, Int((rh * sy).rounded()))
                }
            } else {
                shotX = Int(rx.rounded())
                shotY = Int(ry.rounded())
                shotW = max(1, Int(rw.rounded()))
                shotH = max(1, Int(rh.rounded()))
            }

            let info = AXElementInfo(
                role: role,
                title: title,
                label: label,
                placeholder: placeholder,
                id: elemID,
                value: value,
                x: shotX, y: shotY, w: shotW, h: shotH,
                enabled: enabled ? nil : false,
                help: help,
                ancestor: ancestor,
                dialog: dialog
            )
            let snapName = [title ?? "", label ?? "", placeholder ?? "", elemID ?? ""].joined(separator: "\u{1F}")
            let snap = ElementSnapshot(role: role, name: snapName, frame: [rx, ry, rw, rh], enabled: enabled, pid: pid)
            let ref = ElementRef.cdp(targetID: targetID, tableID: tableID, n: domIdx)
            collected.append(ElementEntry(info: info, actionable: actionable, snapshot: snap, ref: ref))
        }

        let (numbered, cut) = ElementOrdering.numbered(collected, limit: limit)
        return (numbered, cut || jsTruncated)
    }

    // MARK: - `read_page` Structured Markdown & ARIA Grid Reader

    public func readPage(scope: String = "all") -> ExecOutcome {
        let t = clock.now()
        guard verifyOwnership() else {
            return ExecOutcome(ok: false, error: "no_target_app", via: "none")
        }
        if state.withLock({ $0.pinnedWSURL }) == nil {
            guard attach() else {
                return ExecOutcome(ok: false, error: "no_target_app", via: "none")
            }
        }
        let normalizedScope = ["all", "tables", "text"].contains(scope) ? scope : "all"
        let js = Self.readPageJS(scope: normalizedScope, maxChars: Self.readPageMaxChars)
        guard let raw = evalIsolated(js, timeout: 2.0) as? String else {
            return ExecOutcome(ok: false, error: "cdp_read_failed", via: "cdp-read", postedAt: t)
        }
        let capped = raw.count > Self.readPageMaxChars
            ? String(raw.prefix(Self.readPageMaxChars - 1)) + "…"
            : raw
        return ExecOutcome(ok: true, via: "cdp-read", postedAt: t, observed: [
            "scope": normalizedScope,
            "content": capped,
        ])
    }

    // MARK: - `ax_focus` Reader

    /// Read the currently focused DOM element without ever reading sensitive/password values.
    public func readFocus() -> (role: String, title: String, context: String)? {
        guard verifyOwnership(), state.withLock({ $0.pinnedWSURL }) != nil else { return nil }
        guard let dict = evalIsolated(Self.readFocusJS) as? [String: Any],
              let role = dict["role"] as? String, !role.isEmpty
        else { return nil }
        let title = (dict["title"] as? String) ?? ""
        let context = (dict["context"] as? String) ?? ""
        return (role: role, title: title, context: context)
    }

    // MARK: - Invisible Navigation & Tab Routing + Direct Viewport Input

    /// Open an `http://` or `https://` URL directly inside the pinned tab via `Page.navigate`.
    public func openURL(_ url: URL) -> ExecOutcome {
        let t = clock.now()
        guard let validated = (try? OpenTarget.linkURL(url.absoluteString)) ?? nil,
              let scheme = validated.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return ExecOutcome(ok: false, error: "off_target_app", via: "none")
        }
        guard verifyOwnership() else {
            return ExecOutcome(ok: false, error: "no_target_app", via: "none")
        }
        if state.withLock({ $0.pinnedWSURL }) == nil {
            guard attach() else { return ExecOutcome(ok: false, error: "no_target_app", via: "none") }
        }
        guard sendPage("Page.navigate", ["url": validated.absoluteString], timeout: 2.0) != nil else {
            return ExecOutcome(ok: false, error: "cdp_navigate_failed", via: "cdp-key", postedAt: t)
        }
        state.withLock { $0.isolatedContextID = nil }
        return ExecOutcome(ok: true, via: "cdp-key", postedAt: t, observed: ["open": "url"])
    }

    /// Execute direct viewport input, invisible tab/navigation shortcuts, or `read_page`.
    public func execute(_ cmd: Command, mapping: Mapping?, held: HeldState = HeldState()) -> ExecOutcome? {
        if case .readPage(let scope) = cmd {
            return readPage(scope: scope)
        }
        guard verifyOwnership() else { return nil }
        if state.withLock({ $0.pinnedWSURL }) == nil {
            guard attach() else { return nil }
        }
        let t = clock.now()
        let mods = CDPBridge.cdpModifiers(held.modifiers)

        func toViewport(_ x: Int, _ y: Int) -> CGPoint? {
            if let m = mapping {
                let g = m.toGlobal(Double(x), Double(y))
                return CGPoint(x: g.x - m.display.x, y: g.y - m.display.y)
            }
            return CGPoint(x: Double(x), y: Double(y))
        }

        switch cmd {
        case .open(let target):
            guard let url = try? OpenTarget.linkURL(target),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else { return nil }
            return openURL(url)

        case .press(let keys):
            if let navOutcome = executeNavigationShortcut(keys: keys, held: held, at: t) {
                return navOutcome
            }
            let extraMods = keys.filter(Keys.isModifier)
            let mains = keys.filter { !Keys.isModifier($0) }
            guard !mains.isEmpty else { return nil }
            let allMods = CDPBridge.cdpModifiers(held.modifiers + extraMods)
            let shifted = (allMods & 8) != 0
            var specs: [CDPBridge.KeySpec] = []
            specs.reserveCapacity(mains.count)
            for k in mains {
                guard let spec = CDPBridge.cdpKeySpec(k, shifted: shifted) else { return nil }
                specs.append(spec)
            }
            for spec in specs {
                var down: [String: Any] = [
                    "type": spec.text != nil ? "keyDown" : "rawKeyDown",
                    "key": spec.key,
                    "code": spec.code,
                    "windowsVirtualKeyCode": spec.vk,
                    "nativeVirtualKeyCode": spec.vk,
                    "modifiers": allMods,
                ]
                if let text = spec.text, (allMods & 7) == 0 {
                    down["text"] = text
                    down["unmodifiedText"] = spec.unmodifiedText ?? text
                }
                guard sendPage("Input.dispatchKeyEvent", down) != nil else {
                    return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-key", postedAt: t)
                }
                let up: [String: Any] = [
                    "type": "keyUp",
                    "key": spec.key,
                    "code": spec.code,
                    "windowsVirtualKeyCode": spec.vk,
                    "nativeVirtualKeyCode": spec.vk,
                    "modifiers": allMods,
                ]
                guard sendPage("Input.dispatchKeyEvent", up) != nil else {
                    return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-key", postedAt: t)
                }
            }
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t)

        case .type(let text):
            guard !text.isEmpty else { return nil }
            guard sendPage("Input.insertText", ["text": text]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-text", postedAt: t)
            }
            return ExecOutcome(ok: true, via: "cdp-text", postedAt: t)

        case .move(let x, let y):
            guard let vp = toViewport(x, y) else { return nil }
            let buttons = held.button.map(CDPBridge.cdpButtonMask) ?? 0
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mouseMoved", "x": vp.x, "y": vp.y, "modifiers": mods, "buttons": buttons,
            ]) != nil else { return nil }
            return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: vp)

        case .click(let x, let y, let button, let count):
            guard let vp = toViewport(x, y) else { return nil }
            return dispatchMouseClick(at: vp, button: button, count: count, mods: mods, t: t)

        case .double(let x, let y):
            guard let vp = toViewport(x, y) else { return nil }
            return dispatchMouseClick(at: vp, button: .left, count: 2, mods: mods, t: t)

        case .drag(let x1, let y1, let x2, let y2):
            guard let vp1 = toViewport(x1, y1), let vp2 = toViewport(x2, y2) else { return nil }
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mouseMoved", "x": vp1.x, "y": vp1.y, "modifiers": mods, "buttons": 0,
            ]) != nil else { return nil }
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mousePressed", "x": vp1.x, "y": vp1.y, "button": "left", "buttons": 1, "clickCount": 1, "modifiers": mods,
            ]) != nil else { return nil }
            let steps = 8
            var lastPos = vp1
            for i in 1...steps {
                let frac = Double(i) / Double(steps)
                let x = vp1.x + (vp2.x - vp1.x) * frac
                let y = vp1.y + (vp2.y - vp1.y) * frac
                guard sendPage("Input.dispatchMouseEvent", [
                    "type": "mouseMoved", "x": x, "y": y, "button": "left", "buttons": 1, "modifiers": mods,
                ]) != nil else {
                    _ = sendPage("Input.dispatchMouseEvent", [
                        "type": "mouseReleased", "x": lastPos.x, "y": lastPos.y, "button": "left", "buttons": 0, "clickCount": 1, "modifiers": mods,
                    ])
                    return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: vp1)
                }
                lastPos = CGPoint(x: x, y: y)
            }
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mouseReleased", "x": vp2.x, "y": vp2.y, "button": "left", "buttons": 0, "clickCount": 1, "modifiers": mods,
            ]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: vp1)
            }
            return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: vp1)

        case .scroll(let x, let y, let dx, let dy):
            guard let vp = toViewport(x, y) else { return nil }
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mouseWheel", "x": vp.x, "y": vp.y, "deltaX": Double(dx), "deltaY": Double(dy), "modifiers": mods,
            ]) != nil else { return nil }
            return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: vp)

        default:
            return nil
        }
    }

    private func dispatchMouseClick(at vp: CGPoint, button: MouseButton, count: Int, mods: Int, t: Double) -> ExecOutcome {
        guard sendPage("Input.dispatchMouseEvent", [
            "type": "mouseMoved", "x": vp.x, "y": vp.y, "modifiers": mods, "buttons": 0,
        ]) != nil else {
            return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: vp)
        }
        let btn = CDPBridge.cdpButton(button)
        let mask = CDPBridge.cdpButtonMask(button)
        for n in 1...max(1, count) {
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mousePressed", "x": vp.x, "y": vp.y,
                "button": btn, "buttons": mask, "clickCount": n, "modifiers": mods,
            ]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: vp)
            }
            guard sendPage("Input.dispatchMouseEvent", [
                "type": "mouseReleased", "x": vp.x, "y": vp.y,
                "button": btn, "buttons": 0, "clickCount": n, "modifiers": mods,
            ]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: vp)
            }
        }
        return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: vp)
    }

    private func executeNavigationShortcut(keys: [String], held: HeldState, at t: Double) -> ExecOutcome? {
        let all = Set(keys + held.modifiers)
        let hasCmd = all.contains("cmd") || all.contains("rightcmd")
        let hasCtrl = all.contains("control") || all.contains("rightcontrol")
        let hasShift = all.contains("shift") || all.contains("rightshift")
        let mains = keys.filter { !Keys.isModifier($0) }
        guard mains.count == 1, let main = mains.first else { return nil }

        // cmd+t -> Target.createTarget
        if hasCmd && !hasCtrl && !hasShift && main == "t" {
            guard let res = sendBrowser("Target.createTarget", ["url": "about:blank"]),
                  let newID = res["targetId"] as? String, !newID.isEmpty
            else {
                return ExecOutcome(ok: false, error: "cdp_tab_failed", via: "cdp-key", postedAt: t)
            }
            state.withLock { s in
                s.pinnedTargetID = newID
                s.pinnedWSURL = nil
                s.isolatedContextID = nil
                s.attached = false
            }
            _ = attach(tabHint: newID)
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t, observed: ["tab": "created"])
        }

        // cmd+w -> Target.closeTarget
        if hasCmd && !hasCtrl && !hasShift && main == "w" {
            guard let currentID = state.withLock({ $0.pinnedTargetID }) else {
                return ExecOutcome(ok: false, error: "no_target_app", via: "none")
            }
            guard sendBrowser("Target.closeTarget", ["targetId": currentID]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_tab_failed", via: "cdp-key", postedAt: t)
            }
            state.withLock { s in
                s.pinnedTargetID = nil
                s.pinnedWSURL = nil
                s.isolatedContextID = nil
                s.attached = false
            }
            _ = attach()
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t, observed: ["tab": "closed"])
        }

        // ctrl+tab / ctrl+shift+tab -> cycle pinned tab + Target.activateTarget
        if hasCtrl && !hasCmd && main == "tab" {
            let pages = listPageTargets()
            guard !pages.isEmpty else {
                return ExecOutcome(ok: false, error: "no_target_app", via: "none")
            }
            let currentID = state.withLock { $0.pinnedTargetID }
            let idx = pages.firstIndex(where: { $0.id == currentID }) ?? 0
            let nextIdx = hasShift ? (idx - 1 + pages.count) % pages.count : (idx + 1) % pages.count
            let next = pages[nextIdx]
            guard sendBrowser("Target.activateTarget", ["targetId": next.id]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_tab_failed", via: "cdp-key", postedAt: t)
            }
            state.withLock { s in
                s.pinnedTargetID = next.id
                s.pinnedWSURL = next.webSocketDebuggerUrl.flatMap { CDPBridge.loopbackWebSocketURL($0, port: port) }
                s.isolatedContextID = nil
                s.attached = false
            }
            _ = attach(tabHint: next.id)
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t, observed: ["tab": next.id])
        }

        // cmd+r -> Page.reload
        if hasCmd && !hasCtrl && main == "r" {
            guard sendPage("Page.reload", ["ignoreCache": hasShift]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_reload_failed", via: "cdp-key", postedAt: t)
            }
            state.withLock { $0.isolatedContextID = nil }
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t, observed: ["nav": "reload"])
        }

        // cmd+[ / cmd+] -> history back / forward
        if hasCmd && !hasCtrl && !hasShift && (main == "[" || main == "]") {
            let delta = (main == "[") ? -1 : 1
            guard let hist = sendPage("Page.getNavigationHistory", [:]),
                  let cur = (hist["currentIndex"] as? NSNumber)?.intValue,
                  let entries = hist["entries"] as? [[String: Any]]
            else {
                return ExecOutcome(ok: false, error: "cdp_history_failed", via: "cdp-key", postedAt: t)
            }
            let targetIdx = cur + delta
            guard targetIdx >= 0, targetIdx < entries.count,
                  let entryID = (entries[targetIdx]["id"] as? NSNumber)?.intValue
            else {
                return ExecOutcome(ok: true, via: "noop", postedAt: t, observed: ["nav": "boundary"])
            }
            guard sendPage("Page.navigateToHistoryEntry", ["entryId": entryID]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_history_failed", via: "cdp-key", postedAt: t)
            }
            state.withLock { $0.isolatedContextID = nil }
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t, observed: ["nav": delta < 0 ? "back" : "forward"])
        }

        return nil
    }

    // MARK: - Element Execution (`press #N`, `type #N`, `focus #N`, `point #N`, `draw #N`)

    public func executeElement(_ cmd: Command,
                               targetID: String,
                               tableID: String,
                               n: Int,
                               expected: ElementSnapshot,
                               mapping: Mapping?,
                               axOnly: Bool = false,
                               mode: InputMode = .background) -> ExecOutcome
    {
        func fail(_ why: String, _ detail: String? = nil) -> ExecOutcome {
            ExecOutcome(ok: false, error: why, via: "none", observed: detail.map { ["detail": $0] } ?? [:])
        }
        if mode == .guide && !cmd.isGuideSafe { return fail(Executor.guideRefusal) }
        guard verifyOwnership() else { return fail("no_target_app") }
        guard state.withLock({ $0.pinnedTargetID }) == targetID else {
            return fail("stale_target", "pinned tab changed")
        }
        guard expected.pid == ownerPID else { return fail("off_target_element") }

        let live = inspectElement(tableID: tableID, n: n)
        guard let live else {
            return fail("stale_target", "element gone")
        }
        if live.isSecure {
            return fail("off_target_element", "secure password field")
        }
        if let why = ElementCheck.changed(expected, live.snapshot) {
            return fail("stale_target", why)
        }

        let center = live.snapshot.center.map { CGPoint(x: $0.x, y: $0.y) }
        let t = clock.now()

        if cmd.isShow {
            var out = ExecOutcome(ok: true, via: "overlay", postedAt: t, observed: ["role": live.snapshot.role], cursor: center)
            if live.snapshot.frame.count == 4 {
                out.area = CGRect(x: live.snapshot.frame[0], y: live.snapshot.frame[1],
                                  width: live.snapshot.frame[2], height: live.snapshot.frame[3])
            }
            return out
        }

        if case .focusElement = cmd {} else if !live.snapshot.enabled {
            return fail("element_disabled")
        }

        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: t, observed: ["role": live.snapshot.role], cursor: center)
        }

        switch cmd {
        case .focusElement:
            if focusElementDOM(tableID: tableID, n: n) {
                return ExecOutcome(ok: true, via: "cdp-focus", postedAt: t, observed: ["role": live.snapshot.role], cursor: center)
            }
            if axOnly { return Executor.axFocusFailed }
            guard let c = center else { return fail("stale_target", "no center") }
            return dispatchMouseClick(at: c, button: .left, count: 1, mods: 0, t: t)

        case .pressElement:
            if live.isEditable {
                if focusElementDOM(tableID: tableID, n: n) {
                    return ExecOutcome(ok: true, via: "cdp-focus", postedAt: t, observed: ["role": live.snapshot.role], cursor: center)
                }
                if axOnly { return Executor.axFocusFailed }
            }
            if axOnly {
                guard focusElementDOM(tableID: tableID, n: n) else { return Executor.axFocusFailed }
                if clickElementDOM(tableID: tableID, n: n) {
                    return ExecOutcome(ok: true, via: "cdp-focus", postedAt: t, observed: ["role": live.snapshot.role], cursor: center)
                }
                return Executor.axFocusFailed
            }
            guard let c = center else { return fail("stale_target", "no center") }
            return dispatchMouseClick(at: c, button: .left, count: 1, mods: 0, t: t)

        case .typeElement(_, let text):
            var focused = focusElementDOM(tableID: tableID, n: n)
            if !focused {
                if axOnly { return Executor.axFocusFailed }
                if let c = center {
                    let clickOut = dispatchMouseClick(at: c, button: .left, count: 1, mods: 0, t: t)
                    guard clickOut.ok else { return clickOut }
                    focused = focusElementDOM(tableID: tableID, n: n)
                }
            }
            if axOnly && !focused { return Executor.axFocusFailed }
            guard sendPage("Input.insertText", ["text": text]) != nil else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-text", postedAt: t, cursor: center)
            }
            return ExecOutcome(ok: true, via: "cdp-text", postedAt: t, observed: ["role": live.snapshot.role], cursor: center)

        default:
            return fail("bad_command: not an element command")
        }
    }

    private struct LiveElementInfo {
        let snapshot: ElementSnapshot
        let isEditable: Bool
        let isSecure: Bool
    }

    private func inspectElement(tableID: String, n: Int) -> LiveElementInfo? {
        let js = Self.inspectElementJS(tableID: tableID, n: n)
        guard let dict = evalIsolated(js) as? [String: Any],
              (dict["found"] as? Bool) == true
        else { return nil }
        let isSecure = (dict["secure"] as? Bool) ?? false
        guard let role = dict["role"] as? String, !role.isEmpty,
              let x = (dict["x"] as? NSNumber)?.doubleValue,
              let y = (dict["y"] as? NSNumber)?.doubleValue,
              let w = (dict["w"] as? NSNumber)?.doubleValue,
              let h = (dict["h"] as? NSNumber)?.doubleValue
        else { return nil }
        let name = (dict["name"] as? String) ?? ""
        let enabled = (dict["enabled"] as? Bool) ?? true
        let editable = (dict["editable"] as? Bool) ?? false
        let snap = ElementSnapshot(role: role, name: name, frame: [x, y, w, h], enabled: enabled, pid: ownerPID)
        return LiveElementInfo(snapshot: snap, isEditable: editable, isSecure: isSecure)
    }

    private func focusElementDOM(tableID: String, n: Int) -> Bool {
        let js = Self.focusElementJS(tableID: tableID, n: n)
        guard let dict = evalIsolated(js) as? [String: Any] else { return false }
        return (dict["focused"] as? Bool) == true
    }

    private func clickElementDOM(tableID: String, n: Int) -> Bool {
        let js = Self.clickElementJS(tableID: tableID, n: n)
        guard let dict = evalIsolated(js) as? [String: Any] else { return false }
        return (dict["clicked"] as? Bool) == true
    }

    /// True if `cmd` is a navigation/tab-switching command that benefits from longer settle.
    public static func isNavigationCommand(_ cmd: Command) -> Bool {
        switch cmd {
        case .open: return true
        case .press(let keys):
            let s = Set(keys)
            let hasCmd = s.contains("cmd") || s.contains("rightcmd")
            let hasCtrl = s.contains("control") || s.contains("rightcontrol")
            if hasCmd && (s.contains("t") || s.contains("w") || s.contains("r") || s.contains("[") || s.contains("]")) {
                return true
            }
            if hasCtrl && s.contains("tab") { return true }
            return false
        default:
            return false
        }
    }

    // MARK: - Isolated-World JavaScript Payloads

    static let mutationObserverJS = """
    (() => {
      if (globalThis.__ffObserverInstalled) return true;
      globalThis.__ffObserverInstalled = true;
      let timer = null;
      const fire = () => {
        timer = null;
        try { if (typeof globalThis.__ffDomSettled === 'function') globalThis.__ffDomSettled('1'); } catch (_) {}
      };
      const obs = new MutationObserver(() => {
        if (timer) clearTimeout(timer);
        timer = setTimeout(fire, \(CDPSettle.domQuietMs));
      });
      const root = document.documentElement || document;
      if (root) obs.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
      return true;
    })()
    """

    static let viewportMetricsJS = """
    (() => {
      const doc = document.documentElement;
      return {
        innerWidth: Number(window.innerWidth || 0),
        innerHeight: Number(window.innerHeight || 0),
        clientWidth: Number((doc && doc.clientWidth) || window.innerWidth || 0),
        clientHeight: Number((doc && doc.clientHeight) || window.innerHeight || 0)
      };
    })()
    """

    /// Shared JS security + visibility helpers embedded in DOM queries.
    private static let sharedHelpersJS = """
    const isPasswordLike = (el) => {
      if (!el || el.nodeType !== 1) return false;
      const tag = (el.tagName || '').toLowerCase();
      if (tag === 'input' && ((el.getAttribute('type') || '').toLowerCase() === 'password' || el.type === 'password')) return true;
      const ac = (el.getAttribute('autocomplete') || '').toLowerCase().split(/\\s+/);
      if (ac.includes('current-password') || ac.includes('new-password')) return true;
      try {
        const cs = getComputedStyle(el);
        const wts = (cs && (cs.webkitTextSecurity || cs.getPropertyValue('-webkit-text-security'))) || 'none';
        if (wts && wts !== 'none') return true;
      } catch (_) {}
      return false;
    };
    const isSensitiveValueField = (el) => {
      if (isPasswordLike(el)) return true;
      const ac = (el.getAttribute('autocomplete') || '').toLowerCase().split(/\\s+/);
      return ac.includes('cc-number') || ac.includes('cc-csc') || ac.includes('one-time-code');
    };
    const isHiddenTrap = (el) => {
      if (!el || el.nodeType !== 1) return true;
      if (el.hidden || el.getAttribute('aria-hidden') === 'true') return true;
      try {
        const cs = getComputedStyle(el);
        if (!cs || cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') return true;
        if (parseFloat(cs.opacity || '1') === 0) return true;
        const fs = parseFloat(cs.fontSize || '12');
        if (!isNaN(fs) && fs < 4) return true;
      } catch (_) {}
      const r = el.getBoundingClientRect();
      if (!r || r.width <= 0 || r.height <= 0) return true;
      return false;
    };
    const hasHiddenAncestor = (el) => {
      let cur = el.parentElement;
      while (cur) {
        if (cur.hidden || cur.getAttribute('aria-hidden') === 'true') return true;
        try {
          const cs = getComputedStyle(cur);
          if (cs) {
            if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') return true;
            if (parseFloat(cs.opacity || '1') === 0) return true;
            const ov = cs.overflow || '';
            const ovx = cs.overflowX || '';
            const ovy = cs.overflowY || '';
            if (ov === 'hidden' || ov === 'clip' || ovx === 'hidden' || ovx === 'clip' || ovy === 'hidden' || ovy === 'clip') {
              const cr = cur.getBoundingClientRect();
              if (!cr || cr.width <= 0 || cr.height <= 0) return true;
            }
          }
        } catch (_) {}
        cur = cur.parentElement;
      }
      return false;
    };
    const cleanText = (el) => {
      if (!el || isPasswordLike(el) || isHiddenTrap(el)) return '';
      let out = '';
      for (const ch of el.childNodes) {
        if (ch.nodeType === 3) {
          out += ch.nodeValue || '';
        } else if (ch.nodeType === 1) {
          if (isPasswordLike(ch) || isHiddenTrap(ch)) continue;
          const tag = (ch.tagName || '').toLowerCase();
          if (tag === 'script' || tag === 'style' || tag === 'noscript') continue;
          if (tag === 'input' || tag === 'textarea' || tag === 'select') {
            if (!isSensitiveValueField(ch) && ch.value) out += ' ' + String(ch.value);
            continue;
          }
          if (ch.isContentEditable && isSensitiveValueField(ch)) continue;
          out += ' ' + cleanText(ch);
        }
      }
      return out.replace(/\\s+/g, ' ').trim();
    };
    const dialogContext = (el) => {
      let cur = el;
      while (cur && cur.nodeType === 1) {
        const tag = (cur.tagName || '').toLowerCase();
        const role = (cur.getAttribute('role') || '').toLowerCase();
        const modal = cur.getAttribute('aria-modal') === 'true';
        if ((tag === 'dialog' && cur.hasAttribute('open')) || role === 'dialog' || role === 'alertdialog' || modal) {
          if (isHiddenTrap(cur) || hasHiddenAncestor(cur)) return '';
          const parts = [];
          const labelled = cur.getAttribute('aria-labelledby');
          if (labelled) {
            for (const refId of labelled.trim().split(/\\s+/)) {
              const ref = document.getElementById(refId);
              if (ref && !isPasswordLike(ref)) {
                const rt = cleanText(ref);
                if (rt) parts.push(rt);
              }
            }
          }
          const al = cur.getAttribute('aria-label');
          if (al) parts.push(al.trim());
          const h = cur.querySelector('h1,h2,h3,[role="heading"]');
          if (h && !isPasswordLike(h)) {
            const ht = cleanText(h);
            if (ht) parts.push(ht);
          }
          const body = cleanText(cur).slice(0, 160);
          if (body && parts.length === 0) parts.push(body);
          return parts.filter(Boolean).join(': ').slice(0, 180);
        }
        cur = cur.parentElement;
      }
      return '';
    };
    const mapRole = (el) => {
      const ar = (el.getAttribute('role') || '').toLowerCase();
      if (ar === 'button') return 'AXButton';
      if (ar === 'link') return 'AXLink';
      if (ar === 'textbox' || ar === 'searchbox') return 'AXTextField';
      if (ar === 'combobox') return 'AXComboBox';
      if (ar === 'checkbox') return 'AXCheckBox';
      if (ar === 'radio') return 'AXRadioButton';
      if (ar === 'switch') return 'AXSwitch';
      if (ar === 'tab') return 'AXTab';
      if (ar === 'menuitem') return 'AXMenuItem';
      if (ar === 'slider') return 'AXSlider';
      const tag = (el.tagName || '').toLowerCase();
      if (tag === 'button') return 'AXButton';
      if (tag === 'a') return 'AXLink';
      if (tag === 'textarea') return 'AXTextArea';
      if (tag === 'select') return 'AXPopUpButton';
      if (tag === 'input') {
        const tp = (el.getAttribute('type') || 'text').toLowerCase();
        if (tp === 'submit' || tp === 'button' || tp === 'reset') return 'AXButton';
        if (tp === 'checkbox') return 'AXCheckBox';
        if (tp === 'radio') return 'AXRadioButton';
        if (tp === 'range') return 'AXSlider';
        return 'AXTextField';
      }
      if (el.isContentEditable) return 'AXTextArea';
      return 'AXGroup';
    };
    const accessibleMeta = (el) => {
      const label = (el.getAttribute('aria-label') || '').trim();
      const placeholder = (el.getAttribute('placeholder') || '').trim();
      const id = (el.id || '').trim();
      const help = (el.getAttribute('title') || '').trim();
      const tag = (el.tagName || '').toLowerCase();
      const isValueControl = isSensitiveValueField(el) || tag === 'textarea' || tag === 'select' || Boolean(el.isContentEditable);
      let title = '';
      if (tag === 'input' && !isSensitiveValueField(el)) {
        const tp = (el.getAttribute('type') || 'text').toLowerCase();
        if (tp === 'submit' || tp === 'button' || tp === 'reset') title = (el.value || '').trim();
      }
      if (!title && !isValueControl) {
        const txt = cleanText(el);
        if (txt && txt.length <= 120) title = txt;
      }
      if (!title && id) {
        const lbl = document.querySelector(`label[for="${CSS.escape(id)}"]`);
        if (lbl && !hasHiddenAncestor(lbl)) title = cleanText(lbl);
      }
      return { title: title.slice(0, 120), label: label.slice(0, 120), placeholder: placeholder.slice(0, 120), id: id.slice(0, 80), help: help.slice(0, 120) };
    };
    """

    static func jsStringLiteral(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    static func extractElementsJS(tableID: String, limit: Int) -> String {
        """
        (() => {
          \(sharedHelpersJS)
          const tableId = \(jsStringLiteral(tableID));
          const maxItems = \(max(1, limit));
          globalThis.__ffTables = globalThis.__ffTables || new Map();
          while (globalThis.__ffTables.size >= 8) {
            const oldest = globalThis.__ffTables.keys().next().value;
            globalThis.__ffTables.delete(oldest);
          }
          const refMap = new Map();
          globalThis.__ffTables.set(tableId, refMap);
          const selector = 'a[href],button,input,textarea,select,[contenteditable="true"],[contenteditable=""],[role="button"],[role="link"],[role="textbox"],[role="searchbox"],[role="combobox"],[role="checkbox"],[role="radio"],[role="switch"],[role="tab"],[role="menuitem"],[role="option"],[role="slider"],[tabindex]';
          const nodes = Array.from(document.querySelectorAll(selector));
          const vw = window.innerWidth || 1280;
          const vh = window.innerHeight || 800;
          const out = [];
          let truncated = false;
          let domIndex = 0;
          for (const el of nodes) {
            if (isPasswordLike(el) || isHiddenTrap(el) || hasHiddenAncestor(el)) continue;
            const r = el.getBoundingClientRect();
            if (r.right < 0 || r.bottom < 0 || r.left > vw || r.top > vh) continue;
            if (out.length >= maxItems) { truncated = true; break; }
            domIndex += 1;
            refMap.set(domIndex, new WeakRef(el));
            const m = accessibleMeta(el);
            const tag = (el.tagName || '').toLowerCase();
            let value = '';
            if (!isSensitiveValueField(el) && (tag === 'input' || tag === 'textarea' || tag === 'select')) {
              const tp = (el.getAttribute('type') || 'text').toLowerCase();
              if (tp !== 'submit' && tp !== 'button' && tp !== 'reset') {
                value = String(el.value || '').slice(0, 120);
              }
            }
            const disabled = Boolean(el.disabled) || el.getAttribute('aria-disabled') === 'true';
            let ancestor = '';
            if (!m.title && !m.label && !m.placeholder && !m.help) {
              let p = el.parentElement;
              for (let d = 0; p && d < 5; d += 1, p = p.parentElement) {
                const a = (p.getAttribute('aria-label') || '').trim();
                if (a) { ancestor = a.slice(0, 80); break; }
              }
            }
            out.push({
              domIndex,
              role: mapRole(el),
              title: m.title,
              label: m.label,
              placeholder: m.placeholder,
              id: m.id,
              value,
              enabled: !disabled,
              actionable: true,
              help: m.help,
              ancestor,
              dialog: dialogContext(el),
              x: r.left,
              y: r.top,
              w: r.width,
              h: r.height
            });
          }
          return { elements: out, truncated };
        })()
        """
    }

    static func inspectElementJS(tableID: String, n: Int) -> String {
        """
        (() => {
          \(sharedHelpersJS)
          const map = globalThis.__ffTables && globalThis.__ffTables.get(\(jsStringLiteral(tableID)));
          const wr = map && map.get(\(n));
          const el = wr && wr.deref();
          if (!el || !el.isConnected) return { found: false };
          if (isPasswordLike(el)) return { found: true, secure: true, role: 'AXSecureTextField', name: '', x: 0, y: 0, w: 0, h: 0, enabled: false, editable: false };
          const r = el.getBoundingClientRect();
          if (!r || r.width <= 0 || r.height <= 0) return { found: false };
          const m = accessibleMeta(el);
          const name = [m.title, m.label, m.placeholder, m.id].join('\\u001F');
          const disabled = Boolean(el.disabled) || el.getAttribute('aria-disabled') === 'true';
          const tag = (el.tagName || '').toLowerCase();
          const role = mapRole(el);
          const editable = el.isContentEditable || tag === 'textarea' || (tag === 'input' && role === 'AXTextField');
          return { found: true, secure: false, role, name, x: r.left, y: r.top, w: r.width, h: r.height, enabled: !disabled, editable };
        })()
        """
    }

    static func focusElementJS(tableID: String, n: Int) -> String {
        """
        (() => {
          const map = globalThis.__ffTables && globalThis.__ffTables.get(\(jsStringLiteral(tableID)));
          const wr = map && map.get(\(n));
          const el = wr && wr.deref();
          if (!el || !el.isConnected) return { focused: false };
          try { el.scrollIntoView({ block: 'nearest', inline: 'nearest' }); } catch (_) {}
          try { el.focus({ preventScroll: false }); } catch (_) { try { el.focus(); } catch (_) {} }
          return { focused: document.activeElement === el };
        })()
        """
    }

    static func clickElementJS(tableID: String, n: Int) -> String {
        """
        (() => {
          const map = globalThis.__ffTables && globalThis.__ffTables.get(\(jsStringLiteral(tableID)));
          const wr = map && map.get(\(n));
          const el = wr && wr.deref();
          if (!el || !el.isConnected) return { clicked: false };
          try { el.click(); return { clicked: true }; } catch (_) { return { clicked: false }; }
        })()
        """
    }

    static let readFocusJS = """
    (() => {
      \(sharedHelpersJS)
      let el = document.activeElement;
      for (let depth = 0; el && depth < 16; depth += 1) {
        let next = null;
        try {
          if (el.shadowRoot && el.shadowRoot.activeElement && el.shadowRoot.activeElement !== el) {
            next = el.shadowRoot.activeElement;
          } else {
            const tag = (el.tagName || '').toLowerCase();
            if ((tag === 'iframe' || tag === 'frame') && el.contentDocument && el.contentDocument.activeElement) {
              next = el.contentDocument.activeElement;
            }
          }
        } catch (_) { break; }
        if (!next || next === el) break;
        el = next;
      }
      if (!el || el === document.body || el === document.documentElement) return null;
      const ctx = dialogContext(el);
      if (isPasswordLike(el)) {
        const m = accessibleMeta(el);
        return { role: 'AXSecureTextField', title: m.label || m.placeholder || m.title || '', context: ctx };
      }
      const m = accessibleMeta(el);
      return { role: mapRole(el), title: m.title || m.label || m.placeholder || '', context: ctx };
    })()
    """

    static func readPageJS(scope: String, maxChars: Int) -> String {
        """
        (() => {
          \(sharedHelpersJS)
          const scope = \(jsStringLiteral(scope));
          const cap = \(maxChars);
          const cleanUrl = (() => {
            try {
              const u = new URL(location.href);
              return (u.protocol === 'http:' || u.protocol === 'https:') ? (u.origin + u.pathname) : (u.protocol + '//' + u.pathname);
            } catch (_) { return ''; }
          })();
          const lines = [];
          const title = (document.title || '').trim();
          if (title) lines.push('# ' + title);
          if (cleanUrl) lines.push('URL: ' + cleanUrl);

          const dialogs = Array.from(document.querySelectorAll('dialog[open],[role="dialog"],[role="alertdialog"],[aria-modal="true"]'));
          for (const dlg of dialogs) {
            if (isHiddenTrap(dlg) || hasHiddenAncestor(dlg)) continue;
            const dt = cleanText(dlg).slice(0, 400);
            if (dt) lines.push('\\n> Dialog: ' + dt);
          }

          const formatTable = (rows) => {
            const clean = rows.filter(r => r.some(c => c.length > 0));
            if (clean.length === 0) return '';
            const cols = Math.max(...clean.map(r => r.length));
            const pad = (r) => Array.from({ length: cols }, (_, i) => (r[i] || '').replace(/\\|/g, '\\\\|').slice(0, 120));
            const header = pad(clean[0]);
            const sep = header.map(() => '---');
            const body = clean.slice(1).map(pad);
            return ['| ' + header.join(' | ') + ' |', '| ' + sep.join(' | ') + ' |', ...body.map(r => '| ' + r.join(' | ') + ' |')].join('\\n');
          };

          if (scope === 'all' || scope === 'tables') {
            const tables = Array.from(document.querySelectorAll('table,[role="table"],[role="grid"]'));
            for (const tbl of tables) {
              if (isHiddenTrap(tbl) || hasHiddenAncestor(tbl)) continue;
              const rows = [];
              if ((tbl.tagName || '').toLowerCase() === 'table') {
                for (const tr of tbl.querySelectorAll('tr')) {
                  if (isHiddenTrap(tr)) continue;
                  const cells = Array.from(tr.querySelectorAll(':scope > th, :scope > td')).map(c => cleanText(c));
                  if (cells.length) rows.push(cells);
                }
              } else {
                for (const tr of tbl.querySelectorAll('[role="row"]')) {
                  if (isHiddenTrap(tr)) continue;
                  const cells = Array.from(tr.querySelectorAll('[role="columnheader"],[role="rowheader"],[role="gridcell"],[role="cell"]')).map(c => cleanText(c));
                  if (cells.length) rows.push(cells);
                }
              }
              const md = formatTable(rows);
              if (md) lines.push('\\n' + md);
            }
          }

          if (scope === 'all' || scope === 'text') {
            const blocks = Array.from(document.querySelectorAll('h1,h2,h3,h4,p,li,blockquote,pre'));
            for (const b of blocks) {
              if (isHiddenTrap(b) || hasHiddenAncestor(b)) continue;
              if (b.closest('table,[role="table"],[role="grid"]')) continue;
              const t = cleanText(b);
              if (!t) continue;
              const tag = (b.tagName || '').toLowerCase();
              if (tag.startsWith('h')) lines.push('\\n' + '#'.repeat(Number(tag[1]) || 2) + ' ' + t);
              else if (tag === 'li') lines.push('- ' + t);
              else lines.push(t);
              if (lines.join('\\n').length >= cap) break;
            }
          }
          return lines.join('\\n').slice(0, cap);
        })()
        """
    }
}
