import AppKit
import FreefallCore

/// Reference stored in `ElementTableStore`: either a macOS Accessibility node
/// or a WeakRef-backed DOM handle inside a pinned CDP browser tab.
public enum ElementRef {
    case ax(AXNode)
    case cdp(targetID: String, tableID: String, n: Int)
}

/// Reads the target app's element table (`ax.elements`) with the same walk
/// `ax.query` uses (`AXSearch`), and re-reads one element before acting.
///
/// Privacy: only the app the capture is bound to (pid plus start time) is
/// read, never another app; password fields and what is under them are never
/// listed; elements whose top-left is not on the frame are skipped.
public enum ElementReader {
    /// Roles the model acts on directly (listed first).
    static let actionable: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXCell", "AXRow", "AXSwitch", "AXSlider", "AXIncrementor",
    ])

    public static func snapshot(_ n: AXNode) -> ElementSnapshot? {
        let a = n.attrs([
            kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute,
            kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue",
            kAXIdentifierAttribute, kAXEnabledAttribute,
        ])
        let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
        guard !role.isEmpty, let f = AXNode.extractFrame(position: a[kAXPositionAttribute], size: a[kAXSizeAttribute]) else {
            return nil  // gone, or not on screen
        }
        let title = AXNode.extractString(a[kAXTitleAttribute]) ?? ""
        let label = AXNode.extractString(a[kAXDescriptionAttribute]) ?? ""
        let placeholder = AXNode.extractString(a["AXPlaceholderValue"]) ?? ""
        let id = AXNode.extractString(a[kAXIdentifierAttribute]) ?? ""
        let name = [title, label, placeholder, id].joined(separator: "\u{1F}")
        let enabled = AXNode.extractBool(a[kAXEnabledAttribute]) ?? true
        return ElementSnapshot(role: role, name: name, frame: [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)],
                               enabled: enabled, pid: n.pid)
    }

    /// The numbered table for one frame: actionable and enabled first, at most `limit`.
    public static func table(of app: NSRunningApplication?, mapping: Mapping?, limit: Int = ElementOrdering.defaultLimit)
        -> (entries: [ElementEntry<AXNode>], truncated: Bool)
    {
        let res = tableWithMeta(of: app, mapping: mapping, limit: limit)
        return (res.entries, res.truncated)
    }

    static func tableWithMeta(of app: NSRunningApplication?, mapping: Mapping?, limit: Int = ElementOrdering.defaultLimit)
        -> (entries: [ElementEntry<AXNode>], truncated: Bool, needsWebAXRetry: Bool)
    {
        let res = AXSearch.collectWithRetry(of: app, mapping: mapping, limit: limit * 3, maxNodes: 4000)
        let entries: [ElementEntry<AXNode>] = res.items.map { item in
            ElementEntry(info: item.info, actionable: item.actionable, snapshot: item.snapshot, ref: item.node)
        }
        let (numbered, cut) = ElementOrdering.numbered(entries, limit: limit)
        return (numbered, cut || res.items.count >= limit * 3, res.needsWebAXRetry)
    }
}
