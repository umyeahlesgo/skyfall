import AppKit
import ApplicationServices
import Darwin
import Foundation
import FreefallCore
import os

/// One Chrome DevTools Protocol target returned by `/json/list`.
public struct CDPTarget: Equatable, Decodable, Sendable {
    public let id: String
    public let type: String
    public let title: String
    public let url: String
    public let webSocketDebuggerUrl: String?

    public init(id: String, type: String = "page", title: String, url: String, webSocketDebuggerUrl: String?) {
        self.id = id
        self.type = type
        self.title = title
        self.url = url
        self.webSocketDebuggerUrl = webSocketDebuggerUrl
    }
}

/// Transport seam for `CDPBridge` so tests can stub target discovery and
/// WebSocket JSON-RPC calls without a running Chromium browser.
public protocol CDPTransport: AnyObject {
    func listTargets(port: Int, timeout: TimeInterval) -> [CDPTarget]?
    func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval) -> [String: Any]?
    func close()
    func setEventHandler(_ handler: ((String, [String: Any]) -> Void)?)
    func browserWebSocketURL(port: Int) -> URL?
    func setDisconnectHandler(_ handler: ((URL) -> Void)?)
    func connectionGeneration(for wsURL: URL) -> UInt64
}

public extension CDPTransport {
    func setEventHandler(_ handler: ((String, [String: Any]) -> Void)?) {}
    func browserWebSocketURL(port: Int) -> URL? { nil }
    func setDisconnectHandler(_ handler: ((URL) -> Void)?) {}
    func connectionGeneration(for wsURL: URL) -> UInt64 { 0 }
}

/// Zero-dependency loopback-only CDP transport built on `URLSessionWebSocketTask`.
public final class URLSessionCDPTransport: CDPTransport {
    private static let maxConnections = 4

    private final class PendingCall {
        let sem = DispatchSemaphore(value: 0)
        var payload: [String: Any]?
    }

    private final class Connection {
        let wsURL: URL
        let task: URLSessionWebSocketTask
        let generation: UInt64
        var pending: [Int: PendingCall] = [:]
        var lastUsed: UInt64

        init(wsURL: URL, task: URLSessionWebSocketTask, generation: UInt64, lastUsed: UInt64) {
            self.wsURL = wsURL
            self.task = task
            self.generation = generation
            self.lastUsed = lastUsed
        }
    }

    private struct State {
        var connections: [URL: Connection] = [:]
        var generations: [URL: UInt64] = [:]
        var useClock: UInt64 = 0
        var nextID = 1
        var eventHandler: ((String, [String: Any]) -> Void)?
        var disconnectHandler: ((URL) -> Void)?
    }

    private let session: URLSession
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let cdpEventQueue = DispatchQueue(label: "freefall.cdp.events")

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        // Never allow system HTTP/SOCKS proxies to intercept loopback CDP traffic.
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 0.5
        cfg.timeoutIntervalForResource = 1.0
        session = URLSession(configuration: cfg)
    }

    deinit {
        close()
        session.invalidateAndCancel()
    }

    public func setEventHandler(_ handler: ((String, [String: Any]) -> Void)?) {
        state.withLock { $0.eventHandler = handler }
    }

    public func setDisconnectHandler(_ handler: ((URL) -> Void)?) {
        state.withLock { $0.disconnectHandler = handler }
    }

    public func connectionGeneration(for wsURL: URL) -> UInt64 {
        state.withLock { $0.generations[wsURL] ?? 0 }
    }

    public func browserWebSocketURL(port: Int) -> URL? {
        guard (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)/json/version") else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 0.3)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let task = session.dataTask(with: req) { data, response, error in
            if error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200 {
                box.withLock { $0 = data }
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 0.3) == .timedOut {
            task.cancel()
            return nil
        }
        guard let data = box.withLock({ $0 }),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawWS = obj["webSocketDebuggerUrl"] as? String
        else { return nil }
        return CDPBridge.loopbackWebSocketURL(rawWS, port: port)
    }

    public func listTargets(port: Int, timeout: TimeInterval = 0.2) -> [CDPTarget]? {
        guard (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let task = session.dataTask(with: req) { data, response, error in
            if error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200 {
                box.withLock { $0 = data }
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            return nil
        }
        guard let data = box.withLock({ $0 }) else { return nil }
        return try? JSONDecoder().decode([CDPTarget].self, from: data)
    }

    public func send(wsURL: URL, method: String, params: [String: Any], timeout: TimeInterval = 0.4) -> [String: Any]? {
        guard CDPBridge.loopbackWebSocketURL(wsURL.absoluteString) != nil else { return nil }
        let call = PendingCall()
        let (conn, id, evicted, evictedCalls, evictedHandler, startedNew):
            (Connection, Int, Connection?, [PendingCall], ((URL) -> Void)?, Bool) =
            state.withLock { s in
                s.useClock &+= 1
                var evictedConn: Connection?
                var evictedPending: [PendingCall] = []
                var created = false
                let targetConn: Connection
                if let existing = s.connections[wsURL] {
                    existing.lastUsed = s.useClock
                    targetConn = existing
                } else {
                    if s.connections.count >= Self.maxConnections {
                        let idle = s.connections.values.filter { $0.pending.isEmpty }
                        let victim = (idle.isEmpty ? Array(s.connections.values) : idle)
                            .min(by: { $0.lastUsed < $1.lastUsed })
                        if let victim {
                            s.connections.removeValue(forKey: victim.wsURL)
                            evictedConn = victim
                            evictedPending = Array(victim.pending.values)
                            victim.pending.removeAll()
                        }
                    }
                    let gen = (s.generations[wsURL] ?? 0) &+ 1
                    s.generations[wsURL] = gen
                    let t = session.webSocketTask(with: wsURL)
                    t.maximumMessageSize = 16 << 20
                    let c = Connection(wsURL: wsURL, task: t, generation: gen, lastUsed: s.useClock)
                    s.connections[wsURL] = c
                    targetConn = c
                    created = true
                }
                let callID = s.nextID
                s.nextID &+= 1
                if s.nextID <= 0 { s.nextID = 1 }
                targetConn.pending[callID] = call
                return (targetConn, callID, evictedConn, evictedPending, evictedConn != nil ? s.disconnectHandler : nil, created)
            }
        if let evicted {
            evicted.task.cancel(with: .normalClosure, reason: nil)
            for c in evictedCalls { c.sem.signal() }
            if let evictedHandler {
                cdpEventQueue.async { evictedHandler(evicted.wsURL) }
            }
        }
        if startedNew {
            conn.task.resume()
            receiveLoop(conn)
        }
        let body: [String: Any] = ["id": id, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let text = String(data: data, encoding: .utf8)
        else {
            _ = state.withLock { _ in conn.pending.removeValue(forKey: id) }
            return nil
        }
        conn.task.send(.string(text)) { [weak self] err in
            if err != nil { self?.drop(connection: conn) }
        }
        let waitResult = call.sem.wait(timeout: .now() + timeout)
        _ = state.withLock { _ in conn.pending.removeValue(forKey: id) }
        if waitResult == .timedOut {
            drop(connection: conn)
            return nil
        }
        guard let payload = call.payload, payload["error"] == nil else { return nil }
        return (payload["result"] as? [String: Any]) ?? [:]
    }

    public func close() {
        let (conns, calls) = state.withLock { s -> ([Connection], [PendingCall]) in
            let allConns = Array(s.connections.values)
            var allCalls: [PendingCall] = []
            for c in allConns {
                allCalls.append(contentsOf: c.pending.values)
                c.pending.removeAll()
            }
            s.connections.removeAll()
            return (allConns, allCalls)
        }
        for c in conns { c.task.cancel(with: .normalClosure, reason: nil) }
        for call in calls { call.sem.signal() }
    }

    private func drop(connection: Connection) {
        let (dropped, calls, handler) = state.withLock { s -> (Connection?, [PendingCall], ((URL) -> Void)?) in
            guard s.connections[connection.wsURL] === connection else { return (nil, [], nil) }
            s.connections.removeValue(forKey: connection.wsURL)
            let c = Array(connection.pending.values)
            connection.pending.removeAll()
            return (connection, c, s.disconnectHandler)
        }
        guard let dropped else { return }
        dropped.task.cancel(with: .goingAway, reason: nil)
        for c in calls { c.sem.signal() }
        if let handler {
            cdpEventQueue.async { handler(dropped.wsURL) }
        }
    }

    private func receiveLoop(_ conn: Connection) {
        conn.task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.drop(connection: conn)
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: data = nil
                }
                if let data, let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    if let id = dict["id"] as? Int,
                       let call = self.state.withLock({ _ in conn.pending.removeValue(forKey: id) })
                    {
                        call.payload = dict
                        call.sem.signal()
                    } else if dict["id"] == nil, let method = dict["method"] as? String {
                        let params = (dict["params"] as? [String: Any]) ?? [:]
                        let handler = self.state.withLock { $0.eventHandler }
                        if let handler {
                            self.cdpEventQueue.async { handler(method, params) }
                        }
                    }
                }
                self.receiveLoop(conn)
            }
        }
    }
}

/// Fail-soft Chrome DevTools Protocol client for background-mode Chromium input.
///
/// Security invariants:
/// - Connects ONLY to loopback (`127.0.0.1` / `localhost` / `::1`) over plain `ws://`.
/// - Disables system proxies (`connectionProxyDictionary = [:]`).
/// - Fails soft (`nil`) on any error, closed port, omnibox/chrome click, or cmd shortcut
///   so `Executor` falls back transparently to AX / `CGEventPostToPid`.
public final class CDPBridge {
    public static let shared = CDPBridge()
    public static let defaultPort = 9222
    public static let negativeProbeTTL: TimeInterval = 5.0
    private static let positiveProbeTTL: TimeInterval = 0.5

    public struct WebAreaInfo: Equatable, Sendable {
        public var frame: CGRect
        public var url: String?
        public var title: String?

        public init(frame: CGRect, url: String? = nil, title: String? = nil) {
            self.frame = frame
            self.url = url
            self.title = title
        }
    }

    private struct ProbeState {
        var failedUntil: Double = -.infinity
        var targets: [CDPTarget] = []
        var targetsAt: Double = -.infinity
    }

    private struct PortOwnerKey: Hashable {
        let id: ProcessIdentity
        let port: Int
    }

    private struct PortOwnerEntry {
        let owns: Bool
        let checkedAt: Double
    }

    private static let portOwnerCacheCap = 64
    private static let portOwnerCacheTTL: TimeInterval = 5.0

    public let transport: CDPTransport
    public let port: Int
    private let now: () -> Double
    private let probeState = OSAllocatedUnfairLock(initialState: ProbeState())
    private let portOwnerCache = OSAllocatedUnfairLock<[PortOwnerKey: PortOwnerEntry]>(initialState: [:])

    /// Resolvable hooks for tests (defaults query the live OS/AX state).
    var webAreaLookup: (_ app: AXNode, _ point: CGPoint?) -> WebAreaInfo? = { app, p in
        CDPBridge.webAreaFrame(app: app, containing: p)
    }
    var webFocusLookup: (_ app: AXNode) -> WebAreaInfo? = { app in
        CDPBridge.focusedWebArea(app: app)
    }
    /// Verifies that the target process itself owns the loopback listening TCP
    /// socket on `port`, preventing cross-browser CDP hijacking. Replaceable in tests.
    lazy var ownsListeningPort: (_ pid: pid_t, _ port: Int) -> Bool = { [weak self] pid, port in
        self?.cachedOwnsListeningPort(pid: pid, port: port) ?? false
    }

    public init(transport: CDPTransport = URLSessionCDPTransport(), port: Int? = nil,
                now: @escaping () -> Double = { CFAbsoluteTimeGetCurrent() })
    {
        self.transport = transport
        self.port = port ?? Self.configuredPort()
        self.now = now
    }

    private func cachedOwnsListeningPort(pid: pid_t, port: Int) -> Bool {
        guard pid > 0, (1...65535).contains(port), let id = ProcessIdentity.of(pid) else { return false }
        let key = PortOwnerKey(id: id, port: port)
        let t = now()
        if let cached = portOwnerCache.withLock({ $0[key] }), (t - cached.checkedAt) < Self.portOwnerCacheTTL {
            return cached.owns
        }
        let owns = Self.processOwnsListeningPort(pid: pid, port: port)
        portOwnerCache.withLock { cache in
            if cache.count >= Self.portOwnerCacheCap && cache[key] == nil {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = PortOwnerEntry(owns: owns, checkedAt: t)
        }
        return owns
    }

    /// True iff `pid` owns a listening TCP socket (`AF_INET`/`AF_INET6`,
    /// `SOCK_STREAM`, `TSI_S_LISTEN`) bound to `port` on loopback or wildcard
    /// (`127.0.0.1`, `0.0.0.0`, `::1`, `::`).
    public static func processOwnsListeningPort(pid: pid_t, port: Int) -> Bool {
        guard pid > 0, (1...65535).contains(port) else { return false }
        let targetPort = UInt16(port)
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let count = Int(needed) / fdStride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let got = fds.withUnsafeMutableBytes { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
        }
        guard got > 0 else { return false }
        let fdCount = Int(got) / fdStride
        let sockSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        for i in 0..<fdCount {
            guard fds[i].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }
            var sinfo = socket_fdinfo()
            let res = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &sinfo, sockSize)
            guard res == sockSize else { continue }
            let family = sinfo.psi.soi_family
            guard (family == AF_INET || family == AF_INET6),
                  sinfo.psi.soi_type == SOCK_STREAM,
                  sinfo.psi.soi_kind == SOCKINFO_TCP
            else { continue }
            let tcp = sinfo.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            guard localPort == targetPort else { continue }
            if Self.isLoopbackOrAnyLocalAddress(ini: tcp.tcpsi_ini, family: family) {
                return true
            }
        }
        return false
    }

    private static func isLoopbackOrAnyLocalAddress(ini: in_sockinfo, family: Int32) -> Bool {
        let vflag = ini.insi_vflag
        if (vflag & UInt8(INI_IPV4)) != 0 || (vflag == 0 && family == AF_INET) {
            let ip = UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr)
            return ip == INADDR_LOOPBACK || ip == INADDR_ANY
        }
        if (vflag & UInt8(INI_IPV6)) != 0 || family == AF_INET6 {
            let b = ini.insi_laddr.ina_6.__u6_addr.__u6_addr8
            let bytes: [UInt8] = [
                b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7,
                b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15,
            ]
            let isAny = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMappedLoopback = bytes.prefix(10).allSatisfy { $0 == 0 }
                && bytes[10] == 0xFF && bytes[11] == 0xFF
                && bytes[12] == 127 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 1
            return isAny || isLoopback || isMappedLoopback
        }
        return false
    }

    public static func configuredPort(env: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        if let raw = env["FREEFALL_CDP_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let p = Int(raw), (1...65535).contains(p)
        {
            return p
        }
        return defaultPort
    }

    /// Accept ONLY `ws://` URLs pointing at loopback (`127.0.0.1`, `localhost`, `::1`).
    /// When `port` is specified, also pins `url.port == port`.
    public static func loopbackWebSocketURL(_ raw: String, port expectedPort: Int? = nil) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "ws",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1"
        else { return nil }
        if let expectedPort {
            guard url.port == expectedPort else { return nil }
        } else if let p = url.port, !(1...65535).contains(p) {
            return nil
        }
        return url
    }

    /// Map a global Quartz point inside `webArea` to page-viewport CSS points.
    /// Returns nil for any point outside `webArea` (omnibox, tab bar, bookmarks, etc.).
    public static func toViewport(point: CGPoint, webArea: CGRect) -> CGPoint? {
        guard webArea.width > 0, webArea.height > 0, webArea.contains(point) else { return nil }
        return CGPoint(x: point.x - webArea.minX, y: point.y - webArea.minY)
    }

    private static func normalizeURL(_ raw: String) -> String {
        let noFragment: String
        if let hash = raw.firstIndex(of: "#") {
            noFragment = String(raw[..<hash])
        } else {
            noFragment = raw
        }
        return noFragment.hasSuffix("/") ? String(noFragment.dropLast()) : noFragment
    }

    /// Pick the exact loopback `page` target matching `url` / `title` (and `port` if set).
    /// Never falls back to an arbitrary tab when multiple pages exist or a filter fails to match.
    public static func selectTarget(_ targets: [CDPTarget], url: String?, title: String?, port: Int? = nil) -> CDPTarget? {
        let pages = targets.filter { t in
            t.type == "page"
                && !t.url.hasPrefix("devtools://")
                && t.webSocketDebuggerUrl.flatMap { loopbackWebSocketURL($0, port: port) } != nil
        }
        guard !pages.isEmpty else { return nil }
        if let u = url?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            if let exact = pages.first(where: { $0.url == u }) { return exact }
            let norm = normalizeURL(u)
            if let stripped = pages.first(where: { normalizeURL($0.url) == norm }) { return stripped }
            return nil
        }
        if let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            let cleaned = stripBrowserSuffix(rawTitle)
            if let exact = pages.first(where: {
                $0.title.caseInsensitiveCompare(rawTitle) == .orderedSame
                    || $0.title.caseInsensitiveCompare(cleaned) == .orderedSame
            }) { return exact }
            return nil
        }
        return pages.count == 1 ? pages[0] : nil
    }

    private static func stripBrowserSuffix(_ title: String) -> String {
        let browsers = [
            "Google Chrome", "Chromium", "Brave", "Microsoft Edge",
            "Arc", "Vivaldi", "Opera", "Dia", "Comet", "SigmaOS",
        ]
        for b in browsers {
            for sep in [" - ", " — ", " – "] {
                let suffix = sep + b
                if title.count > suffix.count,
                   title.suffix(suffix.count).caseInsensitiveCompare(suffix) == .orderedSame
                {
                    return String(title.dropLast(suffix.count))
                }
            }
        }
        return title
    }

    /// Locate the `AXWebArea` inside `app` containing `point` (or the first
    /// visible `AXWebArea` when `point == nil`). Scans frontmost window first.
    public static func webAreaFrame(app: AXNode, containing point: CGPoint?) -> WebAreaInfo? {
        app.setMessagingTimeout(0.15)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.15
        let keys = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, "AXURL", kAXTitleAttribute]
        var stack: [(node: AXNode, windowTitle: String?)] = app.allWindows.reversed().map { w in
            w.setMessagingTimeout(0.15)
            return (w, w.title.nilIfEmpty)
        }
        var seen = 0
        while let (n, winTitle) = stack.popLast(), seen < 400, CFAbsoluteTimeGetCurrent() < deadline {
            seen += 1
            n.setMessagingTimeout(0.15)
            let a = n.attrs(keys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            let frame = AXNode.extractFrame(position: a[kAXPositionAttribute], size: a[kAXSizeAttribute])
            if let p = point, let f = frame, f.width > 0, f.height > 0, !f.contains(p) {
                continue
            }
            if role == "AXWebArea", let f = frame, f.width > 1, f.height > 1 {
                if let p = point, !f.contains(p) { continue }
                let url = extractURL(a["AXURL"])
                let title = AXNode.extractString(a[kAXTitleAttribute])?.nilIfEmpty ?? winTitle
                return WebAreaInfo(frame: f, url: url, title: title)
            }
            let kids = AXNode.extractChildren(a[kAXChildrenAttribute])
            if !kids.isEmpty {
                stack.append(contentsOf: kids.reversed().map { ($0, winTitle) })
            }
        }
        return nil
    }

    /// Returns the outermost enclosing `AXWebArea` if `app.focused` lives inside
    /// web content (inheriting the enclosing `AXWindow`'s title when empty),
    /// or nil when focus is in browser chrome (omnibox, tabs, bookmarks, dialogs).
    public static func focusedWebArea(app: AXNode) -> WebAreaInfo? {
        app.setMessagingTimeout(0.15)
        guard let focused = app.focused else { return nil }
        let deadline = CFAbsoluteTimeGetCurrent() + 0.15
        let keys = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXURL", kAXTitleAttribute, kAXParentAttribute]
        var cursor: AXNode? = focused
        var depth = 0
        var outermost: WebAreaInfo?
        var windowTitle: String?
        while let n = cursor, depth < 64, CFAbsoluteTimeGetCurrent() < deadline {
            depth += 1
            n.setMessagingTimeout(0.15)
            let a = n.attrs(keys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            if role == "AXWebArea" {
                let frame = AXNode.extractFrame(position: a[kAXPositionAttribute], size: a[kAXSizeAttribute]) ?? .zero
                outermost = WebAreaInfo(frame: frame, url: extractURL(a["AXURL"]), title: AXNode.extractString(a[kAXTitleAttribute])?.nilIfEmpty)
            } else if role == "AXWindow" {
                windowTitle = AXNode.extractString(a[kAXTitleAttribute])?.nilIfEmpty
                break
            } else if role == "AXApplication" {
                break
            }
            cursor = AXNode.extractNode(a[kAXParentAttribute])
        }
        guard var area = outermost else { return nil }
        if area.title == nil { area.title = windowTitle }
        return area
    }

    private static func extractURL(_ raw: CFTypeRef?) -> String? {
        guard let v = raw else { return nil }
        if let u = v as? URL { return u.absoluteString }
        if let s = v as? String, !s.isEmpty { return s }
        return nil
    }

    // MARK: - Probe cache

    func probeTargets() -> [CDPTarget]? {
        let t = now()
        enum Action { case negative, cached([CDPTarget]), fetch }
        let action: Action = probeState.withLock { s in
            if t < s.failedUntil { return .negative }
            if !s.targets.isEmpty && (t - s.targetsAt) < Self.positiveProbeTTL { return .cached(s.targets) }
            return .fetch
        }
        switch action {
        case .negative: return nil
        case .cached(let targets): return targets
        case .fetch: break
        }
        guard let fresh = transport.listTargets(port: port, timeout: 0.2), !fresh.isEmpty else {
            let failTime = now()
            probeState.withLock { s in
                s.failedUntil = failTime + Self.negativeProbeTTL
                s.targets = []
            }
            return nil
        }
        let okTime = now()
        probeState.withLock { s in
            s.failedUntil = -.infinity
            s.targets = fresh
            s.targetsAt = okTime
        }
        return fresh
    }

    public func invalidateCache() {
        probeState.withLock { s in
            s.targets = []
            s.targetsAt = -.infinity
        }
    }

    /// Snapshot of open loopback CDP browser tabs (origin host ONLY, never path/query/tokens),
    /// capped at `limit`. When `ownerPID` is set, returns `nil` unless that exact PID owns the
    /// listening CDP port.
    public func pageTabs(ownerPID: pid_t? = nil, limit: Int = 20) -> [ClientState.CDPTabInfo]? {
        if let pid = ownerPID {
            guard pid > 0, ownsListeningPort(pid, port) else { return nil }
        }
        guard let targets = probeTargets() else { return nil }
        let pages = targets.filter { t in
            t.type == "page"
                && !t.url.hasPrefix("devtools://")
                && t.webSocketDebuggerUrl.flatMap { Self.loopbackWebSocketURL($0, port: port) } != nil
        }
        guard !pages.isEmpty else { return nil }
        return pages.prefix(max(1, limit)).enumerated().map { idx, target in
            let host = URL(string: target.url)?.host?.lowercased() ?? ""
            let title = String(target.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            return ClientState.CDPTabInfo(index: idx + 1, title: title, host: host, active: idx == 0)
        }
    }

    /// Switch or close browser tabs via verified loopback CDP (`Target.activateTarget` / `Target.closeTarget`).
    /// Matches `query` by exact 1-based index OR case-insensitive substring on `title`/`host`.
    /// Returns `nil` when `ownerPID` does not own the CDP port or the transport is unreachable (fail soft to AX).
    public func tabAction(_ action: TabAction, query: String, all: Bool, count: Int? = nil, ownerPID: pid_t, clock: SessionClock) -> ExecOutcome? {
        guard ownerPID > 0, ownsListeningPort(ownerPID, port) else { return nil }
        guard let targets = probeTargets() else { return nil }
        let pages = targets.filter { t in
            t.type == "page"
                && !t.url.hasPrefix("devtools://")
                && t.webSocketDebuggerUrl.flatMap { Self.loopbackWebSocketURL($0, port: port) } != nil
        }
        guard !pages.isEmpty else { return nil }
        let tabPairs: [(info: ClientState.CDPTabInfo, value: CDPTarget)] = pages.enumerated().map { idx, target in
            let host = URL(string: target.url)?.host?.lowercased() ?? ""
            let title = String(target.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(BrowserTabStrip.maxTitleChars))
            let info = ClientState.CDPTabInfo(index: idx + 1, title: title, host: host, active: idx == 0)
            return (info: info, value: target)
        }
        let t = clock.now()
        let browserWS = transport.browserWebSocketURL(port: port)
        func controlWebSocket(avoiding targetID: String? = nil, excluding closedIDs: Set<String> = []) -> URL? {
            if let browserWS { return browserWS }
            if let avoid = targetID,
               let other = pages.first(where: { $0.id != avoid && !closedIDs.contains($0.id) }),
               let raw = other.webSocketDebuggerUrl,
               let url = Self.loopbackWebSocketURL(raw, port: port)
            {
                return url
            }
            return pages.first(where: { !closedIDs.contains($0.id) })?.webSocketDebuggerUrl.flatMap { Self.loopbackWebSocketURL($0, port: port) }
                ?? pages.first?.webSocketDebuggerUrl.flatMap { Self.loopbackWebSocketURL($0, port: port) }
        }
        switch action {
        case .switchTab:
            let matches = BrowserTabStrip.matchTabs(tabPairs, query: query, all: false)
            guard let match = matches.first else {
                return ExecOutcome(ok: false, error: "tab_not_found", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": action.rawValue, "query": query])
            }
            guard let ws = controlWebSocket(),
                  let res = transport.send(wsURL: ws, method: "Target.activateTarget",
                                           params: ["targetId": match.value.id], timeout: 1.0),
                  (res["success"] as? Bool) != false
            else {
                invalidateCache()
                return ExecOutcome(ok: false, error: "tab_switch_failed", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": "switch", "query": query])
            }
            invalidateCache()
            return ExecOutcome(ok: true, via: "cdp-tab", postedAt: t,
                               observed: [
                                   "tab": "switch",
                                   "index": String(match.info.index),
                                   "title": String(match.info.title.prefix(80)),
                               ])
        case .close:
            let ordered: [(info: ClientState.CDPTabInfo, value: CDPTarget)]
            switch BrowserTabStrip.planClose(tabPairs, query: query, all: all, count: count) {
            case .notFound:
                return ExecOutcome(ok: false, error: "tab_not_found", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": action.rawValue, "query": query])
            case .lastTabProtected:
                return ExecOutcome(ok: false, error: "last_tab_protected", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": "close", "query": query])
            case .close(let list):
                ordered = list
            }
            var closed = 0
            var closedIDs = Set<String>()
            for m in ordered {
                guard let ws = controlWebSocket(avoiding: m.value.id, excluding: closedIDs) else { continue }
                if let res = transport.send(wsURL: ws, method: "Target.closeTarget",
                                            params: ["targetId": m.value.id], timeout: 1.0),
                   (res["success"] as? Bool) != false
                {
                    closed += 1
                    closedIDs.insert(m.value.id)
                }
            }
            invalidateCache()
            guard closed > 0 else {
                return ExecOutcome(ok: false, error: "tab_close_failed", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": "close", "query": query])
            }
            return ExecOutcome(ok: true, via: "cdp-tab", postedAt: t,
                               observed: ["tab": "close", "closed": String(closed)])
        case .keep:
            let plan = BrowserTabStrip.matchKeepTabs(tabPairs, query: query)
            guard !plan.kept.isEmpty else {
                return ExecOutcome(ok: false, error: "tab_not_found", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": action.rawValue, "query": query])
            }
            if plan.toClose.isEmpty {
                invalidateCache()
                return ExecOutcome(ok: true, via: "cdp-tab", postedAt: t,
                                   observed: ["tab": "keep", "closed": "0", "kept": String(plan.kept.count)])
            }
            var closed = 0
            var closedIDs = Set<String>()
            for m in plan.toClose {
                guard let ws = controlWebSocket(avoiding: m.value.id, excluding: closedIDs) else { continue }
                if let res = transport.send(wsURL: ws, method: "Target.closeTarget",
                                            params: ["targetId": m.value.id], timeout: 1.0),
                   (res["success"] as? Bool) != false
                {
                    closed += 1
                    closedIDs.insert(m.value.id)
                }
            }
            invalidateCache()
            guard closed > 0 else {
                return ExecOutcome(ok: false, error: "tab_close_failed", via: "cdp-tab", postedAt: t,
                                   observed: ["tab": "keep", "query": query])
            }
            return ExecOutcome(ok: true, via: "cdp-tab", postedAt: t,
                               observed: ["tab": "keep", "closed": String(closed), "kept": String(plan.kept.count)])
        }
    }

    /// Navigate the active page tab of a verified loopback CDP Chromium process to `url` via `Page.navigate`.
    public func navigate(url: URL, ownerPID: pid_t, clock: SessionClock) -> ExecOutcome? {
        guard ownerPID > 0, ownsListeningPort(ownerPID, port) else { return nil }
        guard let validated = (try? OpenTarget.linkURL(url.absoluteString)) ?? nil,
              let scheme = validated.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        guard let targets = probeTargets() else { return nil }
        guard let target = targets.first(where: { t in
            t.type == "page"
                && !t.url.hasPrefix("devtools://")
                && t.webSocketDebuggerUrl.flatMap { Self.loopbackWebSocketURL($0, port: port) } != nil
        }),
              let wsRaw = target.webSocketDebuggerUrl,
              let wsURL = Self.loopbackWebSocketURL(wsRaw, port: port)
        else { return nil }
        let t = clock.now()
        guard transport.send(wsURL: wsURL, method: "Page.navigate", params: ["url": validated.absoluteString], timeout: 2.0) != nil else {
            invalidateCache()
            return nil
        }
        return ExecOutcome(ok: true, via: "cdp-navigate", postedAt: t, observed: ["open": "url"])
    }

    // MARK: - Execute

    public func execute(_ cmd: Command, app: AXNode, cursor: CGPoint?, held: HeldState,
                        mapping: Mapping?, clock: SessionClock) -> ExecOutcome?
    {
        switch cmd {
        case .move, .click, .double, .drag, .scroll, .type, .press:
            break
        default:
            return nil
        }

        // Reject cmd shortcuts immediately before any AX/network work so Cmd+A / Cmd+L / Cmd+T stay on AX/pid-events.
        if case .press(let keys) = cmd {
            if keys.contains("cmd") || keys.contains("rightcmd")
                || held.keys.contains("cmd") || held.keys.contains("rightcmd")
            {
                return nil
            }
        }

        // Enforce strict target-PID isolation: only dispatch via CDP if this exact
        // browser process owns the listening loopback TCP socket on `self.port`.
        let pid = app.pid
        guard pid > 0, ownsListeningPort(pid, port) else { return nil }

        // Fast-exit when port was recently found closed.
        guard let targets = probeTargets() else { return nil }

        let area: WebAreaInfo
        switch cmd {
        case .type, .press:
            guard let focused = webFocusLookup(app) else { return nil }
            area = focused
        case .move, .click, .double, .drag, .scroll:
            guard let p = cursor, let found = webAreaLookup(app, p) else { return nil }
            area = found
        default:
            return nil
        }

        guard let target = Self.selectTarget(targets, url: area.url, title: area.title, port: port),
              let wsRaw = target.webSocketDebuggerUrl,
              let wsURL = Self.loopbackWebSocketURL(wsRaw, port: port)
        else { return nil }

        func rpc(_ method: String, _ params: [String: Any]) -> Bool {
            if transport.send(wsURL: wsURL, method: method, params: params, timeout: 0.4) != nil {
                return true
            }
            invalidateCache()
            return false
        }

        let mods = Self.cdpModifiers(held.modifiers)
        let t = clock.now()

        switch cmd {
        case .move:
            guard let p = cursor, let vp = Self.toViewport(point: p, webArea: area.frame) else { return nil }
            let buttons = held.button.map(Self.cdpButtonMask) ?? 0
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mouseMoved", "x": vp.x, "y": vp.y, "modifiers": mods, "buttons": buttons,
            ]) else { return nil }
            return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: p)

        case .click(_, _, let button, let count):
            guard let p = cursor, let vp = Self.toViewport(point: p, webArea: area.frame) else { return nil }
            return dispatchClick(vp: vp, global: p, button: button, count: count, mods: mods, t: t, rpc: rpc)

        case .double:
            guard let p = cursor, let vp = Self.toViewport(point: p, webArea: area.frame) else { return nil }
            return dispatchClick(vp: vp, global: p, button: .left, count: 2, mods: mods, t: t, rpc: rpc)

        case .drag(let x1, let y1, let x2, let y2):
            guard let m = mapping else { return nil }
            let g1 = m.toGlobal(Double(x1), Double(y1))
            let g2 = m.toGlobal(Double(x2), Double(y2))
            let p1 = CGPoint(x: g1.x, y: g1.y), p2 = CGPoint(x: g2.x, y: g2.y)
            guard let vp1 = Self.toViewport(point: p1, webArea: area.frame),
                  let vp2 = Self.toViewport(point: p2, webArea: area.frame)
            else { return nil }
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mouseMoved", "x": vp1.x, "y": vp1.y, "modifiers": mods, "buttons": 0,
            ]) else { return nil }
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mousePressed", "x": vp1.x, "y": vp1.y, "button": "left", "buttons": 1, "clickCount": 1, "modifiers": mods,
            ]) else { return nil }
            let steps = 8
            var lastPos = vp1
            for i in 1...steps {
                let frac = Double(i) / Double(steps)
                let x = vp1.x + (vp2.x - vp1.x) * frac
                let y = vp1.y + (vp2.y - vp1.y) * frac
                guard rpc("Input.dispatchMouseEvent", [
                    "type": "mouseMoved", "x": x, "y": y, "button": "left", "buttons": 1, "modifiers": mods,
                ]) else {
                    _ = rpc("Input.dispatchMouseEvent", [
                        "type": "mouseReleased", "x": lastPos.x, "y": lastPos.y, "button": "left", "buttons": 0, "clickCount": 1, "modifiers": mods,
                    ])
                    return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: p1)
                }
                lastPos = CGPoint(x: x, y: y)
            }
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mouseReleased", "x": vp2.x, "y": vp2.y, "button": "left", "buttons": 0, "clickCount": 1, "modifiers": mods,
            ]) else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: p1)
            }
            return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: p1)

        case .scroll(_, _, let dx, let dy):
            guard let p = cursor, let vp = Self.toViewport(point: p, webArea: area.frame) else { return nil }
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mouseWheel", "x": vp.x, "y": vp.y, "deltaX": Double(dx), "deltaY": Double(dy), "modifiers": mods,
            ]) else { return nil }
            return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: p)

        case .type(let text):
            guard !text.isEmpty else { return nil }
            guard rpc("Input.insertText", ["text": text]) else { return nil }
            return ExecOutcome(ok: true, via: "cdp-text", postedAt: t)

        case .press(let keys):
            let extraMods = keys.filter(Keys.isModifier)
            let mains = keys.filter { !Keys.isModifier($0) }
            guard !mains.isEmpty else { return nil }
            let allMods = Self.cdpModifiers(held.modifiers + extraMods)
            let shifted = (allMods & 8) != 0
            var specs: [KeySpec] = []
            specs.reserveCapacity(mains.count)
            for k in mains {
                guard let spec = Self.cdpKeySpec(k, shifted: shifted) else { return nil }
                specs.append(spec)
            }
            var dispatchedAny = false
            for spec in specs {
                var down: [String: Any] = [
                    "type": spec.text != nil ? "keyDown" : "rawKeyDown",
                    "key": spec.key,
                    "code": spec.code,
                    "windowsVirtualKeyCode": spec.vk,
                    "nativeVirtualKeyCode": spec.vk,
                    "modifiers": allMods,
                ]
                if let text = spec.text, (allMods & 3) == 0 {
                    down["text"] = text
                    down["unmodifiedText"] = spec.unmodifiedText ?? text
                }
                guard rpc("Input.dispatchKeyEvent", down) else {
                    if dispatchedAny {
                        return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-key", postedAt: t)
                    }
                    return nil
                }
                dispatchedAny = true
                let up: [String: Any] = [
                    "type": "keyUp",
                    "key": spec.key,
                    "code": spec.code,
                    "windowsVirtualKeyCode": spec.vk,
                    "nativeVirtualKeyCode": spec.vk,
                    "modifiers": allMods,
                ]
                guard rpc("Input.dispatchKeyEvent", up) else {
                    return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-key", postedAt: t)
                }
            }
            return ExecOutcome(ok: true, via: "cdp-key", postedAt: t)

        default:
            return nil
        }
    }

    private func dispatchClick(vp: CGPoint, global: CGPoint, button: MouseButton, count: Int,
                               mods: Int, t: Double, rpc: (String, [String: Any]) -> Bool) -> ExecOutcome?
    {
        guard rpc("Input.dispatchMouseEvent", [
            "type": "mouseMoved", "x": vp.x, "y": vp.y, "modifiers": mods, "buttons": 0,
        ]) else { return nil }
        let btn = Self.cdpButton(button)
        let mask = Self.cdpButtonMask(button)
        for n in 1...max(1, count) {
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mousePressed", "x": vp.x, "y": vp.y,
                "button": btn, "buttons": mask, "clickCount": n, "modifiers": mods,
            ]) else {
                if n > 1 {
                    return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: global)
                }
                return nil
            }
            guard rpc("Input.dispatchMouseEvent", [
                "type": "mouseReleased", "x": vp.x, "y": vp.y,
                "button": btn, "buttons": 0, "clickCount": n, "modifiers": mods,
            ]) else {
                return ExecOutcome(ok: false, error: "cdp_interrupted", via: "cdp-mouse", postedAt: t, cursor: global)
            }
        }
        return ExecOutcome(ok: true, via: "cdp-mouse", postedAt: t, cursor: global)
    }

    // MARK: - CDP input mapping helpers

    static func cdpButton(_ b: MouseButton) -> String {
        switch b {
        case .left: return "left"
        case .right: return "right"
        case .middle: return "middle"
        }
    }

    static func cdpButtonMask(_ b: MouseButton) -> Int {
        switch b {
        case .left: return 1
        case .right: return 2
        case .middle: return 4
        }
    }

    /// CDP modifier bitmask: Alt=1, Ctrl=2, Meta/Command=4, Shift=8.
    static func cdpModifiers(_ mods: [String]) -> Int {
        var mask = 0
        for m in mods {
            switch m {
            case "option", "rightoption": mask |= 1
            case "control", "rightcontrol": mask |= 2
            case "cmd", "rightcmd": mask |= 4
            case "shift", "rightshift": mask |= 8
            default: break
            }
        }
        return mask
    }

    struct KeySpec {
        let key: String
        let code: String
        let vk: Int
        let text: String?
        let unmodifiedText: String?
    }

    static func cdpKeySpec(_ name: String, shifted: Bool) -> KeySpec? {
        switch name {
        case "return": return KeySpec(key: "Enter", code: "Enter", vk: 13, text: "\r", unmodifiedText: "\r")
        case "tab": return KeySpec(key: "Tab", code: "Tab", vk: 9, text: nil, unmodifiedText: nil)
        case "escape": return KeySpec(key: "Escape", code: "Escape", vk: 27, text: nil, unmodifiedText: nil)
        case "delete": return KeySpec(key: "Backspace", code: "Backspace", vk: 8, text: nil, unmodifiedText: nil)
        case "forwarddelete": return KeySpec(key: "Delete", code: "Delete", vk: 46, text: nil, unmodifiedText: nil)
        case "space": return KeySpec(key: " ", code: "Space", vk: 32, text: " ", unmodifiedText: " ")
        case "left": return KeySpec(key: "ArrowLeft", code: "ArrowLeft", vk: 37, text: nil, unmodifiedText: nil)
        case "up": return KeySpec(key: "ArrowUp", code: "ArrowUp", vk: 38, text: nil, unmodifiedText: nil)
        case "right": return KeySpec(key: "ArrowRight", code: "ArrowRight", vk: 39, text: nil, unmodifiedText: nil)
        case "down": return KeySpec(key: "ArrowDown", code: "ArrowDown", vk: 40, text: nil, unmodifiedText: nil)
        case "home": return KeySpec(key: "Home", code: "Home", vk: 36, text: nil, unmodifiedText: nil)
        case "end": return KeySpec(key: "End", code: "End", vk: 35, text: nil, unmodifiedText: nil)
        case "pageup": return KeySpec(key: "PageUp", code: "PageUp", vk: 33, text: nil, unmodifiedText: nil)
        case "pagedown": return KeySpec(key: "PageDown", code: "PageDown", vk: 34, text: nil, unmodifiedText: nil)
        default:
            if name.hasPrefix("f"), let n = Int(name.dropFirst()), (1...12).contains(n) {
                return KeySpec(key: "F\(n)", code: "F\(n)", vk: 111 + n, text: nil, unmodifiedText: nil)
            }
            guard name.count == 1, let ch = name.first, let ascii = ch.asciiValue else { return nil }
            if ascii >= 97 && ascii <= 122 {
                let upper = String(ch).uppercased()
                let out = shifted ? upper : name
                return KeySpec(key: out, code: "Key\(upper)", vk: Int(ascii - 32), text: out, unmodifiedText: name)
            }
            if ascii >= 48 && ascii <= 57 {
                let shiftedDigits: [String: String] = [
                    "0": ")", "1": "!", "2": "@", "3": "#", "4": "$",
                    "5": "%", "6": "^", "7": "&", "8": "*", "9": "(",
                ]
                let out = shifted ? (shiftedDigits[name] ?? name) : name
                return KeySpec(key: out, code: "Digit\(name)", vk: Int(ascii), text: out, unmodifiedText: name)
            }
            let punct: [String: (code: String, vk: Int, shifted: String)] = [
                "-": ("Minus", 189, "_"), "=": ("Equal", 187, "+"),
                "[": ("BracketLeft", 219, "{"), "]": ("BracketRight", 221, "}"), "\\": ("Backslash", 220, "|"),
                ";": ("Semicolon", 186, ":"), "'": ("Quote", 222, "\""), "`": ("Backquote", 192, "~"),
                ",": ("Comma", 188, "<"), ".": ("Period", 190, ">"), "/": ("Slash", 191, "?"),
            ]
            if let p = punct[name] {
                let out = shifted ? p.shifted : name
                return KeySpec(key: out, code: p.code, vk: p.vk, text: out, unmodifiedText: name)
            }
            let directShifted: [String: (code: String, vk: Int, base: String)] = [
                "!": ("Digit1", 49, "1"), "@": ("Digit2", 50, "2"), "#": ("Digit3", 51, "3"),
                "$": ("Digit4", 52, "4"), "%": ("Digit5", 53, "5"), "^": ("Digit6", 54, "6"),
                "&": ("Digit7", 55, "7"), "*": ("Digit8", 56, "8"), "(": ("Digit9", 57, "9"),
                ")": ("Digit0", 48, "0"), "_": ("Minus", 189, "-"), "+": ("Equal", 187, "="),
                "{": ("BracketLeft", 219, "["), "}": ("BracketRight", 221, "]"), "|": ("Backslash", 220, "\\"),
                ":": ("Semicolon", 186, ";"), "\"": ("Quote", 222, "'"), "~": ("Backquote", 192, "`"),
                "<": ("Comma", 188, ","), ">": ("Period", 190, "."), "?": ("Slash", 191, "/"),
            ]
            if let s = directShifted[name] {
                return KeySpec(key: name, code: s.code, vk: s.vk, text: name, unmodifiedText: s.base)
            }
            return nil
        }
    }
}
