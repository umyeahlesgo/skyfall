import AppKit
import Combine
import CoreGraphics
import Foundation
import FreefallCore

/// Independent observable state machine for the floating Reply Card.
/// Completely decoupled from `BuddyModel.pose` (zero 60 Hz SwiftUI redraw churn when idle or steady).
@MainActor
public final class ReplyCardModel: ObservableObject {
    public static let baseWordInterval: Double = 0.028
    public static let backlogAccelerationThreshold: Int = 8
    public static let minHoldSeconds: Double = 4.0
    public static let maxHoldSeconds: Double = 14.0
    public static let fadeDurationSeconds: Double = 0.6
    public static let interruptFadeSeconds: Double = 1.0
    public static let unhoverGraceSeconds: Double = 1.8
    public static let copyFlashSeconds: Double = 1.2
    public static let caretBlinkInterval: Double = 0.52

    // MARK: - Published UI state

    @Published public private(set) var rawText: String = ""
    @Published public private(set) var displayedText: String = ""
    @Published public private(set) var isFinal: Bool = false
    @Published public private(set) var isInterrupted: Bool = false
    @Published public var isPinned: Bool = false {
        didSet { handlePauseFlagChange(from: oldValue, to: isPinned) }
    }
    @Published public var isExpanded: Bool = false
    @Published public var isHovered: Bool = false {
        didSet { handlePauseFlagChange(from: oldValue, to: isHovered) }
    }
    @Published public var isDragging: Bool = false {
        didSet { handlePauseFlagChange(from: oldValue, to: isDragging) }
    }
    @Published public private(set) var copiedFlash: Bool = false
    /// True when the user has dragged the card to a custom pin on the current display (vs Auto).
    @Published public var isUserPinned: Bool = false
    @Published public private(set) var opacity: Double = 0
    @Published public private(set) var isVisible: Bool = false
    @Published public private(set) var caretVisible: Bool = true
    /// Monotonic timestamp of the most recent reply update.
    public private(set) var updatedAt: Double = 0

    // MARK: - Non-published layout & seams (never trigger SwiftUI churn)

    /// Exact visual card rect in local panel coordinates (reported by `ReplyCardView`).
    public var hitRectLocal: CGRect?
    /// Top-right action buttons rect in local panel coordinates (excluded from drag initiation).
    public var actionButtonsRectLocal: CGRect?
    /// Replaceable Reduce Motion check (defaults to macOS Accessibility setting).
    public var reduceMotion: () -> Bool = { Theme.Motion.reduce }
    /// Replaceable pasteboard writer (defaults to `NSPasteboard.general`).
    public var writePasteboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public var onResetAutoPosition: (() -> Void)?
    public var onDismiss: (() -> Void)?

    // MARK: - Internal streaming & fade timers

    private var tokens: [String] = []
    private var revealedWordCount: Int = 0
    private var lastRevealAt: Double = 0
    private var fadeStartAt: Double = 0
    private var fadeDuration: Double = ReplyCardModel.fadeDurationSeconds
    private var pauseStartedAt: Double?
    private var sawPauseSinceStep: Bool = false
    private var copiedFlashUntil: Double = 0
    private var lastCaretToggleAt: Double = 0
    private var cachedEstimatedSizeKey: (text: String, expanded: Bool)?
    private var cachedEstimatedSizeValue: CGSize = .zero
    private var cachedParsedBlocksKey: String?
    private var cachedParsedBlocksValue: [AnswerBlock] = []
    private var cachedLongContentKey: String?
    private var cachedLongContentValue: Bool = false

    public init() {}

    /// True while auto-fade is paused due to hover, pin, or active drag.
    public var isFadePaused: Bool { isHovered || isPinned || isDragging }

    /// True when the reply is long enough to offer an Expand/Collapse toggle.
    public var isLongContent: Bool {
        if let key = cachedLongContentKey, key == rawText {
            return cachedLongContentValue
        }
        let long = rawText.count > 220
            || rawText.filter({ $0 == "\n" }).count >= 4
            || (rawText == displayedText ? parsedBlocks.count > 2 : AnswerBlock.parse(rawText).count > 2)
        cachedLongContentKey = rawText
        cachedLongContentValue = long
        return long
    }

    /// Cached Markdown blocks for `displayedText` (avoids re-parsing on every SwiftUI body pass).
    public var parsedBlocks: [AnswerBlock] {
        if let key = cachedParsedBlocksKey, key == displayedText {
            return cachedParsedBlocksValue
        }
        let blocks = AnswerBlock.parse(displayedText)
        cachedParsedBlocksKey = displayedText
        cachedParsedBlocksValue = blocks
        return blocks
    }

    /// Number of words currently in `rawText`.
    public var wordCount: Int { tokens.count }

    /// Number of words currently revealed into `displayedText`.
    public var revealedCount: Int { revealedWordCount }

    /// Reading-time-scaled hold duration: `clamp(3.6 + words * 0.14, 4.0, 14.0)` seconds.
    public static func holdDuration(for text: String) -> Double {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        return min(maxHoldSeconds, max(minHoldSeconds, 3.6 + Double(words) * 0.14))
    }

    /// Estimated visual card dimensions before `GeometryReader` reports exact layout.
    /// Cached on `(displayedText/rawText, isExpanded)` to avoid repeated AppKit text measurement.
    public var estimatedSize: CGSize {
        let text = displayedText.isEmpty ? rawText : displayedText
        if let key = cachedEstimatedSizeKey, key.text == text && key.expanded == isExpanded {
            return cachedEstimatedSizeValue
        }
        let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        let innerMaxW: CGFloat = 380 - 28
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: innerMaxW, height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let width = min(380, max(180, ceil(rect.width) + 42))
        let maxBodyH: CGFloat = isExpanded ? 340 : 150
        let bodyH = min(maxBodyH, max(22, ceil(rect.height) + 12))
        let headerH: CGFloat = 24
        let height = bodyH + headerH + 20
        let size = CGSize(width: width, height: height)
        cachedEstimatedSizeKey = (text, isExpanded)
        cachedEstimatedSizeValue = size
        return size
    }

    // MARK: - Public controls

    /// Present or update the reply card text. Streams smoothly word-by-word unless Reduce Motion is on.
    public func show(_ text: String, isFinal: Bool, now: Double = BuddyModel.now) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        let newTokens = Self.tokenize(cleaned)
        let wasVisible = isVisible
        let wasInterrupted = isInterrupted

        if !wasVisible || wasInterrupted {
            revealedWordCount = 0
            isExpanded = false
        } else {
            let shared = Self.commonPrefixCount(tokens, newTokens)
            revealedWordCount = min(revealedWordCount, shared)
        }

        tokens = newTokens
        rawText = cleaned
        self.isFinal = isFinal
        isInterrupted = false
        updatedAt = now
        fadeDuration = Self.fadeDurationSeconds
        fadeStartAt = now + Self.holdDuration(for: cleaned)
        pauseStartedAt = isFadePaused ? now : nil
        sawPauseSinceStep = false
        lastCaretToggleAt = now
        if !caretVisible { caretVisible = true }

        if reduceMotion() {
            revealedWordCount = tokens.count
            displayedText = cleaned
        } else {
            if revealedWordCount == 0 && !tokens.isEmpty {
                revealedWordCount = 1
                lastRevealAt = now
            } else if revealedWordCount < tokens.count && lastRevealAt == 0 {
                lastRevealAt = now
            }
            let nextDisplayed = Self.joinTokens(tokens, count: revealedWordCount, full: cleaned)
            if nextDisplayed != displayedText {
                displayedText = nextDisplayed
            }
        }

        if !isVisible { isVisible = true }
        if opacity != 1.0 { opacity = 1.0 }
    }

    /// Fade out cleanly over 1.0 s when the user barges in or interrupts the agent mid-reply.
    /// Pinned cards stay visible until explicitly unpinned or dismissed.
    public func markInterrupted(now: Double = BuddyModel.now) {
        guard isVisible, !isPinned else { return }
        isInterrupted = true
        isFinal = true
        fadeStartAt = now
        fadeDuration = Self.interruptFadeSeconds
        pauseStartedAt = isFadePaused ? now : nil
        if caretVisible { caretVisible = false }
    }

    /// Clear the card only if the user has not pinned it.
    public func clearIfUnpinned() {
        guard isVisible, !isPinned else { return }
        dismiss()
    }

    /// Copy the full `rawText` to the pasteboard and flash a checkmark for 1.2 s.
    public func copyText(now: Double = BuddyModel.now) {
        guard !rawText.isEmpty else { return }
        writePasteboard(rawText)
        copiedFlash = true
        copiedFlashUntil = now + Self.copyFlashSeconds
    }

    public func togglePin() {
        isPinned.toggle()
    }

    public func toggleExpand() {
        isExpanded.toggle()
    }

    public func resetAutoPosition() {
        isUserPinned = false
        onResetAutoPosition?()
    }

    public func dismiss() {
        let wasVisible = isVisible
        rawText = ""
        displayedText = ""
        tokens = []
        revealedWordCount = 0
        isFinal = false
        isInterrupted = false
        isPinned = false
        isExpanded = false
        isHovered = false
        isDragging = false
        copiedFlash = false
        copiedFlashUntil = 0
        pauseStartedAt = nil
        sawPauseSinceStep = false
        hitRectLocal = nil
        actionButtonsRectLocal = nil
        if opacity != 0 { opacity = 0 }
        if isVisible { isVisible = false }
        if wasVisible { onDismiss?() }
    }

    // MARK: - Frame step

    /// Advance streaming word reveal, caret blink, copy-flash, and auto-fade timers.
    /// Mutates `@Published` properties ONLY when visible state actually changes.
    public func step(now: Double) {
        if copiedFlash && now >= copiedFlashUntil {
            copiedFlash = false
        }

        guard isVisible else { return }

        // 1. Word-by-word reveal with backlog catch-up acceleration
        if revealedWordCount < tokens.count {
            if reduceMotion() {
                revealedWordCount = tokens.count
                if displayedText != rawText { displayedText = rawText }
            } else {
                if lastRevealAt <= 0 { lastRevealAt = now }
                var steps = 0
                let maxStepsPerTick = 64
                while revealedWordCount < tokens.count && steps < maxStepsPerTick {
                    let backlog = tokens.count - revealedWordCount
                    let interval: Double
                    if backlog > Self.backlogAccelerationThreshold {
                        interval = max(0.006, Self.baseWordInterval * Double(Self.backlogAccelerationThreshold) / Double(backlog))
                    } else {
                        interval = Self.baseWordInterval
                    }
                    guard now - lastRevealAt >= interval else { break }
                    revealedWordCount += 1
                    lastRevealAt += interval
                    steps += 1
                }
                if revealedWordCount < tokens.count && now - lastRevealAt > 1.0 {
                    // Prevent unbounded lag after a large jump in clock time.
                    lastRevealAt = now
                }
                let nextDisplayed = Self.joinTokens(tokens, count: revealedWordCount, full: rawText)
                if nextDisplayed != displayedText {
                    displayedText = nextDisplayed
                }
            }
        }

        // 2. Subtle caret blink ONLY while actively streaming and Reduce Motion is off
        if !isFinal && !isInterrupted && !reduceMotion() {
            if now - lastCaretToggleAt >= Self.caretBlinkInterval {
                lastCaretToggleAt = now
                caretVisible.toggle()
            }
        } else if caretVisible {
            caretVisible = false
        }

        // 3. Auto-fade with pause while hovered/pinned/dragging and >= 1.8s unhover grace
        if isFadePaused {
            if pauseStartedAt == nil { pauseStartedAt = now }
            sawPauseSinceStep = false
            if opacity != 1.0 { opacity = 1.0 }
            return
        }

        if let started = pauseStartedAt {
            let pausedFor = max(0, now - started)
            fadeStartAt = max(fadeStartAt + pausedFor, now + Self.unhoverGraceSeconds)
            pauseStartedAt = nil
            sawPauseSinceStep = false
            if opacity != 1.0 { opacity = 1.0 }
        } else if sawPauseSinceStep {
            fadeStartAt = max(fadeStartAt, now + Self.unhoverGraceSeconds)
            sawPauseSinceStep = false
            if opacity != 1.0 { opacity = 1.0 }
        }

        // Keep the card opaque while words are still revealing (unless interrupted).
        if revealedWordCount < tokens.count && !isInterrupted {
            if opacity != 1.0 { opacity = 1.0 }
            return
        }

        if now < fadeStartAt {
            if opacity != 1.0 { opacity = 1.0 }
            return
        }

        let progress = (now - fadeStartAt) / max(0.05, fadeDuration)
        if progress >= 1.0 {
            dismiss()
        } else {
            let nextOpacity = max(0, 1.0 - progress)
            if abs(nextOpacity - opacity) >= 0.015 {
                opacity = nextOpacity
            }
        }
    }

    // MARK: - Helpers

    private func handlePauseFlagChange(from oldValue: Bool, to newValue: Bool) {
        guard oldValue != newValue else { return }
        if newValue {
            sawPauseSinceStep = true
        }
    }

    /// Split text into word tokens preserving trailing spaces/newlines so partial joins keep exact markdown formatting.
    static func tokenize(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var out: [String] = []
        var idx = text.startIndex
        let end = text.endIndex
        while idx < end {
            var tokenEnd = idx
            // Consume leading whitespace (only possible at very start)
            while tokenEnd < end && (text[tokenEnd].isWhitespace || text[tokenEnd].isNewline) {
                tokenEnd = text.index(after: tokenEnd)
            }
            // Consume non-whitespace word
            while tokenEnd < end && !text[tokenEnd].isWhitespace && !text[tokenEnd].isNewline {
                tokenEnd = text.index(after: tokenEnd)
            }
            // Consume trailing whitespace/newlines attached to this word
            while tokenEnd < end && (text[tokenEnd].isWhitespace || text[tokenEnd].isNewline) {
                tokenEnd = text.index(after: tokenEnd)
            }
            out.append(String(text[idx..<tokenEnd]))
            idx = tokenEnd
        }
        return out
    }

    private static func commonPrefixCount(_ a: [String], _ b: [String]) -> Int {
        let limit = min(a.count, b.count)
        var i = 0
        while i < limit {
            let ta = a[i].trimmingCharacters(in: .whitespacesAndNewlines)
            let tb = b[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if ta == tb {
                i += 1
            } else if i == a.count - 1 && !ta.isEmpty && tb.hasPrefix(ta) {
                i += 1
                break
            } else {
                break
            }
        }
        return i
    }

    private static func joinTokens(_ tokens: [String], count: Int, full: String) -> String {
        if count >= tokens.count { return full }
        if count <= 0 { return "" }
        let joined = tokens[0..<count].joined()
        return joined.trimmingCharacters(in: .whitespaces)
    }
}
