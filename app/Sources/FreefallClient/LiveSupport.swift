import AVFoundation
import AppKit
import FreefallCore
import os

/// Answers `ax.query`: the actionable elements of the target app (or, only
/// in a session without a target, the frontmost app) with their frames in
/// screenshot pixels. The brain matches spoken targets ("the search field",
/// "the second result") against these before it pays for a grounding model.
public enum AXSearch {
    static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXCell", "AXRow", "AXLink", "AXDisclosureTriangle",
        "AXSwitch", "AXSlider", "AXIncrementor",
    ])

    /// Synthesizes a clean human-readable label for macOS window traffic-light buttons
    /// (`AXCloseButton`, `AXMinimizeButton`, `AXFullScreenButton`, `AXZoomButton`).
    public static func windowControlLabel(role: String, subrole: String) -> String? {
        guard role == "AXButton" else { return nil }
        switch subrole {
        case "AXCloseButton": return "Close window"
        case "AXMinimizeButton": return "Minimize window"
        case "AXFullScreenButton", "AXZoomButton": return "Maximize green full screen button"
        default: return nil
        }
    }

    /// Fallback label synthesized when a window traffic-light button has no title/label,
    /// or when a text input / contenteditable group has no visible name or value at all.
    public static func synthesizedLabel(
        role: String,
        subrole: String,
        isEditable: Bool,
        title: String,
        label: String,
        placeholder: String,
        id: String,
        value: String
    ) -> String? {
        if let wc = windowControlLabel(role: role, subrole: subrole) {
            return (title.isEmpty && label.isEmpty) ? wc : nil
        }
        if isEditable && title.isEmpty && label.isEmpty && placeholder.isEmpty && id.isEmpty && value.isEmpty {
            return "text input"
        }
        return nil
    }

    /// Inclusion rule for AXSearch: window controls and editable text inputs/groups are
    /// always included even when unnamed; other roles need a name, tooltip, or named ancestor.
    public static func shouldInclude(
        role: String,
        subrole: String,
        isEditable: Bool,
        pressable: Bool,
        title: String,
        label: String,
        placeholder: String,
        id: String,
        value: String,
        help: String,
        ancestor: String
    ) -> Bool {
        if windowControlLabel(role: role, subrole: subrole) != nil { return true }
        if isEditable { return true }
        let named = !(title.isEmpty && label.isEmpty && id.isEmpty && placeholder.isEmpty && value.isEmpty)
        return named || ElementContext.listsUnnamed(pressable: pressable, help: help, ancestor: ancestor)
    }

    /// Clamp a partially off-screen element frame into screenshot pixel coordinates
    /// instead of dropping elements whose origin is slightly outside display bounds.
    public static func clampedShotRect(_ f: CGRect, mapping m: Mapping) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard f.width > 1, f.height > 1 else { return nil }
        let bounds = CGRect(x: m.display.x, y: m.display.y, width: m.display.widthPt, height: m.display.heightPt)
        let clipped = f.intersection(bounds)
        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { return nil }
        let maxX = m.display.x + m.display.widthPt - 0.5
        let maxY = m.display.y + m.display.heightPt - 0.5
        let x0 = max(m.display.x, min(clipped.minX, maxX))
        let y0 = max(m.display.y, min(clipped.minY, maxY))
        let x1 = max(x0, min(clipped.maxX, maxX))
        let y1 = max(y0, min(clipped.maxY, maxY))
        guard let p0 = m.toShot(x0, y0), let p1 = m.toShot(x1, y1) else { return nil }
        let sx = max(0, min(p0.x, m.shotW - 1))
        let sy = max(0, min(p0.y, m.shotH - 1))
        let sw = max(1, min(p1.x - sx, m.shotW - sx))
        let sh = max(1, min(p1.y - sy, m.shotH - sy))
        return (sx, sy, sw, sh)
    }

    /// The app AX may read. With a target set, only that target: the process
    /// instance the capture is bound to (pid plus start time) when there is
    /// one, else the target by name, bundle id or pid; nil when it is not
    /// running. Never another app then, not even the frontmost one. Only a
    /// session without a target falls back to the frontmost app.
    public static func app(target: String?, bound: ProcessIdentity? = nil) -> NSRunningApplication? {
        if let t = target {
            if let b = bound {
                guard ProcessIdentity.stillBound(b, current: ProcessIdentity.of(b.pid)) else { return nil }
                return NSRunningApplication(processIdentifier: b.pid)
            }
            return ScreenCapturer.targetProcess(t)
        }
        let own = ProcessInfo.processInfo.processIdentifier
        if let f = Apps.frontmost, f.processIdentifier != own { return f }
        return nil
    }

    /// Password fields (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField) are never listed, so their values never leave.
    public static func isSecure(role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    public static func elements(of a: NSRunningApplication?, mapping: Mapping?, limit: Int = 300, maxNodes: Int = 4000) -> (String?, [AXElementInfo]) {
        let (name, found) = collect(of: a, mapping: mapping, limit: limit, maxNodes: maxNodes)
        return (name, found.map(\.info))
    }

    /// The walk behind `elements` and the element table (`ElementReader`):
    /// each listed element with its AX handle, pre-built snapshot, and
    /// actionable flag so `ElementReader.table` needs zero duplicate IPCs.
    static func collect(of a: NSRunningApplication?, mapping: Mapping?, limit: Int, maxNodes: Int)
        -> (String?, [(node: AXNode, info: AXElementInfo, snapshot: ElementSnapshot, actionable: Bool)])
    {
        let res = collectWithRetry(of: a, mapping: mapping, limit: limit, maxNodes: maxNodes)
        return (res.name, res.items)
    }

    /// Single-pass AX walk deadline (tightened once per-AXGroup Mach IPC storms were removed).
    public static let collectDeadline: TimeInterval = 0.18

    /// Returns true only when an `AXGroup` lacking an explicit `AXEditable` bool is
    /// plausible enough to justify probing `isSettable(AXSelectedText/AXValue)`.
    public static func shouldProbeGroupEditable(subrole: String, title: String, label: String, frame: CGRect) -> Bool {
        let lowSub = subrole.lowercased()
        if lowSub.contains("edit") || lowSub.contains("text") || lowSub.contains("input") {
            return true
        }
        return title.isEmpty && label.isEmpty && frame.width >= 80 && frame.height >= 20 && frame.height <= 260
    }

    /// Returns true only when a non-editable `AXGroup` is bounded and named enough
    /// to justify probing `n.actions` for `AXPress`.
    public static func shouldProbeGroupActions(title: String, label: String, frame: CGRect) -> Bool {
        frame.width <= 600 && frame.height <= 240 && (!title.isEmpty || !label.isEmpty)
    }

    /// Returns true when an editable interactive element is eligible to receive
    /// an overlapping Electron/Web `AXStaticText` overlay as its placeholder.
    public static func isOverlayPlaceholderCandidate(
        role: String,
        subrole: String = "",
        isEditable: Bool,
        placeholder: String?,
        value: String?
    ) -> Bool {
        guard isEditable, !isSecure(role: role, subrole: subrole) else { return false }
        return (placeholder ?? "").isEmpty && (value ?? "").isEmpty
    }

    /// Geometry guard for matching an `AXStaticText` overlay onto an empty editable:
    /// must be reasonably sized (not a huge page-spanning container), have its center
    /// inside (or within 4pt of) the editable, and overlap by at least 50% of its area.
    public static func overlayMatchesEditable(staticFrame: CGRect, editableFrame: CGRect) -> Bool {
        guard staticFrame.width > 0, staticFrame.height > 0,
              editableFrame.width > 0, editableFrame.height > 0,
              staticFrame.width <= editableFrame.width + 24,
              staticFrame.height <= editableFrame.height + 24
        else { return false }
        let overlap = staticFrame.intersection(editableFrame)
        guard !overlap.isNull else { return false }
        let staticArea = staticFrame.width * staticFrame.height
        return editableFrame.insetBy(dx: -4, dy: -4).contains(CGPoint(x: staticFrame.midX, y: staticFrame.midY))
            && (overlap.width * overlap.height) >= staticArea * 0.5
    }

    /// Attempts to attach an overlapping `AXStaticText` node's value as `placeholder`
    /// onto a matching empty editable element. `fetchValue` is invoked lazily ONLY when
    /// a matching eligible editable exists, keeping zero IPC overhead on unrelated static
    /// text nodes. Removes the matched slot from `emptyEditables` so the first valid
    /// overlay wins.
    @discardableResult
    static func attachOverlayPlaceholder(
        staticFrame: CGRect,
        emptyEditables: inout [(index: Int, frame: CGRect)],
        infoAt: (Int) -> AXElementInfo?,
        setPlaceholder: (Int, String) -> Void,
        fetchValue: () -> String?
    ) -> Int? {
        guard !emptyEditables.isEmpty else { return nil }
        var bestSlot: Int? = nil
        var bestArea: CGFloat = 0
        for (slotIdx, ed) in emptyEditables.enumerated() {
            guard overlayMatchesEditable(staticFrame: staticFrame, editableFrame: ed.frame) else { continue }
            guard let info = infoAt(ed.index),
                  !isSecure(role: info.role, subrole: ""),
                  (info.placeholder ?? "").isEmpty,
                  (info.value ?? "").isEmpty
            else { continue }
            let overlap = staticFrame.intersection(ed.frame)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if bestSlot == nil || area > bestArea {
                bestSlot = slotIdx
                bestArea = area
            }
        }
        guard let slotIdx = bestSlot else { return nil }
        guard let raw = fetchValue() else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clipped = String(trimmed.prefix(120))
        let targetIndex = emptyEditables[slotIdx].index
        setPlaceholder(targetIndex, clipped)
        emptyEditables.remove(at: slotIdx)
        return targetIndex
    }

    /// Array-backed overload for unit-testing overlay placeholder attachment without live AX IPC.
    @discardableResult
    public static func attachOverlayPlaceholder(
        staticFrame: CGRect,
        emptyEditables: inout [(index: Int, frame: CGRect)],
        elements: inout [AXElementInfo],
        fetchValue: () -> String?
    ) -> Int? {
        attachOverlayPlaceholder(
            staticFrame: staticFrame,
            emptyEditables: &emptyEditables,
            infoAt: { elements.indices.contains($0) ? elements[$0] : nil },
            setPlaceholder: { elements[$0].placeholder = $1 },
            fetchValue: fetchValue
        )
    }

    static func collectWithRetry(
        of a: NSRunningApplication?, mapping: Mapping?, limit: Int, maxNodes: Int,
        synthesizeLabels: Bool = false
    )
        -> (name: String?, items: [(node: AXNode, info: AXElementInfo, snapshot: ElementSnapshot, actionable: Bool)], needsWebAXRetry: Bool, emptyWebArea: Bool, populatedWebArea: Bool)
    {
        guard let a, let m = mapping else { return (nil, [], false, false, false) }
        let pid = a.processIdentifier
        let newlyEnabled = AXNode.enableWebAccessibility(pid: pid)
        let root = AXNode.application(pid: pid)
        root.setMessagingTimeout(0.15)
        let deadline = CFAbsoluteTimeGetCurrent() + Self.collectDeadline
        let bounds = CGRect(x: m.display.x, y: m.display.y, width: m.display.widthPt, height: m.display.heightPt)
        let staticReserveCap = min(40, max(10, limit / 6))
        var interactive: [(node: AXNode, info: AXElementInfo, snapshot: ElementSnapshot, actionable: Bool)] = []
        var staticReserve: [(node: AXNode, info: AXElementInfo, snapshot: ElementSnapshot, actionable: Bool)] = []
        var seen = 0
        var forcedWebAX = false
        var emptyWebArea = false
        var populatedWebArea = false
        let pass1Keys = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, "AXEditable",
        ]
        let pass2Keys = [
            kAXIdentifierAttribute, "AXPlaceholderValue", kAXHelpAttribute,
            kAXValueAttribute, kAXEnabledAttribute,
        ]
        // Walk each window front-to-back with window-scoped overlay placeholder matching
        // so static texts from one window never leak into another window's inputs, and
        // preceding-sibling placeholder overlays attach cleanly after the window walk.
        for window in root.allWindows {
            guard seen < maxNodes, interactive.count < limit, CFAbsoluteTimeGetCurrent() < deadline else { break }
            var emptyEditables: [(index: Int, frame: CGRect)] = []
            var windowStaticTexts: [(frame: CGRect, node: AXNode, cachedValue: String?)] = []
            // Each node with the nearest named ancestor, inherited dialog text (ElementContext),
            // and whether it descends from an editable AXGroup (to never leak user drafts as placeholders).
            var stack: [(node: AXNode, ancestor: String, dialog: String, insideEditableGroup: Bool)] = [
                (window, "", "", false)
            ]
            while let (n, ancestor, dialog, insideEditableGroup) = stack.popLast(),
                  seen < maxNodes, interactive.count < limit,
                  CFAbsoluteTimeGetCurrent() < deadline
            {
                seen += 1
                n.setMessagingTimeout(0.15)
                let p1 = n.attrs(pass1Keys)
                let role = AXNode.extractString(p1[kAXRoleAttribute]) ?? ""
                let subrole = AXNode.extractString(p1[kAXSubroleAttribute]) ?? ""
                if isSecure(role: role, subrole: subrole) { continue }  // and nothing under it
                let frame = AXNode.extractFrame(position: p1[kAXPositionAttribute], size: p1[kAXSizeAttribute])
                // Prune off-screen subtrees whose valid frame does not touch capture bounds.
                if let f = frame, f.width > 0, f.height > 0, !f.intersects(bounds) { continue }
                let title = AXNode.extractString(p1[kAXTitleAttribute]) ?? ""
                let label = AXNode.extractString(p1[kAXDescriptionAttribute]) ?? ""
                var nodeIsEditableGroup = false

                if role != "AXImage", let f = frame, let shot = clampedShotRect(f, mapping: m) {
                    let inRoles = roles.contains(role)
                    let isTextRole = AXNode.textRoles.contains(role)
                    let isStaticText = (role == "AXStaticText")
                    let isEditableGroup: Bool
                    if !inRoles && role == "AXGroup" {
                        if let ed = AXNode.extractBool(p1["AXEditable"]) {
                            isEditableGroup = ed
                        } else if subrole == "AXTextEntryArea" || subrole == "AXContentEditable" {
                            isEditableGroup = true
                        } else if Self.shouldProbeGroupEditable(subrole: subrole, title: title, label: label, frame: f) {
                            isEditableGroup = n.isSettable(kAXSelectedTextAttribute) || n.isSettable(kAXValueAttribute)
                        } else {
                            isEditableGroup = false
                        }
                    } else {
                        isEditableGroup = false
                    }
                    nodeIsEditableGroup = isEditableGroup
                    let isEditable = isTextRole || isEditableGroup
                    // Never call slow `n.actions` IPC on unbounded or unnamed non-editable AXGroups.
                    let clickableGroup = !inRoles && !isEditableGroup && role == "AXGroup"
                        && Self.shouldProbeGroupActions(title: title, label: label, frame: f)
                        && n.actions.contains(kAXPressAction)
                    let wantStatic = isStaticText && staticReserve.count < staticReserveCap
                    var staticValueFromPass2: String? = nil
                    if inRoles || isEditableGroup || clickableGroup || wantStatic {
                        let p2 = n.attrs(pass2Keys)
                        let id = AXNode.extractString(p2[kAXIdentifierAttribute]) ?? ""
                        let placeholder = AXNode.extractString(p2["AXPlaceholderValue"]) ?? ""
                        let help = String((AXNode.extractString(p2[kAXHelpAttribute]) ?? "").prefix(ElementContext.nameLimit))
                        let rawValue = AXNode.extractString(p2[kAXValueAttribute]) ?? ""
                        if isStaticText {
                            staticValueFromPass2 = rawValue
                        }
                        let value = String(rawValue.prefix(120))
                        let enabled = AXNode.extractBool(p2[kAXEnabledAttribute]) ?? true
                        let pressable = AXNode.pressRoles.contains(role) || clickableGroup
                        if shouldInclude(
                            role: role, subrole: subrole, isEditable: isEditable, pressable: pressable,
                            title: title, label: label, placeholder: placeholder, id: id, value: value,
                            help: help, ancestor: ancestor
                        ) {
                            let synth = synthesizeLabels ? synthesizedLabel(
                                role: role, subrole: subrole, isEditable: isEditable,
                                title: title, label: label, placeholder: placeholder, id: id, value: value
                            ) : nil
                            let effectiveLabel = label.isEmpty ? (synth ?? "") : label
                            let unnamed = title.isEmpty && label.isEmpty && placeholder.isEmpty && help.isEmpty && id.isEmpty
                            let info = AXElementInfo(
                                role: role, title: title.nilIfEmpty, label: effectiveLabel.nilIfEmpty,
                                placeholder: placeholder.nilIfEmpty, id: id.nilIfEmpty, value: value.nilIfEmpty,
                                x: shot.x, y: shot.y, w: shot.w, h: shot.h,
                                help: help.nilIfEmpty, ancestor: unnamed ? ancestor.nilIfEmpty : nil,
                                dialog: dialog.nilIfEmpty)
                            // Snapshot keeps raw AX attributes so ElementReader.snapshot matches without false stale_target.
                            let snapName = [title, label, placeholder, id].joined(separator: "\u{1F}")
                            let snap = ElementSnapshot(
                                role: role, name: snapName,
                                frame: [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)],
                                enabled: enabled, pid: n.pid)
                            let actionable = ElementReader.actionable.contains(role) || clickableGroup || isEditableGroup
                            let entry = (node: n, info: info, snapshot: snap, actionable: actionable)
                            if isStaticText {
                                staticReserve.append(entry)
                            } else {
                                interactive.append(entry)
                                if Self.isOverlayPlaceholderCandidate(
                                    role: role, subrole: subrole, isEditable: isEditable,
                                    placeholder: placeholder, value: value
                                ) {
                                    emptyEditables.append((index: interactive.count - 1, frame: f))
                                }
                            }
                        }
                    }
                    if isStaticText && !insideEditableGroup {
                        windowStaticTexts.append((frame: f, node: n, cachedValue: staticValueFromPass2))
                    }
                } else if role == "AXGroup" {
                    if let ed = AXNode.extractBool(p1["AXEditable"]) {
                        nodeIsEditableGroup = ed
                    } else if subrole == "AXTextEntryArea" || subrole == "AXContentEditable" {
                        nodeIsEditableGroup = true
                    }
                }
                // Text fields rarely hold actionable children, except AXComboBox
                // which holds its dropdown button / list items.
                if !AXNode.textRoles.contains(role) || role == "AXComboBox" {
                    var kids = AXNode.extractChildren(p1[kAXChildrenAttribute])
                    if role == "AXWebArea" {
                        if kids.isEmpty {
                            if !forcedWebAX {
                                forcedWebAX = true
                                AXNode.enableWebAccessibility(pid: pid, force: true)
                                kids = n.children
                            }
                            if kids.isEmpty { emptyWebArea = true }
                        }
                        if !kids.isEmpty {
                            populatedWebArea = true
                        }
                    }
                    if !kids.isEmpty {
                        let own = title.isEmpty ? label : title
                        let childAncestor = ElementContext.ancestor(role: role, ownName: own, inherited: ancestor)
                        let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: own) ? dialogText(n, title: own) : dialog
                        let childInsideEditableGroup = insideEditableGroup || nodeIsEditableGroup
                        stack.append(contentsOf: kids.reversed().map { ($0, childAncestor, childDialog, childInsideEditableGroup) })
                    }
                }
            }
            if !emptyEditables.isEmpty {
                for st in windowStaticTexts {
                    if emptyEditables.isEmpty { break }
                    Self.attachOverlayPlaceholder(
                        staticFrame: st.frame,
                        emptyEditables: &emptyEditables,
                        infoAt: { interactive.indices.contains($0) ? interactive[$0].info : nil },
                        setPlaceholder: { interactive[$0].info.placeholder = $1 },
                        fetchValue: {
                            if let cached = st.cachedValue { return cached }
                            guard CFAbsoluteTimeGetCurrent() < deadline else { return nil }
                            return AXNode.extractString(st.node.attr(kAXValueAttribute))
                        }
                    )
                }
            }
        }
        let remaining = max(0, limit - interactive.count)
        let out = interactive + staticReserve.prefix(remaining)
        return (a.localizedName, out, newlyEnabled || emptyWebArea, emptyWebArea, populatedWebArea)
    }

    /// A dialog's title and the text in it (static texts, a bounded walk,
    /// never under a password field), for the gate: "Delete “Report 12”?
    /// This cannot be undone."
    static func dialogText(_ d: AXNode, title: String, maxNodes: Int = 80) -> String {
        d.setMessagingTimeout(0.15)
        var texts: [String] = []
        var stack = d.children.reversed() as [AXNode]
        var seen = 0
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXChildrenAttribute]
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            n.setMessagingTimeout(0.15)
            let a = n.attrs(keys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            let subrole = AXNode.extractString(a[kAXSubroleAttribute]) ?? ""
            if isSecure(role: role, subrole: subrole) { continue }
            if role == "AXStaticText", let v = AXNode.extractString(a[kAXValueAttribute]), !v.isEmpty {
                texts.append(v)
            }
            stack.append(contentsOf: AXNode.extractChildren(a[kAXChildrenAttribute]).reversed())
        }
        return ElementContext.dialogText(title: title, texts: texts)
    }

    /// The focused element of the app AX may read (`app(target:bound:)`):
    /// its role, name (title, description, placeholder, help, else its
    /// nearest named ancestor) and the dialog around it. Never a value.
    /// Call it off the main thread: an app that hangs answers late.
    public static func focus(of a: NSRunningApplication?) -> (role: String, title: String, context: String)? {
        guard let a else { return nil }
        let pid = a.processIdentifier
        AXNode.enableWebAccessibility(pid: pid)
        let root = AXNode.application(pid: pid)
        root.setMessagingTimeout(0.15)
        guard let f = root.focused else { return nil }
        f.setMessagingTimeout(0.15)
        let fa = f.attrs([
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            "AXPlaceholderValue", kAXHelpAttribute, kAXParentAttribute,
        ])
        let fRole = AXNode.extractString(fa[kAXRoleAttribute]) ?? ""
        let fSubrole = AXNode.extractString(fa[kAXSubroleAttribute]) ?? ""
        let role = isSecure(role: fRole, subrole: fSubrole) ? "AXSecureTextField" : fRole
        var title = ElementContext.name(
            title: AXNode.extractString(fa[kAXTitleAttribute]) ?? "",
            label: AXNode.extractString(fa[kAXDescriptionAttribute]) ?? "",
            placeholder: AXNode.extractString(fa["AXPlaceholderValue"]) ?? "",
            help: AXNode.extractString(fa[kAXHelpAttribute]) ?? "")
        var context = ""
        var p = AXNode.extractNode(fa[kAXParentAttribute])
        var depth = 0
        let parentKeys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXParentAttribute]
        while let n = p, depth < 12 {
            depth += 1
            n.setMessagingTimeout(0.15)
            let pa = n.attrs(parentKeys)
            let nRole = AXNode.extractString(pa[kAXRoleAttribute]) ?? ""
            if nRole == "AXApplication" { break }
            let nSubrole = AXNode.extractString(pa[kAXSubroleAttribute]) ?? ""
            let nTitle = AXNode.extractString(pa[kAXTitleAttribute]) ?? ""
            let nLabel = AXNode.extractString(pa[kAXDescriptionAttribute]) ?? ""
            let own = nTitle.isEmpty ? nLabel : nTitle
            if title.isEmpty, nRole != "AXWindow", !own.isEmpty { title = String(own.prefix(ElementContext.nameLimit)) }
            if context.isEmpty, ElementContext.isDialog(role: nRole, subrole: nSubrole, title: own) {
                context = dialogText(n, title: own)
            }
            if !title.isEmpty && !context.isEmpty { break }
            p = AXNode.extractNode(pa[kAXParentAttribute])
        }
        return (role, title, context)
    }

    /// The app's on-screen window rectangles in frame pixels (the same
    /// rectangles the capture mask keeps), so the brain can check that a
    /// frame shows nothing outside them.
    public static func windowRects(of a: NSRunningApplication?, mapping: Mapping?) -> [[Int]] {
        guard let a, let m = mapping else { return [] }
        return CaptureSource.maskRects(windows: ScreenCapturer.windowBounds(pid: a.processIdentifier), mapping: m)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

public extension AXNode {
    /// Non-Chromium macOS web browsers (Safari, Firefox, Zen, Orion).
    static let nonChromiumBrowserBundles: Set<String> = ReplyPlacement.nonChromiumBrowserBundleIDs

    /// True when `bundleID` belongs to any known macOS web browser (Chromium,
    /// Safari, Firefox, Arc, Dia, Brave, Edge, Zen, Orion, Helium, etc.).
    static func isBrowserBundle(_ bundleID: String?) -> Bool {
        ReplyPlacement.isBrowser(bundleID: bundleID)
    }
}

/// Fast (<5 ms typical) shallow AX Tab-Strip probe and pure tab matching helpers.
/// Walks only top-level browser window chrome (explicitly skipping `AXWebArea`)
/// so personal Chrome, Safari, Arc, Brave, Edge, and Dia expose tabs without CDP.
public enum BrowserTabStrip {
    public static let maxTitleChars = 120
    public static let maxHostChars = 128

    /// Extract ONLY the lowercased host from an address-bar string, never exposing
    /// URL path, query parameters, fragments, credentials, or non-web schemes.
    public static func extractHostOnly(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return ""
        }
        let low = trimmed.lowercased()
        let hasScheme = low.contains("://")
        if hasScheme {
            guard low.hasPrefix("http://") || low.hasPrefix("https://") else { return "" }
        } else if let colon = low.firstIndex(of: ":") {
            let prefix = String(low[..<colon])
            // Reject non-web schemes (about:, chrome:, file:, javascript:, data:, mailto:, etc.)
            // while allowing host:port (where the part after ":" starts with digits).
            let afterColon = low[low.index(after: colon)...]
            let isPort = afterColon.first?.isNumber == true && !prefix.isEmpty
            if !isPort { return "" }
        }
        let candidate = hasScheme ? trimmed : "https://" + trimmed
        guard let comps = URLComponents(string: candidate),
              comps.user == nil, comps.password == nil,
              let host = comps.host?.lowercased(), !host.isEmpty
        else { return "" }
        guard host == "localhost" || host.contains(".") else { return "" }
        return String(host.prefix(maxHostChars))
    }

    /// Build 1-based `ClientState.CDPTabInfo` records from raw tab-strip tuples,
    /// attaching host-only address bar info strictly to the active tab.
    public static func buildTabInfos(
        rawTabs: [(title: String, active: Bool)],
        activeAddressRaw: String?,
        limit: Int = 20
    ) -> [ClientState.CDPTabInfo] {
        guard !rawTabs.isEmpty else { return [] }
        let activeHost = activeAddressRaw.map(extractHostOnly) ?? ""
        return rawTabs.prefix(max(1, limit)).enumerated().map { idx, tab in
            let cleanTitle = String(tab.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxTitleChars))
            return ClientState.CDPTabInfo(
                index: idx + 1,
                title: cleanTitle,
                host: tab.active ? activeHost : "",
                active: tab.active
            )
        }
    }

    /// Match tabs by exact 1-based index OR case-insensitive substring on `title`,
    /// falling back to `host` ONLY when no tab matched by `title`.
    /// Pure ASCII-digit queries strictly match by 1-based index and never fall through to substring matching.
    public static func matchTabs<T>(
        _ tabs: [(info: ClientState.CDPTabInfo, value: T)],
        query: String,
        all: Bool
    ) -> [(info: ClientState.CDPTabInfo, value: T)] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        if q.allSatisfy({ $0.isASCII && $0.isNumber }) {
            guard let exactIdx = Int(q), exactIdx >= 1,
                  let match = tabs.first(where: { $0.info.index == exactIdx })
            else { return [] }
            return [match]
        }
        let titleMatches = tabs.filter { $0.info.title.localizedCaseInsensitiveContains(q) }
        if !titleMatches.isEmpty {
            return all ? titleMatches : Array(titleMatches.prefix(1))
        }
        let hostMatches = tabs.filter { !$0.info.host.isEmpty && $0.info.host.localizedCaseInsensitiveContains(q) }
        return all ? hostMatches : Array(hostMatches.prefix(1))
    }

    /// Resolve tabs to keep and complement tabs to close (right-to-left) for `tab keep` / `tab close_others`.
    /// Treats `"active"` / `"current"` as the currently active tab(s).
    public static func matchKeepTabs<T>(
        _ tabs: [(info: ClientState.CDPTabInfo, value: T)],
        query: String
    ) -> (kept: [(info: ClientState.CDPTabInfo, value: T)], toClose: [(info: ClientState.CDPTabInfo, value: T)]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return ([], []) }
        let low = q.lowercased()
        let kept: [(info: ClientState.CDPTabInfo, value: T)]
        if low == "active" || low == "current" {
            kept = tabs.filter { $0.info.active }
        } else {
            kept = matchTabs(tabs, query: q, all: true)
        }
        guard !kept.isEmpty else { return ([], []) }
        let keptIndices = Set(kept.map(\.info.index))
        let complement = tabs.filter { !keptIndices.contains($0.info.index) }
        return (kept, orderForClose(complement))
    }

    /// Protect the last remaining tab in a browser window during `tab close ... all`
    /// or counted `tab close ... <N>`.
    /// Returns `nil` when only 1 tab exists total; otherwise drops the leftmost
    /// (lowest-index) matched tab when closing all matched tabs would wipe every tab.
    public static func protectLastTab<T>(
        ordered: [(info: ClientState.CDPTabInfo, value: T)],
        totalCount: Int,
        all: Bool
    ) -> [(info: ClientState.CDPTabInfo, value: T)]? {
        guard all, ordered.count >= totalCount else { return ordered }
        guard totalCount > 1, ordered.count > 1 else { return nil }
        var safe = ordered
        safe.removeLast()
        return safe
    }

    public enum ClosePlan<T> {
        case notFound
        case lastTabProtected
        case close([(info: ClientState.CDPTabInfo, value: T)])
    }

    /// Resolve the ordered right-to-left tabs to close for `tab close "<query>" [all | <count>]`.
    /// When `count` is provided (`>= 1`), matches ALL tabs matching `query`, orders right-to-left,
    /// takes up to `count`, and still applies `protectLastTab` so the last tab is never closed.
    public static func planClose<T>(
        _ tabs: [(info: ClientState.CDPTabInfo, value: T)],
        query: String,
        all: Bool,
        count: Int? = nil
    ) -> ClosePlan<T> {
        let multi = all || (count != nil)
        let matches = matchTabs(tabs, query: query, all: multi)
        guard !matches.isEmpty else { return .notFound }
        let orderedAll = orderForClose(matches)
        let selected: [(info: ClientState.CDPTabInfo, value: T)]
        if let n = count {
            guard n >= 1 else { return .notFound }
            selected = Array(orderedAll.prefix(n))
        } else {
            selected = orderedAll
        }
        guard let safe = protectLastTab(ordered: selected, totalCount: tabs.count, all: multi) else {
            return .lastTabProtected
        }
        return .close(safe)
    }

    /// Sort matched tabs right-to-left (highest 1-based index first) so closing
    /// multiple tabs never shifts remaining indices.
    public static func orderForClose<T>(
        _ matched: [(info: ClientState.CDPTabInfo, value: T)]
    ) -> [(info: ClientState.CDPTabInfo, value: T)] {
        matched.sorted { $0.info.index > $1.info.index }
    }

    /// Shallow AX walk of a browser's frontmost `AXWindow` (explicitly skipping
    /// `AXWebArea`) to extract up to `limit` tabs from `AXTabGroup` and the active
    /// tab's host-only address bar value.
    public static func probe(pid: pid_t, limit: Int = 20, timeout: TimeInterval = 0.04) -> [(info: ClientState.CDPTabInfo, node: AXNode)] {
        guard pid > 0, AXPermission.trusted else { return [] }
        let root = AXNode.application(pid: pid)
        let effectiveTimeout = max(0.01, timeout)
        let nodeTimeout = Float(min(0.08, max(0.02, effectiveTimeout / 3.0)))
        root.setMessagingTimeout(max(0.05, nodeTimeout))
        guard let window = root.node(kAXFocusedWindowAttribute)
            ?? root.node(kAXMainWindowAttribute)
            ?? root.windows.first
        else { return [] }

        let deadline = CFAbsoluteTimeGetCurrent() + effectiveTimeout
        let keys = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
            kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute,
        ]
        let skipRoles: Set<String> = [
            "AXWebArea", "AXMenuBar", "AXSheet", "AXPopover", "AXStaticText", "AXImage",
        ]

        var rawTabs: [(title: String, active: Bool, node: AXNode)] = []
        var activeAddress: String?
        var queue: [(node: AXNode, depth: Int)] = [(window, 0)]
        var head = 0
        var seen = 0
        let maxNodes = 160
        let maxDepth = 8

        while head < queue.count, seen < maxNodes, CFAbsoluteTimeGetCurrent() < deadline {
            let (node, depth) = queue[head]
            head += 1
            seen += 1
            node.setMessagingTimeout(nodeTimeout)
            let a = node.attrs(keys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            if skipRoles.contains(role) { continue }

            if role == "AXTabGroup", rawTabs.isEmpty {
                let collected = collectTabsFromTabGroup(
                    children: AXNode.extractChildren(a[kAXChildrenAttribute]),
                    limit: limit,
                    deadline: deadline,
                    nodeTimeout: nodeTimeout
                )
                if !collected.isEmpty {
                    rawTabs = collected
                    if activeAddress != nil { break }
                    continue
                }
            }

            if activeAddress == nil, (role == "AXTextField" || role == "AXComboBox") {
                let title = AXNode.extractString(a[kAXTitleAttribute]) ?? ""
                let label = AXNode.extractString(a[kAXDescriptionAttribute]) ?? ""
                let subrole = AXNode.extractString(a[kAXSubroleAttribute]) ?? ""
                if isAddressBar(title: title, label: label, subrole: subrole),
                   let val = AXNode.extractString(a[kAXValueAttribute]), !val.isEmpty
                {
                    activeAddress = val
                    if !rawTabs.isEmpty { break }
                }
                continue
            }

            if depth < maxDepth {
                let kids = AXNode.extractChildren(a[kAXChildrenAttribute])
                for kid in kids {
                    queue.append((kid, depth + 1))
                }
            }
        }

        guard !rawTabs.isEmpty else { return [] }
        let infos = buildTabInfos(
            rawTabs: rawTabs.map { ($0.title, $0.active) },
            activeAddressRaw: activeAddress,
            limit: limit
        )
        return zip(infos, rawTabs.prefix(infos.count)).map { (info: $0, node: $1.node) }
    }

    private static func isAddressBar(title: String, label: String, subrole: String) -> Bool {
        if title.localizedCaseInsensitiveContains("address")
            || label.localizedCaseInsensitiveContains("address")
            || title.localizedCaseInsensitiveContains("smart search")
            || label.localizedCaseInsensitiveContains("smart search")
        {
            return true
        }
        return subrole == "AXSearchField" && (title.localizedCaseInsensitiveContains("url") || label.localizedCaseInsensitiveContains("url"))
    }

    private static func collectTabsFromTabGroup(
        children: [AXNode],
        limit: Int,
        deadline: CFAbsoluteTime,
        nodeTimeout: Float = 0.02
    ) -> [(title: String, active: Bool, node: AXNode)] {
        let cap = max(1, limit)
        let tabKeys = [
            kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXValueAttribute, kAXSelectedAttribute, kAXChildrenAttribute,
        ]
        var out: [(title: String, active: Bool, node: AXNode)] = []
        var stack: [(node: AXNode, depth: Int)] = children.reversed().map { ($0, 0) }
        var seen = 0

        while let (node, depth) = stack.popLast(), out.count < cap, seen < 80,
              CFAbsoluteTimeGetCurrent() < deadline
        {
            seen += 1
            node.setMessagingTimeout(nodeTimeout)
            let a = node.attrs(tabKeys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXRadioButton" || role == "AXTab" {
                let title = AXNode.extractString(a[kAXTitleAttribute]) ?? ""
                let label = AXNode.extractString(a[kAXDescriptionAttribute]) ?? ""
                let name = title.isEmpty ? label : title
                let active = (AXNode.extractBool(a[kAXValueAttribute]) == true)
                    || (AXNode.extractBool(a[kAXSelectedAttribute]) == true)
                out.append((title: name, active: active, node: node))
            } else if depth < 3 && (role == "AXGroup" || role == "AXList" || role == "AXToolbar" || role == "AXScrollArea") {
                let kids = AXNode.extractChildren(a[kAXChildrenAttribute])
                if !kids.isEmpty {
                    stack.append(contentsOf: kids.reversed().map { ($0, depth + 1) })
                }
            }
        }
        return out
    }

    /// Locate a tab element's close button (`AXButton` with `subrole == "AXCloseButton"`
    /// or title/description containing `"Close"`).
    public static func findCloseButton(in tabNode: AXNode) -> AXNode? {
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute]
        var queue: [(node: AXNode, depth: Int)] = tabNode.children.map { ($0, 0) }
        var head = 0
        var seen = 0
        while head < queue.count, seen < 16 {
            let (node, depth) = queue[head]
            head += 1
            seen += 1
            node.setMessagingTimeout(0.05)
            let a = node.attrs(keys)
            let role = AXNode.extractString(a[kAXRoleAttribute]) ?? ""
            if role == "AXButton" {
                let subrole = AXNode.extractString(a[kAXSubroleAttribute]) ?? ""
                let title = AXNode.extractString(a[kAXTitleAttribute]) ?? ""
                let label = AXNode.extractString(a[kAXDescriptionAttribute]) ?? ""
                if subrole == "AXCloseButton"
                    || title.localizedCaseInsensitiveContains("close")
                    || label.localizedCaseInsensitiveContains("close")
                {
                    return node
                }
            } else if depth < 1 && role == "AXGroup" {
                for kid in AXNode.extractChildren(a[kAXChildrenAttribute]) {
                    queue.append((kid, depth + 1))
                }
            }
        }
        return nil
    }
}

/// Plays the live agent's voice (PCM16 24 kHz mono chunks) as it streams in.
public final class VoicePlayer {
    public static let idleStopDelay: TimeInterval = 1.5

    private struct PlaybackState: @unchecked Sendable {
        var pendingBuffers = 0
        var generation = 0
        var lastNotified = false
        var onSpeakingChanged: ((Bool) -> Void)?
        var idleStopWork: DispatchWorkItem?
    }

    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    var started = false
    private var attached = false
    private let stateLock = OSAllocatedUnfairLock(initialState: PlaybackState())
    private let engineLock = NSLock()
    private let notifyLock = NSLock()
    private let idleQueue = DispatchQueue(label: "freefall.voice.idle")
    public var onLevel: ((Double) -> Void)?
    public var onSpeakingChanged: ((Bool) -> Void)? {
        get { stateLock.withLock { $0.onSpeakingChanged } }
        set { stateLock.withLock { $0.onSpeakingChanged = newValue } }
    }

    public init() {}

    deinit {
        stop()
    }

    public func play(_ pcm: Data) {
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        var samples = [Int16](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        let dst = buf.floatChannelData![0]
        for i in 0..<n { dst[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        onLevel?(AudioLevel.level(samples))

        engineLock.lock()
        if !attached {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            attached = true
        }
        if !started {
            do { try engine.start() } catch {
                engineLock.unlock()
                return
            }
            node.play()
            started = true
        }
        let gen: Int = stateLock.withLock { s in
            s.idleStopWork?.cancel()
            s.idleStopWork = nil
            s.pendingBuffers += 1
            return s.generation
        }
        node.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.bufferFinished(generation: gen)
        }
        engineLock.unlock()

        notifySpeakingIfChanged()
    }

    private func bufferFinished(generation gen: Int) {
        let (updated, becameIdle): (Bool, Bool) = stateLock.withLock { s in
            guard s.generation == gen, s.pendingBuffers > 0 else { return (false, false) }
            s.pendingBuffers -= 1
            return (true, s.pendingBuffers == 0)
        }
        if updated { notifySpeakingIfChanged() }
        if becameIdle { scheduleIdleStop(generation: gen) }
    }

    private func scheduleIdleStop(generation gen: Int) {
        let work = DispatchWorkItem { [weak self] in
            self?.stopIfIdle(generation: gen)
        }
        stateLock.withLock { s in
            guard s.generation == gen, s.pendingBuffers == 0 else { return }
            s.idleStopWork?.cancel()
            s.idleStopWork = work
            idleQueue.asyncAfter(deadline: .now() + Self.idleStopDelay, execute: work)
        }
    }

    private func stopIfIdle(generation gen: Int) {
        engineLock.lock()
        let shouldStop = stateLock.withLock { s -> Bool in
            guard s.generation == gen, s.pendingBuffers == 0 else { return false }
            s.idleStopWork = nil
            return true
        }
        if shouldStop && started {
            node.stop()
            engine.stop()
            started = false
        }
        engineLock.unlock()
    }

    private func notifySpeakingIfChanged() {
        notifyLock.lock()
        defer { notifyLock.unlock() }
        let change: (Bool, ((Bool) -> Void)?)? = stateLock.withLock { s in
            let isSpeaking = s.pendingBuffers > 0
            guard isSpeaking != s.lastNotified else { return nil }
            s.lastNotified = isSpeaking
            return (isSpeaking, s.onSpeakingChanged)
        }
        if let (speaking, cb) = change {
            cb?(speaking)
        }
    }

    /// Barge-in: drop whatever is still queued.
    public func flush() {
        engineLock.lock()
        let gen: Int = stateLock.withLock { s in
            s.idleStopWork?.cancel()
            s.idleStopWork = nil
            s.generation &+= 1
            s.pendingBuffers = 0
            return s.generation
        }
        let wasStarted = started
        if started {
            node.stop()
            node.play()
        }
        engineLock.unlock()
        if wasStarted { scheduleIdleStop(generation: gen) }
        notifySpeakingIfChanged()
    }

    public func stop() {
        engineLock.lock()
        stateLock.withLock { s in
            s.idleStopWork?.cancel()
            s.idleStopWork = nil
            s.generation &+= 1
            s.pendingBuffers = 0
        }
        if started {
            node.stop()
            engine.stop()
            started = false
        }
        engineLock.unlock()
        notifySpeakingIfChanged()
    }
}
