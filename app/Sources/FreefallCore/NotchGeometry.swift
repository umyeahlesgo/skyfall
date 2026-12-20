import CoreGraphics
import Foundation

/// Where Freefall shows live status, voice feedback, and approvals.
public enum HUDStyle: String, CaseIterable, Codable, Sendable {
    /// Top-bar notch pill / floating capsule only (default).
    case notchOnly = "notch_only"
    /// Top-bar notch HUD plus the floating cursor companion.
    case notchAndCursor = "notch_and_cursor"
    /// Classic cursor-following companion only.
    case cursorOnly = "cursor_only"

    public var title: String {
        switch self {
        case .notchOnly: return "Top-bar notch"
        case .notchAndCursor: return "Notch + cursor"
        case .cursorOnly: return "Cursor only"
        }
    }

    public var showsNotch: Bool { self != .cursorOnly }
    public var showsCursorBuddy: Bool { self != .notchOnly }
}

/// Pure, testable geometry for the top-bar Notch HUD:
/// - On notched MacBook Pro displays, docks flush with the top edge with
///   obsidian wings flanking the camera housing.
/// - On external / non-notched displays, floats as a centered top capsule
///   just below the menu bar (or top edge in full-screen spaces).
/// - Tracks active display with a 350 ms hysteresis so rapid pointer crossings
///   between monitors never flicker the HUD back and forth.
public enum NotchGeometry {
    /// Snapshot of a single display in both AppKit (bottom-left origin of main screen)
    /// and Quartz (top-left origin of main screen) global point coordinates.
    public struct ScreenMetrics: Equatable, Sendable {
        public var displayID: UInt32
        /// AppKit `NSScreen.frame`.
        public var frame: CGRect
        /// AppKit `NSScreen.visibleFrame`.
        public var visibleFrame: CGRect
        /// AppKit `NSScreen.auxiliaryTopLeftArea`.
        public var auxiliaryTopLeft: CGRect?
        /// AppKit `NSScreen.auxiliaryTopRightArea`.
        public var auxiliaryTopRight: CGRect?
        /// Quartz `CGDisplayBounds(displayID)`.
        public var quartzFrame: CGRect

        public init(displayID: UInt32, frame: CGRect, visibleFrame: CGRect,
                    auxiliaryTopLeft: CGRect? = nil, auxiliaryTopRight: CGRect? = nil,
                    quartzFrame: CGRect? = nil, mainDisplayHeight: CGFloat? = nil)
        {
            self.displayID = displayID
            self.frame = frame
            self.visibleFrame = visibleFrame
            self.auxiliaryTopLeft = auxiliaryTopLeft
            self.auxiliaryTopRight = auxiliaryTopRight
            if let q = quartzFrame {
                self.quartzFrame = q
            } else {
                let h = mainDisplayHeight ?? frame.maxY
                self.quartzFrame = NotchGeometry.appKitToQuartz(frame, mainDisplayHeight: h)
            }
        }

        /// True when the menu bar is auto-hidden or the display is in a full-screen Space.
        public var isMenuBarHidden: Bool {
            visibleFrame.maxY >= frame.maxY - 1
        }
    }

    public enum Presentation: Equatable, Sendable {
        /// Flush with top edge of a notched MacBook Pro screen.
        case notched
        /// Floating centered capsule near top of a non-notched display.
        case floatingCapsule
    }

    public struct Placement: Equatable, Sendable {
        public var displayID: UInt32
        public var presentation: Presentation
        /// Hardware notch rect in AppKit global coordinates; nil on external monitors.
        public var notchRectAppKit: CGRect?
        /// Width of the hardware notch (0 when floatingCapsule).
        public var notchWidth: CGFloat
        /// Height of the hardware notch / top menu-bar strip.
        public var notchHeight: CGFloat
        /// Panel frame in AppKit global coordinates (bottom-left origin).
        public var panelFrameAppKit: CGRect
        /// Panel frame in Quartz global coordinates (top-left origin).
        public var panelFrameQuartz: CGRect
        /// Top margin from screen top edge in points (0 when docked flush on a notch).
        public var topInset: CGFloat

        public init(displayID: UInt32, presentation: Presentation, notchRectAppKit: CGRect?,
                    notchWidth: CGFloat, notchHeight: CGFloat,
                    panelFrameAppKit: CGRect, panelFrameQuartz: CGRect, topInset: CGFloat)
        {
            self.displayID = displayID
            self.presentation = presentation
            self.notchRectAppKit = notchRectAppKit
            self.notchWidth = notchWidth
            self.notchHeight = notchHeight
            self.panelFrameAppKit = panelFrameAppKit
            self.panelFrameQuartz = panelFrameQuartz
            self.topInset = topInset
        }
    }

    /// Hardware camera notch between auxiliaryTopLeftArea and auxiliaryTopRightArea.
    public static func notchRect(leftArea: CGRect?, rightArea: CGRect?) -> CGRect? {
        CommandBox.notch(leftArea: leftArea, rightArea: rightArea)
    }

    /// Convert an AppKit global rect (bottom-left of main screen) into Quartz global coordinates (top-left of main screen).
    public static func appKitToQuartz(_ rect: CGRect, mainDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: mainDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Convert a Quartz global rect (top-left of main screen) into AppKit global coordinates (bottom-left of main screen).
    public static func quartzToAppKit(_ rect: CGRect, mainDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: mainDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Compute the top-bar HUD panel placement for `screen` and `contentSize`.
    public static func placement(for screen: ScreenMetrics, contentSize: CGSize,
                                 mainDisplayHeight: CGFloat, floatingGap: CGFloat = 8) -> Placement
    {
        let horizontalMargin: CGFloat = 12
        let maxW = max(120, screen.frame.width - horizontalMargin * 2)
        if let notch = notchRect(leftArea: screen.auxiliaryTopLeft, rightArea: screen.auxiliaryTopRight) {
            let panelW = min(maxW, max(contentSize.width, notch.width + 64))
            let panelH = max(contentSize.height, notch.height)
            let rawX = notch.midX - panelW / 2
            let clampedX = min(max(screen.frame.minX + horizontalMargin, rawX),
                               screen.frame.maxX - horizontalMargin - panelW).rounded()
            let appKit = CGRect(x: clampedX, y: (screen.frame.maxY - panelH).rounded(),
                                width: panelW.rounded(), height: panelH.rounded())
            let quartz = appKitToQuartz(appKit, mainDisplayHeight: mainDisplayHeight)
            return Placement(
                displayID: screen.displayID,
                presentation: .notched,
                notchRectAppKit: notch,
                notchWidth: notch.width,
                notchHeight: notch.height,
                panelFrameAppKit: appKit,
                panelFrameQuartz: quartz,
                topInset: 0
            )
        }

        let panelW = min(maxW, max(120, contentSize.width))
        let panelH = max(28, contentSize.height)
        let rawX = screen.frame.midX - panelW / 2
        let clampedX = min(max(screen.frame.minX + horizontalMargin, rawX),
                           screen.frame.maxX - horizontalMargin - panelW).rounded()
        // On non-notched displays, sit `floatingGap` below the menu bar (or top edge when menu bar is hidden / full-screen).
        let topAnchor = screen.isMenuBarHidden ? screen.frame.maxY : min(screen.visibleFrame.maxY, screen.frame.maxY)
        let topEdge = topAnchor - floatingGap
        let appKit = CGRect(x: clampedX, y: (topEdge - panelH).rounded(),
                            width: panelW.rounded(), height: panelH.rounded())
        let quartz = appKitToQuartz(appKit, mainDisplayHeight: mainDisplayHeight)
        return Placement(
            displayID: screen.displayID,
            presentation: .floatingCapsule,
            notchRectAppKit: nil,
            notchWidth: 0,
            notchHeight: max(0, screen.frame.maxY - screen.visibleFrame.maxY),
            panelFrameAppKit: appKit,
            panelFrameQuartz: quartz,
            topInset: screen.frame.maxY - appKit.maxY
        )
    }

    /// Active-display tracker with 350 ms hysteresis so moving the mouse briefly
    /// across a monitor seam does not bounce the HUD.
    public struct ActiveDisplayTracker: Equatable, Sendable {
        public static let defaultHysteresis: Double = 0.35

        public private(set) var activeDisplayID: UInt32?
        public let hysteresis: Double
        private var candidateID: UInt32?
        private var candidateSince: Double = 0

        public init(hysteresis: Double = ActiveDisplayTracker.defaultHysteresis, initial: UInt32? = nil) {
            self.hysteresis = max(0, hysteresis)
            self.activeDisplayID = initial
        }

        /// Update active display given the current pointer in Quartz global points.
        @discardableResult
        public mutating func update(pointerQuartz: CGPoint, screens: [ScreenMetrics], now: Double) -> UInt32? {
            guard !screens.isEmpty else {
                activeDisplayID = nil
                candidateID = nil
                return nil
            }
            let hit = screens.first(where: { $0.quartzFrame.contains(pointerQuartz) })?.displayID
                ?? screens[0].displayID

            // First selection or previous display disconnected: switch immediately.
            guard let current = activeDisplayID, screens.contains(where: { $0.displayID == current }) else {
                activeDisplayID = hit
                candidateID = nil
                return hit
            }

            if hit == current {
                candidateID = nil
                return current
            }

            if candidateID != hit {
                candidateID = hit
                candidateSince = now
                return current
            }

            if now - candidateSince >= hysteresis {
                activeDisplayID = hit
                candidateID = nil
                return hit
            }
            return current
        }

        /// Reset hysteresis state (e.g. after display configuration change).
        public mutating func reset(to displayID: UInt32? = nil) {
            activeDisplayID = displayID
            candidateID = nil
            candidateSince = 0
        }
    }
}
