import CoreGraphics
import Foundation

/// Freefall's own windows as the drive-mode click check sees them. AppKit
/// state lives on the main thread, but commands run on the input queue, and
/// `ClientSession.halt` waits on that queue from main, so the check cannot
/// ask main. The overlay publishes here instead and the check reads a copy.
public enum OwnWindows {
    private static let lock = NSLock()
    private static var clickThrough: Set<Int> = []
    private static var takingClicks: [String: [CGRect]] = [:]
    private static var draggingOwnUI = false

    /// True while the user is actively dragging one of Freefall's own movable panels (e.g. Reply Card).
    /// Suppresses Drive takeover detection for fast pointer drags that temporarily outrun the card bounds.
    public static var isDraggingOwnUI: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return draggingOwnUI
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            draggingOwnUI = newValue
        }
    }

    /// True when `p` (Quartz global points) falls inside any interactive Freefall UI surface
    /// (Reply Card, Notch HUD, overlay pill, drawing cards) or while the user is dragging own UI.
    public static func containsInteractivePoint(_ p: CGPoint) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if draggingOwnUI { return true }
        for rects in takingClicks.values {
            if rects.contains(where: { $0.contains(p) }) {
                return true
            }
        }
        return false
    }

    /// Record whether window `number` ignores mouse events right now.
    public static func set(_ number: Int, ignoresMouseEvents: Bool) {
        guard number > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if ignoresMouseEvents { clickThrough.insert(number) } else { clickThrough.remove(number) }
    }

    /// Parts of click-through windows that still take clicks (Quartz global
    /// points), e.g. the overlay's pill, which turns mouse events on as soon
    /// as the pointer reaches it. Each `source` (the pill, the drawings)
    /// keeps its own list.
    public static func setTakingClicks(_ rects: [CGRect], source: String = "pill") {
        lock.lock()
        defer { lock.unlock() }
        takingClicks[source] = rects
    }

    public static func snapshot() -> (clickThrough: Set<Int>, takingClicks: [CGRect]) {
        lock.lock()
        defer { lock.unlock() }
        return (clickThrough, takingClicks.keys.sorted().flatMap { takingClicks[$0] ?? [] })
    }

    /// The drawing layer's windows and whether frames may show them
    /// (Settings > Drawings: "Let the model see its drawings"). Read by the
    /// capture filter.
    private static var drawWindows: [UInt32] = []
    private static var drawVisible = true

    public static func setDrawWindows(_ ids: [UInt32], visible: Bool) {
        lock.lock()
        defer { lock.unlock() }
        drawWindows = ids
        drawVisible = visible
    }

    public static func drawLayer() -> (ids: [UInt32], visible: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (drawWindows, drawVisible)
    }
}
