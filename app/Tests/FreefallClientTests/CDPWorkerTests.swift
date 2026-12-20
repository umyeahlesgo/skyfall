import CoreGraphics
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

private final class StubWorkerTransport: CDPTransport {
    var targets: [CDPTarget] = []
    var browserWS: URL? = URL(string: "ws://127.0.0.1:9222/devtools/browser/root")
    var sent: [(wsURL: URL, method: String, params: [String: Any])] = []
    var handler: ((String, [String: Any]) -> Void)?
    var disconnectHandler: ((URL) -> Void)?
    var generations: [URL: UInt64] = [:]
    var responder: ((String, [String: Any]) -> [String: Any]?)?

    func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]? {
        targets
    }

    func browserWebSocketURL(port: Int) -> URL? {
        browserWS
    }

    func setEventHandler(_ handler: ((String, [String: Any]) -> Void)?) {
        self.handler = handler
    }

    func setDisconnectHandler(_ handler: ((URL) -> Void)?) {
        self.disconnectHandler = handler
    }

    func connectionGeneration(for wsURL: URL) -> UInt64 {
        generations[wsURL] ?? 0
    }

    func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        sent.append((wsURL, method, params))
        if let responder { return responder(method, params) }
        if method == "Page.getFrameTree" { return ["frameTree": ["frame": ["id": "frame-main"]]] }
        if method == "Page.createIsolatedWorld" { return ["executionContextId": 77] }
        return [:]
    }

    func close() {}
}

@Suite struct CDPWorkerTests {
    private static let sampleJPEG: Data = {
        ClientSession.grayJPEG(width: 1024, height: 640) ?? Data([0xFF, 0xD8, 0xFF, 0xD9])
    }()

    private func makeWorker(transport: StubWorkerTransport, pid: pid_t = 4242, port: Int = 9222) -> CDPWorker {
        let worker = CDPWorker(ownerPID: pid, port: port, transport: transport, clock: SessionClock())
        let fixedIdentity = ProcessIdentity(pid: pid, startSec: 1_700_000_000, startUsec: 123)
        worker.ownsListeningPort = { p, pt in p == pid && pt == port }
        worker.processIdentityOf = { p in p == pid ? fixedIdentity : nil }
        return worker
    }

    @Test func captureScreenshotMapsViewportHandlesMinimizedFallbackDedupesAndChecksBoundProcess() throws {
        let transport = StubWorkerTransport()
        transport.targets = [
            CDPTarget(id: "tab1", type: "page", title: "Dashboard", url: "https://app.example.com/dash",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/tab1"),
        ]
        var minimized = false
        var overrideCalled = false
        var lastClip: [String: Any]?
        var jpegPayload = Self.sampleJPEG

        transport.responder = { method, params in
            switch method {
            case "Page.getFrameTree":
                return ["frameTree": ["frame": ["id": "F1"]]]
            case "Page.createIsolatedWorld":
                return ["executionContextId": 99]
            case "Emulation.setDeviceMetricsOverride":
                overrideCalled = true
                #expect(params["width"] as? Int == 1280)
                #expect(params["height"] as? Int == 800)
                return [:]
            case "Runtime.evaluate":
                let expr = (params["expression"] as? String) ?? ""
                if expr.contains("clientWidth") {
                    if minimized {
                        return ["result": ["value": ["innerWidth": 0, "innerHeight": 0, "clientWidth": 0, "clientHeight": 0]]]
                    }
                    return ["result": ["value": ["innerWidth": 1600, "innerHeight": 1000, "clientWidth": 1600, "clientHeight": 1000]]]
                }
                return ["result": ["value": true]]
            case "Page.captureScreenshot":
                lastClip = params["clip"] as? [String: Any]
                return ["data": jpegPayload.base64EncodedString()]
            default:
                return [:]
            }
        }

        let worker = makeWorker(transport: transport)
        #expect(worker.attach())
        #expect(worker.isolatedContextID == 99)

        var emitted: [CapturedFrame] = []
        var errors: [String] = []
        let capturer = CDPCapturer(worker: worker, options: CaptureOptions(), clock: SessionClock()) { emitted.append($0) }
        capturer.onError = { errors.append($0) }

        // Normal capture: 1600x1000 scaled to maxEdge 1024 -> scale 0.64, synthetic DisplayGeometry
        let f1 = try #require(capturer.captureNow(forceEmit: true))
        #expect(f1.display.id == CDPCapturer.syntheticDisplayID)
        #expect(f1.display.x == 0 && f1.display.y == 0)
        #expect(f1.display.widthPt == 1600 && f1.display.heightPt == 1000 && f1.display.scale == 1.0)
        #expect(f1.changedRect == [0, 0, f1.width, f1.height])
        let scale = try #require(lastClip?["scale"] as? Double)
        #expect(abs(scale - (1024.0 / 1600.0)) < 0.001)

        // Viewport mapping from shot coords back to CSS points
        let pt = f1.mapping.toGlobal(Double(f1.width) / 2.0, Double(f1.height) / 2.0)
        #expect(abs(pt.x - 800) < 2.0 && abs(pt.y - 500) < 2.0)

        // Identical pixels -> deduped heartbeat (changedRect == [])
        let f2 = try #require(capturer.captureNow(forceEmit: true))
        #expect(f2.changedRect == [])
        #expect(f2.seq == f1.seq + 1)

        // Minimized tab (clientWidth == 0) -> triggers Emulation.setDeviceMetricsOverride(1280, 800)
        minimized = true
        jpegPayload = ClientSession.grayJPEG(width: 1024, height: 640)! + Data([0x00])
        let f3 = try #require(capturer.captureNow(forceEmit: true))
        #expect(overrideCalled)
        #expect(f3.display.widthPt == 1280 && f3.display.heightPt == 800)

        // Bound process exits / PID recycled -> refuses to emit and reports exit error
        worker.processIdentityOf = { _ in ProcessIdentity(pid: 4242, startSec: 1_999_999_999, startUsec: 0) }
        #expect(capturer.captureNow(forceEmit: true) == nil)
        #expect(errors.contains(where: { $0.contains("target app exited") }))
        #expect(emitted.count == 3)
    }

    @Test func executeElementChecksStaleDisabledPasswordAndStrictAxOnlyFocus() {
        let transport = StubWorkerTransport()
        transport.targets = [
            CDPTarget(id: "tab1", type: "page", title: "Form", url: "https://app.example.com/form",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/tab1"),
        ]

        var liveInspect: [String: Any] = [
            "found": true, "secure": false, "role": "AXTextField",
            "name": "Email\u{1F}\u{1F}\u{1F}", "x": 100.0, "y": 200.0, "w": 240.0, "h": 32.0,
            "enabled": true, "editable": true,
        ]
        var focusSucceeds = false

        transport.responder = { method, params in
            switch method {
            case "Page.getFrameTree":
                return ["frameTree": ["frame": ["id": "F1"]]]
            case "Page.createIsolatedWorld":
                return ["executionContextId": 10]
            case "Runtime.evaluate":
                let expr = (params["expression"] as? String) ?? ""
                if expr.contains("document.activeElement === el") {
                    return ["result": ["value": ["focused": focusSucceeds]]]
                }
                if expr.contains("isPasswordLike(el)") && expr.contains("found: true") {
                    return ["result": ["value": liveInspect]]
                }
                if expr.contains("document.activeElement") {
                    return ["result": ["value": ["role": "AXSecureTextField", "title": "Password", "context": "Sign in"]]]
                }
                return ["result": ["value": true]]
            default:
                return [:]
            }
        }

        let worker = makeWorker(transport: transport)
        #expect(worker.attach())

        let expected = ElementSnapshot(role: "AXTextField", name: "Email\u{1F}\u{1F}\u{1F}",
                                       frame: [100, 200, 240, 32], enabled: true, pid: 4242)

        // 1. ax_only with document.activeElement !== el -> ax_focus_failed, zero mouse clicks or text inserted
        transport.sent.removeAll()
        focusSucceeds = false
        let failedFocus = worker.executeElement(.typeElement(n: 1, text: "hi@example.com"),
                                                targetID: "tab1", tableID: "cdp_t1", n: 1,
                                                expected: expected, mapping: nil, axOnly: true)
        #expect(!failedFocus.ok && failedFocus.error == "ax_focus_failed")
        #expect(!transport.sent.contains(where: { $0.method == "Input.dispatchMouseEvent" || $0.method == "Input.insertText" }))

        // 2. ax_only with document.activeElement === el -> inserts text cleanly
        transport.sent.removeAll()
        focusSucceeds = true
        let okType = worker.executeElement(.typeElement(n: 1, text: "hi@example.com"),
                                           targetID: "tab1", tableID: "cdp_t1", n: 1,
                                           expected: expected, mapping: nil, axOnly: true)
        #expect(okType.ok && okType.via == "cdp-text")
        #expect(transport.sent.contains(where: { $0.method == "Input.insertText" && ($0.params["text"] as? String) == "hi@example.com" }))

        // 3. Stale element (moved frame) -> stale_target
        liveInspect["x"] = 350.0
        let stale = worker.executeElement(.pressElement(n: 1),
                                          targetID: "tab1", tableID: "cdp_t1", n: 1,
                                          expected: expected, mapping: nil, axOnly: false)
        #expect(!stale.ok && stale.error == "stale_target")
        liveInspect["x"] = 100.0

        // 4. Disabled element -> element_disabled
        liveInspect["enabled"] = false
        let disabled = worker.executeElement(.pressElement(n: 1),
                                             targetID: "tab1", tableID: "cdp_t1", n: 1,
                                             expected: expected, mapping: nil, axOnly: false)
        #expect(!disabled.ok && disabled.error == "element_disabled")
        liveInspect["enabled"] = true

        // 5. Password field -> refused as off_target_element
        liveInspect["secure"] = true
        let secure = worker.executeElement(.typeElement(n: 1, text: "secret"),
                                           targetID: "tab1", tableID: "cdp_t1", n: 1,
                                           expected: expected, mapping: nil, axOnly: false)
        #expect(!secure.ok && secure.error == "off_target_element")

        // 6. readFocus reports AXSecureTextField with no value
        let focus = worker.readFocus()
        #expect(focus?.role == "AXSecureTextField" && focus?.title == "Password" && focus?.context == "Sign in")

        // 7. JS payload security checks: password, webkitTextSecurity, cc-number/cc-csc/one-time-code, hidden traps
        let extractJS = CDPWorker.extractElementsJS(tableID: "t1", limit: 50)
        #expect(extractJS.contains("current-password") && extractJS.contains("new-password"))
        #expect(extractJS.contains("webkitTextSecurity"))
        #expect(extractJS.contains("cc-number") && extractJS.contains("cc-csc") && extractJS.contains("one-time-code"))
        #expect(extractJS.contains("aria-hidden") && extractJS.contains("fontSize"))
        let readJS = CDPWorker.readPageJS(scope: "all", maxChars: 6000)
        #expect(readJS.contains("u.origin + u.pathname"))
        #expect(readJS.contains("[role=\"table\"]") && readJS.contains("[role=\"grid\"]"))
    }

    @Test func tabPinningSwitchingAndNavigationShortcutsRouteThroughCDP() throws {
        let transport = StubWorkerTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Inbox", url: "https://mail.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1"),
            CDPTarget(id: "t2", type: "page", title: "Docs", url: "https://docs.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t2"),
        ]
        transport.responder = { method, _ in
            switch method {
            case "Page.getFrameTree":
                return ["frameTree": ["frame": ["id": "F1"]]]
            case "Page.createIsolatedWorld":
                return ["executionContextId": 5]
            case "Target.createTarget":
                return ["targetId": "t3"]
            case "Page.getNavigationHistory":
                return ["currentIndex": 1, "entries": [["id": 10], ["id": 11], ["id": 12]]]
            default:
                return [:]
            }
        }

        let worker = makeWorker(transport: transport)
        #expect(worker.attach(tabHint: "Docs"))
        #expect(worker.pinnedTargetID == "t2")

        // open "https://..." -> Page.navigate
        let nav = try #require(worker.execute(.open(target: "https://example.com/report"), mapping: nil))
        #expect(nav.ok)
        #expect(transport.sent.contains(where: { $0.method == "Page.navigate" && ($0.params["url"] as? String) == "https://example.com/report" }))

        // ctrl+tab -> cycle pinned tab back to t1 + Target.activateTarget
        transport.sent.removeAll()
        let nextTab = try #require(worker.execute(.press(keys: ["control", "tab"]), mapping: nil))
        #expect(nextTab.ok && worker.pinnedTargetID == "t1")
        #expect(transport.sent.contains(where: { $0.method == "Target.activateTarget" && ($0.params["targetId"] as? String) == "t1" }))

        // cmd+r -> Page.reload
        transport.sent.removeAll()
        let reload = try #require(worker.execute(.press(keys: ["cmd", "r"]), mapping: nil))
        #expect(reload.ok && transport.sent.contains(where: { $0.method == "Page.reload" }))

        // cmd+[ -> Page.navigateToHistoryEntry(entryId: 10)
        transport.sent.removeAll()
        let back = try #require(worker.execute(.press(keys: ["cmd", "["]), mapping: nil))
        #expect(back.ok && transport.sent.contains(where: { $0.method == "Page.navigateToHistoryEntry" && ($0.params["entryId"] as? Int) == 10 }))

        // cmd+] -> Page.navigateToHistoryEntry(entryId: 12)
        transport.sent.removeAll()
        let fwd = try #require(worker.execute(.press(keys: ["cmd", "]"]), mapping: nil))
        #expect(fwd.ok && transport.sent.contains(where: { $0.method == "Page.navigateToHistoryEntry" && ($0.params["entryId"] as? Int) == 12 }))

        // cmd+t -> Target.createTarget + pin new target
        transport.targets.append(CDPTarget(id: "t3", type: "page", title: "New Tab", url: "about:blank",
                                           webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t3"))
        transport.sent.removeAll()
        let newTab = try #require(worker.execute(.press(keys: ["cmd", "t"]), mapping: nil))
        #expect(newTab.ok && worker.pinnedTargetID == "t3")
        #expect(transport.sent.contains(where: { $0.method == "Target.createTarget" }))

        // cmd+w -> Target.closeTarget
        transport.targets.removeAll { $0.id == "t3" }
        transport.sent.removeAll()
        let closeTab = try #require(worker.execute(.press(keys: ["cmd", "w"]), mapping: nil))
        #expect(closeTab.ok && transport.sent.contains(where: { $0.method == "Target.closeTarget" && ($0.params["targetId"] as? String) == "t3" }))
        #expect(worker.pinnedTargetID == "t1")
    }

    @Test func readPageCommandExecutesViaCDPWorkerCapsAt6000CharsAndAdvertisesCapability() {
        let transport = StubWorkerTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Pricing", url: "https://example.com/pricing?token=secret#frag",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1"),
        ]
        let oversized = "# Pricing\nURL: https://example.com/pricing\n" + String(repeating: "| A | B |\n", count: 800)
        transport.responder = { method, params in
            switch method {
            case "Page.getFrameTree":
                return ["frameTree": ["frame": ["id": "F1"]]]
            case "Page.createIsolatedWorld":
                return ["executionContextId": 21]
            case "Runtime.evaluate":
                let expr = (params["expression"] as? String) ?? ""
                if expr.contains("formatTable") {
                    return ["result": ["value": oversized]]
                }
                return ["result": ["value": true]]
            default:
                return [:]
            }
        }

        let worker = makeWorker(transport: transport)
        #expect(worker.attach())

        let exec = Executor(mode: .background)
        // Without cdpWorker: returns clean error
        let noWorker = exec.execute(.readPage(scope: "tables"), mapping: nil)
        #expect(!noWorker.ok && noWorker.error?.contains("cdp_worker_required") == true)

        // With cdpWorker: returns via "cdp-read" and enforces 6,000-char cap
        exec.cdpWorker = worker
        let out = exec.execute(.readPage(scope: "tables"), mapping: nil)
        #expect(out.ok && out.via == "cdp-read")
        #expect(out.observed["scope"] == "tables")
        let content = out.observed["content"] ?? ""
        #expect(!content.isEmpty && content.count <= CDPWorker.readPageMaxChars)

        // ClientSession advertises read_page capability when cdpWorker is present
        let session = ClientSession(config: SessionConfig())
        #expect(!session.capabilities.contains("read_page"))
        session.cdpWorker = worker
        #expect(session.capabilities.contains("read_page"))

        // ChromeLauncher flags enforce loopback binding and isolated profile
        let args = ChromeLauncher.arguments(port: 9222, profileDir: URL(fileURLWithPath: "/tmp/test-ff-chrome"))
        #expect(args.contains("--remote-debugging-address=127.0.0.1"))
        #expect(args.contains("--remote-debugging-port=9222"))
        #expect(args.contains("--user-data-dir=/tmp/test-ff-chrome"))
        #expect(args.contains("--disable-background-timer-throttling"))
    }

    @Test func cdpSettleTracksFramesNetworkCapAndDomSettledBinding() {
        var now = 100.0
        let settle = CDPSettle(now: { now })

        // Action occurred at t=100.0; frame starts loading -> NOT settled
        settle.handleEvent(method: "Page.frameStartedLoading", params: ["frameId": "f1"])
        #expect(!settle.isSettled(after: 100.0, at: 100.5))

        // Frame stops loading, but an XHR request is in-flight -> NOT settled
        now = 100.2
        settle.handleEvent(method: "Network.requestWillBeSent", params: ["requestId": "r1", "type": "Fetch"])
        settle.handleEvent(method: "Page.frameStoppedLoading", params: ["frameId": "f1"])
        #expect(!settle.isSettled(after: 100.0, at: 100.5))

        // Image requests are ignored (only Document/XHR/Fetch tracked)
        settle.handleEvent(method: "Network.requestWillBeSent", params: ["requestId": "img1", "type": "Image"])
        settle.handleEvent(method: "Network.loadingFinished", params: ["requestId": "r1"])
        // DOM quiet binding arrives after action timestamp -> immediately settled!
        now = 100.25
        settle.handleEvent(method: "Runtime.bindingCalled", params: ["name": "__ffDomSettled", "payload": "1"])
        #expect(settle.isSettled(after: 100.0, at: 100.25))

        // Stalled XHR request exceeding 1.5 s cap does NOT block forever
        now = 101.0
        settle.handleEvent(method: "Network.requestWillBeSent", params: ["requestId": "slow1", "type": "XHR"])
        #expect(!settle.isNetworkAndFrameIdle(at: 102.0))  // 1.0 s elapsed (< 1.5 s)
        #expect(settle.isNetworkAndFrameIdle(at: 102.6))   // 1.6 s elapsed (>= 1.5 s cap)
    }

    @Test func evalIsolatedFailsClosedWhenIsolatedWorldCreationFails() {
        let transport = StubWorkerTransport()
        transport.targets = [
            CDPTarget(id: "tab1", type: "page", title: "Bank", url: "https://bank.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/tab1"),
        ]
        transport.responder = { method, _ in
            if method == "Page.getFrameTree" { return ["frameTree": ["frame": ["id": "F1"]]] }
            if method == "Page.createIsolatedWorld" { return nil }
            return [:]
        }
        let worker = makeWorker(transport: transport)
        #expect(worker.attach())
        #expect(worker.isolatedContextID == nil)

        // Runtime.addBinding MUST be scoped to the isolated world, never main world
        let bindingCall = transport.sent.first { $0.method == "Runtime.addBinding" }
        #expect(bindingCall?.params["name"] as? String == "__ffDomSettled")
        #expect(bindingCall?.params["executionContextName"] as? String == CDPWorker.isolatedWorldName)

        transport.sent.removeAll()
        let result = worker.evalIsolated("1 + 1")
        #expect(result == nil)
        // MUST NEVER send Runtime.evaluate without contextId (no main-world fallback!)
        #expect(!transport.sent.contains(where: { $0.method == "Runtime.evaluate" }))
    }

    @Test func executorBackgroundWithCDPWorkerNeverFallsThroughToOSEvents() {
        let transport = StubWorkerTransport()
        transport.targets = [
            CDPTarget(id: "tab1", type: "page", title: "App", url: "https://app.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/tab1"),
        ]
        let worker = makeWorker(transport: transport)
        #expect(worker.attach())

        let poster = RecordingPoster()
        let exec = Executor(mode: .background, poster: poster)
        exec.cdpWorker = worker

        // 1. Unsupported CDP command (hold) fails closed with cdp_unsupported_command and 0 OS events
        let unsupported = exec.execute(.hold(key: "shift"), mapping: nil)
        #expect(!unsupported.ok && unsupported.error == "cdp_unsupported_command" && unsupported.via == "none")
        #expect(poster.log.isEmpty && exec.postedCount == 0)

        // 2. CDP transport failure during click fails closed without falling through to OS events
        transport.responder = { method, _ in
            if method == "Input.dispatchMouseEvent" { return nil }
            return [:]
        }
        let map = Mapping(shotW: 1024, shotH: 640, display: DisplayGeometry(id: CDPCapturer.syntheticDisplayID, x: 0, y: 0, widthPt: 1280, heightPt: 800, scale: 1.0))
        let clickFail = exec.execute(.click(x: 100, y: 100, button: .left, count: 1), mapping: map)
        #expect(!clickFail.ok)
        #expect(poster.log.isEmpty && exec.postedCount == 0)

        // 3. Lost ownership fails closed with no_target_app and 0 OS events
        worker.ownsListeningPort = { _, _ in false }
        let lostOwner = exec.execute(.type(text: "hello"), mapping: map)
        #expect(!lostOwner.ok && lostOwner.error == "no_target_app" && lostOwner.via == "none")
        #expect(poster.log.isEmpty && exec.postedCount == 0)

        // 4. Inspect with lost ownership fails closed and never inspects desktop apps
        let inspectLost = exec.execute(.inspect(x: 100, y: 100, w: 50, h: 50), mapping: map)
        #expect(!inspectLost.ok && inspectLost.error == "no_target_app")
        #expect(poster.log.isEmpty)
    }

    @Test func chromeLauncherRejectsSymlinkedProfileDir() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("ff-chrome-symlink-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let targetDir = base.appendingPathComponent("real-target", isDirectory: true)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let symlinkDir = base.appendingPathComponent("profile-link", isDirectory: false)
        try fm.createSymbolicLink(at: symlinkDir, withDestinationURL: targetDir)

        #expect(throws: ChromeLauncher.LaunchError.self) {
            _ = try ChromeLauncher.launch(port: 9222, profileDir: symlinkDir, chromePath: "/usr/bin/true")
        }

        // Also reject trailing-slash URL pointing to symlink
        let symlinkWithSlash = URL(fileURLWithPath: symlinkDir.path + "/", isDirectory: true)
        #expect(throws: ChromeLauncher.LaunchError.self) {
            _ = try ChromeLauncher.launch(port: 9222, profileDir: symlinkWithSlash, chromePath: "/usr/bin/true")
        }

        // Reject regular file at profile path
        let regularFile = base.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: regularFile)
        #expect(throws: ChromeLauncher.LaunchError.self) {
            _ = try ChromeLauncher.launch(port: 9222, profileDir: regularFile, chromePath: "/usr/bin/true")
        }
    }

    @Test func cdpSettleRemovesTimedOutWaitersAndClearsOrphanedLoadingFramesOnDetach() {
        let now = 500.0
        let settle = CDPSettle(now: { now })

        // Start a frame that never stops loading, then detach it -> idle immediately
        settle.handleEvent(method: "Page.frameStartedLoading", params: ["frameId": "orphan-frame"])
        #expect(settle.loadingFrameCount == 1)
        #expect(!settle.isNetworkAndFrameIdle(at: 500.5))
        settle.handleEvent(method: "Page.frameDetached", params: ["frameId": "orphan-frame"])
        #expect(settle.loadingFrameCount == 0)
        #expect(settle.isNetworkAndFrameIdle(at: 500.5))

        // Orphaned frame that never detaches expires after 5 s staleness cap
        settle.handleEvent(method: "Page.frameStartedLoading", params: ["frameId": "hung-frame"])
        #expect(!settle.isNetworkAndFrameIdle(at: 504.0))
        #expect(settle.isNetworkAndFrameIdle(at: 505.5))
        #expect(settle.loadingFrameCount == 0)

        // Timed-out waitForSettle MUST clean up its waiter entry (zero leaked semaphores)
        let realSettle = CDPSettle()
        realSettle.handleEvent(method: "Page.frameStartedLoading", params: ["frameId": "busy-frame"])
        let settled = realSettle.waitForSettle(after: CFAbsoluteTimeGetCurrent(), timeout: 0.05)
        #expect(!settled)
        #expect(realSettle.waiterCount == 0)
    }

    @Test func cdpWorkerReconnectReinitializesDomainsAndOwnershipChecksPortBeforeBinding() {
        let transport = StubWorkerTransport()
        let pageURL = URL(string: "ws://127.0.0.1:9222/devtools/page/tab1")!
        transport.targets = [
            CDPTarget(id: "tab1", type: "page", title: "Home", url: "https://example.com",
                      webSocketDebuggerUrl: pageURL.absoluteString),
        ]
        transport.generations[pageURL] = 1

        // Ownership fails BEFORE binding when port is not owned
        let unowned = CDPWorker(ownerPID: 5555, port: 9222, transport: transport)
        unowned.processIdentityOf = { _ in ProcessIdentity(pid: 5555, startSec: 1_700_000_000, startUsec: 1) }
        unowned.ownsListeningPort = { _, _ in false }
        #expect(!unowned.verifyOwnership())
        #expect(unowned.boundProcess == nil)

        // Disconnect invalidates isolatedContextID and next sendPage re-runs domain enables + isolated binding
        let worker = makeWorker(transport: transport)
        #expect(worker.attach())
        #expect(worker.isolatedContextID == 77)

        transport.sent.removeAll()
        transport.generations[pageURL] = 2
        transport.disconnectHandler?(pageURL)
        #expect(worker.isolatedContextID == nil)

        _ = worker.sendPage("Page.captureScreenshot", [:])
        let methods = transport.sent.map(\.method)
        #expect(methods.contains("Page.enable"))
        #expect(methods.contains("Network.enable"))
        #expect(methods.contains("Runtime.enable"))
        #expect(methods.contains("Emulation.setFocusEmulationEnabled"))
        #expect(methods.contains("Runtime.addBinding"))
        #expect(methods.contains("Page.captureScreenshot"))

        // Hardened DOM JS checks: shadow/iframe focus piercing, opacity/overflow ancestor traps, cleanText in accessibleMeta
        #expect(CDPWorker.readFocusJS.contains("shadowRoot"))
        #expect(CDPWorker.readFocusJS.contains("contentDocument"))
        let extractJS = CDPWorker.extractElementsJS(tableID: "t1", limit: 20)
        #expect(extractJS.contains("isValueControl"))
        #expect(extractJS.contains("overflowX"))
        let readJS = CDPWorker.readPageJS(scope: "all", maxChars: 6000)
        #expect(readJS.contains("isHiddenTrap(dlg) || hasHiddenAncestor(dlg)"))
    }
}
