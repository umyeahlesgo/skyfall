import AppKit
import CoreGraphics
import FreefallCore
import SwiftUI

/// Borderless, non-activating panel at `.statusBar + 1` hosting the movable Reply Card.
/// - `sharingType = .none` is hardcoded so the Reply Card is NEVER visible to ScreenCaptureKit.
/// - Supports native 120 Hz cross-monitor dragging directly on the panel while letting clicks
///   on the top-right action buttons pass cleanly to SwiftUI on the very first click.
final class ReplyCardPanel: NSPanel {
    weak var controller: ReplyCardController?

    private var dragArmed = false
    private var dragActive = false
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero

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

    var isDragArmedOrActive: Bool { dragArmed || dragActive }
    var isDragActive: Bool { dragActive }

    func cancelDrag() {
        dragArmed = false
        dragActive = false
        OwnWindows.isDraggingOwnUI = false
    }

    override func orderOut(_ sender: Any?) {
        if isDragArmedOrActive { cancelDrag() }
        super.orderOut(sender)
    }

    override func close() {
        if isDragArmedOrActive { cancelDrag() }
        super.close()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if let local = swiftUILocalPoint(for: event), let ctrl = controller {
                if ctrl.isInsideActionButtons(local) {
                    super.sendEvent(event)
                    return
                }
                if ctrl.isInsideCard(local) {
                    dragArmed = true
                    dragActive = false
                    dragStartMouse = NSEvent.mouseLocation
                    dragStartOrigin = frame.origin
                    ignoresMouseEvents = false
                    OwnWindows.isDraggingOwnUI = true
                    return
                }
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            if dragArmed {
                let current = NSEvent.mouseLocation
                let dx = current.x - dragStartMouse.x
                let dy = current.y - dragStartMouse.y
                if !dragActive && hypot(dx, dy) >= 2.0 {
                    dragActive = true
                    controller?.beginDrag()
                }
                if dragActive {
                    setFrameOrigin(NSPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy))
                    controller?.updateDragFrame(panelFrameAppKit: frame)
                }
                return
            }
            super.sendEvent(event)

        case .leftMouseUp:
            if dragArmed {
                let wasDragging = dragActive
                dragArmed = false
                dragActive = false
                if wasDragging {
                    controller?.endDrag(panelFrameAppKit: frame)
                } else {
                    controller?.cancelArmedDrag()
                }
                return
            }
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }

    private func swiftUILocalPoint(for event: NSEvent) -> CGPoint? {
        guard let view = contentView else { return nil }
        let loc = event.locationInWindow
        return CGPoint(x: loc.x, y: view.bounds.height - loc.y)
    }
}

/// Owns `ReplyCardPanel`, computes screen-aware / pinned placement, handles native drag end +
/// 24 pt magnetic corner snap, persists per-display `ReplyPin`s in `UserDefaults`, and keeps
/// `OwnWindows` interactive click-through & Drive-takeover exclusion synchronized.
public final class ReplyCardController {
    public static let pinsKey = "replyCardPins"
    public static let preferredDisplayKey = "replyCardPreferredDisplayID"

    public let model: ReplyCardModel
    private let defaults: UserDefaults
    private var panel: ReplyCardPanel?
    private var active = false
    private var cachedScreens: [NotchGeometry.ScreenMetrics] = []
    private var cachedMainHeight: CGFloat = 0
    private var currentPlacement: ReplyPlacement.Result?
    private var lastPanelFrameAppKit: CGRect?
    private var lastTakingClicks: [CGRect] = []
    private var pinsByDisplay: [UInt32: ReplyPin] = [:]
    private var preferredPinnedDisplayID: UInt32?
    private var lastTrackedText: String = ""
    private var lastTrackedExpanded: Bool = false
    /// Replaceable hardware primary-mouse-button check (defaults to `NSEvent.pressedMouseButtons`).
    var primaryMouseButtonPressed: () -> Bool = { (NSEvent.pressedMouseButtons & 1) != 0 }

    public init(model: ReplyCardModel? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let model {
            self.model = model
        } else {
            self.model = MainActor.assumeIsolated { ReplyCardModel() }
        }
        loadPins()
        MainActor.assumeIsolated {
            self.model.onResetAutoPosition = { [weak self] in
                self?.resetAutoPosition()
            }
            self.model.onDismiss = { [weak self] in
                self?.hidePanelOnly()
            }
        }
    }

    public var windowNumber: Int? { panel?.windowNumber }

    public var windowNumbers: [Int] {
        panel.map { [$0.windowNumber] } ?? []
    }

    // MARK: - Reply lifecycle

    public func show(_ text: String, isFinal: Bool = true) {
        let work: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != self.model.rawText && !trimmed.hasPrefix(self.model.rawText) {
                self.model.hitRectLocal = nil
            }
            self.model.show(text, isFinal: isFinal)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    public func markInterrupted() {
        let work: @MainActor () -> Void = { [weak self] in
            self?.model.markInterrupted()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    public func clearIfUnpinned() {
        let work: @MainActor () -> Void = { [weak self] in
            self?.model.clearIfUnpinned()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    /// Handle user barge-in / speech start: fade out smoothly via `markInterrupted()`
    /// if a reply is actively streaming (`!isFinal`), or clear immediately if already final.
    public func handleUserSpeechStarted() {
        let work: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            if self.model.isVisible && !self.model.isFinal {
                self.model.markInterrupted()
            } else {
                self.model.clearIfUnpinned()
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    public func dismiss() {
        let work: @MainActor () -> Void = { [weak self] in
            self?.model.dismiss()
            self?.hidePanelOnly()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    // MARK: - Controller lifecycle

    public func activate() {
        active = true
        rebuild()
    }

    public func hide() {
        active = false
        let wasDraggingOrArmed = (panel?.isDragArmedOrActive == true) || MainActor.assumeIsolated { model.isDragging }
        if let p = panel {
            if p.isDragArmedOrActive { p.cancelDrag() }
            p.orderOut(nil)
            p.ignoresMouseEvents = true
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)
        }
        if wasDraggingOrArmed {
            OwnWindows.isDraggingOwnUI = false
        }
        updateTakingClicks([])
        currentPlacement = nil
        lastPanelFrameAppKit = nil
        MainActor.assumeIsolated {
            if model.isHovered { model.isHovered = false }
            if model.isDragging { model.isDragging = false }
        }
    }

    public func close() {
        hide()
        panel?.close()
        panel = nil
    }

    public func rebuild() {
        refreshScreenMetrics()
        currentPlacement = nil
        lastPanelFrameAppKit = nil
    }

    // MARK: - Pin persistence

    public func pin(for displayID: UInt32) -> ReplyPin? {
        pinsByDisplay[displayID]
    }

    public func savePin(_ pin: ReplyPin) {
        pinsByDisplay[pin.displayID] = pin
        preferredPinnedDisplayID = pin.displayID
        persistPins()
    }

    public func clearPin(for displayID: UInt32) {
        pinsByDisplay.removeValue(forKey: displayID)
        if preferredPinnedDisplayID == displayID {
            preferredPinnedDisplayID = nil
        }
        persistPins()
    }

    public func clearAllPins() {
        pinsByDisplay.removeAll()
        preferredPinnedDisplayID = nil
        persistPins()
    }

    /// Pure/testable drag completion handler: clamps `droppedCardQuartz` onto the drop screen,
    /// applies 24 pt magnetic corner snap, and persists the resulting `ReplyPin`.
    @discardableResult
    public func finishDrag(
        droppedCardQuartz: CGRect,
        screens: [NotchGeometry.ScreenMetrics],
        mainDisplayHeight: CGFloat
    ) -> ReplyPlacement.SnapResult? {
        let center = CGPoint(x: droppedCardQuartz.midX, y: droppedCardQuartz.midY)
        guard let targetScreen = ReplyPlacement.screen(for: center, in: screens) ?? screens.first else {
            return nil
        }
        let snapped = ReplyPlacement.clampAndSnap(
            droppedRect: droppedCardQuartz,
            on: targetScreen,
            mainDisplayHeight: mainDisplayHeight
        )
        savePin(snapped.pin)
        currentPlacement = ReplyPlacement.Result(
            displayID: targetScreen.displayID,
            origin: snapped.origin,
            frameQuartz: snapped.frameQuartz,
            frameAppKit: snapped.frameAppKit,
            corner: snapped.snappedCorner,
            safeRectQuartz: snapped.safeRectQuartz
        )
        MainActor.assumeIsolated {
            model.isUserPinned = true
            model.isDragging = false
        }
        return snapped
    }

    // MARK: - 60 Hz step

    public func step(
        pointer: CGPoint,
        now: Double,
        frontmostIsBrowser: Bool = false,
        avoidRects: [CGRect] = [],
        activeActionPoint: CGPoint? = nil
    ) {
        MainActor.assumeIsolated {
            model.step(now: now)
            guard active && model.isVisible else {
                hidePanelOnly()
                return
            }

            let panelDragArmedOrActive = panel?.isDragArmedOrActive == true
            if panelDragArmedOrActive || model.isDragging {
                if !primaryMouseButtonPressed() {
                    if let p = panel, p.isDragActive {
                        let droppedFrame = p.frame
                        p.cancelDrag()
                        endDrag(panelFrameAppKit: droppedFrame)
                    } else {
                        panel?.cancelDrag()
                        cancelArmedDrag()
                    }
                } else {
                    OwnWindows.isDraggingOwnUI = true
                    if let p = panel {
                        if p.ignoresMouseEvents { p.ignoresMouseEvents = false }
                        let cardQuartz = visualCardQuartz(fromPanelAppKit: p.frame)
                        updateTakingClicks([cardQuartz.insetBy(dx: -4, dy: -4)])
                    }
                    return
                }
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

            guard let targetScreen = resolveTargetScreen(
                screens: screens,
                pointer: pointer,
                activeActionPoint: activeActionPoint
            ) else {
                hidePanelOnly()
                return
            }

            let cardSize = resolveCardSize()
            let placement: ReplyPlacement.Result
            if let savedPin = pinsByDisplay[targetScreen.displayID] {
                if !model.isUserPinned { model.isUserPinned = true }
                placement = ReplyPlacement.resolvePin(
                    savedPin,
                    on: targetScreen,
                    mainDisplayHeight: mainHeight,
                    cardSize: cardSize
                )
            } else {
                if model.isUserPinned { model.isUserPinned = false }
                let sameScreen = currentPlacement?.displayID == targetScreen.displayID
                let prevOrigin = sameScreen ? currentPlacement?.origin : nil
                let prevCorner = sameScreen ? currentPlacement?.corner : nil
                let safe = ReplyPlacement.safeRect(
                    for: targetScreen,
                    mainDisplayHeight: mainHeight,
                    frontmostIsBrowser: frontmostIsBrowser
                )
                let effectiveAvoid = avoidRects + [ReplyPlacement.chatComposerReserve(in: safe)]
                placement = ReplyPlacement.autoPlace(
                    screen: targetScreen,
                    mainDisplayHeight: mainHeight,
                    cardSize: cardSize,
                    frontmostIsBrowser: frontmostIsBrowser,
                    avoidRects: effectiveAvoid,
                    currentOrigin: prevOrigin,
                    currentCorner: prevCorner
                )
            }
            currentPlacement = placement

            let pad = ReplyCardView.panelPadding
            let panelFrameAppKit = placement.frameAppKit.insetBy(dx: -pad, dy: -pad)
            let p = ensurePanel(frame: panelFrameAppKit)
            if lastPanelFrameAppKit != panelFrameAppKit {
                p.setFrame(panelFrameAppKit, display: false)
                lastPanelFrameAppKit = panelFrameAppKit
            }
            if !p.isVisible {
                p.sharingType = .none
                p.orderFrontRegardless()
                OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            }

            let panelFrameQuartz = placement.frameQuartz.insetBy(dx: -pad, dy: -pad)
            let hitQuartz: CGRect
            if let local = model.hitRectLocal, !local.isEmpty {
                hitQuartz = CGRect(
                    x: panelFrameQuartz.minX + local.minX,
                    y: panelFrameQuartz.minY + local.minY,
                    width: local.width,
                    height: local.height
                )
            } else {
                hitQuartz = placement.frameQuartz
            }

            let expandedHit = hitQuartz.insetBy(dx: -2, dy: -2)
            updateTakingClicks([expandedHit])
            let overCard = expandedHit.contains(pointer)
            if model.isHovered != overCard {
                model.isHovered = overCard
            }
            if p.ignoresMouseEvents == overCard {
                p.ignoresMouseEvents = !overCard
            }
        }
    }

    // MARK: - Panel drag bridge

    func isInsideActionButtons(_ localPt: CGPoint) -> Bool {
        MainActor.assumeIsolated {
            guard let rect = model.actionButtonsRectLocal, !rect.isEmpty else { return false }
            return rect.insetBy(dx: -4, dy: -4).contains(localPt)
        }
    }

    func isInsideCard(_ localPt: CGPoint) -> Bool {
        MainActor.assumeIsolated {
            if let rect = model.hitRectLocal, !rect.isEmpty {
                return rect.contains(localPt)
            }
            return true
        }
    }

    func beginDrag() {
        OwnWindows.isDraggingOwnUI = true
        MainActor.assumeIsolated {
            model.isDragging = true
        }
        panel?.ignoresMouseEvents = false
    }

    func updateDragFrame(panelFrameAppKit: CGRect) {
        let cardQuartz = visualCardQuartz(fromPanelAppKit: panelFrameAppKit)
        updateTakingClicks([cardQuartz.insetBy(dx: -4, dy: -4)])
    }

    func cancelArmedDrag() {
        OwnWindows.isDraggingOwnUI = false
        MainActor.assumeIsolated {
            model.isDragging = false
        }
    }

    func endDrag(panelFrameAppKit: CGRect) {
        defer { OwnWindows.isDraggingOwnUI = false }
        if cachedScreens.isEmpty { refreshScreenMetrics() }
        let droppedCardQuartz = visualCardQuartz(fromPanelAppKit: panelFrameAppKit)
        guard let snapped = finishDrag(
            droppedCardQuartz: droppedCardQuartz,
            screens: cachedScreens,
            mainDisplayHeight: cachedMainHeight
        ) else {
            MainActor.assumeIsolated { model.isDragging = false }
            return
        }
        let pad = ReplyCardView.panelPadding
        let snappedPanelAppKit = snapped.frameAppKit.insetBy(dx: -pad, dy: -pad)
        if let p = panel {
            if Theme.Motion.reduce {
                p.setFrame(snappedPanelAppKit, display: true)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    p.animator().setFrame(snappedPanelAppKit, display: true)
                }
            }
            lastPanelFrameAppKit = snappedPanelAppKit
        }
        updateTakingClicks([snapped.frameQuartz.insetBy(dx: -2, dy: -2)])
    }

    // MARK: - Private helpers

    private func resetAutoPosition() {
        if let id = currentPlacement?.displayID ?? preferredPinnedDisplayID {
            clearPin(for: id)
        } else {
            clearAllPins()
        }
        currentPlacement = nil
    }

    private func hidePanelOnly() {
        let wasDraggingOrArmed = panel?.isDragArmedOrActive == true
        let panelVisible = panel?.isVisible == true
        let hasActiveModelFlags = MainActor.assumeIsolated { model.isHovered || model.isDragging }
        guard panelVisible || wasDraggingOrArmed || hasActiveModelFlags
            || !lastTakingClicks.isEmpty || currentPlacement != nil || lastPanelFrameAppKit != nil
        else { return }

        if wasDraggingOrArmed {
            panel?.cancelDrag()
        } else if MainActor.assumeIsolated({ model.isDragging }) {
            OwnWindows.isDraggingOwnUI = false
        }
        if let p = panel, p.isVisible {
            p.orderOut(nil)
            if !p.ignoresMouseEvents {
                p.ignoresMouseEvents = true
            }
        }
        updateTakingClicks([])
        currentPlacement = nil
        lastPanelFrameAppKit = nil
        MainActor.assumeIsolated {
            if model.isHovered { model.isHovered = false }
            if model.isDragging { model.isDragging = false }
        }
    }

    private func updateTakingClicks(_ rects: [CGRect]) {
        guard rects != lastTakingClicks else { return }
        lastTakingClicks = rects
        OwnWindows.setTakingClicks(rects, source: "replyCard")
    }

    private func refreshScreenMetrics() {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        cachedMainHeight = mainHeight
        cachedScreens = Self.screenMetrics(mainHeight: mainHeight)
    }

    private func resolveTargetScreen(
        screens: [NotchGeometry.ScreenMetrics],
        pointer: CGPoint,
        activeActionPoint: CGPoint?
    ) -> NotchGeometry.ScreenMetrics? {
        if let pinnedID = preferredPinnedDisplayID,
           pinsByDisplay[pinnedID] != nil,
           let pinnedScreen = screens.first(where: { $0.displayID == pinnedID })
        {
            return pinnedScreen
        }
        if let currentID = currentPlacement?.displayID,
           let existing = screens.first(where: { $0.displayID == currentID })
        {
            if let actionPt = activeActionPoint,
               pinsByDisplay[currentID] == nil,
               let actionScreen = ReplyPlacement.screen(for: actionPt, in: screens),
               actionScreen.displayID != currentID
            {
                return actionScreen
            }
            return existing
        }
        return ReplyPlacement.screen(for: activeActionPoint ?? pointer, in: screens) ?? screens.first
    }

    @MainActor
    private func resolveCardSize() -> CGSize {
        let textChanged = model.displayedText != lastTrackedText || model.isExpanded != lastTrackedExpanded
        if textChanged {
            lastTrackedText = model.displayedText
            lastTrackedExpanded = model.isExpanded
        }
        if !textChanged, let local = model.hitRectLocal, local.width >= 100, local.height >= 30 {
            let w = min(ReplyCardView.maxWidth, max(ReplyCardView.minWidth, ceil(local.width)))
            let h = max(46, ceil(local.height))
            return CGSize(width: w, height: h)
        }
        let est = model.estimatedSize
        if let local = model.hitRectLocal, local.width >= 100, local.height >= 30 {
            let w = min(ReplyCardView.maxWidth, max(ReplyCardView.minWidth, max(est.width, ceil(local.width))))
            let h = max(46, textChanged ? max(est.height, ceil(local.height)) : ceil(local.height))
            return CGSize(width: w, height: h)
        }
        return est
    }

    private func visualCardQuartz(fromPanelAppKit panelFrameAppKit: CGRect) -> CGRect {
        let pad = ReplyCardView.panelPadding
        let cardAppKit = panelFrameAppKit.insetBy(dx: pad, dy: pad)
        let mainH = cachedMainHeight > 0 ? cachedMainHeight : CGDisplayBounds(CGMainDisplayID()).height
        return NotchGeometry.appKitToQuartz(cardAppKit, mainDisplayHeight: mainH)
    }

    private func loadPins() {
        if let data = defaults.data(forKey: Self.pinsKey) {
            pinsByDisplay = ReplyPlacement.decodePins(data)
        } else {
            pinsByDisplay = [:]
        }
        if let num = defaults.object(forKey: Self.preferredDisplayKey) as? NSNumber {
            let id = num.uint32Value
            preferredPinnedDisplayID = pinsByDisplay[id] != nil ? id : nil
        } else {
            preferredPinnedDisplayID = nil
        }
    }

    private func persistPins() {
        if pinsByDisplay.isEmpty {
            defaults.removeObject(forKey: Self.pinsKey)
        } else if let data = ReplyPlacement.encodePins(pinsByDisplay) {
            defaults.set(data, forKey: Self.pinsKey)
        }
        if let id = preferredPinnedDisplayID, pinsByDisplay[id] != nil {
            defaults.set(NSNumber(value: id), forKey: Self.preferredDisplayKey)
        } else {
            defaults.removeObject(forKey: Self.preferredDisplayKey)
        }
    }

    @MainActor
    private func ensurePanel(frame: CGRect) -> ReplyCardPanel {
        if let existing = panel {
            return existing
        }
        let p = ReplyCardPanel(frame: frame)
        p.controller = self
        p.sharingType = .none
        let host = FirstClickHostingView(rootView: ReplyCardView(model: model))
        p.contentView = host
        OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
        panel = p
        return p
    }

    private static func screenMetrics(mainHeight: CGFloat) -> [NotchGeometry.ScreenMetrics] {
        NSScreen.screens.map { screen in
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
