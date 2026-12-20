import AVFoundation
import Foundation
import os

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is the on-device voice (AVSpeechSynthesizer): no key,
/// no network. Optional cloud voices (Gemini TTS or OpenAI TTS) use the keys
/// the app already keeps for the brain and fall back to the on-device voice
/// without a key. `stop()` silences any engine at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
    /// Fired when local TTS playback starts (`true`) or finishes (`false`), for echo suppression.
    var onSpeakingChanged: ((Bool) -> Void)? { get set }
}

public extension SpeechEngine {
    var onSpeakingChanged: ((Bool) -> Void)? {
        get { nil }
        set {}
    }
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case system  // on-device, default
        case gemini  // cloud (Gemini 2.5 Flash Preview TTS)
        case openai  // cloud (OpenAI gpt-4o-mini-tts)
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .system
    /// On-device: an AVSpeechSynthesisVoice identifier (nil = the system
    /// voice for the user's language). Cloud: a Gemini or OpenAI voice name.
    public var voice: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5

    public init(enabled: Bool = false, engine: Engine = .system, voice: String? = nil, rate: Double = 0.5) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.rate = rate
    }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
    public static let geminiVoices = ["Kore", "Puck", "Zephyr", "Aoede", "Charon", "Fenrir", "Leda", "Orus"]
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. Cloud voices
    /// need their API key; without one the on-device voice speaks.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?,
                            geminiKey: () -> String? = { nil }) -> SpeechEngine?
    {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        switch s.engine {
        case .system:
            return local
        case .gemini:
            if let key = geminiKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                let voice = s.voice.flatMap { SpeechSettings.geminiVoices.contains($0) ? $0 : nil } ?? "Kore"
                return GeminiSpeech(key: key, voice: voice, fallback: local)
            }
            return local
        case .openai:
            if let key = openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
                return OpenAISpeech(key: key, voice: voice, rate: s.rate, fallback: local)
            }
            return local
        }
    }
}

// MARK: - On-device

private final class SystemSpeechDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onStart: ((ObjectIdentifier) -> Void)?
    var onFinish: ((ObjectIdentifier) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        onStart?(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onFinish?(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onFinish?(ObjectIdentifier(utterance))
    }
}

public final class SystemSpeech: SpeechEngine {
    private struct SpeechState: @unchecked Sendable {
        var activeUtterances: Set<ObjectIdentifier> = []
        var lastNotified: Bool = false
        var onSpeakingChanged: ((Bool) -> Void)?
    }

    public let name = "system"
    let synth = AVSpeechSynthesizer()
    private let delegate = SystemSpeechDelegate()
    let voice: AVSpeechSynthesisVoice?
    let rate: Float
    public var onSpeakingChanged: ((Bool) -> Void)? {
        get { stateLock.withLock { $0.onSpeakingChanged } }
        set { stateLock.withLock { $0.onSpeakingChanged = newValue } }
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: SpeechState())
    private let notifyLock = NSLock()

    public init(voice: String? = nil, rate: Double = 0.5) {
        self.voice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
        delegate.onStart = { [weak self] id in self?.utteranceStarted(id) }
        delegate.onFinish = { [weak self] id in self?.utteranceFinished(id) }
        synth.delegate = delegate
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    public func stop() {
        synth.stopSpeaking(at: .immediate)
        stateLock.withLock { $0.activeUtterances.removeAll() }
        notifySpeakingIfChanged()
    }

    private func utteranceStarted(_ id: ObjectIdentifier) {
        stateLock.withLock { _ = $0.activeUtterances.insert(id) }
        notifySpeakingIfChanged()
    }

    private func utteranceFinished(_ id: ObjectIdentifier) {
        stateLock.withLock { _ = $0.activeUtterances.remove(id) }
        notifySpeakingIfChanged()
    }

    private func notifySpeakingIfChanged() {
        notifyLock.lock()
        defer { notifyLock.unlock() }
        let change: (Bool, ((Bool) -> Void)?)? = stateLock.withLock { s in
            let isSpeaking = !s.activeUtterances.isEmpty
            guard isSpeaking != s.lastNotified else { return nil }
            s.lastNotified = isSpeaking
            return (isSpeaking, s.onSpeakingChanged)
        }
        if let (speaking, cb) = change {
            cb?(speaking)
        }
    }

    /// Installed voices for the Settings picker: (identifier, "Name (language)"),
    /// sorted with Premium and Enhanced voices first.
    public static var voices: [(id: String, name: String)] {
        func qualityRank(_ q: AVSpeechSynthesisVoiceQuality) -> Int {
            switch q {
            case .premium: return 0
            case .enhanced: return 1
            default: return 2
            }
        }
        return AVSpeechSynthesisVoice.speechVoices()
            .sorted { (qualityRank($0.quality), $0.language, $0.name) < (qualityRank($1.quality), $1.language, $1.name) }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
    }
}

// MARK: - Cloud (PCM sink)

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

// MARK: - Cloud (Gemini TTS)

public final class GeminiSpeech: SpeechEngine {
    public let name = "gemini"
    public static let model = "gemini-2.5-flash-preview-tts"
    public static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash-preview-tts:generateContent")!
    /// 100 ms of PCM16 at 24 kHz.
    static let chunkBytes = 4_800

    public enum FetchError: Error, Equatable {
        case status(Int)
        case invalidAudio
    }

    /// Performs the HTTP POST and returns the raw response body; throws on non-2xx.
    public typealias Fetch = (URLRequest) async throws -> Data

    let key: String
    let voice: String
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?
    public var onSpeakingChanged: ((Bool) -> Void)? {
        didSet {
            (sink as? VoicePlayer)?.onSpeakingChanged = onSpeakingChanged
            fallback?.onSpeakingChanged = onSpeakingChanged
        }
    }

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String, voice: String = "Kore", sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = GeminiSpeech.urlSessionFetch)
    {
        self.key = key
        self.voice = voice
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: Self.endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "contents": [["parts": [["text": text]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": [
                            "voiceName": voice,
                        ],
                    ],
                ],
            ],
        ]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    /// Decode base64 24 kHz PCM16LE audio from a Gemini `generateContent` JSON response.
    public static func decodePCM(from data: Data) -> Data? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]] else { return nil }
        for cand in candidates {
            guard let content = cand["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }
            for part in parts {
                let inline = (part["inlineData"] as? [String: Any]) ?? (part["inline_data"] as? [String: Any])
                if let b64 = inline?["data"] as? String, !b64.isEmpty,
                   let pcm = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), pcm.count >= 2
                {
                    let even = pcm.count - (pcm.count % 2)
                    return even == pcm.count ? pcm : pcm.prefix(even)
                }
            }
        }
        return nil
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    private func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    private func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    private func drain(_ gen: Int) async {
        while let text = next(gen) {
            do {
                let responseData = try await fetch(request(for: text))
                guard current(gen) else { return }
                guard let pcm = Self.decodePCM(from: responseData) else {
                    throw FetchError.invalidAudio
                }
                var offset = 0
                while offset < pcm.count {
                    guard current(gen) else { return }
                    let end = min(pcm.count, offset + Self.chunkBytes)
                    let slice = pcm.subdata(in: offset..<end)
                    let even = slice.count - (slice.count % 2)
                    if even > 0 { sink.play(slice.prefix(even)) }
                    offset = end
                }
            } catch {
                guard current(gen) else { return }
                onError?("Gemini voice failed: \(Self.describe(error)); using the on-device voice")
                fallback?.speak(text)
            }
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case FetchError.status(let code): return "HTTP \(code)"
        case FetchError.invalidAudio: return "empty audio"
        default:
            return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
        }
    }

    public static func urlSessionFetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FetchError.status(http.statusCode)
        }
        return data
    }
}

// MARK: - Cloud (OpenAI), streamed

public final class OpenAISpeech: SpeechEngine {
    public let name = "openai"
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let key: String
    let voice: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?
    public var onSpeakingChanged: ((Bool) -> Void)? {
        didSet {
            (sink as? VoicePlayer)?.onSpeakingChanged = onSpeakingChanged
            fallback?.onSpeakingChanged = onSpeakingChanged
        }
    }

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String, voice: String = "alloy", rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        self.key = key
        self.voice = voice
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = pow(2, (min(1, max(0, rate)) - 0.5) * 2)
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: Self.endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": Self.model, "input": text, "voice": voice, "response_format": "pcm",
                                   "speed": (speed * 100).rounded() / 100]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            var played = false
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        sink.play(pending.prefix(Self.chunkBytes))
                        pending.removeFirst(Self.chunkBytes)
                        played = true
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 { sink.play(pending.prefix(even)); played = true }
            } catch {
                guard current(gen) else { return }
                onError?("cloud voice failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields raw `Data` chunks directly as they arrive
    /// via `SpeechStreamSession` without byte-by-byte async iteration.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        SpeechStreamSession.shared.stream(request)
    }
}

/// Chunk-level `URLSessionDataDelegate` streamer for OpenAI TTS responses.
final class SpeechStreamSession: NSObject, URLSessionDataDelegate {
    static let shared = SpeechStreamSession()

    private let lock = OSAllocatedUnfairLock<[Int: AsyncThrowingStream<Data, Error>.Continuation]>(initialState: [:])
    private var session: URLSession!

    init(configuration: URLSessionConfiguration = .ephemeral) {
        super.init()
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    func stream(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = session.dataTask(with: request)
            let id = task.taskIdentifier
            lock.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.cancel(id: id, task: task)
            }
            task.resume()
        }
    }

    private func cancel(id: Int, task: URLSessionDataTask) {
        let removed = lock.withLock { $0.removeValue(forKey: id) != nil }
        if removed { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let cont = lock.withLock { $0.removeValue(forKey: dataTask.taskIdentifier) }
            cont?.finish(throwing: OpenAISpeech.FetchError.status(http.statusCode))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let cont = lock.withLock { $0[dataTask.taskIdentifier] }
        cont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let cont = lock.withLock { $0.removeValue(forKey: task.taskIdentifier) }
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }
}
