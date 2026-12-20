import Foundation
import FreefallCore
import os

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
/// `send(_:)` and `send(media:)` are thread-safe so captured frames can go
/// straight onto the socket from the capture queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    private struct State {
        var task: URLSessionWebSocketTask?
        var isOpen = false
        var sentFrames = 0
        var sentEvents = 0
        var sentTap: ((Envelope) -> Void)?
    }

    public let url: URL
    public var onEvent: ((Envelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    var task: URLSessionWebSocketTask? {
        get { state.withLock { $0.task } }
        set { state.withLock { $0.task = newValue } }
    }

    public var isOpen: Bool { state.withLock { $0.isOpen } }
    public var sentFrames: Int { state.withLock { $0.sentFrames } }
    public var sentEvents: Int { state.withLock { $0.sentEvents } }

    public init(url: URL) { self.url = url }

    public func connect() {
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 16 << 20
        state.withLock { $0.task = t }
        t.resume()
        receive(t)
    }

    public func close() {
        let t = state.withLock { s -> URLSessionWebSocketTask? in
            let current = s.task
            s.task = nil
            s.isOpen = false
            return current
        }
        t?.cancel(with: .normalClosure, reason: nil)
    }

    /// Tests read outgoing events here (no socket needed).
    var sentTap: ((Envelope) -> Void)? {
        get { state.withLock { $0.sentTap } }
        set { state.withLock { $0.sentTap = newValue } }
    }

    public func send(_ env: Envelope) {
        guard let text = try? env.encoded() else { return }
        let (t, tap) = state.withLock { s -> (URLSessionWebSocketTask?, ((Envelope) -> Void)?) in
            s.sentEvents += 1
            return (s.task, s.sentTap)
        }
        tap?(env)
        t?.send(.string(text)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)", for: t) }
        }
    }

    public func send(media: MediaFrame) {
        let data = media.encoded()
        let t = state.withLock { s -> URLSessionWebSocketTask? in
            s.sentFrames += 1
            return s.task
        }
        t?.send(.data(data)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)", for: t) }
        }
    }

    func receive(_ t: URLSessionWebSocketTask? = nil) {
        let target = t ?? state.withLock { $0.task }
        target?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.closed(e.localizedDescription, for: target)
            case .success(let msg):
                if case .string(let s) = msg, let env = try? Envelope.decode(s) {
                    DispatchQueue.main.async { self.onEvent?(env) }
                } else if case .data(let d) = msg, let m = try? MediaFrame.decode(d) {
                    DispatchQueue.main.async { self.onMedia?(m) }
                }
                self.receive(target)
            }
        }
    }

    func closed(_ why: String, for task: URLSessionWebSocketTask? = nil) {
        let shouldNotify = state.withLock { s -> Bool in
            if let task, s.task !== task { return false }
            guard s.isOpen || s.task != nil else { return false }
            s.isOpen = false
            s.task = nil
            return true
        }
        guard shouldNotify else { return }
        DispatchQueue.main.async { self.onClose?(why) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        let shouldOpen = state.withLock { s -> Bool in
            guard s.task === webSocketTask else { return false }
            s.isOpen = true
            return true
        }
        guard shouldOpen else { return }
        DispatchQueue.main.async { self.onOpen?() }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closed("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)", for: webSocketTask)
    }
}
