import CoreGraphics
import Foundation
import FreefallCore
import ImageIO
import os

/// Invisible CDP frame producer: captures a pinned Chrome tab via
/// `Page.captureScreenshot` scaled to `maxEdge` (1024 px), without requiring
/// ScreenCaptureKit or an on-screen window.
public final class CDPCapturer: FrameProducer, @unchecked Sendable {
    public static let syntheticDisplayID: UInt32 = 0xCDF0_0001

    public let worker: CDPWorker
    public let options: CaptureOptions
    public let tabHint: String?
    let clock: SessionClock
    let onFrame: (CapturedFrame) -> Void
    public var onLog: ((String) -> Void)?
    public var onError: ((String) -> Void)?

    public var bound: ProcessIdentity? { worker.boundProcess }
    public var isStopped: Bool { stateLock.withLock { $0.stopped } }

    private let queue = DispatchQueue(label: "freefall.cdp.capture")
    private let stateLock = OSAllocatedUnfairLock(initialState: CaptureState())

    private struct CaptureState {
        var stopped = false
        var heartbeatTimer: DispatchSourceTimer?
        var seq: UInt32 = 0
        var lastSent: Double = -.infinity
        var lastJPEG: Data?
        var lastActionAt: Double = -.infinity
    }

    public init(worker: CDPWorker,
                options: CaptureOptions = CaptureOptions(),
                clock: SessionClock,
                tabHint: String? = nil,
                onFrame: @escaping (CapturedFrame) -> Void)
    {
        self.worker = worker
        self.options = options
        self.tabHint = tabHint
        self.clock = clock
        self.onFrame = onFrame
    }

    public func start() async throws {
        guard !isStopped else { throw ScreenCapturer.stoppedError }
        let port = worker.port
        let hint = tabHint
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self, !self.isStopped else {
                    cont.resume(throwing: ScreenCapturer.stoppedError)
                    return
                }
                guard self.worker.attach(tabHint: hint) else {
                    cont.resume(throwing: NSError(domain: "Freefall", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Freefall Chrome CDP tab unavailable on port \(port)",
                    ]))
                    return
                }
                self.worker.setFocusEmulation(true)
                self.onLog?("cdp capture attached to target \(self.worker.pinnedTargetID ?? "?") on port \(port)")

                let interval = max(0.25, self.options.heartbeat)
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
                timer.setEventHandler { [weak self] in
                    self?.captureNow(forceEmit: false)
                }
                let installed: Bool = self.stateLock.withLock { s in
                    guard !s.stopped else { return false }
                    s.heartbeatTimer?.cancel()
                    s.heartbeatTimer = timer
                    return true
                }
                guard installed else {
                    timer.cancel()
                    cont.resume(throwing: ScreenCapturer.stoppedError)
                    return
                }
                timer.resume()
                self.queue.async { [weak self] in
                    self?.captureNow(forceEmit: true)
                }
                cont.resume(returning: ())
            }
        }
    }

    public func stop() {
        stateLock.withLock { s in
            s.stopped = true
            s.heartbeatTimer?.cancel()
            s.heartbeatTimer = nil
        }
        worker.settle.reset()
    }

    public func markActionPosted() {
        let t = clock.now()
        stateLock.withLock { $0.lastActionAt = t }
    }

    /// Wait for `CDPSettle` after an action or navigation, then emit a fresh screenshot.
    public func captureAfterSettle(after: Double, isNavigation: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.stateLock.withLock({ $0.stopped }) else { return }
            _ = self.worker.settle.waitForSettle(after: after, isNavigation: isNavigation)
            self.captureNow(forceEmit: true)
        }
    }

    /// Synchronous screenshot capture & emit (also directly callable from unit tests).
    @discardableResult
    public func captureNow(forceEmit: Bool = true) -> CapturedFrame? {
        guard !stateLock.withLock({ $0.stopped }) else { return nil }
        guard worker.verifyOwnership() else {
            stop()
            onError?("capture stopped: the target app exited")
            return nil
        }

        var cssW = 1280.0
        var cssH = 800.0
        if let metrics = worker.viewportMetrics() {
            if metrics.clientWidth <= 0 || metrics.clientHeight <= 0 {
                // Minimized / offscreen tab: force a clean 1280x800 layout surface.
                worker.setDeviceMetricsOverride(width: 1280, height: 800)
                cssW = 1280.0
                cssH = 800.0
            } else {
                cssW = metrics.clientWidth
                cssH = metrics.clientHeight
            }
        }

        let maxEdge = Double(max(64, options.maxEdge))
        let scale = min(1.0, maxEdge / max(1.0, max(cssW, cssH)))
        let quality = Int((options.jpegQuality * 100).rounded())
        let capturedAt = clock.now()

        guard let jpeg = worker.captureScreenshot(quality: quality, cssWidth: cssW, cssHeight: cssH, scale: scale),
              !jpeg.isEmpty
        else { return nil }

        // Re-check ownership after capture so an exited browser never emits stale pixels.
        guard worker.verifyOwnership(), !stateLock.withLock({ $0.stopped }) else { return nil }

        let (shotW, shotH) = Self.jpegDimensions(jpeg)
            ?? (max(1, Int((cssW * scale).rounded())), max(1, Int((cssH * scale).rounded())))

        let now = clock.now()
        let emitDecision: (shouldEmit: Bool, seq: UInt32, changed: [Int]) = stateLock.withLock { s in
            let identical = (s.lastJPEG == jpeg)
            if identical && !forceEmit && (now - s.lastSent) < options.heartbeat {
                return (false, s.seq, [])
            }
            s.seq &+= 1
            s.lastSent = now
            s.lastJPEG = jpeg
            let changed = identical ? [] : [0, 0, shotW, shotH]
            return (true, s.seq, changed)
        }
        guard emitDecision.shouldEmit else { return nil }

        let display = DisplayGeometry(
            id: Self.syntheticDisplayID,
            x: 0, y: 0,
            widthPt: cssW, heightPt: cssH,
            scale: 1.0
        )
        let frame = CapturedFrame(
            jpeg: jpeg,
            seq: emitDecision.seq,
            ts: now,
            width: shotW,
            height: shotH,
            display: display,
            changedRect: emitDecision.changed,
            cropped: false,
            windows: 1,
            captured: min(capturedAt, now)
        )
        onFrame(frame)
        return frame
    }

    static func jpegDimensions(_ data: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0
        else { return nil }
        return (w, h)
    }
}
