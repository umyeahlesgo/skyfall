import AppKit
import ApplicationServices
import FreefallCore
import SwiftUI

/// Transparent panel covering one screen at screen-saver level. Click-through
/// everywhere except over a pill (stop, cancel, now): `OverlayController`
/// turns mouse events on only while the pointer is over one. Never activates
/// Freefall. `sharingType = .none` keeps it out of ScreenCaptureKit unless the
/// user lets the model see Freefall.
final class OverlayPanel: NSPanel {
    let displayID: CGDirectDisplayID

    init(screen: NSScreen, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
        setFrame(screen.frame, display: false)
    }
    /// Drive mode lets clicks through this window only while it ignores mouse events.
    override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }
    override var canBecomeKey: Bool { true }  // Return / Esc on the confirmation pill
    override var canBecomeMain: Bool { false }
}

struct PillFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue()
        if !n.isNull { value = n }
    }
}

/// Everything drawn on one screen: ink, trail, ripple, buddy, bubble, pill.
struct OverlayRootView: View {
    @ObservedObject var model: BuddyModel
    /// Quartz origin of this screen (global points, top-left).
    let origin: CGPoint
    let size: CGSize

    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }

    var body: some View {
        let pose = model.pose
        let tip = local(pose.tip)
        let center = CGPoint(x: tip.x + Theme.Buddy.tipToCenter.width, y: tip.y + Theme.Buddy.tipToCenter.height)
        let onThisScreen = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60).contains(tip)
        ZStack(alignment: .topLeading) {
            Color.clear
            if !model.ink.isEmpty { InkLayer(inks: model.ink, origin: origin, time: pose.time) }
            if !pose.trail.isEmpty && !Theme.Motion.reduce {
                Canvas { ctx, _ in
                    for d in pose.trail {
                        let p = local(d.point)
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - d.size / 2, y: p.y - d.size / 2, width: d.size, height: d.size)),
                                 with: .color(Theme.Palette.canopy.opacity(d.alpha)))
                    }
                }
                .allowsHitTesting(false)
            }
            if let r = model.ripple {
                let k = max(0, (pose.time - r.time) / 0.6)
                Circle().stroke(Theme.Palette.canopy, lineWidth: 2)
                    .frame(width: 26, height: 26)
                    .scaleEffect(0.4 + 1.2 * k)
                    .opacity(max(0, 0.7 * (1 - k)))
                    .position(local(r.point))
                    .allowsHitTesting(false)
            }
            if (model.visible || model.showActiveClicker) && onThisScreen {
                BuddyView(state: model.state, micLevel: model.micLevel, time: pose.time, breath: pose.breath,
                          burst: model.burstStart.map { pose.time - $0 })
                    .scaleEffect(pose.scale, anchor: UnitPoint(x: 16 / 28, y: 16 / 28))
                    .rotationEffect(.degrees(pose.tilt), anchor: UnitPoint(x: 16 / 28, y: 16 / 28))
                    .position(x: tip.x - 3 + 14 + pose.shake, y: tip.y - 3 + 14)
                    .allowsHitTesting(false)
            }
            if model.visible && onThisScreen {
                if let b = model.bubble {
                    let flip = center.x + 24 + 240 > size.width
                    let w: CGFloat = 264, h: CGFloat = 140
                    // Tail tip sits 16 pt from the body centre (bubble edge 24 pt).
                    let x = flip ? center.x - 16 - w / 2 : center.x + 16 + w / 2
                    SpeechBubble(bubble: b, time: pose.time, tailOnLeft: !flip)
                        .frame(width: w, height: h, alignment: flip ? .trailing : .leading)
                        .position(x: x, y: center.y)
                        .allowsHitTesting(false)
                }
                // Pill: centred on the body centre, its centre 22 pt + half height below it.
                PillContent(model: model, time: pose.time)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: PillFrameKey.self, value: g.frame(in: .named("overlay")))
                    })
                    .frame(width: 600, height: 60)
                    .position(x: center.x, y: center.y + Theme.Buddy.pillGap + 15)
            }
        }
        .coordinateSpace(name: "overlay")
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(PillFrameKey.self) { r in
            model.pillRect = r.isNull ? nil : r.offsetBy(dx: origin.x, dy: origin.y)
        }
        .accessibilityHidden(model.confirm == nil)
    }
}

/// All ink on one screen, drawn in one canvas. Shapes are clipped to their
/// `clip` rects (the target app's windows); labels are not, so a label next
/// to a window edge stays readable.
struct InkLayer: View {
    let inks: [BuddyModel.Ink]
    let origin: CGPoint
    let time: Double

    var body: some View {
        Canvas { ctx, size in
            for ink in inks {
                var c = ctx
                c.opacity = ink.opacity(at: time)
                let r = ink.rect.offsetBy(dx: -origin.x, dy: -origin.y)
                if let clip = ink.clip, ink.shape != "label" {
                    var p = Path()
                    for w in clip { p.addRect(w.offsetBy(dx: -origin.x, dy: -origin.y)) }
                    c.clip(to: p)
                }
                switch ink.shape {
                case "circle":
                    c.stroke(Path(ellipseIn: r), with: .color(ink.color), lineWidth: 3)
                case "highlight":
                    let p = Path(roundedRect: r.insetBy(dx: -3, dy: -3), cornerRadius: 6)
                    c.fill(p, with: .color(ink.color.opacity(0.14)))
                    c.stroke(p, with: .color(ink.color), lineWidth: 2.5)
                case "arrow":
                    guard let e = ink.end else { continue }
                    Self.arrow(&c, from: r.origin, to: CGPoint(x: e.x - origin.x, y: e.y - origin.y), color: ink.color)
                case "label":
                    Self.label(&c, ink.text ?? "", near: r, size: size, color: ink.color)
                case "text":
                    c.draw(c.resolve(Text(ink.text ?? "").font(Theme.Typography.headline).foregroundColor(ink.color)),
                           at: CGPoint(x: r.midX, y: r.midY))
                default:  // rect (inspect)
                    c.stroke(Path(roundedRect: r, cornerRadius: 6), with: .color(ink.color),
                             style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
            }
        }
        .allowsHitTesting(false)
    }

    static func arrow(_ c: inout GraphicsContext, from a: CGPoint, to b: CGPoint, color: Color) {
        let angle = atan2(b.y - a.y, b.x - a.x), head: CGFloat = 14
        var line = Path()
        line.move(to: a)
        line.addLine(to: CGPoint(x: b.x - cos(angle) * head * 0.6, y: b.y - sin(angle) * head * 0.6))
        c.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        var tip = Path()
        tip.move(to: b)
        tip.addLine(to: CGPoint(x: b.x - cos(angle - .pi / 7) * head, y: b.y - sin(angle - .pi / 7) * head))
        tip.addLine(to: CGPoint(x: b.x - cos(angle + .pi / 7) * head, y: b.y - sin(angle + .pi / 7) * head))
        tip.closeSubpath()
        c.fill(tip, with: .color(color))
    }

    /// A bubble below the target (above it near the bottom edge), kept on screen.
    static func label(_ c: inout GraphicsContext, _ text: String, near r: CGRect, size: CGSize, color: Color) {
        guard !text.isEmpty else { return }
        let t = c.resolve(Text(text).font(Theme.Typography.headline).foregroundColor(.white))
        let m = t.measure(in: CGSize(width: 280, height: 60))
        let w = m.width + 20, h = m.height + 10
        let below = r.maxY + 10 + h < size.height
        let x = min(max(8, r.midX - w / 2), size.width - w - 8)
        let y = below ? r.maxY + 10 : r.minY - 10 - h
        let box = CGRect(x: x, y: y, width: w, height: h)
        c.fill(Path(roundedRect: box, cornerRadius: h / 2), with: .color(color))
        c.draw(t, in: box.insetBy(dx: 10, dy: 5))
    }
}

/// Confirmation pill when a confirm is pending, else the label pill.
struct PillContent: View {
    @ObservedObject var model: BuddyModel
    let time: Double
    var body: some View {
        Group {
            if let c = model.confirm, !model.suppressConfirmPill {
                ConfirmPill(summary: c.summary, remaining: c.remaining(at: time), total: c.total, hovering: c.hoverStart != nil,
                            onApprove: { model.answerConfirm(true) }, onCancel: { model.answerConfirm(false) })
                    .onHover { model.hoverConfirm($0) }
            } else if model.confirm == nil && model.state != .idle && !model.labelText.isEmpty {
                LabelPill(state: model.state, text: model.labelText, time: time, onStop: { model.onStop?() })
            }
        }
        .animation(Theme.Motion.snappy, value: model.state)
    }
}

/// Owns the overlay windows and steps the model at 60 Hz.
public final class OverlayController {
    public let model: BuddyModel
    /// The drawing layer: shapes, ink and the answer card (DrawOverlay.swift).
    public let drawing = DrawOverlayController()
    /// Top-bar Skydive-style Notch HUD (NotchHUDController.swift).
    public let notch = NotchHUDController()
    /// Movable ChatGPT / Skydive-style floating Reply Card (ReplyCardController.swift).
    public let replyCard = ReplyCardController()
    var panels: [OverlayPanel] = []
    var timer: Timer?
    var observer: NSObjectProtocol?
    private var panelsOrderedIn = false
    private var lastTakingClicks: [CGRect] = []

    private var overlayHasContent: Bool {
        model.visible || model.showActiveClicker || !model.ink.isEmpty || model.confirm != nil || model.bubble != nil
    }

    private func updateTakingClicks(_ rects: [CGRect]) {
        guard rects != lastTakingClicks else { return }
        lastTakingClicks = rects
        OwnWindows.setTakingClicks(rects)
    }

    private let focusProbeQueue = DispatchQueue(label: "freefall.reply.focus", qos: .utility)
    private var lastContextSampleAt: Double = 0
    private var cachedFrontmostIsBrowser: Bool = false
    private var cachedFocusedEditableRect: CGRect?
    private var probingFocus = false

    public init(model: BuddyModel = BuddyModel()) {
        self.model = model
        self.model.onClearInk = { [weak self] in
            self?.replyCard.clearIfUnpinned()
        }
    }

    public func show() {
        drawing.show()
        notch.show()
        replyCard.activate()
        rebuild()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.drawing.rebuild()
                self?.notch.rebuild()
                self?.replyCard.rebuild()
                self?.rebuild()
            }
        }
    }

    public func hide() {
        timer?.invalidate()
        timer = nil
        panels.forEach { $0.orderOut(nil) }
        panelsOrderedIn = false
        updateTakingClicks([])
        notch.hide()
        replyCard.hide()
        drawing.hide()
    }

    public func close() {
        hide()
        if let obs = observer {
            NotificationCenter.default.removeObserver(obs)
            observer = nil
        }
        replyCard.close()
    }

    /// Let the model see Freefall: include the overlay in screen capture.
    /// Note: `replyCard` keeps `sharingType = .none` hardcoded so it never leaks into ScreenCaptureKit.
    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        panels.forEach { $0.sharingType = on ? .readOnly : .none }
        notch.setVisibleToCapture(on)
    }

    /// True when the user lets the model see Freefall: then anything on the
    /// pill can reach the model through a frame.
    public private(set) var visibleToCapture = false

    /// Window numbers to exclude from capture by id (belt and braces).
    public var windowNumbers: [Int] { panels.map(\.windowNumber) + notch.windowNumbers + replyCard.windowNumbers }

    func rebuild() {
        for p in panels {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        }
        let shouldShow = overlayHasContent
        panels = NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let p = OverlayPanel(screen: screen, displayID: id)
            let b = CGDisplayBounds(id)
            let host = NSHostingView(rootView: OverlayRootView(model: model, origin: b.origin, size: b.size))
            p.contentView = host
            if shouldShow {
                p.orderFrontRegardless()
            }
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            return p
        }
        panelsOrderedIn = shouldShow
    }

    func step() {
        let pointer = Displays.pointer
        let now = BuddyModel.now
        model.advance(pointer: pointer, now: now)
        drawing.step(pointer: pointer, now: now)
        notch.step(pointer: pointer, now: now)

        let replyVisible = MainActor.assumeIsolated { replyCard.model.isVisible }
        if replyVisible && now - lastContextSampleAt >= 0.25 {
            lastContextSampleAt = now
            let frontApp = NSWorkspace.shared.frontmostApplication
            cachedFrontmostIsBrowser = ReplyPlacement.isBrowser(bundleID: frontApp?.bundleIdentifier)
            sampleFocusedEditableFieldAsync()
        } else if !replyVisible {
            cachedFocusedEditableRect = nil
        }

        var avoidRects: [CGRect] = []
        if let r = model.ripple {
            avoidRects.append(ReplyPlacement.actionBuffer(around: r.point))
        }
        if let f = model.flight {
            avoidRects.append(ReplyPlacement.actionBuffer(around: f.end))
        }
        if let axRect = cachedFocusedEditableRect {
            avoidRects.append(axRect)
        }
        replyCard.step(
            pointer: pointer,
            now: now,
            frontmostIsBrowser: cachedFrontmostIsBrowser,
            avoidRects: avoidRects,
            activeActionPoint: model.activeTargetPoint
        )

        let suppress = notch.isShowingApproval
        if model.suppressConfirmPill != suppress { model.suppressConfirmPill = suppress }

        if !overlayHasContent {
            if panelsOrderedIn {
                for p in panels {
                    p.orderOut(nil)
                    if !p.ignoresMouseEvents { p.ignoresMouseEvents = true }
                }
                panelsOrderedIn = false
            }
            updateTakingClicks([])
            return
        }

        if !panelsOrderedIn {
            for p in panels {
                p.orderFrontRegardless()
                OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            }
            panelsOrderedIn = true
        }

        // Clicks pass through except over a pill.
        let pill = model.pillRect?.insetBy(dx: -2, dy: -2)
        // The pill takes clicks once the pointer reaches it, so drive mode
        // treats it as a window on top even while the panel lets clicks through.
        updateTakingClicks(pill.map { [$0] } ?? [])
        let overPill = pill?.contains(pointer) ?? false
        for p in panels where p.ignoresMouseEvents == overPill {
            p.ignoresMouseEvents = !overPill
        }
    }

    private func sampleFocusedEditableFieldAsync() {
        guard !probingFocus else { return }
        probingFocus = true
        focusProbeQueue.async { [weak self] in
            let rect = Self.focusedEditableRect()
            DispatchQueue.main.async {
                guard let self else { return }
                self.probingFocus = false
                self.cachedFocusedEditableRect = rect
            }
        }
    }

    private static let editableAXRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField",
    ]

    private static func focusedEditableRect() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let sys = AXNode.systemWide
        sys.setMessagingTimeout(0.08)
        guard let focused = AXNode.extractNode(sys.attr(kAXFocusedUIElementAttribute)) else { return nil }
        focused.setMessagingTimeout(0.08)
        let attrs = focused.attrs([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute])
        guard let role = AXNode.extractString(attrs[kAXRoleAttribute]),
              editableAXRoles.contains(role),
              let frame = AXNode.extractFrame(position: attrs[kAXPositionAttribute], size: attrs[kAXSizeAttribute]),
              frame.width > 10, frame.height > 10, frame.height <= 360
        else { return nil }
        return frame.insetBy(dx: -8, dy: -8)
    }
}
