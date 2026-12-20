import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

private final class StubCDPTransport: CDPTransport {
    var targets: [CDPTarget]? = []
    var listCalls = 0
    var sent: [(wsURL: URL, method: String, params: [String: Any])] = []
    var failSend = false
    var failOnSendIndex: Int? = nil
    var failAfterSendIndex: Int? = nil

    func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]? {
        listCalls += 1
        return targets
    }

    func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        let idx = sent.count
        sent.append((wsURL, method, params))
        if failSend { return nil }
        if let f = failOnSendIndex, idx == f { return nil }
        if let f = failAfterSendIndex, idx >= f { return nil }
        return [:]
    }

    func close() {}
}

@Suite struct CDPBridgeTests {
    @Test func configuredPortDefaultsTo9222AndParsesEnv() {
        #expect(CDPBridge.configuredPort(env: [:]) == 9222)
        #expect(CDPBridge.configuredPort(env: ["FREEFALL_CDP_PORT": "9333"]) == 9333)
        #expect(CDPBridge.configuredPort(env: ["FREEFALL_CDP_PORT": "0"]) == 9222)
        #expect(CDPBridge.configuredPort(env: ["FREEFALL_CDP_PORT": "99999"]) == 9222)
        #expect(CDPBridge.configuredPort(env: ["FREEFALL_CDP_PORT": "bad"]) == 9222)
    }

    @Test func loopbackWebSocketURLRejectsNonLoopbackNonWSAndMismatchedPort() {
        #expect(CDPBridge.loopbackWebSocketURL("ws://127.0.0.1:9222/devtools/page/1") != nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://localhost:9222/devtools/page/1") != nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://[::1]:9222/devtools/page/1") != nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://127.0.0.1:9222/devtools/page/1", port: 9222) != nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://127.0.0.1:9333/devtools/page/1", port: 9222) == nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://127.0.0.1/devtools/page/1", port: 9222) == nil)
        #expect(CDPBridge.loopbackWebSocketURL("wss://127.0.0.1:9222/devtools/page/1") == nil)
        #expect(CDPBridge.loopbackWebSocketURL("http://127.0.0.1:9222/devtools/page/1") == nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://192.168.1.5:9222/devtools/page/1") == nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://example.com:9222/devtools/page/1") == nil)
        #expect(CDPBridge.loopbackWebSocketURL("ws://user:pass@127.0.0.1:9222/devtools/page/1") == nil)
    }

    @Test func toViewportMapsInsideAndRejectsOutsideWebArea() {
        let web = CGRect(x: 100, y: 120, width: 1000, height: 700)
        #expect(CDPBridge.toViewport(point: CGPoint(x: 250, y: 320), webArea: web) == CGPoint(x: 150, y: 200))
        // Omnibox / tab strip above the web area must return nil.
        #expect(CDPBridge.toViewport(point: CGPoint(x: 250, y: 80), webArea: web) == nil)
        #expect(CDPBridge.toViewport(point: CGPoint(x: 50, y: 320), webArea: web) == nil)
        #expect(CDPBridge.toViewport(point: CGPoint(x: 1100, y: 320), webArea: web) == nil)
    }

    @Test func selectTargetRequiresExactMatchAndNeverHijacksWrongTab() {
        let targets = [
            CDPTarget(id: "d", type: "page", title: "DevTools", url: "devtools://devtools/bundled/inspector.html",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/d"),
            CDPTarget(id: "remote", type: "page", title: "Evil", url: "https://example.com/",
                      webSocketDebuggerUrl: "ws://evil.example:9222/devtools/page/r"),
            CDPTarget(id: "wrongport", type: "page", title: "OtherPort", url: "https://other.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9333/devtools/page/wp"),
            CDPTarget(id: "1", type: "page", title: "Inbox", url: "https://mail.example.com/inbox",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1"),
            CDPTarget(id: "2", type: "page", title: "Docs", url: "https://docs.example.com/doc/1/#section",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/2"),
            CDPTarget(id: "sw", type: "service_worker", title: "SW", url: "https://docs.example.com/sw.js",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/sw"),
        ]
        // Exact URL and normalized URL (sans fragment/trailing slash).
        #expect(CDPBridge.selectTarget(targets, url: "https://docs.example.com/doc/1", title: nil, port: 9222)?.id == "2")
        #expect(CDPBridge.selectTarget(targets, url: "https://docs.example.com/doc/1/#other", title: nil, port: 9222)?.id == "2")
        // Unmatched URL must NOT fall back to pages.first or title.
        #expect(CDPBridge.selectTarget(targets, url: "https://unknown.example.com/", title: "Inbox", port: 9222) == nil)
        // Port pinning rejects wsURL on a different port.
        #expect(CDPBridge.selectTarget(targets, url: "https://other.example.com", title: nil, port: 9222) == nil)
        // Exact case-insensitive title match with browser suffix stripped.
        #expect(CDPBridge.selectTarget(targets, url: nil, title: "inbox - Google Chrome", port: 9222)?.id == "1")
        #expect(CDPBridge.selectTarget(targets, url: nil, title: "Docs — Brave", port: 9222)?.id == "2")
        #expect(CDPBridge.selectTarget(targets, url: nil, title: "Docs - Microsoft Edge", port: 9222)?.id == "2")
        #expect(CDPBridge.selectTarget(targets, url: nil, title: "Docs - Arc", port: 9222)?.id == "2")
        // Loose prefix title must NOT match.
        #expect(CDPBridge.selectTarget(targets, url: nil, title: "Inb", port: 9222) == nil)
        #expect(CDPBridge.selectTarget(targets, url: nil, title: "Inbox Extra", port: 9222) == nil)
        // Multiple pages with empty url & title must NOT fall back to pages.first.
        #expect(CDPBridge.selectTarget(targets, url: nil, title: nil, port: 9222) == nil)
        // Sole page with both url and title empty IS allowed.
        let single = [targets[3]]
        #expect(CDPBridge.selectTarget(single, url: nil, title: nil, port: 9222)?.id == "1")
        #expect(CDPBridge.selectTarget(single, url: "", title: "", port: 9222)?.id == "1")
    }

    @Test func pidOwnershipCheckGatesCDPAndDetectsRealLoopbackListener() throws {
        // Real loopback listening TCP socket owned by our own process.
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(fd, 1) == 0)
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        #expect(nameRes == 0)
        let boundPort = Int(UInt16(bigEndian: boundAddr.sin_port))
        #expect(boundPort > 0)

        let me = getpid()
        #expect(CDPBridge.processOwnsListeningPort(pid: me, port: boundPort))
        #expect(!CDPBridge.processOwnsListeningPort(pid: me, port: boundPort == 65535 ? 65534 : boundPort + 1))
        #expect(!CDPBridge.processOwnsListeningPort(pid: 1, port: boundPort))

        // When ownsListeningPort returns false, execute returns nil without probing transport.
        let transport = StubCDPTransport()
        transport.targets = [
            CDPTarget(id: "1", type: "page", title: "App", url: "https://app.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1")
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { _, _ in false }
        let web = CDPBridge.WebAreaInfo(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                        url: "https://app.example.com", title: "App")
        bridge.webAreaLookup = { _, _ in web }
        bridge.webFocusLookup = { _ in web }
        let out = bridge.execute(.click(x: 100, y: 100, button: .left, count: 1),
                                 app: AXNode.application(pid: 42), cursor: CGPoint(x: 100, y: 100),
                                 held: HeldState(), mapping: nil, clock: SessionClock())
        #expect(out == nil)
        #expect(transport.listCalls == 0)
        #expect(transport.sent.isEmpty)
    }

    @Test func negativeProbeCacheSuppressesRepeatedProbesFor5Seconds() {
        let transport = StubCDPTransport()
        transport.targets = nil
        var clockNow = 100.0
        let bridge = CDPBridge(transport: transport, port: 9222, now: { clockNow })

        #expect(bridge.probeTargets() == nil)
        #expect(transport.listCalls == 1)
        clockNow = 103.0
        #expect(bridge.probeTargets() == nil)
        #expect(transport.listCalls == 1)  // still cached
        clockNow = 105.1
        transport.targets = [
            CDPTarget(id: "1", type: "page", title: "Tab", url: "https://example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1")
        ]
        #expect(bridge.probeTargets()?.count == 1)
        #expect(transport.listCalls == 2)
    }

    @Test func dispatchesMouseDragScrollTypeAndKeyCommands() throws {
        let transport = StubCDPTransport()
        transport.targets = [
            CDPTarget(id: "1", type: "page", title: "App", url: "https://app.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1")
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { _, _ in true }
        let web = CDPBridge.WebAreaInfo(frame: CGRect(x: 100, y: 100, width: 800, height: 600),
                                        url: "https://app.example.com", title: "App")
        bridge.webAreaLookup = { _, _ in web }
        bridge.webFocusLookup = { _ in web }

        let app = AXNode.application(pid: 1)
        let clock = SessionClock()
        let held = HeldState()
        let map = Mapping(shotW: 1000, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1))

        let click = try #require(bridge.execute(.click(x: 200, y: 250, button: .left, count: 1),
                                                app: app, cursor: CGPoint(x: 200, y: 250), held: held, mapping: map, clock: clock))
        #expect(click.ok && click.via == "cdp-mouse")
        #expect(transport.sent.map { $0.params["type"] as? String } == ["mouseMoved", "mousePressed", "mouseReleased"])
        #expect(transport.sent[1].params["x"] as? CGFloat == 100 && transport.sent[1].params["y"] as? CGFloat == 150)

        transport.sent.removeAll()
        let dbl = try #require(bridge.execute(.double(x: 200, y: 250),
                                              app: app, cursor: CGPoint(x: 200, y: 250), held: held, mapping: map, clock: clock))
        #expect(dbl.ok && transport.sent.count == 5)

        transport.sent.removeAll()
        let drag = try #require(bridge.execute(.drag(x1: 150, y1: 150, x2: 350, y2: 350),
                                               app: app, cursor: CGPoint(x: 150, y: 150), held: held, mapping: map, clock: clock))
        #expect(drag.ok && drag.via == "cdp-mouse")
        #expect(transport.sent.count == 11)  // move + press + 8 drags + release

        transport.sent.removeAll()
        let scroll = try #require(bridge.execute(.scroll(x: 200, y: 200, dx: 0, dy: 120),
                                                 app: app, cursor: CGPoint(x: 200, y: 200), held: held, mapping: map, clock: clock))
        #expect(scroll.ok && transport.sent.last?.params["type"] as? String == "mouseWheel")
        #expect(transport.sent.last?.params["deltaY"] as? Double == 120)

        transport.sent.removeAll()
        let typed = try #require(bridge.execute(.type(text: "hello"),
                                                app: app, cursor: nil, held: held, mapping: map, clock: clock))
        #expect(typed.ok && typed.via == "cdp-text")
        #expect(transport.sent.last?.method == "Input.insertText")
        #expect(transport.sent.last?.params["text"] as? String == "hello")

        transport.sent.removeAll()
        let key = try #require(bridge.execute(.press(keys: ["return"]),
                                              app: app, cursor: nil, held: held, mapping: map, clock: clock))
        #expect(key.ok && key.via == "cdp-key")
        #expect(transport.sent.map(\.method) == ["Input.dispatchKeyEvent", "Input.dispatchKeyEvent"])
        #expect(transport.sent[0].params["key"] as? String == "Enter")

        // Shifted digit & punctuation map to shifted symbols while keeping unmodifiedText.
        transport.sent.removeAll()
        let bang = try #require(bridge.execute(.press(keys: ["shift", "1"]),
                                               app: app, cursor: nil, held: held, mapping: map, clock: clock))
        #expect(bang.ok && transport.sent[0].params["key"] as? String == "!")
        #expect(transport.sent[0].params["code"] as? String == "Digit1")
        #expect(transport.sent[0].params["text"] as? String == "!")
        #expect(transport.sent[0].params["unmodifiedText"] as? String == "1")

        transport.sent.removeAll()
        let qmark = try #require(bridge.execute(.press(keys: ["shift", "/"]),
                                                app: app, cursor: nil, held: held, mapping: map, clock: clock))
        #expect(qmark.ok && transport.sent[0].params["key"] as? String == "?")
        #expect(transport.sent[0].params["code"] as? String == "Slash")
    }

    @Test func midSequenceFailureReturnsInterruptedAndReleasesInsteadOfDoubleExecuting() throws {
        let app = AXNode.application(pid: 1)
        let clock = SessionClock()
        let held = HeldState()
        let map = Mapping(shotW: 1000, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1))
        let web = CDPBridge.WebAreaInfo(frame: CGRect(x: 100, y: 100, width: 800, height: 600),
                                        url: "https://app.example.com", title: "App")

        func makeBridge(_ transport: StubCDPTransport) -> CDPBridge {
            transport.targets = [
                CDPTarget(id: "1", type: "page", title: "App", url: "https://app.example.com",
                          webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1")
            ]
            let b = CDPBridge(transport: transport, port: 9222)
            b.ownsListeningPort = { _, _ in true }
            b.webAreaLookup = { _, _ in web }
            b.webFocusLookup = { _ in web }
            return b
        }

        // Pre-mutation failure on mouseMoved still fails soft (nil).
        let t0 = StubCDPTransport()
        t0.failOnSendIndex = 0
        #expect(makeBridge(t0).execute(.click(x: 200, y: 200, button: .left, count: 1),
                                       app: app, cursor: CGPoint(x: 200, y: 200), held: held, mapping: map, clock: clock) == nil)

        // Click fails on mouseReleased after mousePressed succeeded: returns cdp_interrupted (non-nil).
        let t1 = StubCDPTransport()
        t1.failOnSendIndex = 2
        let clickOut = try #require(makeBridge(t1).execute(.click(x: 200, y: 200, button: .left, count: 1),
                                                           app: app, cursor: CGPoint(x: 200, y: 200), held: held, mapping: map, clock: clock))
        #expect(!clickOut.ok && clickOut.error == "cdp_interrupted" && clickOut.via == "cdp-mouse")

        // Drag fails mid-move after mousePressed succeeded: sends best-effort mouseReleased and returns cdp_interrupted.
        let t2 = StubCDPTransport()
        t2.failOnSendIndex = 4  // 0=move, 1=press, 2=drag1, 3=drag2, 4=drag3 (fails), 5=best-effort release
        let dragOut = try #require(makeBridge(t2).execute(.drag(x1: 150, y1: 150, x2: 350, y2: 350),
                                                          app: app, cursor: CGPoint(x: 150, y: 150), held: held, mapping: map, clock: clock))
        #expect(!dragOut.ok && dragOut.error == "cdp_interrupted" && dragOut.via == "cdp-mouse")
        #expect(t2.sent.last?.params["type"] as? String == "mouseReleased")

        // Key press fails on keyUp after keyDown succeeded: returns cdp_interrupted (non-nil).
        let t3 = StubCDPTransport()
        t3.failOnSendIndex = 1
        let keyOut = try #require(makeBridge(t3).execute(.press(keys: ["return"]),
                                                         app: app, cursor: nil, held: held, mapping: map, clock: clock))
        #expect(!keyOut.ok && keyOut.error == "cdp_interrupted" && keyOut.via == "cdp-key")
    }

    @Test func failsSoftForOmniboxClicksUnfocusedWebContentAndCmdShortcuts() {
        let transport = StubCDPTransport()
        transport.targets = [
            CDPTarget(id: "1", type: "page", title: "App", url: "https://app.example.com",
                      webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/1")
        ]
        let bridge = CDPBridge(transport: transport, port: 9222)
        bridge.ownsListeningPort = { _, _ in true }
        let web = CDPBridge.WebAreaInfo(frame: CGRect(x: 100, y: 120, width: 800, height: 600),
                                        url: "https://app.example.com", title: "App")
        bridge.webAreaLookup = { _, _ in web }
        bridge.webFocusLookup = { _ in nil }  // focus is in omnibox, not web content

        let app = AXNode.application(pid: 1)
        let clock = SessionClock()
        let held = HeldState()

        // Click in omnibox above webArea: fails soft.
        #expect(bridge.execute(.click(x: 200, y: 50, button: .left, count: 1),
                               app: app, cursor: CGPoint(x: 200, y: 50), held: held, mapping: nil, clock: clock) == nil)
        // Typing while omnibox is focused: fails soft.
        #expect(bridge.execute(.type(text: "https://example.com"),
                               app: app, cursor: nil, held: held, mapping: nil, clock: clock) == nil)
        // Pressing key while omnibox is focused: fails soft.
        #expect(bridge.execute(.press(keys: ["return"]),
                               app: app, cursor: nil, held: held, mapping: nil, clock: clock) == nil)

        // Even when web content IS focused, cmd shortcuts fail soft to AX/pid-events.
        bridge.webFocusLookup = { _ in web }
        #expect(bridge.execute(.press(keys: ["cmd", "a"]),
                               app: app, cursor: nil, held: held, mapping: nil, clock: clock) == nil)
        #expect(bridge.execute(.press(keys: ["rightcmd", "l"]),
                               app: app, cursor: nil, held: held, mapping: nil, clock: clock) == nil)
        #expect(transport.sent.isEmpty)
    }
}
