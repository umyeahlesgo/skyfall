import Foundation

/// Audio output sources tracked by Always-Listening echo suppression.
public enum EchoSource: Hashable, Sendable {
    case speech
    case liveVoice
    case soundCues
    case testVoice
}

/// Multi-source echo suppression gate for Always-Listening idle mic audio.
/// Starts the 250 ms post-playback acoustic tail ONLY when all active sources finish.
public struct EchoGateState: Equatable, Sendable {
    public static let tailDuration: Double = 0.25

    public var activeSources: Set<EchoSource> = []
    public var echoGateUntil: Double = 0
    public var alwaysListening: Bool = false
    public var live: Bool = false
    public var listening: Bool = false

    public init() {}

    public mutating func setSpeaking(_ speaking: Bool, source: EchoSource, now: Double = CFAbsoluteTimeGetCurrent()) {
        if speaking {
            activeSources.insert(source)
        } else {
            let wasNonEmpty = !activeSources.isEmpty
            activeSources.remove(source)
            if wasNonEmpty && activeSources.isEmpty {
                echoGateUntil = now + Self.tailDuration
            }
        }
    }

    public func shouldDrop(now: Double = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard alwaysListening && !live && !listening else { return false }
        return !activeSources.isEmpty || now < echoGateUntil
    }
}

/// Subtle synthesized earcons for voice / HUD state transitions.
/// Zero disk assets, zero main-thread hitch: pre-rendered 24 kHz mono PCM16LE
/// buffers played through `VoicePlayer` and routed into `onSpeakingChanged`
/// so Always-Listening echo suppression ignores every cue.
public enum SoundCue: String, CaseIterable, Sendable {
    case wakeArmed
    case approvalNeeded
    case taskDone
    case liveOn
    case liveOff
}

public final class SoundCuePlayer {
    public static let sampleRate: Double = 24_000

    public var enabled: Bool = true
    public var onSpeakingChanged: ((Bool) -> Void)? {
        didSet { (sink as? VoicePlayer)?.onSpeakingChanged = onSpeakingChanged }
    }

    private let sink: PCMSink
    private let queue = DispatchQueue(label: "freefall.soundcues", qos: .userInteractive)
    private static let cache: [SoundCue: Data] = {
        var map: [SoundCue: Data] = [:]
        for cue in SoundCue.allCases {
            map[cue] = SoundCuePlayer.synthesize(cue)
        }
        return map
    }()

    public init(sink: PCMSink = VoicePlayer()) {
        self.sink = sink
    }

    /// Pre-synthesized 24 kHz mono PCM16LE buffer for `cue`.
    public static func pcm(for cue: SoundCue) -> Data {
        cache[cue] ?? synthesize(cue)
    }

    public func play(_ cue: SoundCue) {
        guard enabled else { return }
        let data = Self.pcm(for: cue)
        guard !data.isEmpty else { return }
        queue.async { [weak self] in
            self?.sink.play(data)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.sink.flush()
        }
    }

    // MARK: - Pure PCM synthesis (24 kHz mono Int16 LE)

    private struct Tone {
        let freq: Double
        let durationMs: Double
        let gapMs: Double
        let gain: Double
    }

    private static func tones(for cue: SoundCue) -> [Tone] {
        switch cue {
        case .wakeArmed:
            // Soft rising two-note chime (C5 -> E5)
            return [
                Tone(freq: 523.25, durationMs: 48, gapMs: 12, gain: 0.14),
                Tone(freq: 659.25, durationMs: 65, gapMs: 0, gain: 0.16),
            ]
        case .approvalNeeded:
            // Gentle amber double ping (A4 -> D5)
            return [
                Tone(freq: 440.00, durationMs: 70, gapMs: 35, gain: 0.16),
                Tone(freq: 587.33, durationMs: 95, gapMs: 0, gain: 0.18),
            ]
        case .taskDone:
            // Warm major triad resolve (C5 -> E5 -> G5)
            return [
                Tone(freq: 523.25, durationMs: 45, gapMs: 10, gain: 0.12),
                Tone(freq: 659.25, durationMs: 45, gapMs: 10, gain: 0.13),
                Tone(freq: 783.99, durationMs: 85, gapMs: 0, gain: 0.14),
            ]
        case .liveOn:
            // Smooth upward triad (A4 -> E5 -> A5)
            return [
                Tone(freq: 440.00, durationMs: 45, gapMs: 10, gain: 0.13),
                Tone(freq: 659.25, durationMs: 50, gapMs: 10, gain: 0.15),
                Tone(freq: 880.00, durationMs: 80, gapMs: 0, gain: 0.16),
            ]
        case .liveOff:
            // Soft descending settle (E5 -> A4)
            return [
                Tone(freq: 659.25, durationMs: 55, gapMs: 15, gain: 0.14),
                Tone(freq: 440.00, durationMs: 75, gapMs: 0, gain: 0.12),
            ]
        }
    }

    private static func synthesize(_ cue: SoundCue) -> Data {
        var samples: [Int16] = []
        for tone in tones(for: cue) {
            let count = max(1, Int((tone.durationMs / 1000.0) * sampleRate))
            let attack = max(1, Int(0.008 * sampleRate))
            let release = max(1, Int(0.025 * sampleRate))
            for i in 0..<count {
                let t = Double(i) / sampleRate
                // Soft sine + subtle warm 2nd harmonic
                let wave = sin(2.0 * .pi * tone.freq * t) + 0.15 * sin(4.0 * .pi * tone.freq * t)
                let env: Double
                if i < attack {
                    env = 0.5 * (1.0 - cos(.pi * Double(i) / Double(attack)))
                } else if i >= count - release {
                    let rem = Double(count - 1 - i) / Double(release)
                    env = 0.5 * (1.0 - cos(.pi * max(0.0, rem)))
                } else {
                    env = 1.0
                }
                let scaled = max(-1.0, min(1.0, wave * env * tone.gain))
                samples.append(Int16((scaled * 32767.0).rounded()))
            }
            let gapCount = Int((tone.gapMs / 1000.0) * sampleRate)
            if gapCount > 0 {
                samples.append(contentsOf: repeatElement(Int16(0), count: gapCount))
            }
        }
        return PCMChunker.littleEndian(samples)
    }
}
