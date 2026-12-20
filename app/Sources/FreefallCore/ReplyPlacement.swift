import CoreGraphics
import Foundation

/// Screen-edge anchor corners for the floating Reply Card, in default priority order.
public enum ReplyCorner: String, Codable, CaseIterable, Sendable {
    case bottomRight
    case topRight
    case bottomLeft
    case topLeft
}

/// Persisted user-chosen location for the Reply Card on a specific display.
/// `normX` and `normY` are normalized in `0...1` across the display's movable safe area.
/// When `corner` is non-nil, the card stays flush to that corner and grows inward as text expands.
public struct ReplyPin: Codable, Equatable, Sendable {
    public var displayID: UInt32
    public var normX: Double
    public var normY: Double
    public var corner: ReplyCorner?

    public init(displayID: UInt32, normX: Double, normY: Double, corner: ReplyCorner? = nil) {
        self.displayID = displayID
        self.normX = min(1, max(0, normX))
        self.normY = min(1, max(0, normY))
        self.corner = corner
    }
}

/// Pure, screen-aware placement and drag-snap geometry for the floating Reply Card.
/// All coordinates passed in and returned as Quartz are global Quartz points (top-left origin, Y down).
/// AppKit frames use global AppKit coordinates (bottom-left origin of main display, Y up).
public enum ReplyPlacement {
    /// Inset inside `NSScreen.visibleFrame` so the card always clears Menu Bar, Notch, and Dock.
    public static let safeInset: CGFloat = 16
    /// Extra top clearance below `visibleFrame` top when a browser is frontmost
    /// so the card never covers tab strips, omnibox, or bookmarks bar.
    public static let browserTopReserve: CGFloat = 96
    /// Distance (pt) within which a dragged card magnetically snaps to a safe corner.
    public static let magneticSnapDistance: CGFloat = 24
    /// Default avoidance buffer radius (pt) around an active Freefall click/flight target.
    public static let actionBufferRadius: CGFloat = 56
    /// Default corner priority: bottom-right -> top-right -> bottom-left -> top-left.
    public static let cornerPriority: [ReplyCorner] = [.bottomRight, .topRight, .bottomLeft, .topLeft]

    /// Lowercased bundle IDs of Chromium-based macOS browsers.
    public static let chromiumBrowserBundleIDs: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "com.google.chrome.dev",
        "org.chromium.chromium",
        "com.brave.browser",
        "com.brave.browser.beta",
        "com.brave.browser.nightly",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.microsoft.edgemac.canary",
        "company.thebrowser.browser",
        "company.thebrowser.dia",
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera",
        "com.operasoftware.operagx",
        "com.sigmaos.sigmaos.macos",
        "ai.perplexity.comet",
        "net.imput.helium",
    ]

    /// Lowercased bundle IDs of non-Chromium macOS web browsers (Safari, Firefox, Zen, Orion).
    public static let nonChromiumBrowserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "app.zen-browser.zen",
        "com.kagi.kagimacos",
    ]

    /// Bundle IDs of common macOS browsers whose top chrome (tabs + omnibox + bookmarks) needs `+96pt` clearance.
    public static let browserBundleIDs: Set<String> = chromiumBrowserBundleIDs.union(nonChromiumBrowserBundleIDs)

    public static func isBrowser(bundleID: String?) -> Bool {
        guard let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !id.isEmpty else {
            return false
        }
        return browserBundleIDs.contains(id)
    }

    public struct Result: Equatable, Sendable {
        public var displayID: UInt32
        public var origin: CGPoint
        public var frameQuartz: CGRect
        public var frameAppKit: CGRect
        public var corner: ReplyCorner?
        public var safeRectQuartz: CGRect

        public init(displayID: UInt32, origin: CGPoint, frameQuartz: CGRect, frameAppKit: CGRect,
                    corner: ReplyCorner?, safeRectQuartz: CGRect)
        {
            self.displayID = displayID
            self.origin = origin
            self.frameQuartz = frameQuartz
            self.frameAppKit = frameAppKit
            self.corner = corner
            self.safeRectQuartz = safeRectQuartz
        }
    }

    public struct SnapResult: Equatable, Sendable {
        public var origin: CGPoint
        public var frameQuartz: CGRect
        public var frameAppKit: CGRect
        public var pin: ReplyPin
        public var snappedCorner: ReplyCorner?
        public var safeRectQuartz: CGRect

        public init(origin: CGPoint, frameQuartz: CGRect, frameAppKit: CGRect,
                    pin: ReplyPin, snappedCorner: ReplyCorner?, safeRectQuartz: CGRect)
        {
            self.origin = origin
            self.frameQuartz = frameQuartz
            self.frameAppKit = frameAppKit
            self.pin = pin
            self.snappedCorner = snappedCorner
            self.safeRectQuartz = safeRectQuartz
        }
    }

    /// Compute the Quartz safe rect for `screen` from its AppKit `visibleFrame`, inset by `inset` (default 16 pt).
    /// When `frontmostIsBrowser` is true, raises the top safe edge by `+96pt` below `visibleFrame` top.
    public static func safeRect(for screen: NotchGeometry.ScreenMetrics, mainDisplayHeight: CGFloat,
                                frontmostIsBrowser: Bool = false, inset: CGFloat = safeInset) -> CGRect
    {
        let visibleQuartz = NotchGeometry.appKitToQuartz(screen.visibleFrame, mainDisplayHeight: mainDisplayHeight)
        let insetX = min(inset, max(0, visibleQuartz.width / 2))
        let insetY = min(inset, max(0, visibleQuartz.height / 2))
        var safe = visibleQuartz.insetBy(dx: insetX, dy: insetY)
        if frontmostIsBrowser {
            let extraTop = min(browserTopReserve, max(0, safe.height))
            safe = CGRect(
                x: safe.minX,
                y: safe.minY + extraTop,
                width: safe.width,
                height: max(0, safe.height - extraTop)
            )
        }
        return safe
    }

    /// Compute the edge-aligned Quartz rect for `corner` inside `safeRect`.
    /// Cards grow inward from the anchored edges so short replies stay flush to the margin
    /// and expanding replies never clip off screen.
    public static func cornerRect(for corner: ReplyCorner, cardSize: CGSize, in safeRect: CGRect) -> CGRect {
        let w = max(0, cardSize.width)
        let h = max(0, cardSize.height)
        let maxX = max(safeRect.minX, safeRect.maxX - w)
        let maxY = max(safeRect.minY, safeRect.maxY - h)
        let origin: CGPoint
        switch corner {
        case .bottomRight:
            origin = CGPoint(x: maxX, y: maxY)
        case .topRight:
            origin = CGPoint(x: maxX, y: safeRect.minY)
        case .bottomLeft:
            origin = CGPoint(x: safeRect.minX, y: maxY)
        case .topLeft:
            origin = CGPoint(x: safeRect.minX, y: safeRect.minY)
        }
        return CGRect(origin: origin, size: CGSize(width: w, height: h))
    }

    /// Avoidance buffer centered on an active Freefall click or flight target.
    public static func actionBuffer(around point: CGPoint, radius: CGFloat = actionBufferRadius) -> CGRect {
        CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
    }

    /// Bottom-center chat composer reserve inside `safeRect` so auto-placed cards never obscure a chat box.
    public static func chatComposerReserve(in safeRect: CGRect, width: CGFloat = 520, height: CGFloat = 88) -> CGRect {
        let w = min(width, safeRect.width * 0.48)
        let h = min(height, safeRect.height * 0.25)
        return CGRect(x: safeRect.midX - w / 2, y: safeRect.maxY - h, width: w, height: h)
    }

    /// Find the display containing `pointQuartz`, falling back to the nearest display.
    public static func screen(for pointQuartz: CGPoint, in screens: [NotchGeometry.ScreenMetrics]) -> NotchGeometry.ScreenMetrics? {
        if let hit = screens.first(where: { $0.quartzFrame.contains(pointQuartz) }) {
            return hit
        }
        return screens.min { distance(pointQuartz, to: $0.quartzFrame) < distance(pointQuartz, to: $1.quartzFrame) }
    }

    /// Automatic screen-aware placement with 4-corner priority and intersection-only hysteresis.
    ///
    /// - If `currentCorner` or `currentOrigin` is provided, stays inside safe bounds, and has zero
    ///   overlap with `avoidRects`, the card stays put (zero jitter).
    /// - Otherwise selects the first non-overlapping corner in priority order:
    ///   `bottomRight -> topRight -> bottomLeft -> topLeft`.
    /// - If every corner overlaps at least one avoidance rect, chooses the corner with the smallest
    ///   total overlap area (tie-breaking by priority order).
    public static func autoPlace(
        screen: NotchGeometry.ScreenMetrics,
        mainDisplayHeight: CGFloat,
        cardSize: CGSize,
        frontmostIsBrowser: Bool = false,
        avoidRects: [CGRect] = [],
        currentOrigin: CGPoint? = nil,
        currentCorner: ReplyCorner? = nil
    ) -> Result {
        let safe = safeRect(for: screen, mainDisplayHeight: mainDisplayHeight, frontmostIsBrowser: frontmostIsBrowser)
        let size = CGSize(width: max(0, cardSize.width), height: max(0, cardSize.height))
        let nonEmptyAvoid = avoidRects.filter { !$0.isNull && !$0.isEmpty }

        // Intersection-only hysteresis:
        // 1) If anchored to a known corner, re-anchor inward at that corner first so streaming growth
        //    never drifts off the edge while still avoiding jitter.
        if let corner = currentCorner {
            let candidate = cornerRect(for: corner, cardSize: size, in: safe)
            if isInsideSafe(candidate, safe: safe), !overlapsAny(candidate, nonEmptyAvoid) {
                return makeResult(displayID: screen.displayID, rectQuartz: candidate, corner: corner,
                                  safeRectQuartz: safe, mainDisplayHeight: mainDisplayHeight)
            }
        } else if let origin = currentOrigin {
            let candidate = CGRect(origin: origin, size: size)
            if isInsideSafe(candidate, safe: safe), !overlapsAny(candidate, nonEmptyAvoid) {
                let matchedCorner = matchingCorner(for: origin, cardSize: size, in: safe, tolerance: 1.5)
                return makeResult(displayID: screen.displayID, rectQuartz: candidate, corner: matchedCorner,
                                  safeRectQuartz: safe, mainDisplayHeight: mainDisplayHeight)
            }
        }

        // Priority scan: bottomRight -> topRight -> bottomLeft -> topLeft
        var bestCorner: ReplyCorner = .bottomRight
        var bestRect = cornerRect(for: .bottomRight, cardSize: size, in: safe)
        var bestOverlap = CGFloat.greatestFiniteMagnitude

        for corner in cornerPriority {
            let rect = cornerRect(for: corner, cardSize: size, in: safe)
            let overlap = totalIntersectionArea(rect, against: nonEmptyAvoid)
            if overlap <= 0 {
                return makeResult(displayID: screen.displayID, rectQuartz: rect, corner: corner,
                                  safeRectQuartz: safe, mainDisplayHeight: mainDisplayHeight)
            }
            if overlap < bestOverlap {
                bestOverlap = overlap
                bestCorner = corner
                bestRect = rect
            }
        }

        return makeResult(displayID: screen.displayID, rectQuartz: bestRect, corner: bestCorner,
                          safeRectQuartz: safe, mainDisplayHeight: mainDisplayHeight)
    }

    /// Resolve a user-dragged `ReplyPin` onto `screen`, clamping strictly inside safe bounds.
    /// Pinned corners grow inward from their anchored edges as the card resizes.
    public static func resolvePin(
        _ pin: ReplyPin,
        on screen: NotchGeometry.ScreenMetrics,
        mainDisplayHeight: CGFloat,
        cardSize: CGSize
    ) -> Result {
        let safe = safeRect(for: screen, mainDisplayHeight: mainDisplayHeight, frontmostIsBrowser: false)
        let size = CGSize(width: max(0, cardSize.width), height: max(0, cardSize.height))
        if let corner = pin.corner {
            let rect = cornerRect(for: corner, cardSize: size, in: safe)
            return makeResult(displayID: screen.displayID, rectQuartz: rect, corner: corner,
                              safeRectQuartz: safe, mainDisplayHeight: mainDisplayHeight)
        }
        let spanX = max(0, safe.width - size.width)
        let spanY = max(0, safe.height - size.height)
        let x = safe.minX + CGFloat(min(1, max(0, pin.normX))) * spanX
        let y = safe.minY + CGFloat(min(1, max(0, pin.normY))) * spanY
        let clamped = clampOrigin(CGPoint(x: x, y: y), cardSize: size, in: safe)
        let rect = CGRect(origin: clamped, size: size)
        return makeResult(displayID: screen.displayID, rectQuartz: rect, corner: nil,
                          safeRectQuartz: safe, mainDisplayHeight: mainDisplayHeight)
    }

    /// Clamp a dropped card rect strictly inside `screen`'s `visibleFrame` safe rect and
    /// magnetically snap to any of the 4 corners within `snapDistance` (default 24 pt).
    public static func clampAndSnap(
        droppedRect: CGRect,
        on screen: NotchGeometry.ScreenMetrics,
        mainDisplayHeight: CGFloat,
        snapDistance: CGFloat = magneticSnapDistance
    ) -> SnapResult {
        let safe = safeRect(for: screen, mainDisplayHeight: mainDisplayHeight, frontmostIsBrowser: false)
        let size = CGSize(width: max(0, droppedRect.width), height: max(0, droppedRect.height))
        let clamped = clampOrigin(droppedRect.origin, cardSize: size, in: safe)

        var snappedCorner: ReplyCorner?
        var finalOrigin = clamped
        var nearestDist = CGFloat.greatestFiniteMagnitude

        for corner in cornerPriority {
            let target = cornerRect(for: corner, cardSize: size, in: safe).origin
            let dist = hypot(clamped.x - target.x, clamped.y - target.y)
            if dist <= snapDistance && dist < nearestDist {
                nearestDist = dist
                snappedCorner = corner
                finalOrigin = target
            }
        }

        let spanX = max(0, safe.width - size.width)
        let spanY = max(0, safe.height - size.height)
        let normX = spanX > 0 ? Double(min(1, max(0, (finalOrigin.x - safe.minX) / spanX))) : 0
        let normY = spanY > 0 ? Double(min(1, max(0, (finalOrigin.y - safe.minY) / spanY))) : 0
        let pin = ReplyPin(displayID: screen.displayID, normX: normX, normY: normY, corner: snappedCorner)

        let rounded = CGPoint(x: finalOrigin.x.rounded(), y: finalOrigin.y.rounded())
        let clampedRounded = clampOrigin(rounded, cardSize: size, in: safe)
        let frameQuartz = CGRect(origin: clampedRounded, size: size)
        let frameAppKit = NotchGeometry.quartzToAppKit(frameQuartz, mainDisplayHeight: mainDisplayHeight)
        return SnapResult(
            origin: clampedRounded,
            frameQuartz: frameQuartz,
            frameAppKit: frameAppKit,
            pin: pin,
            snappedCorner: snappedCorner,
            safeRectQuartz: safe
        )
    }

    // MARK: - Persistence helpers

    /// Encode per-display pins to JSON data (keyed by stringified display ID).
    public static func encodePins(_ pins: [UInt32: ReplyPin]) -> Data? {
        var keyed: [String: ReplyPin] = [:]
        keyed.reserveCapacity(pins.count)
        for (k, v) in pins { keyed[String(k)] = v }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try? enc.encode(keyed)
    }

    /// Decode per-display pins from JSON data.
    public static func decodePins(_ data: Data) -> [UInt32: ReplyPin] {
        guard let keyed = try? JSONDecoder().decode([String: ReplyPin].self, from: data) else { return [:] }
        var out: [UInt32: ReplyPin] = [:]
        for (k, v) in keyed {
            if let id = UInt32(k) { out[id] = v }
        }
        return out
    }

    // MARK: - Private geometry helpers

    private static func clampOrigin(_ origin: CGPoint, cardSize: CGSize, in safe: CGRect) -> CGPoint {
        let maxX = max(safe.minX, safe.maxX - cardSize.width)
        let maxY = max(safe.minY, safe.maxY - cardSize.height)
        return CGPoint(
            x: min(max(origin.x, safe.minX), maxX),
            y: min(max(origin.y, safe.minY), maxY)
        )
    }

    private static func isInsideSafe(_ rect: CGRect, safe: CGRect, epsilon: CGFloat = 0.5) -> Bool {
        // When the card is larger than the safe area along an axis, accept clamped flush-to-min edge.
        let xOK: Bool = rect.width <= safe.width + epsilon
            ? (rect.minX >= safe.minX - epsilon && rect.maxX <= safe.maxX + epsilon)
            : abs(rect.minX - safe.minX) <= epsilon
        let yOK: Bool = rect.height <= safe.height + epsilon
            ? (rect.minY >= safe.minY - epsilon && rect.maxY <= safe.maxY + epsilon)
            : abs(rect.minY - safe.minY) <= epsilon
        return xOK && yOK
    }

    private static func overlapsAny(_ rect: CGRect, _ avoid: [CGRect]) -> Bool {
        avoid.contains { $0.intersects(rect) }
    }

    private static func totalIntersectionArea(_ rect: CGRect, against avoid: [CGRect]) -> CGFloat {
        var area: CGFloat = 0
        for r in avoid {
            let inter = rect.intersection(r)
            if !inter.isNull && !inter.isEmpty {
                area += inter.width * inter.height
            }
        }
        return area
    }

    private static func matchingCorner(for origin: CGPoint, cardSize: CGSize, in safe: CGRect, tolerance: CGFloat) -> ReplyCorner? {
        for corner in cornerPriority {
            let target = cornerRect(for: corner, cardSize: cardSize, in: safe).origin
            if hypot(origin.x - target.x, origin.y - target.y) <= tolerance {
                return corner
            }
        }
        return nil
    }

    private static func distance(_ p: CGPoint, to r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    private static func makeResult(displayID: UInt32, rectQuartz: CGRect, corner: ReplyCorner?,
                                   safeRectQuartz: CGRect, mainDisplayHeight: CGFloat) -> Result
    {
        let clamped = clampOrigin(CGPoint(x: rectQuartz.origin.x.rounded(), y: rectQuartz.origin.y.rounded()),
                                  cardSize: rectQuartz.size, in: safeRectQuartz)
        let quartz = CGRect(origin: clamped, size: rectQuartz.size)
        let appKit = NotchGeometry.quartzToAppKit(quartz, mainDisplayHeight: mainDisplayHeight)
        return Result(
            displayID: displayID,
            origin: clamped,
            frameQuartz: quartz,
            frameAppKit: appKit,
            corner: corner,
            safeRectQuartz: safeRectQuartz
        )
    }
}
