import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import os
import Testing
@testable import FreefallClient
@testable import FreefallCore

private final class Wave1CDPTransport: CDPTransport {
    var targets: [CDPTarget]? = []
    var browserWS: URL? = URL(string: "ws://127.0.0.1:9222/devtools/browser/root")
    var sent: [(wsURL: URL, method: String, params: [String: Any])] = []

    func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]? { targets }
    func browserWebSocketURL(port: Int) -> URL? { browserWS }

    func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        sent.append((wsURL, method, params))
        return [:]
    }

    func close() {}
}

@Suite struct Wave1ClientTests {
    // MARK: - 1-based cdp_tabs fix

    @Test func cdpPageTabsAreOneBasedAndHostOnly() {
        let transport = Wave1CDPTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Inbox - Gmail",
                      url: "https://mail.google.com/mail/u/0/#inbox?token=SECRET",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1"),
            CDPTarget(id: "t2", type: "page", title: "PR #42",
                      url: "https://github.com/org/repo/pull/42?code=TOPSECRET",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t2"),
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 500 }

        let tabs = bridge.pageTabs(ownerPID: 500)
        #expect(tabs?.count == 2)
        #expect(tabs?[0] == ClientState.CDPTabInfo(index: 1, title: "Inbox - Gmail", host: "mail.google.com", active: true))
        #expect(tabs?[1] == ClientState.CDPTabInfo(index: 2, title: "PR #42", host: "github.com", active: false))
    }

    // MARK: - Shallow AX Tab-Strip helpers & OSContextMonitor fallback

    @Test func browserTabStripExtractsHostOnlyAndTruncatesTitles() {
        // Host only: strips path, query, fragment; rejects credentials, spaces, and non-web schemes.
        #expect(BrowserTabStrip.extractHostOnly("https://mail.google.com/mail/u/0/#inbox?token=SECRET") == "mail.google.com")
        #expect(BrowserTabStrip.extractHostOnly("github.com/org/repo/issues?q=secret") == "github.com")
        #expect(BrowserTabStrip.extractHostOnly("http://localhost:3000/dashboard?key=123") == "localhost")
        #expect(BrowserTabStrip.extractHostOnly("https://user:pass@evil.example.com/path") == "")
        #expect(BrowserTabStrip.extractHostOnly("chrome://settings/passwords") == "")
        #expect(BrowserTabStrip.extractHostOnly("file:///etc/passwd") == "")
        #expect(BrowserTabStrip.extractHostOnly("javascript:alert(1)") == "")
        #expect(BrowserTabStrip.extractHostOnly("weather in san francisco") == "")
        #expect(BrowserTabStrip.extractHostOnly("weather") == "")

        // Build 1-based CDPTabInfo with 120-char truncation and active-only host.
        let longTitle = String(repeating: "A", count: 150)
        let built = BrowserTabStrip.buildTabInfos(
            rawTabs: [
                (title: longTitle, active: false),
                (title: "  GitHub PR  ", active: true),
                (title: "YouTube", active: false),
            ],
            activeAddressRaw: "https://github.com/org/repo/pull/99?secret=1",
            limit: 20
        )
        #expect(built.count == 3)
        #expect(built[0].index == 1 && built[0].title.count == 120 && built[0].host == "" && !built[0].active)
        #expect(built[1] == ClientState.CDPTabInfo(index: 2, title: "GitHub PR", host: "github.com", active: true))
        #expect(built[2] == ClientState.CDPTabInfo(index: 3, title: "YouTube", host: "", active: false))
    }

    @Test func browserTabStripMatchesByIndexTitleHostAndOrdersCloseRightToLeft() {
        let tabs: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "Inbox - Gmail", host: "mail.google.com", active: true), "id1"),
            (ClientState.CDPTabInfo(index: 2, title: "Lo-Fi Radio - YouTube", host: "youtube.com", active: false), "id2"),
            (ClientState.CDPTabInfo(index: 3, title: "Swift Concurrency - YouTube", host: "youtube.com", active: false), "id3"),
            (ClientState.CDPTabInfo(index: 4, title: "Pull Requests", host: "github.com", active: false), "id4"),
        ]

        // Exact 1-based index match
        #expect(BrowserTabStrip.matchTabs(tabs, query: "2", all: false).map(\.value) == ["id2"])
        // Case-insensitive title substring (single vs all)
        #expect(BrowserTabStrip.matchTabs(tabs, query: "youtube", all: false).map(\.value) == ["id2"])
        #expect(BrowserTabStrip.matchTabs(tabs, query: "youtube", all: true).map(\.value) == ["id2", "id3"])
        // Case-insensitive host substring
        #expect(BrowserTabStrip.matchTabs(tabs, query: "GITHUB.COM", all: false).map(\.value) == ["id4"])
        // Right-to-left close ordering (highest index first so indices don't shift)
        let ytAll = BrowserTabStrip.matchTabs(tabs, query: "youtube", all: true)
        #expect(BrowserTabStrip.orderForClose(ytAll).map(\.info.index) == [3, 2])
    }

    @Test func osContextMonitorFallsBackToAXTabStripAndRespectsPrivateIsolation() {
        // CDP returns nil (personal browser without port 9222).
        let transport = Wave1CDPTransport()
        transport.targets = nil
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { _, _ in false }

        let monitor = OSContextMonitor(cdpBridge: bridge)
        monitor.collectApps = { [] }
        monitor.frontmostBrowserApp = { (pid: 700, bundleID: "com.apple.Safari") }
        monitor.isBrowserPID = { $0 == 700 }
        var probedPIDs: [pid_t] = []
        monitor.collectAXTabs = { pid, _ in
            probedPIDs.append(pid)
            return [
                ClientState.CDPTabInfo(index: 1, title: "Docs", host: "docs.swift.org", active: true),
                ClientState.CDPTabInfo(index: 2, title: "Notes", host: "", active: false),
            ]
        }

        // Screen mode: falls back to frontmost browser's AX tab strip.
        let screenSnap = monitor.refreshNow(boundPID: nil)
        #expect(probedPIDs == [700])
        #expect(screenSnap.cdpTabs?.count == 2)
        #expect(screenSnap.cdpTabs?[0].index == 1 && screenSnap.cdpTabs?[0].host == "docs.swift.org")

        // Private mode WITHOUT a bound PID must NEVER probe frontmost browser!
        probedPIDs.removeAll()
        monitor.isPrivateMode = true
        monitor.boundPIDProvider = { nil }
        let privUnbound = monitor.refreshNow(boundPID: nil)
        #expect(probedPIDs.isEmpty)
        #expect(privUnbound.cdpTabs == nil)

        // Private mode bound to another non-browser PID (701): never inspects Safari (700).
        probedPIDs.removeAll()
        monitor.boundPIDProvider = { 701 }
        let privNonBrowser = monitor.refreshNow(boundPID: nil)
        #expect(probedPIDs.isEmpty)
        #expect(privNonBrowser.cdpTabs == nil)

        // Private mode bound to Safari (700): inspects ONLY pid 700 and exposes tabs only for boundPID 700.
        probedPIDs.removeAll()
        monitor.boundPIDProvider = { 700 }
        _ = monitor.refreshNow(boundPID: nil)
        #expect(probedPIDs == [700])
        #expect(monitor.snapshot(isPrivate: true, boundPID: 700).cdpTabs?.count == 2)
        #expect(monitor.snapshot(isPrivate: true, boundPID: 701).cdpTabs == nil)
    }

    // MARK: - Deterministic tab command (Guide, Dry-run, Seam, CDP)

    @Test func tabCommandRespectsGuideDryRunAndUsesCDP() {
        // Guide refuses
        let guide = Executor(mode: .guide)
        let guideOut = guide.execute(.tab(action: .switchTab, query: "Gmail", all: false), mapping: nil)
        #expect(!guideOut.ok && guideOut.error == Executor.guideRefusal)

        // Dry-run succeeds with via: "dry-run"
        let dry = Executor(mode: .dryRun)
        let dryOut = dry.execute(.tab(action: .close, query: "YouTube", all: true), mapping: nil)
        #expect(dryOut.ok && dryOut.via == "dry-run" && dryOut.observed["tab"] == "close" && dryOut.observed["all"] == "true")

        // Testable seam (`performTab`)
        let seamExec = Executor(mode: .drive)
        var calls: [(TabAction, String, Bool, Int?)] = []
        seamExec.performTab = { action, query, all, count in
            calls.append((action, query, all, count))
            return ExecOutcome(ok: true, via: "ax-tab", observed: ["closed": "2"])
        }
        let seamOut = seamExec.execute(.tab(action: .close, query: "YouTube", all: true, count: 2), mapping: nil)
        #expect(seamOut.ok && seamOut.observed["closed"] == "2")
        #expect(calls.count == 1 && calls[0].0 == .close && calls[0].1 == "YouTube" && calls[0].2 == true && calls[0].3 == 2)

        // Live CDP path via stub transport: switch by 1-based index, close right-to-left in `all` mode.
        let transport = Wave1CDPTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Gmail", url: "https://mail.google.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1"),
            CDPTarget(id: "t2", type: "page", title: "Music - YouTube", url: "https://youtube.com/watch?v=1",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t2"),
            CDPTarget(id: "t3", type: "page", title: "News - YouTube", url: "https://youtube.com/watch?v=2",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t3"),
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 800 }

        let cdpExec = Executor(mode: .drive)
        cdpExec.cdp = bridge
        cdpExec.frontmostPID = { 800 }

        let swOut = cdpExec.execute(.tab(action: .switchTab, query: "2", all: false), mapping: nil)
        #expect(swOut.ok && swOut.via == "cdp-tab" && swOut.observed["index"] == "2")
        #expect(transport.sent.last?.method == "Target.activateTarget")
        #expect(transport.sent.last?.params["targetId"] as? String == "t2")

        transport.sent.removeAll()
        let closeAllOut = cdpExec.execute(.tab(action: .close, query: "youtube", all: true), mapping: nil)
        #expect(closeAllOut.ok && closeAllOut.via == "cdp-tab" && closeAllOut.observed["closed"] == "2")
        // Right-to-left close order: t3 (index 3) closed before t2 (index 2).
        #expect(transport.sent.map(\.method) == ["Target.closeTarget", "Target.closeTarget"])
        #expect(transport.sent.compactMap { $0.params["targetId"] as? String } == ["t3", "t2"])

        // Unmatched tab returns tab_not_found
        let miss = cdpExec.execute(.tab(action: .switchTab, query: "Nonexistent", all: false), mapping: nil)
        #expect(!miss.ok && miss.error == "tab_not_found")
    }

    @Test func browserTabStripOutOfRangeNumericQueryNeverSubstringMatchesTitles() {
        let tabs: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "2026 Roadmap", host: "docs.example.com", active: true), "id1"),
            (ClientState.CDPTabInfo(index: 2, title: "99 Bottles of Swift", host: "swift.org", active: false), "id2"),
            (ClientState.CDPTabInfo(index: 3, title: "Issue #0 Tracking", host: "github.com", active: false), "id3"),
        ]

        // Out-of-range pure digit queries MUST return [] rather than substring-matching "2026 Roadmap" or "99 Bottles"
        #expect(BrowserTabStrip.matchTabs(tabs, query: "0", all: false).isEmpty)
        #expect(BrowserTabStrip.matchTabs(tabs, query: "99", all: false).isEmpty)
        #expect(BrowserTabStrip.matchTabs(tabs, query: "2026", all: true).isEmpty)
        // Valid 1-based index still matches exact tab
        #expect(BrowserTabStrip.matchTabs(tabs, query: "2", all: false).map(\.value) == ["id2"])
        // Non-digit queries still match titles by substring
        #expect(BrowserTabStrip.matchTabs(tabs, query: "2026 Roadmap", all: false).map(\.value) == ["id1"])
    }

    @Test func executorTabWithCDPWorkerFailsClosedAndAvoidsSelfClosingWS() {
        final class WorkerTabTransport: CDPTransport {
            var targets: [CDPTarget]? = []
            var browserWS: URL? = nil
            var sent: [(wsURL: URL, method: String, params: [String: Any])] = []
            var failClose = false

            func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]? { targets }
            func browserWebSocketURL(port: Int) -> URL? { browserWS }
            func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
                sent.append((wsURL, method, params))
                if method == "Target.closeTarget" && failClose {
                    return ["success": false]
                }
                return ["success": true]
            }
            func close() {}
        }

        let transport = WorkerTabTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Home", url: "https://example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9333/devtools/page/t1"),
            CDPTarget(id: "t2", type: "page", title: "Target Tab", url: "https://target.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9333/devtools/page/t2"),
        ]

        let worker = CDPWorker(ownerPID: 4242, port: 9333, transport: transport)
        var ownsPort = true
        worker.ownsListeningPort = { pid, port in ownsPort && pid == 4242 && port == 9333 }
        worker.processIdentityOf = { pid in pid == 4242 ? ProcessIdentity(pid: 4242, startSec: 1, startUsec: 0) : nil }

        let exec = Executor(mode: .background)
        exec.cdpWorker = worker
        // Even if frontmostPID points to another app, cdpWorker path must never touch it
        var frontmostCalled = false
        exec.frontmostPID = { frontmostCalled = true; return 1 }

        // 1. Closing t1 without browserWS picks t2's WS (never t1's own WS)
        let closeT1 = exec.execute(.tab(action: .close, query: "Home", all: false), mapping: nil)
        #expect(closeT1.ok && closeT1.via == "cdp-tab")
        #expect(!frontmostCalled)
        #expect(transport.sent.last?.wsURL.absoluteString == "ws://127.0.0.1:9333/devtools/page/t2")

        // 2. When Target.closeTarget returns success: false, returns structured failure (never falls through to AX)
        transport.failClose = true
        let failedClose = exec.execute(.tab(action: .close, query: "Target Tab", all: false), mapping: nil)
        #expect(!failedClose.ok && failedClose.error == "tab_close_failed" && failedClose.via == "cdp-tab")
        #expect(!frontmostCalled)

        // 3. Lost worker ownership fails closed with no_target_app
        ownsPort = false
        let lost = exec.execute(.tab(action: .switchTab, query: "Home", all: false), mapping: nil)
        #expect(!lost.ok && lost.error == "no_target_app")
        #expect(!frontmostCalled)
    }

    @MainActor @Test func onDemandCaptureLifecycleMonotonicSeqAndPostStopRecovery() {
        final class FakeCapturer: FrameProducer {
            var bound: ProcessIdentity? = nil
            var isStopped: Bool = false
            var onLog: ((String) -> Void)?
            var onError: ((String) -> Void)?
            let initialSeq: UInt32
            var starts = 0
            var stops = 0

            init(initialSeq: UInt32) { self.initialSeq = initialSeq }
            func start() async throws { starts += 1 }
            func stop() { isStopped = true; stops += 1 }
            func markActionPosted() {}
        }

        var cfg = SessionConfig()
        cfg.captureEnabled = true
        cfg.captureMode = .screen
        cfg.onDemandCapture = true
        cfg.osAwareness = false
        let session = ClientSession(config: cfg)
        session.isConnectionOpenOverride = { true }

        var created: [FakeCapturer] = []
        session.makeScreenCapturer = { _, _, initialSeq, _ in
            let f = FakeCapturer(initialSeq: initialSeq)
            created.append(f)
            return f
        }

        // 1. Capabilities advertise capture.on_demand
        #expect(session.capabilities.contains("capture.on_demand"))

        // 2. Idle startup (opened()) does NOT start capture
        session.opened()
        #expect(session.capturer == nil)
        #expect(created.isEmpty)

        // 3. sendText starts capture on demand
        session.sendText("open Safari")
        #expect(session.capturer != nil)
        #expect(created.count == 1)

        // 4. Monotonic sequence numbers stay strictly increasing across capture restart
        let s1 = session.nextMonotonicSeq(1)
        let s2 = session.nextMonotonicSeq(2)
        let s3 = session.nextMonotonicSeq(5)
        #expect(s1 == 1 && s2 == 2 && s3 == 5)

        // 5. userStop releases capture immediately
        let firstCapturer = created[0]
        session.userStop()
        #expect(session.stopped)
        #expect(session.capturer == nil)
        #expect(firstCapturer.isStopped && firstCapturer.stops == 1)

        // 6. taskUpdated(active, origin: "user") recovers from stopped and starts fresh capture
        session.handle(Envelope(type: EventType.taskUpdated, ts: 10, data: [
            "task_id": "t_wake", "state": "active", "title": "check mail", "origin": "user",
        ]))
        #expect(!session.stopped)
        #expect(session.capturer != nil)
        #expect(created.count == 2)
        #expect(created[1].initialSeq == 5)

        // Even if the new capturer emits candidate seq=1, nextMonotonicSeq advances past 5
        let sAfterRestart = session.nextMonotonicSeq(1)
        #expect(sAfterRestart == 6)

        // 7. startLive also activates on-demand capture after userStop
        session.userStop()
        #expect(session.capturer == nil)
        session.startLive(provider: "gemini-live:gemini-4-live")
        #expect(!session.stopped)
        #expect(session.capturer != nil)
        #expect(created.count == 3)

        session.close()
    }

    @Test func browserBundleIDsStayConsistentAcrossCoreAndClient() {
        #expect(ReplyPlacement.isBrowser(bundleID: "net.imput.helium"))
        #expect(AXNode.isBrowserBundle("net.imput.helium"))
        #expect(AXNode.isChromiumBundle("net.imput.helium"))
        #expect(ReplyPlacement.isBrowser(bundleID: "com.microsoft.edgemac.dev"))
        #expect(AXNode.isBrowserBundle("com.microsoft.edgemac.dev"))
        #expect(AXNode.isChromiumBundle("com.microsoft.edgemac.dev"))
    }

    @Test func postActionStateRefreshCoversNavTabsChordsAndClicks() {
        #expect(ClientSession.postActionStateRefreshDelay(for: .tab(action: .close, query: "Canva", all: false)) == 0.08)
        #expect(ClientSession.postActionStateRefreshDelay(for: .open(target: "Google Chrome")) == 0.08)
        #expect(ClientSession.postActionStateRefreshDelay(for: .press(keys: ["cmd", "w"])) == 0.14)
        #expect(ClientSession.postActionStateRefreshDelay(for: .press(keys: ["ctrl", "up"])) == 0.14)
        #expect(ClientSession.postActionStateRefreshDelay(for: .press(keys: ["return"])) == 0.14)
        #expect(ClientSession.postActionStateRefreshDelay(for: .press(keys: ["escape"])) == 0.14)
        #expect(ClientSession.postActionStateRefreshDelay(for: .click(x: 10, y: 10, button: .left, count: 1)) == 0.22)
        #expect(ClientSession.postActionStateRefreshDelay(for: .press(keys: ["a"])) == nil)
        #expect(ClientSession.postActionStateRefreshDelay(for: .wait(ms: 200)) == nil)
    }

    // MARK: - Bounded Drive Typing Cadence & <15ms Cooperative Cancellation

    @Test func driveTypeCadenceStaysBoundedAcrossAllLengthRegimes() {
        // 1..120 chars: 1 char at a time @ 14 ms/char
        let short = Executor.driveTypeCadence(forLength: 1)
        let edge120 = Executor.driveTypeCadence(forLength: 120)
        #expect(short.charDelayUs == 14_000 && short.chunkDelayUs == 0)
        #expect(edge120.charDelayUs == 14_000 && edge120.chunkDelayUs == 0)

        // 121..300 chars: 1 char at a time @ 6 ms/char
        let mid150 = Executor.driveTypeCadence(forLength: 150)
        let edge300 = Executor.driveTypeCadence(forLength: 300)
        #expect(mid150.charDelayUs == 6_000 && mid150.chunkDelayUs == 0)
        #expect(edge300.charDelayUs == 6_000 && edge300.chunkDelayUs == 0)

        // 301..500 chars: 1 char at a time @ 5 ms/char
        let mid313 = Executor.driveTypeCadence(forLength: 313)
        let edge500 = Executor.driveTypeCadence(forLength: 500)
        #expect(mid313.charDelayUs == 5_000 && mid313.chunkDelayUs == 0)
        #expect(edge500.charDelayUs == 5_000 && edge500.chunkDelayUs == 0)

        // >500 chars: char-by-char @ 2 ms/char so Electron never drops 20-char chunks
        let huge = Executor.driveTypeCadence(forLength: 1200)
        #expect(huge.charDelayUs == 2_000 && huge.chunkDelayUs == 0)
    }

    // MARK: - Tab Bulletproofing: title-first matching, last-tab protection, tab keep

    @Test func tabCloseNeverWidensOntoActiveHostWhenTitlesMatchedAndProtectsLastTab() {
        // Active tab title is Prime Video, host is www.amazon.com; other tabs have "Amazon.com" in title.
        let tabs: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "Watch The Complete First Season | Prime", host: "www.amazon.com", active: true), "prime"),
            (ClientState.CDPTabInfo(index: 2, title: "Amazon.com: Shopping Cart", host: "", active: false), "amz2"),
            (ClientState.CDPTabInfo(index: 3, title: "Amazon.com: Deals", host: "", active: false), "amz3"),
        ]
        // Title matched tabs 2 & 3 -> MUST NOT widen onto tab 1 via host "www.amazon.com"!
        let matched = BrowserTabStrip.matchTabs(tabs, query: "Amazon.com", all: true)
        #expect(matched.map(\.value) == ["amz2", "amz3"])

        // When NO title matches, host fallback still works (e.g. tab switch "github.com").
        let hostTabs: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "Pull Requests", host: "github.com", active: true), "gh"),
            (ClientState.CDPTabInfo(index: 2, title: "Inbox", host: "mail.google.com", active: false), "gm"),
        ]
        #expect(BrowserTabStrip.matchTabs(hostTabs, query: "github.com", all: false).map(\.value) == ["gh"])

        // Last-tab protection helper: closing all 3 tabs leaves tab 1 open; closing only 1 tab returns nil.
        let allThree = BrowserTabStrip.orderForClose(tabs)
        let safeThree = BrowserTabStrip.protectLastTab(ordered: allThree, totalCount: 3, all: true)
        #expect(safeThree?.map(\.value) == ["amz3", "amz2"])
        let onlyOne = [(ClientState.CDPTabInfo(index: 1, title: "Amazon.com", host: "www.amazon.com", active: true), "only")]
        #expect(BrowserTabStrip.protectLastTab(ordered: onlyOne, totalCount: 1, all: true) == nil)

        // CDP end-to-end: `tab close "Amazon.com" all` leaves Prime untouched; all-match leaves 1 tab; single-tab returns last_tab_protected.
        let transport = Wave1CDPTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Watch The Complete First Season | Prime",
                      url: "https://www.amazon.com/gp/video/detail/1",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1"),
            CDPTarget(id: "t2", type: "page", title: "Amazon.com: Cart",
                      url: "https://www.amazon.com/cart",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t2"),
            CDPTarget(id: "t3", type: "page", title: "Amazon.com: Deals",
                      url: "https://www.amazon.com/deals",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t3"),
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 801 }
        let exec = Executor(mode: .drive)
        exec.cdp = bridge
        exec.frontmostPID = { 801 }

        let closeAmz = exec.execute(.tab(action: .close, query: "Amazon.com", all: true), mapping: nil)
        #expect(closeAmz.ok && closeAmz.observed["closed"] == "2")
        #expect(transport.sent.compactMap { $0.params["targetId"] as? String } == ["t3", "t2"])

        // When every tab matches `tab close ... all`, drops leftmost so Chrome stays alive.
        transport.sent.removeAll()
        transport.targets = [
            CDPTarget(id: "a1", type: "page", title: "YouTube 1", url: "https://youtube.com/1",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/a1"),
            CDPTarget(id: "a2", type: "page", title: "YouTube 2", url: "https://youtube.com/2",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/a2"),
        ]
        bridge.invalidateCache()
        let keepOne = exec.execute(.tab(action: .close, query: "YouTube", all: true), mapping: nil)
        #expect(keepOne.ok && keepOne.observed["closed"] == "1")
        #expect(transport.sent.compactMap { $0.params["targetId"] as? String } == ["a2"])

        // Single remaining tab refuses with last_tab_protected.
        transport.sent.removeAll()
        transport.targets = [
            CDPTarget(id: "only1", type: "page", title: "YouTube Only", url: "https://youtube.com/only",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/only1"),
        ]
        bridge.invalidateCache()
        let protected = exec.execute(.tab(action: .close, query: "YouTube", all: true), mapping: nil)
        #expect(!protected.ok && protected.error == "last_tab_protected")
        #expect(transport.sent.isEmpty)
    }

    @Test func tabKeepClosesComplementRightToLeftForCDPAndAXHelpers() {
        let tabs: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "Prime Video", host: "amazon.com", active: true), "t1"),
            (ClientState.CDPTabInfo(index: 2, title: "GitHub", host: "github.com", active: false), "t2"),
            (ClientState.CDPTabInfo(index: 3, title: "YouTube", host: "youtube.com", active: false), "t3"),
            (ClientState.CDPTabInfo(index: 4, title: "Docs", host: "swift.org", active: false), "t4"),
        ]

        // AX / pure complement helper: keep by 1-based index, title, and "active"/"current"
        let keepByIdx = BrowserTabStrip.matchKeepTabs(tabs, query: "2")
        #expect(keepByIdx.kept.map(\.value) == ["t2"])
        #expect(keepByIdx.toClose.map(\.info.index) == [4, 3, 1])

        let keepActive = BrowserTabStrip.matchKeepTabs(tabs, query: "active")
        #expect(keepActive.kept.map(\.value) == ["t1"])
        #expect(keepActive.toClose.map(\.info.index) == [4, 3, 2])

        let keepCurrent = BrowserTabStrip.matchKeepTabs(tabs, query: "current")
        #expect(keepCurrent.kept.map(\.value) == ["t1"])
        #expect(keepCurrent.toClose.map(\.info.index) == [4, 3, 2])

        // CDP execution of `tab keep "Prime"` (equivalent to `tab close_others "Prime"`)
        let transport = Wave1CDPTransport()
        transport.targets = [
            CDPTarget(id: "t1", type: "page", title: "Prime Video", url: "https://amazon.com/prime",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t1"),
            CDPTarget(id: "t2", type: "page", title: "GitHub", url: "https://github.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t2"),
            CDPTarget(id: "t3", type: "page", title: "YouTube", url: "https://youtube.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/t3"),
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 802 }
        let exec = Executor(mode: .drive)
        exec.cdp = bridge
        exec.frontmostPID = { 802 }

        let keepOut = exec.execute(.tab(action: .keep, query: "Prime", all: false), mapping: nil)
        #expect(keepOut.ok && keepOut.via == "cdp-tab" && keepOut.observed["tab"] == "keep" && keepOut.observed["closed"] == "2")
        #expect(transport.sent.map(\.method) == ["Target.closeTarget", "Target.closeTarget"])
        #expect(transport.sent.compactMap { $0.params["targetId"] as? String } == ["t3", "t2"])

        // Unmatched query closes nothing and returns tab_not_found
        transport.sent.removeAll()
        let miss = exec.execute(.tab(action: .keep, query: "NoSuchTab", all: false), mapping: nil)
        #expect(!miss.ok && miss.error == "tab_not_found" && transport.sent.isEmpty)
    }

    @MainActor @Test func clientSessionReleasesIdleCaptureAfterFinishStopLiveAndDoneLabel() async {
        final class FakeCapturer: FrameProducer {
            var bound: ProcessIdentity? = nil
            var isStopped: Bool = false
            var onLog: ((String) -> Void)?
            var onError: ((String) -> Void)?
            var stops = 0
            func start() async throws {}
            func stop() { isStopped = true; stops += 1 }
            func markActionPosted() {}
        }

        func makeSession() -> (ClientSession, () -> [FakeCapturer]) {
            var cfg = SessionConfig()
            cfg.mode = .dryRun
            cfg.captureEnabled = true
            cfg.captureMode = .screen
            cfg.onDemandCapture = true
            cfg.osAwareness = false
            let s = ClientSession(config: cfg)
            s.isConnectionOpenOverride = { true }
            s.idleCaptureReleaseDelayOverride = 0.02
            var made: [FakeCapturer] = []
            s.makeScreenCapturer = { _, _, _, _ in
                let f = FakeCapturer()
                made.append(f)
                return f
            }
            return (s, { made })
        }

        // 1. After finish() with empty queue, idle capture release stops capturer
        let (s1, made1) = makeSession()
        s1.handle(Envelope(type: EventType.commands, ts: 1, data: [
            "cmds": [["cmd_id": "c_1", "line": "wait 1", "mode": "dry-run"]],
        ]))
        #expect(s1.capturer != nil && made1().count == 1)
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(s1.capturer == nil && made1()[0].isStopped)
        s1.close()

        // 2. After stopLive() even if planning was previously true, capture releases
        let (s2, made2) = makeSession()
        s2.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Working"]))
        s2.startLive(provider: "gemini-live:gemini-4-live")
        #expect(s2.capturer != nil)
        s2.stopLive()
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(s2.capturer == nil && made2().last?.isStopped == true)
        s2.close()

        // 3. LabelUpdated("Done") schedules idle release instead of re-starting capture
        let (s3, made3) = makeSession()
        s3.handle(Envelope(type: EventType.labelUpdated, ts: 1, data: ["label": "Working"]))
        #expect(s3.capturer != nil && made3().count == 1)
        s3.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: ["label": "Done"]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(s3.capturer == nil && made3()[0].isStopped)
        // Fresh "Done" while already released does NOT spin capture back up
        s3.handle(Envelope(type: EventType.labelUpdated, ts: 3, data: ["label": "Done"]))
        #expect(s3.capturer == nil && made3().count == 1)
        s3.close()
    }

    @Test func missionControlDetectionAndOpenEscapeExit() {
        let screen = CGSize(width: 1512, height: 982)
        // Normal Dock tile bar (wide but short) is NOT Mission Control
        let normalDock: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(920), "Width": CGFloat(1512), "Height": CGFloat(62)],
        ]]
        #expect(!Executor.detectMissionControl(windows: normalDock, mainDisplaySize: screen))

        // Mission Control backdrop: Dock window at layer >= 18 covering >= 80% W and >= 50% H
        let exposeBackdrop: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowLayer as String: 18,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(1512), "Height": CGFloat(982)],
        ]]
        #expect(Executor.detectMissionControl(windows: exposeBackdrop, mainDisplaySize: screen))

        // Executor.open in Drive mode posts Escape before performOpen when Mission Control is active
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, poster: poster)
        exec.isMissionControlActive = { true }
        var sleeps: [useconds_t] = []
        exec.driveSettleSleep = { sleeps.append($0) }
        exec.resolveOpen = { _ in .app(path: "/Applications/Safari.app") }
        var eventsAtOpen = 0
        exec.performOpen = { _, _ in
            eventsAtOpen = poster.log.count
            return nil
        }
        exec.runningPID = { _ in nil }
        let out = exec.execute(.open(target: "Safari"), mapping: nil)
        #expect(out.ok)
        #expect(eventsAtOpen == 2)
        #expect(poster.log.map { ($0.0.kind, $0.0.key) }.map { "\($0.0.rawValue):\($0.1 ?? "")" } == ["key_down:escape", "key_up:escape"])
        #expect(sleeps == [120_000])
    }

    @Test func driveModeTypingSettleAndElementVisibleTypingPreference() {
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, targetApp: "FixtureApp", poster: poster)
        exec.restrictClicksToTarget = false
        exec.frontmostPID = { 42 }
        exec.driveProbe = { (nil, nil, nil, nil) }
        var sleeps: [useconds_t] = []
        exec.driveSettleSleep = { sleeps.append($0) }

        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        _ = exec.execute(.click(x: 20, y: 20, button: .left, count: 1), mapping: m)
        _ = exec.execute(.type(text: "hi"), mapping: m)
        _ = exec.execute(.press(keys: ["return"]), mapping: m)
        #expect(sleeps == [35_000, 25_000])

        // typeIntoElement in Drive mode skips instant axInsert and types visibly via Drive events
        var axInsertCalled = false
        poster.clear()
        let out = exec.typeIntoElement("hello", pid: 42, mapping: m, focus: { true },
                                       axInsert: { axInsertCalled = true; return ExecOutcome(ok: true, via: "ax-insert") },
                                       clickCenter: { ExecOutcome(ok: true, via: "click") })
        #expect(out.ok && !axInsertCalled)
        #expect(poster.log.contains { $0.0.kind == .unicode && $0.0.text == "hello" })
    }

    @Test func cgEventPosterCancelsCooperativelyWithin15ms() async throws {
        let poster = CGEventPoster()
        poster.canPostCheck = { true }

        // 1. Pre-cancelled .unicode aborts immediately without posting any OS event.
        poster.shouldCancel = { true }
        #expect(throws: PostError.cancelled) {
            try poster.post(OSEvent(.unicode, text: "hello world"), to: .system)
        }

        // 2. Long .sleep aborts within <15 ms when shouldCancel flips mid-sleep.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        poster.shouldCancel = { cancelled.withLock { $0 } }
        let start = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(3)) {
            cancelled.withLock { $0 = true }
        }
        #expect(throws: PostError.cancelled) {
            try poster.post(OSEvent(.sleep, ms: 500), to: .system)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        #expect(elapsedMs < 35.0, "Expected cooperative cancel well below 500ms sleep, got \(elapsedMs)ms")
    }

    // MARK: - Live voice confirmation, counted tab close, robust Mission Control exit

    @MainActor @Test func liveActivityAndStateEventsNeverAutoDenyPendingConfirmation() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.osAwareness = false
        let session = ClientSession(config: cfg, overlay: overlay)

        var sentEnvelopes: [Envelope] = []
        session.connection.sentTap = { sentEnvelopes.append($0) }

        var resolved: [(String, Bool)] = []
        session.events.confirmResolved = { id, ok in resolved.append((id, ok)) }

        var buddyReplies: [(String, Bool)] = []
        overlay.model.onConfirm = { [weak session] id, ok in
            buddyReplies.append((id, ok))
            session?.replyConfirm(id: id, approved: ok)
        }

        // Brain issues a live confirmation request
        session.handle(Envelope(type: EventType.confirmRequest, ts: 1, data: [
            "confirm_id": "cf_live_1",
            "cmd_id": "c_1",
            "summary": "Send message",
            "countdown_s": 10,
        ]))
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.confirm?.id == "cf_live_1")

        sentEnvelopes.removeAll()

        // User starts speaking "Yes, do it." -> Gemini Live emits live.activity(who: "user", active: true)
        session.handle(Envelope(type: EventType.liveActivity, ts: 2, data: [
            "who": "user",
            "active": true,
        ]))
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.confirm?.id == "cf_live_1")
        #expect(buddyReplies.isEmpty)
        #expect(resolved.isEmpty)
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)

        // Concurrent live.state and unrelated task.updated(done) must also not auto-deny
        session.handle(Envelope(type: EventType.liveState, ts: 3, data: ["on": true]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 4, data: [
            "task_id": "t_old", "state": "done", "title": "Previous task", "origin": "user",
        ]))
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.confirm?.id == "cf_live_1")
        #expect(buddyReplies.isEmpty)
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)

        // Explicit approval afterwards still works and sends approved: true
        session.replyConfirm(id: "cf_live_1", approved: true)
        #expect(overlay.model.confirm == nil)
        #expect(resolved.count == 1 && resolved[0] == ("cf_live_1", true))
        let replies = sentEnvelopes.filter { $0.type == EventType.confirmReply }
        #expect(replies.count == 1)
        if case .object(let payload) = replies[0].data {
            #expect(payload["confirm_id"] == .string("cf_live_1"))
            #expect(payload["approved"] == .bool(true))
        } else {
            Issue.record("Expected object payload on confirm.reply")
        }
        session.close()
    }

    @Test func countedTabCloseClosesStrictlyRightmostNAndProtectsLastTab() {
        // Dry-run records count in observed
        let dry = Executor(mode: .dryRun)
        let dryOut = dry.execute(.tab(action: .close, query: "Google", all: false, count: 2), mapping: nil)
        #expect(dryOut.ok && dryOut.via == "dry-run" && dryOut.observed["count"] == "2")

        // Pure helper: 1 Gmail + 3 Google tabs -> `tab close "Google" 2` selects strictly rightmost 2 (indices 4, 3)
        let mixed: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "Inbox - Gmail", host: "mail.google.com", active: true), "gm"),
            (ClientState.CDPTabInfo(index: 2, title: "Google Search 1", host: "google.com", active: false), "g1"),
            (ClientState.CDPTabInfo(index: 3, title: "Google Search 2", host: "google.com", active: false), "g2"),
            (ClientState.CDPTabInfo(index: 4, title: "Google Search 3", host: "google.com", active: false), "g3"),
        ]
        if case .close(let selected) = BrowserTabStrip.planClose(mixed, query: "Google", all: false, count: 2) {
            #expect(selected.map(\.value) == ["g3", "g2"])
        } else {
            Issue.record("Expected .close with rightmost 2 Google tabs")
        }

        // CDP end-to-end: 1 Gmail + 3 Google tabs -> `tab close "Google" 2` closes strictly g3 & g2
        let transport = Wave1CDPTransport()
        transport.targets = [
            CDPTarget(id: "gm", type: "page", title: "Inbox - Gmail", url: "https://mail.google.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/gm"),
            CDPTarget(id: "g1", type: "page", title: "Google Search 1", url: "https://www.google.com/search?q=1",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/g1"),
            CDPTarget(id: "g2", type: "page", title: "Google Search 2", url: "https://www.google.com/search?q=2",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/g2"),
            CDPTarget(id: "g3", type: "page", title: "Google Search 3", url: "https://www.google.com/search?q=3",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/g3"),
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { pid, _ in pid == 805 }
        let exec = Executor(mode: .drive)
        exec.cdp = bridge
        exec.frontmostPID = { 805 }

        let closeTwo = exec.execute(.tab(action: .close, query: "Google", all: false, count: 2), mapping: nil)
        #expect(closeTwo.ok && closeTwo.via == "cdp-tab" && closeTwo.observed["closed"] == "2")
        #expect(transport.sent.compactMap { $0.params["targetId"] as? String } == ["g3", "g2"])

        // Last-tab protection when count >= totalTabs and every tab matches: closes 2, keeps tab 1 alive
        transport.sent.removeAll()
        transport.targets = [
            CDPTarget(id: "g1", type: "page", title: "Google 1", url: "https://www.google.com/1",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/g1"),
            CDPTarget(id: "g2", type: "page", title: "Google 2", url: "https://www.google.com/2",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/g2"),
            CDPTarget(id: "g3", type: "page", title: "Google 3", url: "https://www.google.com/3",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/g3"),
        ]
        bridge.invalidateCache()
        let closeFourOfThree = exec.execute(.tab(action: .close, query: "Google", all: false, count: 4), mapping: nil)
        #expect(closeFourOfThree.ok && closeFourOfThree.observed["closed"] == "2")
        #expect(transport.sent.compactMap { $0.params["targetId"] as? String } == ["g3", "g2"])

        // Single remaining tab refuses with last_tab_protected even for count == 1 or count == 2
        transport.sent.removeAll()
        transport.targets = [
            CDPTarget(id: "only1", type: "page", title: "Google Only", url: "https://www.google.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/only1"),
        ]
        bridge.invalidateCache()
        let protectedOne = exec.execute(.tab(action: .close, query: "Google", all: false, count: 1), mapping: nil)
        #expect(!protectedOne.ok && protectedOne.error == "last_tab_protected" && transport.sent.isEmpty)
        let protectedTwo = exec.execute(.tab(action: .close, query: "Google", all: false, count: 2), mapping: nil)
        #expect(!protectedTwo.ok && protectedTwo.error == "last_tab_protected" && transport.sent.isEmpty)
    }

    @Test func missionControlDetectionHandlesSpacesBarNamedWindowsAndRecentCtrlUp() {
        let screen = CGSize(width: 1512, height: 982)

        // (a) Top Spaces Bar: wide Dock window at layer >= 18 pinned near top (y <= 10, height >= 80)
        let spacesBar: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(1512), "Height": CGFloat(120)],
        ]]
        #expect(Executor.detectMissionControl(windows: spacesBar, mainDisplaySize: screen))

        // (b) Named Mission Control / Exposé / Spaces Bar Dock windows
        let namedMC: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Mission Control",
            kCGWindowLayer as String: 18,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(400), "Height": CGFloat(100)],
        ]]
        #expect(Executor.detectMissionControl(windows: namedMC, mainDisplaySize: screen))

        let namedExpose: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Exposé",
            kCGWindowLayer as String: 18,
        ]]
        #expect(Executor.detectMissionControl(windows: namedExpose, mainDisplaySize: screen))

        // Normal bottom/left/right Dock bars & desktop wallpaper must NEVER trigger false Escape
        let tallBottomDock: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(850), "Width": CGFloat(1512), "Height": CGFloat(132)],
        ]]
        #expect(!Executor.detectMissionControl(windows: tallBottomDock, mainDisplaySize: screen))

        let leftDock: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(72), "Height": CGFloat(982)],
        ]]
        #expect(!Executor.detectMissionControl(windows: leftDock, mainDisplaySize: screen))

        let rightDock: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(1440), "Y": CGFloat(0), "Width": CGFloat(72), "Height": CGFloat(982)],
        ]]
        #expect(!Executor.detectMissionControl(windows: rightDock, mainDisplaySize: screen))

        let wallpaper: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Desktop Picture",
            kCGWindowLayer as String: -2_147_483_623,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(1512), "Height": CGFloat(982)],
        ]]
        #expect(!Executor.detectMissionControl(windows: wallpaper, mainDisplaySize: screen))

        let hiddenOverlay: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Mission Control",
            kCGWindowAlpha as String: 0.0,
            kCGWindowLayer as String: 18,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(1512), "Height": CGFloat(982)],
        ]]
        #expect(!Executor.detectMissionControl(windows: hiddenOverlay, mainDisplaySize: screen))

        // (c) Recent `press control+up` triggers Escape on `open` even if WindowServer probe returns false
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, poster: poster)
        exec.isMissionControlActive = { false }
        var sleeps: [useconds_t] = []
        exec.driveSettleSleep = { sleeps.append($0) }
        exec.resolveOpen = { .app(path: "/Applications/\($0).app") }
        exec.performOpen = { _, _ in nil }
        exec.runningPID = { _ in nil }

        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt != nil)
        poster.clear()
        sleeps.removeAll()

        let openAfterMC = exec.execute(.open(target: "Slack"), mapping: nil)
        #expect(openAfterMC.ok)
        #expect(poster.log.map { "\($0.0.kind.rawValue):\($0.0.key ?? "")" } == ["key_down:escape", "key_up:escape"])
        #expect(sleeps == [120_000])
        #expect(exec.lastMissionControlTriggerAt == nil)

        // Second open immediately after does NOT send a spurious Escape
        poster.clear()
        sleeps.removeAll()
        _ = exec.execute(.open(target: "Safari"), mapping: nil)
        #expect(poster.log.isEmpty && sleeps.isEmpty)

        // `press escape` clears the pending trigger
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.press(keys: ["escape"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt == nil)
        poster.clear()
        _ = exec.execute(.open(target: "Slack"), mapping: nil)
        #expect(poster.log.isEmpty)

        // `click` clears the pending trigger
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))
        exec.driveProbe = { (nil, nil, nil, nil) }
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.click(x: 10, y: 10, button: .left, count: 1), mapping: m)
        #expect(exec.lastMissionControlTriggerAt == nil)
        poster.clear()
        _ = exec.execute(.open(target: "Slack"), mapping: nil)
        #expect(poster.log.isEmpty)

        // Expired (> 5 s) trigger does NOT send a spurious Escape
        exec.lastMissionControlTriggerAt = exec.clock.now() - 6.0
        poster.clear()
        _ = exec.execute(.open(target: "Slack"), mapping: nil)
        #expect(poster.log.isEmpty)
    }

    // MARK: - Adversarial diff review regression tests

    @MainActor @Test func liveStateOffClearsOrphanedLiveConfirmOnlyWhenWasLive() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.osAwareness = false
        let session = ClientSession(config: cfg, overlay: overlay)

        var sentEnvelopes: [Envelope] = []
        session.connection.sentTap = { sentEnvelopes.append($0) }

        var resolved: [(String, Bool)] = []
        session.events.confirmResolved = { id, ok in resolved.append((id, ok)) }

        overlay.model.onConfirm = { [weak session] id, ok in
            session?.replyConfirm(id: id, approved: ok)
        }

        // Case 1: Live is active (wasLive == true) with a persistent confirmation, then live drops with error.
        session.handle(Envelope(type: EventType.liveState, ts: 1, data: ["on": true]))
        session.handle(Envelope(type: EventType.confirmRequest, ts: 2, data: [
            "confirm_id": "cf_live_orphan",
            "cmd_id": "c_1",
            "summary": "Send email",
            "countdown_s": 0,
            "persistent": true,
        ]))
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.confirm?.id == "cf_live_orphan")
        sentEnvelopes.removeAll()

        session.handle(Envelope(type: EventType.liveState, ts: 3, data: [
            "on": false,
            "error": "Live connection lost",
        ]))
        #expect(overlay.model.confirm == nil)
        #expect(overlay.model.state == .error)
        #expect(overlay.model.labelText.contains("Live connection lost"))
        #expect(resolved.count == 1 && resolved[0] == ("cf_live_orphan", false))
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)

        // Case 2: Live is NOT active (!wasLive) while a non-Live confirmation is pending.
        // A failed Live startup (`live.state(on: false, error: ...)`) must NOT clear the unrelated confirm.
        resolved.removeAll()
        sentEnvelopes.removeAll()
        session.handle(Envelope(type: EventType.confirmRequest, ts: 4, data: [
            "confirm_id": "cf_nonlive_1",
            "cmd_id": "c_2",
            "summary": "Delete draft",
            "countdown_s": 10,
        ]))
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.confirm?.id == "cf_nonlive_1")

        session.handle(Envelope(type: EventType.liveState, ts: 5, data: [
            "on": false,
            "error": "Live startup failed",
        ]))
        #expect(overlay.model.confirm?.id == "cf_nonlive_1")
        #expect(overlay.model.state == .waiting)
        #expect(resolved.isEmpty)
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)

        session.close()
    }

    @MainActor @Test func labelUpdatedWorkingClearsConfirmWithoutDuplicateWireReply() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.osAwareness = false
        let session = ClientSession(config: cfg, overlay: overlay)

        var sentEnvelopes: [Envelope] = []
        session.connection.sentTap = { sentEnvelopes.append($0) }

        var resolved: [(String, Bool)] = []
        session.events.confirmResolved = { id, ok in resolved.append((id, ok)) }

        overlay.model.onConfirm = { [weak session] id, ok in
            session?.replyConfirm(id: id, approved: ok)
        }

        session.handle(Envelope(type: EventType.confirmRequest, ts: 1, data: [
            "confirm_id": "cf_voice_ok",
            "cmd_id": "c_1",
            "summary": "Send Slack message",
            "countdown_s": 0,
            "persistent": true,
        ]))
        #expect(overlay.model.state == .waiting)
        sentEnvelopes.removeAll()

        session.handle(Envelope(type: EventType.labelUpdated, ts: 2, data: [
            "label": "Working",
            "detail": "Sending",
        ]))
        #expect(overlay.model.confirm == nil)
        #expect(overlay.model.state == .working)
        #expect(resolved.count == 1 && resolved[0] == ("cf_voice_ok", true))
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)

        session.close()
    }

    @MainActor @Test func closeAndUserStopExitWaitingCleanlyDuringActiveConfirm() {
        // (a) userStop() transitions out of .waiting into .paused ("Stopped") with no duplicate confirm.reply
        let overlayStop = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.osAwareness = false
        let stopSession = ClientSession(config: cfg, overlay: overlayStop)
        var stopSent: [Envelope] = []
        stopSession.connection.sentTap = { stopSent.append($0) }
        var stopResolved: [(String, Bool)] = []
        stopSession.events.confirmResolved = { id, ok in stopResolved.append((id, ok)) }
        overlayStop.model.onConfirm = { [weak stopSession] id, ok in
            stopSession?.replyConfirm(id: id, approved: ok)
        }

        stopSession.handle(Envelope(type: EventType.confirmRequest, ts: 1, data: [
            "confirm_id": "cf_stop_1",
            "cmd_id": "c_1",
            "summary": "Submit form",
            "countdown_s": 0,
            "persistent": true,
        ]))
        #expect(overlayStop.model.state == .waiting)
        stopSent.removeAll()

        stopSession.userStop()
        #expect(overlayStop.model.confirm == nil)
        #expect(overlayStop.model.state == .paused)
        #expect(overlayStop.model.labelText == "Stopped")
        #expect(stopResolved.count == 1 && stopResolved[0] == ("cf_stop_1", false))
        #expect(stopSent.filter { $0.type == EventType.confirmReply }.isEmpty)
        stopSession.close()

        // (b) close() transitions out of .waiting into .idle with no duplicate confirm.reply
        let overlayClose = OverlayController()
        let closeSession = ClientSession(config: cfg, overlay: overlayClose)
        var closeSent: [Envelope] = []
        closeSession.connection.sentTap = { closeSent.append($0) }
        var closeResolved: [(String, Bool)] = []
        closeSession.events.confirmResolved = { id, ok in closeResolved.append((id, ok)) }
        overlayClose.model.onConfirm = { [weak closeSession] id, ok in
            closeSession?.replyConfirm(id: id, approved: ok)
        }

        closeSession.handle(Envelope(type: EventType.confirmRequest, ts: 1, data: [
            "confirm_id": "cf_close_1",
            "cmd_id": "c_2",
            "summary": "Delete file",
            "countdown_s": 0,
            "persistent": true,
        ]))
        #expect(overlayClose.model.state == .waiting)
        closeSent.removeAll()

        closeSession.close()
        #expect(overlayClose.model.confirm == nil)
        #expect(overlayClose.model.state == .idle)
        #expect(closeResolved.count == 1 && closeResolved[0] == ("cf_close_1", false))
        #expect(closeSent.filter { $0.type == EventType.confirmReply }.isEmpty)
    }

    @MainActor @Test func errorEventDuringActiveConfirmationDoesNotAutoDeny() {
        let overlay = OverlayController()
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.osAwareness = false
        let session = ClientSession(config: cfg, overlay: overlay)

        var sentEnvelopes: [Envelope] = []
        session.connection.sentTap = { sentEnvelopes.append($0) }

        var resolved: [(String, Bool)] = []
        session.events.confirmResolved = { id, ok in resolved.append((id, ok)) }

        var receivedErrors: [ErrorEvent] = []
        session.events.error = { receivedErrors.append($0) }

        overlay.model.onConfirm = { [weak session] id, ok in
            session?.replyConfirm(id: id, approved: ok)
        }

        session.handle(Envelope(type: EventType.confirmRequest, ts: 1, data: [
            "confirm_id": "cf_err_1",
            "cmd_id": "c_1",
            "summary": "Send payment",
            "countdown_s": 0,
            "persistent": true,
        ]))
        #expect(overlay.model.state == .waiting)
        sentEnvelopes.removeAll()

        session.handle(Envelope(type: EventType.error, ts: 2, data: [
            "code": "transient",
            "message": "Minor glitch",
        ]))
        #expect(overlay.model.state == .waiting)
        #expect(overlay.model.confirm?.id == "cf_err_1")
        #expect(resolved.isEmpty)
        #expect(sentEnvelopes.filter { $0.type == EventType.confirmReply }.isEmpty)
        #expect(receivedErrors.count == 1 && receivedErrors[0].code == "transient")

        session.close()
    }

    @Test func detectMissionControlHandlesMultiMonitorNotchAndZeroSizeWindows() {
        let screen = CGSize(width: 1512, height: 982)

        // Upper-monitor Dock at y = -100 with name "Dock" must NOT trigger Mission Control
        let upperMonitorDock: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(-100), "Width": CGFloat(1512), "Height": CGFloat(100)],
        ]]
        #expect(!Executor.detectMissionControl(windows: upperMonitorDock, mainDisplaySize: screen))

        // Notched-display Spaces Bar below menu bar at y = 37 (non-"Dock") MUST trigger Mission Control
        let notchedSpacesBar: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowLayer as String: 20,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(37), "Width": CGFloat(1512), "Height": CGFloat(120)],
        ]]
        #expect(Executor.detectMissionControl(windows: notchedSpacesBar, mainDisplaySize: screen))

        // Zero-size named Mission Control window must NOT trigger Mission Control
        let zeroSizeNamed: [[String: Any]] = [[
            kCGWindowOwnerName as String: "Dock",
            kCGWindowName as String: "Mission Control",
            kCGWindowLayer as String: 18,
            kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(0), "Height": CGFloat(0)],
        ]]
        #expect(!Executor.detectMissionControl(windows: zeroSizeNamed, mainDisplaySize: screen))
    }

    @Test func missionControlTriggerTogglesOnRepeatAndClearsOnReleaseAndReturn() {
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, poster: poster)
        exec.isMissionControlActive = { false }
        exec.driveProbe = { (nil, nil, nil, nil) }
        exec.performTab = { _, _, _, _ in ExecOutcome(ok: true, via: "ax-tab") }
        let m = Mapping(shotW: 100, shotH: 100, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1))

        // Double ctrl+up toggles lastMissionControlTriggerAt on then off
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt != nil)
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt == nil)

        // releaseAll() clears lastMissionControlTriggerAt even when no keys are held
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt != nil)
        _ = exec.releaseAll()
        #expect(exec.lastMissionControlTriggerAt == nil)

        // press return clears lastMissionControlTriggerAt
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt != nil)
        _ = exec.execute(.press(keys: ["return"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt == nil)

        // type, scroll, drag, tab, and press tab also clear lastMissionControlTriggerAt
        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.type(text: "ok"), mapping: m)
        #expect(exec.lastMissionControlTriggerAt == nil)

        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.scroll(x: 10, y: 10, dx: 0, dy: -5), mapping: m)
        #expect(exec.lastMissionControlTriggerAt == nil)

        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.drag(x1: 10, y1: 10, x2: 20, y2: 20), mapping: m)
        #expect(exec.lastMissionControlTriggerAt == nil)

        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.tab(action: .switchTab, query: "1", all: false), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt == nil)

        _ = exec.execute(.press(keys: ["control", "up"]), mapping: nil)
        _ = exec.execute(.press(keys: ["tab"]), mapping: nil)
        #expect(exec.lastMissionControlTriggerAt == nil)
    }

    @Test func planCloseHandlesNonPositiveCountAndCountExceedingMatches() {
        let mixed: [(info: ClientState.CDPTabInfo, value: String)] = [
            (ClientState.CDPTabInfo(index: 1, title: "Inbox - Gmail", host: "mail.google.com", active: true), "gm"),
            (ClientState.CDPTabInfo(index: 2, title: "Google Search 1", host: "google.com", active: false), "g1"),
            (ClientState.CDPTabInfo(index: 3, title: "Google Search 2", host: "google.com", active: false), "g2"),
        ]

        // count <= 0 returns .notFound
        if case .notFound = BrowserTabStrip.planClose(mixed, query: "Google", all: false, count: 0) {
            // expected
        } else {
            Issue.record("Expected .notFound for count == 0")
        }
        if case .notFound = BrowserTabStrip.planClose(mixed, query: "Google", all: false, count: -3) {
            // expected
        } else {
            Issue.record("Expected .notFound for count < 0")
        }

        // count > matches.count closes all matches right-to-left (leaving non-matching Gmail alive)
        if case .close(let selected) = BrowserTabStrip.planClose(mixed, query: "Google", all: false, count: 10) {
            #expect(selected.map(\.value) == ["g2", "g1"])
        } else {
            Issue.record("Expected .close with all 2 Google tabs right-to-left")
        }
    }

    // MARK: - Post-open Space-switch settle & pending state flush after wait

    @Test func driveModeOpenSpaceSwitchSettleCancellationAndPostSettleTimestamp() throws {
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, poster: poster)
        exec.isMissionControlActive = { false }
        exec.resolveOpen = { _ in .app(path: "/Applications/Notes.app") }
        exec.runningPID = { _ in 420 }
        exec.isRegularApp = { _ in true }
        exec.frontmostPID = { nil }
        exec.unminimizeApp = { _, _ in true }

        // 1. Space-switch polling: not on-screen before open, becomes on-screen after 2 poll steps
        //    (2 * 50 ms = 10 chunks of 10 ms), then performs 120 ms compositing settle (12 chunks of 10 ms)
        //    and stamps postedAt AFTER performOpen + settle.
        var sleeps: [useconds_t] = []
        var openFinishedAt = 0.0
        var settleFinishedAt = 0.0
        exec.performOpen = { _, _ in
            usleep(2_000)
            openFinishedAt = exec.clock.now()
            return nil
        }
        exec.driveSettleSleep = { us in
            sleeps.append(us)
            usleep(500)
            settleFinishedAt = exec.clock.now()
        }
        var onScreenChecks = 0
        exec.hasOnScreenWindows = { _ in
            onScreenChecks += 1
            // Call 1: pre-open check (false), Call 2: initial settle check (false),
            // Call 3: after 1st 50 ms step (false), Call 4: after 2nd 50 ms step (true).
            return onScreenChecks >= 4
        }

        let beforeOpen = exec.clock.now()
        let out = exec.execute(.open(target: "Notes"), mapping: nil)
        #expect(out.ok && out.via == "workspace")
        #expect(onScreenChecks == 4)
        #expect(sleeps.count == 22)
        #expect(sleeps.allSatisfy { $0 == 10_000 })
        #expect(sleeps.reduce(0, +) == 220_000)
        let postedAt = try #require(out.postedAt)
        #expect(openFinishedAt > beforeOpen)
        #expect(settleFinishedAt > openFinishedAt)
        #expect(postedAt >= settleFinishedAt)

        // 2. Already on-screen before open skips Space-switch settle completely.
        sleeps.removeAll()
        exec.hasOnScreenWindows = { _ in true }
        let alreadyVisible = exec.execute(.open(target: "Notes"), mapping: nil)
        #expect(alreadyVisible.ok && sleeps.isEmpty)

        // 3. performOpen failure returns immediately with ok: false and no settle sleeps.
        sleeps.removeAll()
        exec.hasOnScreenWindows = { _ in false }
        exec.performOpen = { _, _ in "open_failed" }
        let failed = exec.execute(.open(target: "Notes"), mapping: nil)
        #expect(!failed.ok && failed.error == "open_failed" && sleeps.isEmpty)

        // 4. Cooperative cancellation aborts polling mid-step within <=10 ms without compositing settle.
        sleeps.removeAll()
        exec.performOpen = { _, _ in nil }
        exec.hasOnScreenWindows = { _ in false }
        var cancelled = false
        exec.shouldCancel = { cancelled }
        exec.driveSettleSleep = { us in
            sleeps.append(us)
            if sleeps.count == 2 { cancelled = true }
        }
        _ = exec.execute(.open(target: "Notes"), mapping: nil)
        #expect(sleeps == [10_000, 10_000])

        // 4b. Cooperative cancellation also aborts mid-way through the 120 ms compositing settle.
        sleeps.removeAll()
        cancelled = false
        var compChecks = 0
        exec.hasOnScreenWindows = { _ in
            compChecks += 1
            return compChecks >= 2  // false pre-open, true on initial settle check
        }
        exec.driveSettleSleep = { us in
            sleeps.append(us)
            if sleeps.count == 3 { cancelled = true }
        }
        _ = exec.execute(.open(target: "Notes"), mapping: nil)
        #expect(sleeps == [10_000, 10_000, 10_000])

        // 5. Link open in Drive mode also settles when browser PID was not yet on-screen.
        sleeps.removeAll()
        cancelled = false
        exec.driveSettleSleep = { sleeps.append($0) }
        exec.frontmostBrowser = { nil }
        exec.defaultHandler = { _ in URL(fileURLWithPath: "/Applications/Safari.app") }
        exec.isBrowserApp = { _ in true }
        exec.runningPID = { $0.contains("Safari") ? 421 : nil }
        var linkChecks = 0
        exec.hasOnScreenWindows = { _ in
            linkChecks += 1
            // 1: pre-open, 2: link unminimize guard, 3: initial settle check, 4: after 1st poll step
            return linkChecks >= 4
        }
        let linkOut = exec.execute(.open(target: "https://example.com"), mapping: nil)
        #expect(linkOut.ok && sleeps.count == 17 && sleeps.allSatisfy { $0 == 10_000 } && sleeps.reduce(0, +) == 170_000)
    }

    @Test func openSkipsSettleForNonRegularOrZeroWindowAppsAndHonorsPreOpenCancellation() {
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, poster: poster)
        exec.isMissionControlActive = { false }
        exec.resolveOpen = { _ in .app(path: "/Applications/MenuBarTool.app") }
        exec.runningPID = { _ in 510 }
        exec.unminimizeApp = { _, _ in true }
        exec.hasOnScreenWindows = { _ in false }
        var openCalls = 0
        exec.performOpen = { _, _ in
            openCalls += 1
            return nil
        }
        var sleeps: [useconds_t] = []
        exec.driveSettleSleep = { sleeps.append($0) }

        // 1. Non-regular app (menubar / accessory) skips spaceSwitchSettle completely (0 sleeps).
        exec.isRegularApp = { _ in false }
        let accessoryOut = exec.execute(.open(target: "MenuBarTool"), mapping: nil)
        #expect(accessoryOut.ok && openCalls == 1 && sleeps.isEmpty)

        // 2. Regular app that is already frontmost with 0 layer-0 windows across all Spaces bails immediately (0 sleeps).
        openCalls = 0
        sleeps.removeAll()
        exec.isRegularApp = { _ in true }
        exec.frontmostPID = { 510 }
        exec.hasAnyLayerZeroWindows = { _ in false }
        let zeroWindowOut = exec.execute(.open(target: "MenuBarTool"), mapping: nil)
        #expect(zeroWindowOut.ok && openCalls == 1 && sleeps.isEmpty)

        // 3. Pre-performOpen cancellation returns ok: false, error: "cancelled" without invoking performOpen.
        openCalls = 0
        sleeps.removeAll()
        exec.shouldCancel = { true }
        let cancelledOut = exec.execute(.open(target: "MenuBarTool"), mapping: nil)
        #expect(!cancelledOut.ok && cancelledOut.error == "cancelled" && openCalls == 0 && sleeps.isEmpty)
    }

    @MainActor @Test func clientSessionFlushesPendingStatePublishBeforeCommandResultsAfterWait() async {
        var cfg = SessionConfig()
        cfg.mode = .drive
        cfg.driveConsent = true
        cfg.osAwareness = true
        cfg.captureMode = .screen
        cfg.captureEnabled = false
        let session = ClientSession(config: cfg)

        var apps: [OSContextMonitor.AppProbe] = [
            OSContextMonitor.AppProbe(pid: 101, name: "Finder", isFrontmost: true, hasOnScreenWindow: true),
        ]
        session.osContext.collectApps = { apps }
        session.osContext.collectCDPTabs = { _ in (nil, nil) }
        session.osContext.refreshNow()
        session.publishState()  // establish baseline lastState

        session.osContext.onChange = { [weak session] in
            session?.publishState()
        }

        var sent: [Envelope] = []
        session.connection.sentTap = { sent.append($0) }
        var done: [String: ExecOutcome] = [:]
        session.events.commandDone = { cmd, out in done[cmd.cmd_id] = out }

        // Start a wait command so session.busy == true
        session.handle(Envelope(type: EventType.commands, ts: 1, data: [
            "cmds": [["cmd_id": "c_wait_1", "line": "wait 80", "mode": "drive"]],
        ]))
        #expect(session.busy)

        // Simulate OS app switch arriving while busy during wait
        apps = [
            OSContextMonitor.AppProbe(pid: 202, name: "Notes", isFrontmost: true, hasOnScreenWindow: true),
            OSContextMonitor.AppProbe(pid: 101, name: "Finder", isFrontmost: false, hasOnScreenWindow: true),
        ]
        session.osContext.refreshNow()
        try? await Task.sleep(nanoseconds: 20_000_000)

        // Suppressed while busy, but latched in pendingStatePublish
        #expect(session.busy)
        #expect(session.pendingStatePublish)
        #expect(sent.filter { $0.type == EventType.clientState }.isEmpty)

        // Wait for `wait 80` to complete
        let deadline = Date().addingTimeInterval(1.5)
        while done["c_wait_1"] == nil && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(done["c_wait_1"]?.ok == true)
        #expect(!session.busy)
        #expect(!session.pendingStatePublish)

        // Fresh client.state MUST be flushed BEFORE command.results so the planner sees updated apps
        let stateIdx = sent.firstIndex { $0.type == EventType.clientState }
        let resultIdx = sent.firstIndex { $0.type == EventType.commandResults }
        #expect(stateIdx != nil && resultIdx != nil)
        if let stateIdx, let resultIdx {
            #expect(stateIdx < resultIdx)
            if case .object(let payload) = sent[stateIdx].data,
               case .array(let running)? = payload["running_apps"]
            {
                let names: [String] = running.compactMap { item in
                    if case .object(let obj) = item, case .string(let n)? = obj["name"] { return n }
                    return nil
                }
                #expect(names.contains("Notes"))
            } else {
                Issue.record("Expected flushed client.state to carry updated running_apps")
            }
        }
        session.close()

        // Private-mode isolation: flushing after wait never leaks running_apps
        var privCfg = SessionConfig()
        privCfg.mode = .background
        privCfg.captureMode = .app
        privCfg.targetApp = "FixtureApp"
        privCfg.osAwareness = true
        privCfg.captureEnabled = false
        let priv = ClientSession(config: privCfg)
        priv.osContext.isPrivateMode = true
        priv.osContext.collectApps = {
            [OSContextMonitor.AppProbe(pid: 303, name: "SecretApp", isFrontmost: true, hasOnScreenWindow: true)]
        }
        priv.osContext.collectCDPTabs = { _ in (nil, nil) }
        priv.osContext.refreshNow()

        var privSent: [Envelope] = []
        priv.connection.sentTap = { privSent.append($0) }
        var privDone: [String: ExecOutcome] = [:]
        priv.events.commandDone = { cmd, out in privDone[cmd.cmd_id] = out }

        priv.handle(Envelope(type: EventType.commands, ts: 2, data: [
            "cmds": [["cmd_id": "c_priv_wait", "line": "wait 30", "mode": "background"]],
        ]))
        priv.publishState()  // skipped while busy -> latches pendingStatePublish
        #expect(priv.pendingStatePublish)

        let privDeadline = Date().addingTimeInterval(1.5)
        while privDone["c_priv_wait"] == nil && Date() < privDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(privDone["c_priv_wait"]?.ok == true)
        #expect(!priv.pendingStatePublish)
        for env in privSent where env.type == EventType.clientState {
            if case .object(let payload) = env.data {
                #expect(payload["running_apps"] == nil)
            }
        }
        priv.close()
    }

    // MARK: - Electron/Web Overlay Placeholder AX Attachment

    @Test func overlayPlaceholderAttachesToEmptyTextAreasIncludingSideBySideAndClips() {
        let leftFrame = CGRect(x: 40, y: 120, width: 280, height: 48)
        let rightFrame = CGRect(x: 340, y: 120, width: 280, height: 48)
        var elements: [AXElementInfo] = [
            AXElementInfo(role: "AXTextArea", label: "text input", x: 40, y: 120, w: 280, h: 48),
            AXElementInfo(role: "AXTextArea", label: "text input", x: 340, y: 120, w: 280, h: 48),
        ]
        var emptyEditables: [(index: Int, frame: CGRect)] = [
            (index: 0, frame: leftFrame),
            (index: 1, frame: rightFrame),
        ]

        // Unrelated static text far away never invokes fetchValue (zero IPC overhead).
        var fetchCalls = 0
        let farHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 10, y: 10, width: 120, height: 20),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Header title" }
        )
        #expect(farHit == nil && fetchCalls == 0)

        // Whitespace-only overlay does not attach and leaves slot open for the real placeholder.
        let blankHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 48, y: 130, width: 180, height: 20),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "   \n\t  " }
        )
        #expect(blankHit == nil && fetchCalls == 1 && elements[0].placeholder == nil && emptyEditables.count == 2)

        // Side-by-side left AXTextArea gets its own trimmed overlay placeholder.
        let leftHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 48, y: 130, width: 200, height: 22),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "  Ask anything...  \n" }
        )
        #expect(leftHit == 0 && fetchCalls == 2)
        #expect(elements[0].placeholder == "Ask anything...")
        #expect(elements[0].label == "text input")  // only placeholder metadata updated
        #expect(elements[1].placeholder == nil)
        #expect(emptyEditables.count == 1)

        // Second overlay over already-filled left box is ignored without invoking fetchValue (first valid wins).
        let duplicateLeft = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 50, y: 132, width: 150, height: 20),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Should never overwrite" }
        )
        #expect(duplicateLeft == nil && fetchCalls == 2 && elements[0].placeholder == "Ask anything...")

        // Side-by-side right AXTextArea gets its own overlay placeholder, trimmed and clipped to 120 chars.
        let longText = "   " + String(repeating: "B", count: 140) + "   "
        let rightHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 348, y: 130, width: 220, height: 22),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return longText }
        )
        #expect(rightHit == 1 && fetchCalls == 3)
        #expect(elements[1].placeholder == String(repeating: "B", count: 120))
        #expect(elements[0].placeholder == "Ask anything...")
        #expect(emptyEditables.isEmpty)
    }

    @Test func overlayPlaceholderSkipsSecureFieldsAndNonEmptyEditables() {
        // Candidate guard checks role, subrole, editability, placeholder, and value.
        #expect(AXSearch.isOverlayPlaceholderCandidate(
            role: "AXTextArea", isEditable: true, placeholder: "", value: ""
        ))
        #expect(AXSearch.isOverlayPlaceholderCandidate(
            role: "AXGroup", isEditable: true, placeholder: nil, value: nil
        ))
        #expect(!AXSearch.isOverlayPlaceholderCandidate(
            role: "AXGroup", isEditable: false, placeholder: "", value: ""
        ))
        #expect(!AXSearch.isOverlayPlaceholderCandidate(
            role: "AXSecureTextField", isEditable: true, placeholder: "", value: ""
        ))
        #expect(!AXSearch.isOverlayPlaceholderCandidate(
            role: "AXTextField", subrole: "AXSecureTextField", isEditable: true, placeholder: "", value: ""
        ))
        #expect(!AXSearch.isOverlayPlaceholderCandidate(
            role: "AXTextArea", isEditable: true, placeholder: "Existing", value: ""
        ))
        #expect(!AXSearch.isOverlayPlaceholderCandidate(
            role: "AXTextArea", isEditable: true, placeholder: "", value: "Typed text"
        ))

        // Direct attachment guard also refuses AXSecureTextField and non-empty editables without calling fetchValue.
        let f1 = CGRect(x: 20, y: 20, width: 240, height: 40)
        let f2 = CGRect(x: 20, y: 80, width: 240, height: 40)
        let f3 = CGRect(x: 20, y: 140, width: 240, height: 40)
        var elements: [AXElementInfo] = [
            AXElementInfo(role: "AXSecureTextField", x: 20, y: 20, w: 240, h: 40),
            AXElementInfo(role: "AXTextArea", placeholder: "Already set", x: 20, y: 80, w: 240, h: 40),
            AXElementInfo(role: "AXTextArea", value: "User draft", x: 20, y: 140, w: 240, h: 40),
        ]
        var emptyEditables: [(index: Int, frame: CGRect)] = [
            (index: 0, frame: f1),
            (index: 1, frame: f2),
            (index: 2, frame: f3),
        ]
        var fetchCalls = 0
        for frame in [f1, f2, f3] {
            let hit = AXSearch.attachOverlayPlaceholder(
                staticFrame: frame.insetBy(dx: 8, dy: 8),
                emptyEditables: &emptyEditables,
                elements: &elements,
                fetchValue: { fetchCalls += 1; return "Overlay text" }
            )
            #expect(hit == nil)
        }
        #expect(fetchCalls == 0)
        #expect(elements[0].placeholder == nil)
        #expect(elements[1].placeholder == "Already set")
        #expect(elements[2].placeholder == nil)
    }

    @Test func overlayPlaceholderRejectsHugePageSpanningStaticText() {
        let boxFrame = CGRect(x: 100, y: 400, width: 300, height: 44)
        var elements: [AXElementInfo] = [
            AXElementInfo(role: "AXTextArea", x: 100, y: 400, w: 300, h: 44),
        ]
        var emptyEditables: [(index: Int, frame: CGRect)] = [
            (index: 0, frame: boxFrame),
        ]
        var fetchCalls = 0

        // Huge page-spanning AXStaticText intersects the box, but exceeds width/height + 24 guard.
        let hugePageHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Entire page backdrop text" }
        )
        #expect(hugePageHit == nil && fetchCalls == 0 && elements[0].placeholder == nil)

        // Wide banner intersecting horizontally (> width + 24) is also rejected.
        let wideBannerHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 50, y: 405, width: 325, height: 30),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Wide banner" }
        )
        #expect(wideBannerHit == nil && fetchCalls == 0 && elements[0].placeholder == nil)

        // Tall column intersecting vertically (> height + 24) is also rejected.
        let tallColumnHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 110, y: 380, width: 200, height: 69),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Tall column" }
        )
        #expect(tallColumnHit == nil && fetchCalls == 0 && elements[0].placeholder == nil)

        // Properly bounded centered overlay within +24 margin still succeeds afterwards.
        let validHit = AXSearch.attachOverlayPlaceholder(
            staticFrame: CGRect(x: 88, y: 388, width: 324, height: 68),
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Message #general" }
        )
        #expect(validHit == 0 && fetchCalls == 1 && elements[0].placeholder == "Message #general")
    }

    @Test func overlayMatchesEditableRejectsBorderGrazingAdjacentLabels() {
        let boxFrame = CGRect(x: 100, y: 400, width: 300, height: 44)

        // 1px border-grazing label directly above the AXTextArea (y: 381..401 -> 1px overlap)
        let grazingAbove = CGRect(x: 100, y: 381, width: 120, height: 20)
        #expect(!AXSearch.overlayMatchesEditable(staticFrame: grazingAbove, editableFrame: boxFrame))

        // 1px border-grazing label directly below the AXTextArea (y: 443..463 -> 1px overlap)
        let grazingBelow = CGRect(x: 100, y: 443, width: 120, height: 20)
        #expect(!AXSearch.overlayMatchesEditable(staticFrame: grazingBelow, editableFrame: boxFrame))

        // 1px border-grazing label to the left of the AXTextArea (x: 21..101 -> 1px overlap)
        let grazingLeft = CGRect(x: 21, y: 410, width: 80, height: 20)
        #expect(!AXSearch.overlayMatchesEditable(staticFrame: grazingLeft, editableFrame: boxFrame))

        // Centered overlay inside the AXTextArea passes cleanly
        let centered = CGRect(x: 112, y: 412, width: 180, height: 20)
        #expect(AXSearch.overlayMatchesEditable(staticFrame: centered, editableFrame: boxFrame))

        // End-to-end attachOverlayPlaceholder ignores grazing labels without calling fetchValue, then attaches centered overlay
        var elements: [AXElementInfo] = [
            AXElementInfo(role: "AXTextArea", x: 100, y: 400, w: 300, h: 44),
        ]
        var emptyEditables: [(index: Int, frame: CGRect)] = [
            (index: 0, frame: boxFrame),
        ]
        var fetchCalls = 0
        for labelFrame in [grazingAbove, grazingBelow, grazingLeft] {
            let hit = AXSearch.attachOverlayPlaceholder(
                staticFrame: labelFrame,
                emptyEditables: &emptyEditables,
                elements: &elements,
                fetchValue: { fetchCalls += 1; return "Adjacent Form Label" }
            )
            #expect(hit == nil)
        }
        #expect(fetchCalls == 0 && elements[0].placeholder == nil)

        let attached = AXSearch.attachOverlayPlaceholder(
            staticFrame: centered,
            emptyEditables: &emptyEditables,
            elements: &elements,
            fetchValue: { fetchCalls += 1; return "Write a reply..." }
        )
        #expect(attached == 0 && fetchCalls == 1 && elements[0].placeholder == "Write a reply...")
    }

    @MainActor @Test func clientSessionQueuedBatchPreservesPendingStatePublishUntilBusyClears() async {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.osAwareness = true
        cfg.captureMode = .screen
        cfg.captureEnabled = false
        let session = ClientSession(config: cfg)
        session.simulation.resolveOpen = { _ in .app(path: "/Applications/Notes.app") }

        var apps: [OSContextMonitor.AppProbe] = [
            OSContextMonitor.AppProbe(pid: 101, name: "Finder", isFrontmost: true, hasOnScreenWindow: true),
        ]
        session.osContext.collectApps = { apps }
        session.osContext.collectCDPTabs = { _ in (nil, nil) }
        session.osContext.refreshNow()
        session.publishState()  // establish baseline lastState

        var sent: [Envelope] = []
        session.connection.sentTap = { sent.append($0) }
        var doneOrder: [String] = []
        var pendingAfterOpen: Bool? = nil
        var busyAfterOpen: Bool? = nil
        var stateCountAfterOpen: Int? = nil

        session.events.commandDone = { cmd, _ in
            doneOrder.append(cmd.cmd_id)
            if cmd.cmd_id == "c_open" {
                pendingAfterOpen = session.pendingStatePublish
                busyAfterOpen = session.busy
                stateCountAfterOpen = sent.filter { $0.type == EventType.clientState }.count
                // Update OS snapshot so publishState() emits a fresh client.state once busy clears.
                apps = [
                    OSContextMonitor.AppProbe(pid: 202, name: "Notes", isFrontmost: true, hasOnScreenWindow: true),
                ]
                session.osContext.refreshNow()
            }
        }

        // Batch 1: [open "Notes", wait 40] -> open latches pendingStatePublish while busy; flushes when wait completes.
        session.handle(Envelope(type: EventType.commands, ts: 1, data: [
            "cmds": [
                ["cmd_id": "c_open", "line": "open \"Notes\"", "mode": "dry-run"],
                ["cmd_id": "c_wait", "line": "wait 40", "mode": "dry-run"],
            ],
        ]))

        let deadline1 = Date().addingTimeInterval(1.5)
        while doneOrder.count < 2 && Date() < deadline1 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(doneOrder == ["c_open", "c_wait"])
        #expect(busyAfterOpen == true)
        #expect(pendingAfterOpen == true)
        #expect(stateCountAfterOpen == 0)
        #expect(!session.busy)
        #expect(!session.pendingStatePublish)

        // client.state must be flushed before the final command's command.results
        let stateIdx1 = sent.firstIndex { $0.type == EventType.clientState }
        let lastResultIdx1 = sent.lastIndex { $0.type == EventType.commandResults }
        #expect(stateIdx1 != nil && lastResultIdx1 != nil)
        if let stateIdx1, let lastResultIdx1 {
            #expect(stateIdx1 < lastResultIdx1)
        }

        // Batch 2: [open "Notes", press a] -> trailing non-wait/open/tab command still flushes latched state!
        sent.removeAll()
        doneOrder.removeAll()
        var pendingAfterOpen2: Bool? = nil
        session.events.commandDone = { cmd, _ in
            doneOrder.append(cmd.cmd_id)
            if cmd.cmd_id == "c_open_2" {
                pendingAfterOpen2 = session.pendingStatePublish
                apps = [
                    OSContextMonitor.AppProbe(pid: 203, name: "Safari", isFrontmost: true, hasOnScreenWindow: true),
                ]
                session.osContext.refreshNow()
            }
        }
        session.handle(Envelope(type: EventType.commands, ts: 2, data: [
            "cmds": [
                ["cmd_id": "c_open_2", "line": "open \"Notes\"", "mode": "dry-run"],
                ["cmd_id": "c_press_2", "line": "press a", "mode": "dry-run"],
            ],
        ]))

        let deadline2 = Date().addingTimeInterval(1.5)
        while doneOrder.count < 2 && Date() < deadline2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(doneOrder == ["c_open_2", "c_press_2"])
        #expect(pendingAfterOpen2 == true)
        #expect(!session.busy)
        #expect(!session.pendingStatePublish)
        let stateIdx2 = sent.firstIndex { $0.type == EventType.clientState }
        let lastResultIdx2 = sent.lastIndex { $0.type == EventType.commandResults }
        #expect(stateIdx2 != nil && lastResultIdx2 != nil)
        if let stateIdx2, let lastResultIdx2 {
            #expect(stateIdx2 < lastResultIdx2)
        }

        session.close()
    }

    // MARK: - Speaker-Only AEC (AudioOutputRoute, Multi-Channel PCMConverter, MicStreamer Route/Generation Guard)

    @Test func audioOutputRouteNeedsEchoCancellationCoversAllDeviceTypes() {
        // nil -> false
        #expect(!AudioOutputRoute.needsEchoCancellation(for: nil))

        // MacBook built-in speakers ('ispk') -> true
        let macSpeakers = OutputDeviceInfo(
            id: 10,
            transportType: kAudioDeviceTransportTypeBuiltIn,
            dataSource: AudioOutputRoute.builtInSpeakersDataSource,
            name: "MacBook Pro Speakers"
        )
        #expect(AudioOutputRoute.needsEchoCancellation(for: macSpeakers))

        // Built-in 3.5mm headphones ('hdpn') -> false (both named and generic built-in jack)
        let builtInPhones = OutputDeviceInfo(
            id: 10,
            transportType: kAudioDeviceTransportTypeBuiltIn,
            dataSource: AudioOutputRoute.builtInHeadphonesDataSource,
            name: "External Headphones"
        )
        let builtInJackUnnamed = OutputDeviceInfo(
            id: 10,
            transportType: kAudioDeviceTransportTypeBuiltIn,
            dataSource: AudioOutputRoute.builtInHeadphonesDataSource,
            name: "Built-in Output"
        )
        #expect(!AudioOutputRoute.needsEchoCancellation(for: builtInPhones))
        #expect(!AudioOutputRoute.needsEchoCancellation(for: builtInJackUnnamed))

        // Bluetooth / Bluetooth LE (AirPods, BT speakers/headphones) -> false (never kick into HFP)
        let btClassic = OutputDeviceInfo(
            id: 20,
            transportType: kAudioDeviceTransportTypeBluetooth,
            dataSource: 0,
            name: "User's AirPods Pro"
        )
        let btLE = OutputDeviceInfo(
            id: 21,
            transportType: kAudioDeviceTransportTypeBluetoothLE,
            dataSource: 0,
            name: "BT Audio Device"
        )
        #expect(!AudioOutputRoute.needsEchoCancellation(for: btClassic))
        #expect(!AudioOutputRoute.needsEchoCancellation(for: btLE))

        // Virtual / Aggregate / AutoAggregate / AirPlay drivers -> false
        let blackHole = OutputDeviceInfo(
            id: 30,
            transportType: kAudioDeviceTransportTypeVirtual,
            dataSource: 0,
            name: "BlackHole 2ch"
        )
        let loopback = OutputDeviceInfo(
            id: 31,
            transportType: kAudioDeviceTransportTypeAggregate,
            dataSource: 0,
            name: "Loopback Audio"
        )
        let autoAggregate = OutputDeviceInfo(
            id: 32,
            transportType: kAudioDeviceTransportTypeAutoAggregate,
            dataSource: 0,
            name: "CADefaultDeviceAggregate-1"
        )
        let airplaySpeaker = OutputDeviceInfo(
            id: 43,
            transportType: kAudioDeviceTransportTypeAirPlay,
            dataSource: 0,
            name: "Office HomePod"
        )
        #expect(!AudioOutputRoute.needsEchoCancellation(for: blackHole))
        #expect(!AudioOutputRoute.needsEchoCancellation(for: loopback))
        #expect(!AudioOutputRoute.needsEchoCancellation(for: autoAggregate))
        #expect(!AudioOutputRoute.needsEchoCancellation(for: airplaySpeaker))

        // External speakers (DisplayPort, HDMI, USB) -> true
        let studioDisplay = OutputDeviceInfo(
            id: 40,
            transportType: kAudioDeviceTransportTypeDisplayPort,
            dataSource: 0,
            name: "Studio Display Speakers"
        )
        let usbSpeakers = OutputDeviceInfo(
            id: 41,
            transportType: kAudioDeviceTransportTypeUSB,
            dataSource: 0,
            name: "Audioengine A2+ Speakers"
        )
        let hdmiSpeakers = OutputDeviceInfo(
            id: 42,
            transportType: kAudioDeviceTransportTypeHDMI,
            dataSource: 0,
            name: "LG UltraFine Display Audio"
        )
        #expect(AudioOutputRoute.needsEchoCancellation(for: studioDisplay))
        #expect(AudioOutputRoute.needsEchoCancellation(for: usbSpeakers))
        #expect(AudioOutputRoute.needsEchoCancellation(for: hdmiSpeakers))

        // USB / wired headsets and popular headphone models by name (case-insensitive) -> false
        let namedHeadphones = [
            "HyperX Cloud Headset",
            "USB-C EarPods",
            "Sony WH-1000XM5",
            "Sony wf-1000xm4",
            "Bose QuietComfort Ultra",
            "Bose QC35 II",
            "Bose qc45",
            "Bose NC 700",
            "Beats Studio Pro",
            "Pixel Buds Pro",
            "Sennheiser Earbuds",
            "Sennheiser HD 650 Headphones",
        ]
        for name in namedHeadphones {
            let dev = OutputDeviceInfo(
                id: 50,
                transportType: kAudioDeviceTransportTypeUSB,
                dataSource: 0,
                name: name
            )
            #expect(!AudioOutputRoute.needsEchoCancellation(for: dev), "Expected AEC off for \(name)")
        }
    }

    @Test func pcmConverterHandlesMultiChannel3And4ChannelFloatBuffersWithoutSilence() throws {
        func makeMultiChannelSine(channels: AVAudioChannelCount, layoutTag: AudioChannelLayoutTag) throws -> (AVAudioFormat, AVAudioPCMBuffer) {
            let layout = try #require(AVAudioChannelLayout(layoutTag: layoutTag))
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                interleaved: false,
                channelLayout: layout
            )
            let frames: AVAudioFrameCount = 2_400 // 50 ms at 48 kHz
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buf.frameLength = frames
            let ptrs = try #require(buf.floatChannelData)
            // Put non-zero 440 Hz sine on channel 0 (simulating VP mono voice in ch0 of multi-channel bus).
            for i in 0..<Int(frames) {
                ptrs[0][i] = Float(0.4 * sin(2.0 * .pi * 440.0 * Double(i) / 48_000.0))
                for ch in 1..<Int(channels) {
                    ptrs[ch][i] = 0
                }
            }
            return (format, buf)
        }

        // 1. 3-channel standard layout (MPEG 3.0 A) -> non-zero RMS output
        let (fmt3, buf3) = try makeMultiChannelSine(channels: 3, layoutTag: kAudioChannelLayoutTag_MPEG_3_0_A)
        let conv3 = try #require(PCMConverter(from: fmt3))
        let out3 = conv3.convert(buf3)
        #expect(!out3.isEmpty)
        #expect(AudioLevel.rms(out3) > 0.1)

        // 2. 4-channel standard layout (Quadraphonic) -> non-zero RMS output
        let (fmt4, buf4) = try makeMultiChannelSine(channels: 4, layoutTag: kAudioChannelLayoutTag_Quadraphonic)
        let conv4 = try #require(PCMConverter(from: fmt4))
        let out4 = conv4.convert(buf4)
        #expect(!out4.isEmpty)
        #expect(AudioLevel.rms(out4) > 0.1)

        // 3. 3-channel discrete layout -> non-zero RMS output
        let (fmt3d, buf3d) = try makeMultiChannelSine(channels: 3, layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)
        let conv3d = try #require(PCMConverter(from: fmt3d))
        let out3d = conv3d.convert(buf3d)
        #expect(!out3d.isEmpty)
        #expect(AudioLevel.rms(out3d) > 0.1)

        // 4. 4-channel discrete layout -> non-zero RMS output
        let (fmt4d, buf4d) = try makeMultiChannelSine(channels: 4, layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)
        let conv4d = try #require(PCMConverter(from: fmt4d))
        let out4d = conv4d.convert(buf4d)
        #expect(!out4d.isEmpty)
        #expect(AudioLevel.rms(out4d) > 0.1)
    }

    @Test func micStreamerRouteChangeDebounceGenerationGuardAndFailSoftFallback() async throws {
        // 1. Fail-soft fallback: VP throws -> retries once with wantVP == false and succeeds.
        struct FakeVPError: Error {}
        var attempts: [Bool] = []
        let fallback = try MicStreamer.startWithFailSoftFallback(wantVP: true) { wantVP in
            attempts.append(wantVP)
            if wantVP { throw FakeVPError() }
            return "plain-engine"
        }
        #expect(attempts == [true, false])
        #expect(fallback.result == "plain-engine" && !fallback.vpActive)

        // CancellationError never retries with wantVP == false.
        var cancelAttempts: [Bool] = []
        #expect(throws: CancellationError.self) {
            _ = try MicStreamer.startWithFailSoftFallback(wantVP: true) { wantVP in
                cancelAttempts.append(wantVP)
                throw CancellationError()
            }
        }
        #expect(cancelAttempts == [true])

        // 2. stop() cancels a pending debounced route restart and stale generation never restarts.
        let mic = MicStreamer(chunkMs: 20)
        mic.routeChangeDebounceMs = 40
        let restarts = OSAllocatedUnfairLock(initialState: [Bool]())
        let vpEvents = OSAllocatedUnfairLock(initialState: [Bool]())
        let wantSpeakerVP = OSAllocatedUnfairLock(initialState: false)

        mic.shouldEnableVoiceProcessing = { wantSpeakerVP.withLock { $0 } }
        mic.onVoiceProcessingChanged = { active in vpEvents.withLock { $0.append(active) } }
        mic.isEngineRunningCheck = { true }
        mic.engineRestartHandler = { wantVP, stillValid in
            guard stillValid() else { return nil }
            restarts.withLock { $0.append(wantVP) }
            return (ok: true, vpActive: wantVP)
        }

        // Start simulated session with VP=true (speakers), then flip route to headphones (false)
        // and immediately stop() BEFORE the 40 ms debounce fires.
        let gen1 = mic.simulateRunningForTesting(vpActive: true)
        wantSpeakerVP.withLock { $0 = false }
        mic.scheduleRouteChange(expectedGeneration: gen1)
        #expect(mic.hasPendingRouteWorkForTesting)

        mic.stop()
        #expect(!mic.running)
        #expect(!mic.hasPendingRouteWorkForTesting)

        // Wait past debounce window + flush queue -> ZERO restarts may have occurred.
        try? await Task.sleep(nanoseconds: 90_000_000)
        mic.flushEngineQueueForTesting()
        #expect(restarts.withLock { $0 }.isEmpty)
        #expect(!mic.running && !mic.voiceProcessingActive)

        // Directly firing performRouteRestart with stale gen1 while stopped must be a no-op.
        mic.performRouteRestart(expectedGeneration: gen1)
        #expect(restarts.withLock { $0 }.isEmpty)
        #expect(!mic.running)

        // 3. New generation ignores stale gen1 and coalesces rapid route changes into one restart.
        let gen2 = mic.simulateRunningForTesting(vpActive: false)
        wantSpeakerVP.withLock { $0 = true }

        // Stale gen1 does nothing even while gen2 is running.
        mic.scheduleRouteChange(expectedGeneration: gen1)
        #expect(!mic.hasPendingRouteWorkForTesting)
        mic.performRouteRestart(expectedGeneration: gen1)
        #expect(restarts.withLock { $0 }.isEmpty)

        // Multiple rapid route changes for gen2 coalesce into a single restart toggling VP false -> true.
        mic.scheduleRouteChange(expectedGeneration: gen2)
        mic.scheduleRouteChange(expectedGeneration: gen2)
        mic.scheduleRouteChange(expectedGeneration: gen2)
        try? await Task.sleep(nanoseconds: 100_000_000)
        mic.flushEngineQueueForTesting()

        #expect(restarts.withLock { $0 } == [true])
        #expect(mic.voiceProcessingActive == true)
        #expect(vpEvents.withLock { $0 } == [true])

        // Another route event where wantVP stays true and engine is still running -> skips restart.
        mic.scheduleRouteChange(expectedGeneration: gen2)
        try? await Task.sleep(nanoseconds: 90_000_000)
        mic.flushEngineQueueForTesting()
        #expect(restarts.withLock { $0 } == [true])

        mic.stop()
        mic.flushEngineQueueForTesting()
    }

    @Test func micStreamerHandleRebuildsPCMConverterMidStreamOnFormatChangeWithoutSilence() throws {
        let mic = MicStreamer(chunkMs: 20)
        var emittedChunks: [Data] = []
        var emittedLevels: [Double] = []
        mic.onChunk = { emittedChunks.append($0) }
        mic.onLevel = { emittedLevels.append($0) }

        // 1. First buffer: 44.1 kHz 1ch Float32 sine wave (60 ms -> 2646 frames)
        let fmt1 = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let frames1: AVAudioFrameCount = 2_646
        let buf1 = try #require(AVAudioPCMBuffer(pcmFormat: fmt1, frameCapacity: frames1))
        buf1.frameLength = frames1
        let ptr1 = try #require(buf1.floatChannelData)
        for i in 0..<Int(frames1) {
            ptr1[0][i] = Float(0.4 * sin(2.0 * .pi * 440.0 * Double(i) / 44_100.0))
        }
        mic.handle(buf1)
        let chunksAfterFirst = emittedChunks.count
        #expect(chunksAfterFirst >= 2)
        #expect((emittedLevels.last ?? 0) > 0.3)

        // 2. Mid-stream format change: 48 kHz 3ch discrete Float32 sine wave (60 ms -> 2880 frames)
        let layout3 = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let fmt2 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout3)
        let frames2: AVAudioFrameCount = 2_880
        let buf2 = try #require(AVAudioPCMBuffer(pcmFormat: fmt2, frameCapacity: frames2))
        buf2.frameLength = frames2
        let ptr2 = try #require(buf2.floatChannelData)
        for i in 0..<Int(frames2) {
            ptr2[0][i] = Float(0.45 * sin(2.0 * .pi * 660.0 * Double(i) / 48_000.0))
            ptr2[1][i] = 0
            ptr2[2][i] = 0
        }
        mic.handle(buf2)
        #expect(emittedChunks.count > chunksAfterFirst)
        #expect((emittedLevels.last ?? 0) > 0.3)

        // Verify the newly emitted PCM16 chunk after the format change is non-silent.
        let latestChunk = try #require(emittedChunks.last)
        let samples: [Int16] = latestChunk.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Int16.self))
        }
        #expect(AudioLevel.rms(samples) > 0.1)
    }

    @Test func micStreamerCircuitBreakerDisablesVPAfterTwoRapidConfigRestartsAndResetsOnDeviceChange() {
        let mic = MicStreamer(chunkMs: 20)
        var clock: Double = 100.0
        var outputID: AudioDeviceID = 10
        var restarts: [Bool] = []
        var vpEvents: [Bool] = []
        let vpLock = OSAllocatedUnfairLock(initialState: [Bool]())

        mic.monotonicNow = { clock }
        mic.currentOutputIDProvider = { outputID }
        mic.defaultInputIDProvider = { 1 }
        mic.shouldEnableVoiceProcessing = { true }
        mic.isEngineRunningCheck = { false } // Simulate AVAudioEngine stopped by config change
        mic.onVoiceProcessingChanged = { active in vpLock.withLock { $0.append(active) } }
        mic.engineRestartHandler = { wantVP, stillValid in
            guard stillValid() else { return nil }
            restarts.append(wantVP)
            return (ok: true, vpActive: wantVP)
        }

        let gen = mic.simulateRunningForTesting(vpActive: true, outputDeviceID: 10)

        // Rapid config change #1 (t + 0.4s) on same device 10 -> retries with VP=true (count = 1).
        clock += 0.4
        mic.performRouteRestart(expectedGeneration: gen, source: .configChange)
        #expect(restarts == [true])
        #expect(mic.voiceProcessingActive == true)
        #expect(!mic.vpCircuitBrokenForTesting)

        // Rapid config change #2 (t + 0.8s) on same device 10 -> trips circuit breaker, restarts with VP=false!
        clock += 0.4
        mic.performRouteRestart(expectedGeneration: gen, source: .configChange)
        mic.flushEngineQueueForTesting()
        #expect(restarts == [true, false])
        #expect(mic.voiceProcessingActive == false)
        #expect(mic.vpCircuitBrokenForTesting)
        vpEvents = vpLock.withLock { $0 }
        #expect(vpEvents == [false])

        // Output device switches to Speaker B (id: 20) -> circuit breaker resets and re-enables VP=true!
        outputID = 20
        clock += 0.4
        mic.performRouteRestart(expectedGeneration: gen, source: .routeChange)
        mic.flushEngineQueueForTesting()
        #expect(restarts == [true, false, true])
        #expect(mic.voiceProcessingActive == true)
        #expect(!mic.vpCircuitBrokenForTesting)
        vpEvents = vpLock.withLock { $0 }
        #expect(vpEvents == [false, true])

        mic.stop()
        mic.flushEngineQueueForTesting()

        // Non-VP rapid config-change cap: 3 rapid restarts allowed, 4th trips fatal error via H1.
        let fatalCount = OSAllocatedUnfairLock(initialState: 0)
        mic.onFatalRouteError = { _ in fatalCount.withLock { $0 += 1 } }
        mic.shouldEnableVoiceProcessing = { false }
        restarts.removeAll()
        let genNonVP = mic.simulateRunningForTesting(vpActive: false, outputDeviceID: 20)
        for _ in 0..<3 {
            clock += 0.3
            mic.performRouteRestart(expectedGeneration: genNonVP, source: .configChange)
        }
        #expect(restarts == [false, false, false])
        #expect(mic.running)
        clock += 0.3
        mic.performRouteRestart(expectedGeneration: genNonVP, source: .configChange)
        mic.flushEngineQueueForTesting()
        #expect(restarts == [false, false, false])
        #expect(!mic.running)
        #expect(fatalCount.withLock { $0 } == 1)
    }

    @Test func micStreamerRestartsVPIOWhenSwitchingBetweenTwoSpeakerDevices() {
        let mic = MicStreamer(chunkMs: 20)
        var outputID: AudioDeviceID = 10
        var restarts: [Bool] = []

        mic.currentOutputIDProvider = { outputID }
        mic.defaultInputIDProvider = { 1 }
        mic.shouldEnableVoiceProcessing = { true }
        mic.isEngineRunningCheck = { true } // Engine is still running, wantVP stays true
        mic.engineRestartHandler = { wantVP, stillValid in
            guard stillValid() else { return nil }
            restarts.append(wantVP)
            return (ok: true, vpActive: wantVP)
        }

        let gen = mic.simulateRunningForTesting(vpActive: true, outputDeviceID: 10)

        // Same speaker (id: 10) with running engine and wantVP == true -> no restart needed.
        mic.performRouteRestart(expectedGeneration: gen, source: .routeChange)
        #expect(restarts.isEmpty)

        // Switch from Speaker A (id: 10) -> Speaker B (id: 20) with wantVP == true -> MUST restart!
        outputID = 20
        mic.performRouteRestart(expectedGeneration: gen, source: .routeChange)
        #expect(restarts == [true])
        #expect(mic.voiceProcessingActive == true)

        mic.stop()
        mic.flushEngineQueueForTesting()
    }

    @Test func micStreamerCustomInputDeviceDifferingFromDefaultForcesVPOff() {
        let mic = MicStreamer(chunkMs: 20)
        mic.defaultInputIDProvider = { 100 }

        // Default input (nil) -> allows VP when predicate is true
        #expect(mic.resolvedWantVP(enabled: true, predicate: { true }, customDeviceID: nil, vpCircuitBroken: false))

        // Explicit device matching system default (100 == 100) -> allows VP
        #expect(mic.resolvedWantVP(enabled: true, predicate: { true }, customDeviceID: 100, vpCircuitBroken: false))

        // Custom external/USB device differing from default (200 != 100) -> forces VP = false
        #expect(!mic.resolvedWantVP(enabled: true, predicate: { true }, customDeviceID: 200, vpCircuitBroken: false))

        // Also verified through performRouteRestart: custom device 200 forces restart to wantVP = false
        var restarts: [Bool] = []
        mic.currentOutputIDProvider = { 10 }
        mic.shouldEnableVoiceProcessing = { true }
        mic.deviceID = 200
        mic.isEngineRunningCheck = { true }
        mic.engineRestartHandler = { wantVP, stillValid in
            guard stillValid() else { return nil }
            restarts.append(wantVP)
            return (ok: true, vpActive: wantVP)
        }

        let gen = mic.simulateRunningForTesting(vpActive: true, outputDeviceID: 10)
        mic.performRouteRestart(expectedGeneration: gen, source: .routeChange)
        #expect(restarts == [false])
        #expect(!mic.voiceProcessingActive)

        mic.stop()
        mic.flushEngineQueueForTesting()
    }

    @Test func micStreamerRouteRestartRetriesTwiceThenFailsFatallyAndNotifies() async {
        let mic = MicStreamer(chunkMs: 20)
        mic.routeRetryDelaysMs = [15, 25]
        mic.currentOutputIDProvider = { 10 }
        mic.defaultInputIDProvider = { 1 }
        mic.shouldEnableVoiceProcessing = { true }
        mic.isEngineRunningCheck = { false }

        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let fatalErrors = OSAllocatedUnfairLock(initialState: 0)
        let vpEvents = OSAllocatedUnfairLock(initialState: [Bool]())

        mic.onVoiceProcessingChanged = { active in vpEvents.withLock { $0.append(active) } }
        mic.onFatalRouteError = { _ in fatalErrors.withLock { $0 += 1 } }
        mic.engineRestartHandler = { _, stillValid in
            guard stillValid() else { return nil }
            attempts.withLock { $0 += 1 }
            return (ok: false, vpActive: false)
        }

        let gen = mic.simulateRunningForTesting(vpActive: true, outputDeviceID: 10)
        mic.performRouteRestart(expectedGeneration: gen, source: .routeChange)

        // Wait for initial attempt + 2 bounded retries (15 ms + 25 ms) to exhaust.
        try? await Task.sleep(nanoseconds: 150_000_000)
        mic.flushEngineQueueForTesting()

        #expect(attempts.withLock { $0 } == 3) // 1 initial + 2 retries
        #expect(!mic.running)
        #expect(!mic.voiceProcessingActive)
        #expect(fatalErrors.withLock { $0 } == 1)
        #expect(vpEvents.withLock { $0 } == [false])
    }

    @Test func screenCapturerReEmitsCachedHeartbeatOnStaticScreenAndStopsCleanly() {
        let clock = SessionClock()
        var opts = CaptureOptions()
        opts.heartbeat = 0.05
        var emitted: [CapturedFrame] = []
        let cap = ScreenCapturer(options: opts, clock: clock) { f in
            emitted.append(f)
        }
        let area = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 600, scale: 2.0)
        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        cap.send(sampleJPEG, width: 1000, height: 600, changed: [0, 0, 1000, 600], area: area, windows: nil)
        #expect(emitted.count == 1)
        #expect(emitted[0].seq == 1)

        // Before heartbeat interval elapses, no duplicate heartbeat is emitted
        cap.emitCachedHeartbeatIfDue()
        #expect(emitted.count == 1)

        // Once heartbeat interval elapses (simulating static screen with nil imageBuffer), cached JPEG re-emits with fresh seq & ts
        Thread.sleep(forTimeInterval: 0.07)
        cap.emitCachedHeartbeatIfDue()
        #expect(emitted.count == 2)
        #expect(emitted[1].seq == 2)
        #expect(emitted[1].jpeg == sampleJPEG)
        #expect(emitted[1].meta.changed_rect == [])
        #expect(emitted[1].ts > emitted[0].ts)

        // After stop(), no further heartbeats emit
        cap.stop()
        Thread.sleep(forTimeInterval: 0.07)
        cap.emitCachedHeartbeatIfDue()
        #expect(emitted.count == 2)
    }
}
