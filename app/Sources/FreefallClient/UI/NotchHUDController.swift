import AppKit
import CoreGraphics
import FreefallCore
import SwiftUI

/// Borderless, non-activating panel docked at `.statusBar + 1` for the top-bar Notch HUD.
/// Click-through outside the exact visible pill/card rect; never steals focus or leaks into screen capture.
final class TopBarPanel: NSPanel {
    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }
}

/// Owns the top-bar Notch HUD `TopBarPanel`, tracks the active display with 350 ms hysteresis,
/// and updates `OwnWindows` click-through / taking-clicks registration at 60 Hz.
public final class NotchHUDController {
    public let model: NotchHUDModel
    private var panel: TopBarPanel?
    private var tracker = NotchGeometry.ActiveDisplayTracker()
    private var active = false
    private var visibleToCapture = false
    private var lastPlacement: NotchGeometry.Placement?
    private var cachedScreens: [NotchGeometry.ScreenMetrics] = []
    private var cachedMainHeight: CGFloat = 0
    private var lastTakingClicks: [CGRect] = []

    public init(model: NotchHUDModel? = nil) {
        if let model {
            self.model = model
        } else {
            self.model = MainActor.assumeIsolated { NotchHUDModel() }
        }
    }

    /// True while the Notch HUD is actively presenting an Approval Card (suppresses cursor `ConfirmPill`).
    public var isShowingApproval: Bool {
        MainActor.assumeIsolated {
            model.enabled && model.state == .approval && model.approval != nil
        }
    }

    public var windowNumbers: [Int] {
        panel.map { [$0.windowNumber] } ?? []
    }

    public func show() {
        active = true
        rebuild()
    }

    public func hide() {
        active = false
        if let p = panel {
            p.orderOut(nil)
            p.ignoresMouseEvents = true
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)
        }
        updateTakingClicks([])
        lastPlacement = nil
        MainActor.assumeIsolated { model.isHovered = false }
    }

    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        panel?.sharingType = on ? .readOnly : .none
    }

    public func rebuild() {
        tracker.reset()
        lastPlacement = nil
        refreshScreenMetrics()
        guard active else { return }
        step(pointer: Displays.pointer, now: BuddyModel.now)
    }

    public func step(pointer: CGPoint, now: Double) {
        guard active else { return }
        MainActor.assumeIsolated {
            guard model.enabled else {
                hidePanelOnly()
                return
            }
            model.step(now: now)
            guard model.state != .off else {
                hidePanelOnly()
                return
            }
            if cachedScreens.isEmpty {
                refreshScreenMetrics()
            }
            let screens = cachedScreens
            guard !screens.isEmpty else {
                hidePanelOnly()
                return
            }
            let mainHeight = cachedMainHeight
            let activeID = tracker.update(pointerQuartz: pointer, screens: screens, now: now)
            guard let targetScreen = screens.first(where: { $0.displayID == activeID }) ?? screens.first else {
                hidePanelOnly()
                return
            }

            // Determine presentation first so `preferredContentSize` knows notch vs floating.
            let notch = NotchGeometry.notchRect(leftArea: targetScreen.auxiliaryTopLeft, rightArea: targetScreen.auxiliaryTopRight)
            let newPresentation: NotchGeometry.Presentation = notch != nil ? .notched : .floatingCapsule
            if model.presentation != newPresentation { model.presentation = newPresentation }
            let nw = notch?.width ?? 0
            let nh = notch?.height ?? max(28, targetScreen.frame.maxY - targetScreen.visibleFrame.maxY)
            if abs(model.notchWidth - nw) > 0.5 { model.notchWidth = nw }
            if abs(model.notchHeight - nh) > 0.5 { model.notchHeight = nh }

            var desiredSize = model.preferredContentSize
            guard desiredSize.width > 0 && desiredSize.height > 0 else {
                hidePanelOnly()
                return
            }
            if let localH = model.hitRectLocal?.height, localH > 0 {
                desiredSize.height = max(desiredSize.height, ceil(localH) + 16)
            }
            let placement = NotchGeometry.placement(
                for: targetScreen,
                contentSize: desiredSize,
                mainDisplayHeight: mainHeight
            )

            let p = ensurePanel(frame: placement.panelFrameAppKit)
            if lastPlacement?.panelFrameAppKit != placement.panelFrameAppKit {
                p.setFrame(placement.panelFrameAppKit, display: false)
                lastPlacement = placement
            }
            if !p.isVisible {
                p.orderFrontRegardless()
                OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            }

            // Compute exact Quartz global hit rect from the rendered SwiftUI pill/card rect.
            let hitQuartz: CGRect
            if let local = model.hitRectLocal, !local.isEmpty {
                hitQuartz = CGRect(
                    x: placement.panelFrameQuartz.minX + local.minX,
                    y: placement.panelFrameQuartz.minY + local.minY,
                    width: local.width,
                    height: local.height
                )
            } else {
                hitQuartz = placement.panelFrameQuartz
            }

            let expandedHit = hitQuartz.insetBy(dx: -2, dy: -2)
            updateTakingClicks([expandedHit])
            let overPill = expandedHit.contains(pointer)
            if model.isHovered != overPill {
                model.isHovered = overPill
            }
            if p.ignoresMouseEvents == overPill {
                p.ignoresMouseEvents = !overPill
            }
        }
    }

    private func hidePanelOnly() {
        if let p = panel, p.isVisible {
            p.orderOut(nil)
            p.ignoresMouseEvents = true
        }
        updateTakingClicks([])
        lastPlacement = nil
        MainActor.assumeIsolated { model.isHovered = false }
    }

    private func updateTakingClicks(_ rects: [CGRect]) {
        guard rects != lastTakingClicks else { return }
        lastTakingClicks = rects
        OwnWindows.setTakingClicks(rects, source: "notch")
    }

    private func refreshScreenMetrics() {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        cachedMainHeight = mainHeight
        cachedScreens = Self.screenMetrics(mainHeight: mainHeight)
    }

    @MainActor
    private func ensurePanel(frame: CGRect) -> TopBarPanel {
        if let existing = panel {
            return existing
        }
        let p = TopBarPanel(frame: frame)
        p.sharingType = visibleToCapture ? .readOnly : .none
        let host = FirstClickHostingView(rootView: NotchHUDView(model: model))
        p.contentView = host
        OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
        panel = p
        return p
    }

    private static func screenMetrics(mainHeight: CGFloat) -> [NotchGeometry.ScreenMetrics] {
        return NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            return NotchGeometry.ScreenMetrics(
                displayID: id,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame,
                auxiliaryTopLeft: screen.auxiliaryTopLeftArea,
                auxiliaryTopRight: screen.auxiliaryTopRightArea,
                quartzFrame: CGDisplayBounds(id),
                mainDisplayHeight: mainHeight
            )
        }
    }
}
