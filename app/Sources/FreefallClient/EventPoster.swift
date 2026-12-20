import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import FreefallCore

/// Where OS events go.
public enum PostTarget: Hashable, Sendable {
    /// The HID event stream (drive mode): moves the real pointer.
    case system
    /// One process (background mode): the real pointer does not move.
    case process(pid_t)
}

public protocol EventPoster: AnyObject {
    func post(_ e: OSEvent, to target: PostTarget) throws
    func postMediaKey(_ action: MediaAction, count: Int) throws
}

public extension EventPoster {
    func postMediaKey(_ action: MediaAction, count: Int) throws {
        throw PostError.createFailed("media")
    }
}

public enum PostError: Error, CustomStringConvertible, Equatable {
    case createFailed(String)
    case noPostAccess
    case cancelled
    public var description: String {
        switch self {
        case .createFailed(let k): return "could not create \(k) event"
        case .noPostAccess: return "no permission to post events (Accessibility)"
        case .cancelled: return "cancelled"
        }
    }
}

/// Records events instead of posting them (dry-run and tests).
public final class RecordingPoster: EventPoster {
    public private(set) var log: [(OSEvent, PostTarget)] = []
    public private(set) var mediaLog: [(MediaAction, Int)] = []
    public init() {}
    /// Optional per-character typing cadence (µs) set by Executor for visible Drive typing.
    public var driveTypeDelayUs: useconds_t = 0
    /// Optional per-chunk typing cadence (µs) set by Executor for bounded streamed Drive typing.
    public var driveTypeChunkDelayUs: useconds_t = 0

    public func post(_ e: OSEvent, to target: PostTarget) throws { log.append((e, target)) }
    public func postMediaKey(_ action: MediaAction, count: Int) throws { mediaLog.append((action, count)) }
    public func clear() {
        log.removeAll()
        mediaLog.removeAll()
    }
}

/// Builds CGEvents tagged with `Freefall.eventTag` and posts them.
public final class CGEventPoster: EventPoster {
    let source: CGEventSource?
    /// Last position we sent to each target, used for button events without coordinates.
    var lastPoint: [PostTarget: CGPoint] = [:]

    public init() {
        source = CGEventSource(stateID: .privateState)
        source?.userData = Freefall.eventTag
        // Let our events through right after real user input.
        source?.localEventsSuppressionInterval = 0
    }

    public static var canPost: Bool { CGPreflightPostEventAccess() }
    /// Replaceable permission check (defaults to `CGPreflightPostEventAccess()`).
    public var canPostCheck: () -> Bool = { CGEventPoster.canPost }

    /// kCGMouseEventWindowUnderMousePointer(ThatCanHandleThisEvent).
    static let windowUnderPointer = CGEventField(rawValue: 91)!
    static let windowThatCanHandle = CGEventField(rawValue: 92)!

    /// 50 ms TTL cache of a process's on-screen normal windows, avoiding
    /// repeated `CGWindowListCopyWindowInfo` calls within a single click/drag burst
    /// without misrouting a follow-up action in a newly opened dialog.
    private var windowCache: (pid: pid_t, at: Double, windows: [(id: CGWindowID, rect: CGRect)])?
    private static let windowCacheTTL: Double = 0.05

    private static func windows(pid: pid_t) -> [(id: CGWindowID, rect: CGRect)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { return nil }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            return (id, r)
        }
    }

    /// The target app's on-screen window under `p`, else its frontmost normal window.
    public static func windowID(pid: pid_t, at p: CGPoint) -> CGWindowID? {
        let wins = windows(pid: pid)
        return wins.first(where: { $0.rect.contains(p) })?.id ?? wins.first?.id
    }

    func windowIDCached(pid: pid_t, at p: CGPoint) -> CGWindowID? {
        let now = CFAbsoluteTimeGetCurrent()
        let wins: [(id: CGWindowID, rect: CGRect)]
        if let c = windowCache, c.pid == pid, now - c.at < Self.windowCacheTTL {
            wins = c.windows
        } else {
            wins = Self.windows(pid: pid)
            windowCache = (pid, now, wins)
        }
        return wins.first(where: { $0.rect.contains(p) })?.id ?? wins.first?.id
    }

    func tag(_ ev: CGEvent, flags: UInt64) {
        ev.setIntegerValueField(.eventSourceUserData, value: Freefall.eventTag)
        ev.flags = CGEventFlags(rawValue: flags)
    }

    func deliver(_ ev: CGEvent, _ target: PostTarget) {
        switch target {
        case .system: ev.post(tap: .cghidEventTap)
        case .process(let pid): ev.postToPid(pid)
        }
    }

    func mouseTypes(_ b: MouseButton) -> (down: CGEventType, up: CGEventType, drag: CGEventType, cg: CGMouseButton) {
        switch b {
        case .left: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged, .center)
        }
    }

    func currentPoint(_ target: PostTarget) -> CGPoint {
        if let p = lastPoint[target] { return p }
        return CGEvent(source: nil)?.location ?? .zero
    }

    private var downStrokes: [String: KeyStroke] = [:]

    /// Optional per-character typing cadence (µs) set by Executor for smooth visible Drive typing.
    public var driveTypeDelayUs: useconds_t = 0
    /// Optional per-chunk typing cadence (µs) set by Executor when chunked streaming is used.
    public var driveTypeChunkDelayUs: useconds_t = 0
    /// Cooperative cancellation hook checked between chars/chunks and during sleeps so
    /// user takeover (`ClientSession.halt()`) aborts within <15 ms without blocking `work.sync`.
    public var shouldCancel: () -> Bool = { false }

    private func cancellableSleep(us totalUs: useconds_t) throws {
        var remaining = totalUs
        while remaining > 0 {
            if shouldCancel() { throw PostError.cancelled }
            let step = min(remaining, 5_000)
            usleep(step)
            remaining -= step
        }
        if shouldCancel() { throw PostError.cancelled }
    }

    public func post(_ e: OSEvent, to target: PostTarget) throws {
        if e.kind != .sleep, !canPostCheck() {
            throw PostError.noPostAccess
        }
        let point = (e.x != nil && e.y != nil) ? CGPoint(x: e.x!, y: e.y!) : currentPoint(target)
        switch e.kind {
        case .sleep:
            if shouldCancel() { throw PostError.cancelled }
            if e.ms > 0 { try cancellableSleep(us: useconds_t(e.ms) * 1000) }
        case .mouseMove, .mouseDown, .mouseUp, .mouseDrag:
            let prev = lastPoint[target]
            let t = mouseTypes(e.button)
            let type: CGEventType
            switch e.kind {
            case .mouseMove: type = .mouseMoved
            case .mouseDown: type = t.down
            case .mouseUp: type = t.up
            default: type = t.drag
            }
            guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: t.cg) else {
                throw PostError.createFailed(e.kind.rawValue)
            }
            if (e.kind == .mouseMove || e.kind == .mouseDrag), let prev {
                let dx = Int64((point.x - prev.x).rounded())
                let dy = Int64((point.y - prev.y).rounded())
                ev.setIntegerValueField(.mouseEventDeltaX, value: dx)
                ev.setIntegerValueField(.mouseEventDeltaY, value: dy)
            }
            if e.kind == .mouseDown || e.kind == .mouseUp {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickState))
            }
            if case .process(let pid) = target, let wid = windowIDCached(pid: pid, at: point) {
                // Events posted to a process skip the window server's hit test;
                // without a window number AppKit cannot route the click.
                ev.setIntegerValueField(Self.windowUnderPointer, value: Int64(wid))
                ev.setIntegerValueField(Self.windowThatCanHandle, value: Int64(wid))
            }
            tag(ev, flags: e.flags)
            deliver(ev, target)
            lastPoint[target] = point
        case .keyDown, .keyUp:
            // Character keys follow the user's layout (AZERTY code 0 is "q").
            guard let key = e.key, let stroke = downStrokes[key] ?? KeyboardLayout.shared.resolveStroke(key),
                let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.code), keyDown: e.kind == .keyDown)
            else { throw PostError.createFailed(e.kind.rawValue) }
            tag(ev, flags: e.flags | stroke.flags)
            deliver(ev, target)
            downStrokes[key] = e.kind == .keyDown ? stroke : nil
        case .unicode:
            if shouldCancel() { throw PostError.cancelled }
            let text = e.text ?? ""
            // In visible Drive mode (.system), type char-by-char at `driveTypeDelayUs`
            // (sleeping after every character so 20-char chunk boundaries have zero stutter,
            // and trailing 1-char chunks keep consistent pacing).
            let charDelayUs = driveTypeDelayUs
            let chunkDelayUs = driveTypeChunkDelayUs
            if case .system = target, charDelayUs > 0 {
                for ch in text {
                    if shouldCancel() { throw PostError.cancelled }
                    let units = Array(String(ch).utf16)
                    for down in [true, false] {
                        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                            throw PostError.createFailed("unicode")
                        }
                        units.withUnsafeBufferPointer { ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                        tag(ev, flags: e.flags)
                        deliver(ev, target)
                    }
                    try cancellableSleep(us: charDelayUs)
                }
            } else {
                let units = Array(text.utf16)
                for down in [true, false] {
                    guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                        throw PostError.createFailed("unicode")
                    }
                    units.withUnsafeBufferPointer { ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                    tag(ev, flags: e.flags)
                    deliver(ev, target)
                }
                if case .system = target, chunkDelayUs > 0 {
                    try cancellableSleep(us: chunkDelayUs)
                }
            }
        case .scroll:
            guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(e.dy), wheel2: Int32(e.dx), wheel3: 0) else {
                throw PostError.createFailed("scroll")
            }
            ev.location = point
            if case .process(let pid) = target, let wid = windowIDCached(pid: pid, at: point) {
                ev.setIntegerValueField(Self.windowUnderPointer, value: Int64(wid))
                ev.setIntegerValueField(Self.windowThatCanHandle, value: Int64(wid))
            }
            tag(ev, flags: e.flags)
            deliver(ev, target)
            lastPoint[target] = point
        }
    }

    /// macOS NX_KEYTYPE codes for system-defined auxiliary HID media keys.
    public static func mediaKeyCode(for action: MediaAction) -> Int {
        switch action {
        case .volUp: return 0        // NX_KEYTYPE_SOUND_UP
        case .volDown: return 1      // NX_KEYTYPE_SOUND_DOWN
        case .brightUp: return 2     // NX_KEYTYPE_BRIGHTNESS_UP
        case .brightDown: return 3   // NX_KEYTYPE_BRIGHTNESS_DOWN
        case .mute: return 7         // NX_KEYTYPE_MUTE
        case .playPause: return 16   // NX_KEYTYPE_PLAY
        case .next: return 17        // NX_KEYTYPE_NEXT
        case .prev: return 18        // NX_KEYTYPE_PREVIOUS
        }
    }

    /// Posts `Freefall.eventTag`-tagged system-defined aux HID key down/up pairs
    /// (`subtype: 8`) directly to `.cghidEventTap`.
    public func postMediaKey(_ action: MediaAction, count: Int) throws {
        guard canPostCheck() else { throw PostError.noPostAccess }
        let keyCode = Self.mediaKeyCode(for: action)
        let repeats = max(1, min(10, count))
        for i in 0..<repeats {
            for state in [0x0A, 0x0B] {
                let flags = NSEvent.ModifierFlags(rawValue: UInt(state << 8))
                let data1 = (keyCode << 16) | (state << 8)
                guard let nsEvent = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: data1,
                    data2: -1
                ), let cg = nsEvent.cgEvent else {
                    throw PostError.createFailed("media")
                }
                cg.setIntegerValueField(.eventSourceUserData, value: Freefall.eventTag)
                cg.post(tap: .cghidEventTap)
            }
            if i + 1 < repeats { usleep(25_000) }
        }
    }
}
