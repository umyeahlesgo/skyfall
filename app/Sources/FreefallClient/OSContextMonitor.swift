import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import FreefallCore
import os

/// Event-driven + 8 s `.utility`-queue OS situational awareness monitor.
/// Collects running regular apps (names + window visibility state, max 32)
/// and optional CDP browser tabs (origin host ONLY, max 20).
///
/// **Strict Private-mode invariant:**
/// When `isPrivate == true`:
/// - `running_apps` is ALWAYS `nil` (omitted from `client.state`).
/// - `cdp_tabs` is emitted ONLY when the bound `targetApp` PID itself owns the CDP port.
public final class OSContextMonitor {
    public static let maxApps = 32
    public static let maxTabs = 20
    public static let refreshInterval: TimeInterval = 8.0

    public struct Snapshot: Equatable, Sendable {
        public var runningApps: [ClientState.RunningAppInfo]?
        public var cdpTabs: [ClientState.CDPTabInfo]?

        public init(runningApps: [ClientState.RunningAppInfo]? = nil, cdpTabs: [ClientState.CDPTabInfo]? = nil) {
            self.runningApps = runningApps
            self.cdpTabs = cdpTabs
        }
    }

    /// Raw per-app facts used by the pure classifier (testable without live windows).
    public struct AppProbe: Equatable, Sendable {
        public var pid: pid_t
        public var name: String
        public var isFrontmost: Bool
        public var isHidden: Bool
        public var hasOnScreenWindow: Bool
        public var hasMinimizedWindow: Bool
        public var hasAnyWindow: Bool

        public init(pid: pid_t, name: String, isFrontmost: Bool = false, isHidden: Bool = false,
                    hasOnScreenWindow: Bool = false, hasMinimizedWindow: Bool = false, hasAnyWindow: Bool = false)
        {
            self.pid = pid
            self.name = name
            self.isFrontmost = isFrontmost
            self.isHidden = isHidden
            self.hasOnScreenWindow = hasOnScreenWindow
            self.hasMinimizedWindow = hasMinimizedWindow
            self.hasAnyWindow = hasAnyWindow
        }
    }

    private struct Cache: @unchecked Sendable {
        var apps: [ClientState.RunningAppInfo] = []
        var cdpTabs: [ClientState.CDPTabInfo]?
        var cdpOwnerPID: pid_t?
        var regularChromiumPIDs: [pid_t]?
        var running = false
        var isPrivateMode = false
        var boundPIDProvider: (() -> pid_t?)?
        var timer: DispatchSourceTimer?
        var observers: [NSObjectProtocol] = []
    }

    private let queue = DispatchQueue(label: "freefall.oscontext", qos: .utility)
    private let cache = OSAllocatedUnfairLock(initialState: Cache())
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// When true (Private mode), skips `probeRunningApps` completely and clears cached apps.
    public var isPrivateMode: Bool {
        get { cache.withLock { $0.isPrivateMode } }
        set {
            cache.withLock { s in
                s.isPrivateMode = newValue
                if newValue { s.apps = [] }
            }
        }
    }

    /// Optional provider for the currently bound capture PID (used in Private mode so
    /// periodic refreshes only ever inspect the bound target app, never other apps).
    public var boundPIDProvider: (() -> pid_t?)? {
        get { cache.withLock { $0.boundPIDProvider } }
        set { cache.withLock { $0.boundPIDProvider = newValue } }
    }

    public var cdpBridge: CDPBridge?
    public var onChange: (() -> Void)?

    /// Injectable hooks for deterministic unit testing.
    public var collectApps: () -> [AppProbe]
    public var collectCDPTabs: (_ ownerPID: pid_t?) -> (tabs: [ClientState.CDPTabInfo]?, ownerPID: pid_t?)
    /// Shallow AX Tab-Strip fallback hook (runs when CDP is unavailable for a browser).
    public var collectAXTabs: (_ pid: pid_t, _ limit: Int) -> [ClientState.CDPTabInfo]?
    /// Resolves `(pid, bundleID)` of the frontmost app when it is a known browser.
    public var frontmostBrowserApp: () -> (pid: pid_t, bundleID: String)?
    /// Resolves whether a given PID belongs to a known browser (for bound-PID AX fallback).
    public var isBrowserPID: (_ pid: pid_t) -> Bool

    public init(cdpBridge: CDPBridge? = CDPBridge.shared) {
        self.cdpBridge = cdpBridge
        let own = ownPID
        self.collectApps = { [] }
        self.collectAXTabs = { pid, limit in
            let found = BrowserTabStrip.probe(pid: pid, limit: limit)
            return found.isEmpty ? nil : found.map(\.info)
        }
        self.frontmostBrowserApp = {
            guard let front = NSWorkspace.shared.frontmostApplication,
                  let bid = front.bundleIdentifier,
                  AXNode.isBrowserBundle(bid)
            else { return nil }
            return (front.processIdentifier, bid)
        }
        self.isBrowserPID = { pid in
            guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
            return AXNode.isBrowserBundle(app.bundleIdentifier)
        }
        self.collectCDPTabs = { _ in (nil, nil) }
        self.collectApps = { [weak self] in
            let result = Self.probeRunningApps(excluding: own)
            self?.cache.withLock { $0.regularChromiumPIDs = result.chromiumPIDs }
            return result.probes
        }
        self.collectCDPTabs = { [weak self, weak cdpBridge] ownerPID in
            if let pid = ownerPID {
                if let bridge = cdpBridge,
                   let tabs = bridge.pageTabs(ownerPID: pid, limit: Self.maxTabs), !tabs.isEmpty
                {
                    return (tabs, pid)
                }
                if let self, self.isBrowserPID(pid),
                   let axTabs = self.collectAXTabs(pid, Self.maxTabs), !axTabs.isEmpty
                {
                    return (axTabs, pid)
                }
                return (nil, nil)
            }
            // Screen mode: prefer the frontmost browser (CDP first, then shallow AX tab-strip fallback).
            if let self, let front = self.frontmostBrowserApp() {
                if let bridge = cdpBridge,
                   let tabs = bridge.pageTabs(ownerPID: front.pid, limit: Self.maxTabs), !tabs.isEmpty
                {
                    return (tabs, front.pid)
                }
                if let axTabs = self.collectAXTabs(front.pid, Self.maxTabs), !axTabs.isEmpty {
                    return (axTabs, front.pid)
                }
            }
            // Otherwise, reuse the regular-app Chromium PIDs from this refresh (never query
            // `.bundleIdentifier` on non-regular background daemons).
            if let bridge = cdpBridge {
                let candidatePIDs: [pid_t]
                if let cached = self?.cache.withLock({ $0.regularChromiumPIDs }) {
                    candidatePIDs = cached
                } else {
                    candidatePIDs = NSWorkspace.shared.runningApplications
                        .filter { $0.activationPolicy == .regular && AXNode.isChromiumBundle($0.bundleIdentifier) }
                        .map(\.processIdentifier)
                }
                for pid in candidatePIDs {
                    if let tabs = bridge.pageTabs(ownerPID: pid, limit: Self.maxTabs), !tabs.isEmpty {
                        return (tabs, pid)
                    }
                }
            }
            return (nil, nil)
        }
    }

    deinit {
        stop()
    }

    // MARK: - Pure classification & Private-mode filtering

    public static func classify(_ probe: AppProbe) -> String {
        if probe.isFrontmost { return "frontmost" }
        if probe.isHidden { return "hidden" }
        if probe.hasOnScreenWindow { return "visible" }
        if probe.hasMinimizedWindow { return "minimized" }
        if probe.hasAnyWindow { return "other_space" }
        return "no_window"
    }

    public static func buildRunningApps(from probes: [AppProbe], limit: Int = maxApps) -> [ClientState.RunningAppInfo] {
        var seen = Set<String>()
        let filtered = probes.compactMap { probe -> (name: String, state: String, isFront: Bool)? in
            let clean = probe.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let key = clean.lowercased()
            guard seen.insert(key).inserted else { return nil }
            return (String(clean.prefix(64)), classify(probe), probe.isFrontmost)
        }
        let sorted = filtered.sorted { a, b in
            if a.isFront != b.isFront { return a.isFront }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return sorted.prefix(max(1, limit)).map { ClientState.RunningAppInfo(name: $0.name, state: $0.state) }
    }

    /// Enforce Private-mode invariants synchronously on any collected data.
    public static func filterForSession(apps: [ClientState.RunningAppInfo],
                                        cdpTabs: [ClientState.CDPTabInfo]?,
                                        cdpOwnerPID: pid_t?,
                                        isPrivate: Bool,
                                        boundPID: pid_t?) -> Snapshot
    {
        if isPrivate {
            // Strict invariant: NEVER leak running_apps in Private mode.
            // Only emit cdp_tabs when the bound target app PID itself owns the CDP port.
            let tabs: [ClientState.CDPTabInfo]?
            if let bound = boundPID, let owner = cdpOwnerPID, bound == owner, let list = cdpTabs, !list.isEmpty {
                tabs = Array(list.prefix(maxTabs))
            } else {
                tabs = nil
            }
            return Snapshot(runningApps: nil, cdpTabs: tabs)
        }
        let appsOut = apps.isEmpty ? nil : Array(apps.prefix(maxApps))
        let tabsOut = (cdpTabs?.isEmpty == false) ? Array(cdpTabs!.prefix(maxTabs)) : nil
        return Snapshot(runningApps: appsOut, cdpTabs: tabsOut)
    }

    // MARK: - Lifecycle

    public func start() {
        let shouldStart = cache.withLock { s -> Bool in
            if s.running { return false }
            s.running = true
            return true
        }
        guard shouldStart else { return }

        let ws = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ]
        let newObservers = names.map { name in
            ws.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.refreshAsync(boundPID: nil)
            }
        }

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Self.refreshInterval, repeating: Self.refreshInterval, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            self?.refreshNow(boundPID: nil)
        }

        let installed = cache.withLock { s -> Bool in
            guard s.running else { return false }
            s.observers = newObservers
            s.timer = t
            return true
        }
        if installed {
            t.resume()
            refreshAsync(boundPID: nil)
        } else {
            t.cancel()
            t.resume()
            newObservers.forEach { ws.removeObserver($0) }
        }
    }

    public func stop() {
        let (oldTimer, oldObservers) = cache.withLock { s -> (DispatchSourceTimer?, [NSObjectProtocol]) in
            s.running = false
            let t = s.timer
            let obs = s.observers
            s.timer = nil
            s.observers = []
            return (t, obs)
        }
        oldTimer?.cancel()
        let ws = NSWorkspace.shared.notificationCenter
        oldObservers.forEach { ws.removeObserver($0) }
    }

    /// Trigger an asynchronous refresh on the `.utility` queue.
    public func refreshAsync(boundPID: pid_t?, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            self?.refreshNow(boundPID: boundPID)
            completion?()
        }
    }

    /// Synchronous refresh (useful for unit tests and initial state).
    @discardableResult
    public func refreshNow(boundPID: pid_t? = nil) -> Snapshot {
        let (privateMode, provider) = cache.withLock { s -> (Bool, (() -> pid_t?)?) in
            s.regularChromiumPIDs = nil
            return (s.isPrivateMode, s.boundPIDProvider)
        }
        let apps: [ClientState.RunningAppInfo]
        if privateMode {
            apps = []
        } else {
            let probes = collectApps()
            apps = Self.buildRunningApps(from: probes, limit: Self.maxApps)
        }
        let effectiveBoundPID = boundPID ?? (privateMode ? provider?() : nil)
        let cdp: (tabs: [ClientState.CDPTabInfo]?, ownerPID: pid_t?)
        if privateMode && effectiveBoundPID == nil {
            cdp = (nil, nil)
        } else {
            cdp = collectCDPTabs(effectiveBoundPID)
        }
        let changed = cache.withLock { s -> Bool in
            let prevApps = s.apps
            let prevTabs = s.cdpTabs
            let prevOwner = s.cdpOwnerPID
            s.apps = apps
            s.cdpTabs = cdp.tabs
            s.cdpOwnerPID = cdp.ownerPID
            return prevApps != apps || prevTabs != cdp.tabs || prevOwner != cdp.ownerPID
        }
        if changed, let onChange {
            DispatchQueue.main.async { onChange() }
        }
        return Snapshot(runningApps: apps.isEmpty ? nil : apps, cdpTabs: cdp.tabs)
    }

    /// Read the latest cached snapshot, applying Private-mode filtering synchronously.
    public func snapshot(isPrivate: Bool, boundPID: pid_t?) -> Snapshot {
        let state = cache.withLock { ($0.apps, $0.cdpTabs, $0.cdpOwnerPID) }
        return Self.filterForSession(
            apps: state.0,
            cdpTabs: state.1,
            cdpOwnerPID: state.2,
            isPrivate: isPrivate,
            boundPID: boundPID
        )
    }

    // MARK: - Live macOS probing (runs on `.utility` queue)

    private static func probeRunningApps(excluding ownPID: pid_t) -> (probes: [AppProbe], chromiumPIDs: [pid_t]) {
        let (onScreen, allWindows) = windowOwnerPIDSets()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let trusted = AXPermission.trusted

        let regular = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ownPID
        }
        var probes: [AppProbe] = []
        var chromiumPIDs: [pid_t] = []
        probes.reserveCapacity(regular.count)
        for app in regular {
            let pid = app.processIdentifier
            if AXNode.isChromiumBundle(app.bundleIdentifier) {
                chromiumPIDs.append(pid)
            }
            guard let name = app.localizedName, !name.isEmpty else { continue }
            let isFront = (pid == frontPID)
            let isHidden = app.isHidden
            let hasOnScreen = onScreen.contains(pid)
            let hasAny = allWindows.contains(pid)
            var hasMinimized = false
            if trusted && !hasOnScreen && !isHidden && hasAny {
                hasMinimized = hasMinimizedAXWindow(pid: pid)
            }
            probes.append(AppProbe(
                pid: pid,
                name: name,
                isFrontmost: isFront,
                isHidden: isHidden,
                hasOnScreenWindow: hasOnScreen,
                hasMinimizedWindow: hasMinimized,
                hasAnyWindow: hasAny
            ))
        }
        return (probes, chromiumPIDs)
    }

    private static func windowOwnerPIDSets() -> (onScreen: Set<pid_t>, all: Set<pid_t>) {
        guard let info = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return ([], [])
        }
        var onScreen = Set<pid_t>()
        var all = Set<pid_t>()
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t
            else { continue }
            if let b = w[kCGWindowBounds as String] as? [String: CGFloat],
               (b["Width"] ?? 0) <= 1 || (b["Height"] ?? 0) <= 1
            {
                continue
            }
            all.insert(pid)
            if (w[kCGWindowIsOnscreen as String] as? Bool) == true {
                onScreen.insert(pid)
            }
        }
        return (onScreen, all)
    }

    private static func hasMinimizedAXWindow(pid: pid_t) -> Bool {
        let root = AXNode.application(pid: pid)
        root.setMessagingTimeout(0.08)
        for w in root.windows.prefix(6) {
            w.setMessagingTimeout(0.08)
            if AXNode.extractBool(w.attr(kAXMinimizedAttribute)) == true {
                return true
            }
        }
        return false
    }
}
