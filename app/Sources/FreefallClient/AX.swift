import AppKit
import ApplicationServices
import FreefallCore
import os

/// Thin, fail-soft wrapper over the Accessibility API. Every call returns nil
/// or false instead of throwing, so the executor can fall back to events.
public struct AXNode: CustomStringConvertible {
    public let element: AXUIElement

    public init(_ element: AXUIElement) { self.element = element }

    public static func application(pid: pid_t) -> AXNode { AXNode(AXUIElementCreateApplication(pid)) }
    public static var systemWide: AXNode { AXNode(AXUIElementCreateSystemWide()) }

    // MARK: - Web / Chromium accessibility activation

    /// Process instances for which web accessibility activation has already been
    /// evaluated, capped at 128 entries so long-running sessions stay bounded.
    private static let webAXCache = OSAllocatedUnfairLock<[ProcessIdentity: Bool]>(initialState: [:])
    private static let webAXCacheCap = 128

    /// Bundle IDs (lowercased) of Chromium-based browsers that support Chrome
    /// DevTools Protocol and lazy web accessibility trees.
    public static let chromiumBrowserBundles: Set<String> = ReplyPlacement.chromiumBrowserBundleIDs

    /// Additional browsers and common web/Electron apps that build their AX tree
    /// lazily until AXEnhancedUserInterface / AXManualAccessibility is set.
    private static let webAXExtraBundles: Set<String> = ReplyPlacement.nonChromiumBrowserBundleIDs.union([
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.todesktop.230313mzl4w4u92",
        "com.tinyspeck.slackmacgap",
        "com.hnc.discord",
        "notion.id",
        "com.linear",
        "md.obsidian",
        "com.figma.desktop",
        "com.spotify.client",
    ])

    public static func isChromiumBundle(_ bundleID: String?) -> Bool {
        guard let b = bundleID?.lowercased() else { return false }
        return chromiumBrowserBundles.contains(b)
    }

    public static func isChromiumBrowser(pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return isChromiumBundle(app.bundleIdentifier)
    }

    public static func isWebAXCandidate(pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        if let bid = app.bundleIdentifier?.lowercased() {
            if chromiumBrowserBundles.contains(bid) || webAXExtraBundles.contains(bid) { return true }
        }
        if let frameworks = app.bundleURL?.appendingPathComponent("Contents/Frameworks") {
            let fm = FileManager.default
            if fm.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path)
                || fm.fileExists(atPath: frameworks.appendingPathComponent("Chromium Embedded Framework.framework").path)
            {
                return true
            }
        }
        return false
    }

    /// Turn on lazy web accessibility trees (Chromium, Electron, WebKit, Gecko)
    /// once per process instance. Pass `force: true` when an `AXWebArea` is
    /// encountered with no children yet. Returns true when web accessibility
    /// was newly enabled for this process instance.
    @discardableResult
    public static func enableWebAccessibility(pid: pid_t, force: Bool = false) -> Bool {
        guard pid > 0, let id = ProcessIdentity.of(pid) else { return false }
        let cached = webAXCache.withLock { $0[id] }
        if !force, cached != nil { return false }
        let candidate = force || isWebAXCandidate(pid: pid)
        if !candidate {
            webAXCache.withLock { cache in
                if cache.count >= webAXCacheCap && cache[id] == nil {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[id] = false
            }
            return false
        }
        let app = AXNode.application(pid: pid)
        app.setMessagingTimeout(0.15)
        let ok1 = app.set("AXEnhancedUserInterface", kCFBooleanTrue)
        let ok2 = app.set("AXManualAccessibility", kCFBooleanTrue)
        guard ok1 || ok2 else { return false }
        webAXCache.withLock { cache in
            if cache.count >= webAXCacheCap && cache[id] == nil {
                cache.removeAll(keepingCapacity: true)
            }
            cache[id] = true
        }
        return cached != true
    }

    // MARK: - Attribute access (single & batched)

    public func setMessagingTimeout(_ seconds: Float) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    public func attr(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return err == .success ? value : nil
    }

    /// Fetch multiple attributes in one IPC call, dropping `AXValue` `.axError`
    /// sentinels that macOS returns for missing or unsupported attributes.
    public func attrs(_ names: [String]) -> [String: CFTypeRef] {
        guard !names.isEmpty else { return [:] }
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values)
        if err == .notImplemented {
            var out: [String: CFTypeRef] = [:]
            for name in names {
                if let v = attr(name) { out[name] = v }
            }
            return out
        }
        guard err == .success, let arr = values else { return [:] }
        let count = min(names.count, CFArrayGetCount(arr))
        var out: [String: CFTypeRef] = [:]
        out.reserveCapacity(count)
        let axValueType = AXValueGetTypeID()
        for i in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(arr, i) else { continue }
            let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as CFTypeRef
            if CFGetTypeID(ref) == axValueType, AXValueGetType(ref as! AXValue) == .axError {
                continue
            }
            out[names[i]] = ref
        }
        return out
    }

    public static func extractString(_ raw: CFTypeRef?) -> String? {
        guard let v = raw else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public static func extractBool(_ raw: CFTypeRef?) -> Bool? {
        guard let v = raw else { return nil }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return nil
    }

    public static func extractFrame(position p: CFTypeRef?, size s: CFTypeRef?) -> CGRect? {
        guard let p, let s,
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: point, size: size)
    }

    public static func extractChildren(_ raw: CFTypeRef?) -> [AXNode] {
        guard let arr = raw as? [AXUIElement] else { return [] }
        return arr.map(AXNode.init)
    }

    public static func extractNode(_ raw: CFTypeRef?) -> AXNode? {
        guard let v = raw, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    public func string(_ name: String) -> String? {
        Self.extractString(attr(name))
    }

    public var role: String { string(kAXRoleAttribute) ?? "" }
    public var subrole: String { string(kAXSubroleAttribute) ?? "" }
    public var title: String { string(kAXTitleAttribute) ?? "" }
    public var identifier: String { string(kAXIdentifierAttribute) ?? "" }
    public var label: String { string(kAXDescriptionAttribute) ?? "" }
    public var value: String? { string(kAXValueAttribute) }
    public var enabled: Bool { Self.extractBool(attr(kAXEnabledAttribute)) ?? true }
    public var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(element, &p)
        return p
    }

    public var children: [AXNode] { Self.extractChildren(attr(kAXChildrenAttribute)) }
    public var parent: AXNode? { Self.extractNode(attr(kAXParentAttribute)) }
    public var focused: AXNode? { Self.extractNode(attr(kAXFocusedUIElementAttribute)) }

    public var windows: [AXNode] {
        guard let arr = attr(kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return arr.map(AXNode.init)
    }

    func node(_ name: String) -> AXNode? { Self.extractNode(attr(name)) }

    /// Every window we can reach. `AXWindows` can come back empty (for example
    /// while the app's windows sit on another Space), so also try the main and
    /// focused window, the focused element's window, and window children.
    public var allWindows: [AXNode] {
        var out = windows
        let extra = [node(kAXMainWindowAttribute), node(kAXFocusedWindowAttribute), focused?.node(kAXWindowAttribute),
                     focused.flatMap { $0.role == "AXWindow" ? $0 : nil }]
        for case let w? in extra where !out.contains(where: { CFEqual($0.element, w.element) }) { out.append(w) }
        for c in children where c.role == "AXWindow" && !out.contains(where: { CFEqual($0.element, c.element) }) { out.append(c) }
        return out
    }

    /// Frame in Quartz global points (top-left origin), fetched in 1 IPC.
    public var frame: CGRect? {
        let a = attrs([kAXPositionAttribute, kAXSizeAttribute])
        return Self.extractFrame(position: a[kAXPositionAttribute], size: a[kAXSizeAttribute])
    }

    public var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let arr = names as? [String] else { return [] }
        return arr
    }

    public func isSettable(_ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    @discardableResult
    public func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }

    @discardableResult
    public func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, name as CFString, value) == .success
    }

    /// Hit test. On an application element the app itself answers, so this
    /// works even when other windows cover the point.
    public func element(at point: CGPoint) -> AXNode? {
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &out) == .success, let e = out else {
            return nil
        }
        return AXNode(e)
    }

    /// Hit test with a fallback: when the app does not answer the hit test
    /// (seen right after launch), walk its windows for the smallest element
    /// whose frame holds the point.
    public func elementOrDeepest(at p: CGPoint) -> AXNode? {
        setMessagingTimeout(0.15)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.15
        let containers: Set<String> = [
            "AXApplication", "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea",
            "AXWebArea", "AXGenericElement", "AXSection", "AXList", "AXTable", "AXOutline",
            "AXTabGroup", "AXLandmarkMain", "AXLandmarkNavigation", "AXLandmarkRegion",
            "AXLandmarkContentInfo", "AXLandmarkBanner",
        ]
        // Inactive apps can answer with an element that does not hold the point
        // (often their menu bar); ignore such hits.
        var hitRole = ""
        let hit: AXNode? = element(at: p).flatMap { h -> AXNode? in
            h.setMessagingTimeout(0.15)
            let a = h.attrs([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute])
            let r = Self.extractString(a[kAXRoleAttribute]) ?? ""
            hitRole = r
            guard r != "AXApplication" else { return h }
            guard let f = Self.extractFrame(position: a[kAXPositionAttribute], size: a[kAXSizeAttribute]),
                  f.contains(p) else { return nil }
            return h
        }
        // A hit on a leaf is final; a hit on a container (window, group, web
        // area) is refined by walking down, because some apps answer coarse hit
        // tests when their window is not on the current Space or inactive.
        if let h = hit, !containers.contains(hitRole) { return h }
        var best: (AXNode, CGFloat)?
        let roots: [AXNode] = hit.map { hitRole == "AXApplication" ? allWindows : [$0] } ?? allWindows
        var stack: [AXNode] = []
        for r in roots.reversed() {
            if CFAbsoluteTimeGetCurrent() >= deadline { break }
            r.setMessagingTimeout(0.15)
            if r.frame?.contains(p) ?? false { stack.append(r) }
        }
        var seen = 0
        var forcedWebAX = false
        let batchKeys = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]
        while let n = stack.popLast(), seen < 3000, CFAbsoluteTimeGetCurrent() < deadline {
            seen += 1
            n.setMessagingTimeout(0.15)
            let a = n.attrs(batchKeys)
            guard let f = Self.extractFrame(position: a[kAXPositionAttribute], size: a[kAXSizeAttribute]),
                  f.contains(p) else { continue }
            let area = f.width * f.height
            if best == nil || area <= best!.1 { best = (n, area) }
            var kids = Self.extractChildren(a[kAXChildrenAttribute])
            if kids.isEmpty, !forcedWebAX, Self.extractString(a[kAXRoleAttribute]) == "AXWebArea" {
                forcedWebAX = true
                Self.enableWebAccessibility(pid: n.pid, force: true)
                kids = n.children
            }
            if !kids.isEmpty {
                stack.append(contentsOf: kids.reversed())
            }
        }
        return best?.0 ?? hit
    }

    /// Depth-first search, bounded so a huge tree cannot stall the executor.
    public func first(maxNodes: Int = 4000, where match: (AXNode) -> Bool) -> AXNode? {
        var stack = [self]
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }

    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
        "AXLink", "AXDisclosureTriangle", "AXMenuBarItem", "AXTab",
    ]

    public var isText: Bool { Self.textRoles.contains(role) }

    /// Standard text inputs plus `contenteditable` `AXGroup` elements (Chromium,
    /// Electron, WebKit).
    public func isEditable(role: String) -> Bool {
        if Self.textRoles.contains(role) { return true }
        guard role == "AXGroup" else { return false }
        if Self.extractBool(attr("AXEditable")) == true { return true }
        return isSettable(kAXSelectedTextAttribute) || isSettable(kAXValueAttribute)
    }

    public var isEditable: Bool { isEditable(role: role) }

    public var isPressable: Bool { Self.pressRoles.contains(role) || actions.contains(kAXPressAction) && role != "AXWindow" }

    /// A password field (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField). Its value is never read back or reported.
    public var isSecure: Bool { AXSearch.isSecure(role: role, subrole: subrole) }

    static func buildSummary(role: String, subrole: String, title: String?, id: String?, label: String?, value: String?) -> [String: String] {
        let secure = AXSearch.isSecure(role: role, subrole: subrole)
        var d: [String: String] = ["role": secure ? "AXSecureTextField" : role]
        if secure && !subrole.isEmpty { d["subrole"] = subrole }
        if let t = title, !t.isEmpty { d["title"] = t }
        if let id, !id.isEmpty { d["id"] = id }
        if let l = label, !l.isEmpty { d["label"] = l }
        if !secure, let v = value, !v.isEmpty {
            d["value"] = String(v.prefix(200))
        }
        return d
    }

    public var summary: [String: String] {
        let a = attrs([
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
            kAXIdentifierAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        ])
        return Self.buildSummary(
            role: Self.extractString(a[kAXRoleAttribute]) ?? "",
            subrole: Self.extractString(a[kAXSubroleAttribute]) ?? "",
            title: Self.extractString(a[kAXTitleAttribute]),
            id: Self.extractString(a[kAXIdentifierAttribute]),
            label: Self.extractString(a[kAXDescriptionAttribute]),
            value: Self.extractString(a[kAXValueAttribute]))
    }

    public var description: String {
        let s = summary
        let r = s["role"] ?? ""
        let name = [s["title"], s["label"], s["id"]].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? ""
        return "\(r)\(name.isEmpty ? "" : " '\(name)'")\(s["value"].map { " value='\($0.prefix(60))'" } ?? "")"
    }
}

public enum AXPermission {
    public static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt only when `prompt` is true.
    public static func check(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }
}

/// Finding running apps by name or bundle id.
public enum Apps {
    public static func find(_ nameOrBundle: String) -> NSRunningApplication? {
        let q = nameOrBundle.lowercased()
        let apps = NSWorkspace.shared.runningApplications
        return apps.first { $0.bundleIdentifier?.lowercased() == q }
            ?? apps.first { $0.localizedName?.lowercased() == q }
            ?? apps.first { $0.executableURL?.lastPathComponent.lowercased() == q }
    }

    public static var frontmost: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    /// The app that owns the on-screen window under a global point.
    public static func pidAt(_ p: CGPoint, excluding: Set<pid_t> = []) -> pid_t? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = w[kCGWindowOwnerPID as String] as? pid_t, !excluding.contains(pid),
                let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return pid }
        }
        return nil
    }
}
