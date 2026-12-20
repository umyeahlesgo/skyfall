import AppKit
import FreefallCore
import SwiftUI

struct ReplyCardBoundsKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

struct ReplyCardActionsBoundsKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

/// ChatGPT / Skydive-grade obsidian glass floating Reply Card.
/// Renders safe, link-stripped Markdown with streaming indicator and hover-revealed action bar.
public struct ReplyCardView: View {
    public static let minWidth: CGFloat = 180
    public static let maxWidth: CGFloat = 380
    public static let compactBodyMaxHeight: CGFloat = 150
    public static let expandedBodyMaxHeight: CGFloat = 340
    /// Transparent gutter around the card inside `ReplyCardPanel` so drop shadows never clip.
    public static let panelPadding: CGFloat = 20

    @ObservedObject public var model: ReplyCardModel

    public init(model: ReplyCardModel) {
        self.model = model
    }

    private var obsidianBase: Color { Color(nsColor: NSColor(hex: 0x0A0B0F)) }
    private var textPrimary: Color { Color.white.opacity(0.95) }
    private var textSecondary: Color { Color.white.opacity(0.64) }
    private var codeSurface: Color { Color.white.opacity(0.08) }
    private var codeBorder: Color { Color.white.opacity(0.11) }

    private var showControls: Bool {
        model.isHovered || model.isPinned || model.isDragging || model.copiedFlash
    }

    private var isStreaming: Bool {
        !model.isFinal && !model.isInterrupted
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if model.isVisible {
                card
                    .background(GeometryReader { g in
                        Color.clear.preference(key: ReplyCardBoundsKey.self, value: g.frame(in: .named("replyCardPanel")))
                    })
                    .padding(Self.panelPadding)
                    .opacity(model.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(name: "replyCardPanel")
        .onPreferenceChange(ReplyCardBoundsKey.self) { rect in
            model.hitRectLocal = rect.isNull ? nil : rect
        }
        .onPreferenceChange(ReplyCardActionsBoundsKey.self) { rect in
            model.actionButtonsRectLocal = rect.isNull ? nil : rect
        }
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Freefall reply")
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let solid = Theme.Accessibility.reduceTransparency || Theme.Accessibility.increaseContrast
            || ProcessInfo.processInfo.environment["FREEFALL_SOLID"] == "1"
        let borderOpacity: Double = Theme.Accessibility.increaseContrast
            ? 0.36
            : (model.isDragging ? 0.28 : (model.isHovered || model.isPinned ? 0.18 : 0.12))

        return VStack(alignment: .leading, spacing: 6) {
            topBar
            bodyContent
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(minWidth: Self.minWidth, maxWidth: Self.maxWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if solid {
                shape.fill(obsidianBase.opacity(0.97))
            } else {
                shape.fill(.ultraThinMaterial)
                    .overlay(shape.fill(obsidianBase.opacity(0.88)))
            }
        }
        .overlay(shape.stroke(Color.white.opacity(borderOpacity), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.42), radius: 16, y: 8)
        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: 6) {
            statusDot

            if showControls {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(model.isDragging ? 0.72 : 0.36))
                    .help("Drag to move")
                    .transition(.opacity)
            }

            if model.isPinned {
                Text("Pinned")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.Palette.canopy)
                    .transition(.opacity)
            } else if isStreaming {
                Text("Freefall")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(textSecondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 3) {
                ReplyActionButton(
                    symbol: model.copiedFlash ? "checkmark" : "doc.on.doc",
                    tint: model.copiedFlash ? Theme.Palette.landed : textSecondary,
                    active: model.copiedFlash,
                    help: model.copiedFlash ? "Copied" : "Copy reply"
                ) {
                    model.copyText()
                }

                ReplyActionButton(
                    symbol: model.isPinned ? "pin.fill" : "pin",
                    tint: model.isPinned ? Theme.Palette.canopy : textSecondary,
                    active: model.isPinned,
                    help: model.isPinned ? "Unpin reply" : "Pin reply on screen"
                ) {
                    model.togglePin()
                }

                if model.isLongContent || model.isExpanded {
                    ReplyActionButton(
                        symbol: model.isExpanded
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        tint: textSecondary,
                        active: model.isExpanded,
                        help: model.isExpanded ? "Collapse reply" : "Expand reply"
                    ) {
                        model.toggleExpand()
                    }
                }

                if model.isUserPinned {
                    ReplyActionButton(
                        symbol: "arrow.uturn.backward",
                        tint: textSecondary,
                        active: false,
                        help: "Reset to automatic position"
                    ) {
                        model.resetAutoPosition()
                    }
                }

                ReplyActionButton(
                    symbol: "xmark",
                    tint: textSecondary,
                    active: false,
                    help: "Dismiss (Esc)"
                ) {
                    model.dismiss()
                }
            }
            .opacity(showControls ? 1.0 : 0.0)
            .allowsHitTesting(showControls)
            .background(GeometryReader { g in
                Color.clear.preference(key: ReplyCardActionsBoundsKey.self, value: g.frame(in: .named("replyCardPanel")))
            })
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.14), value: showControls)
        .animation(.easeOut(duration: 0.14), value: model.copiedFlash)
        .animation(.easeOut(duration: 0.14), value: model.isPinned)
    }

    private var statusDot: some View {
        let dotColor: Color = {
            if model.isFinal && !model.isInterrupted {
                return Theme.Palette.landed
            }
            return Theme.Palette.canopy
        }()
        let pulseOpacity: Double = isStreaming ? (model.caretVisible ? 1.0 : 0.45) : 1.0

        return Circle()
            .fill(dotColor)
            .frame(width: 6.5, height: 6.5)
            .opacity(pulseOpacity)
            .shadow(color: dotColor.opacity(isStreaming ? 0.55 : 0.25), radius: isStreaming ? 4 : 2)
            .animation(.easeInOut(duration: 0.45), value: model.caretVisible)
    }

    // MARK: - Body Markdown rendering

    private var bodyContent: some View {
        let maxH = model.isExpanded ? Self.expandedBodyMaxHeight : Self.compactBodyMaxHeight
        let blocks = model.parsedBlocks

        return Group {
            if model.isExpanded {
                ScrollView(.vertical, showsIndicators: true) {
                    markdownStack(blocks)
                }
                .frame(maxHeight: maxH)
            } else {
                ViewThatFits(in: .vertical) {
                    markdownStack(blocks)
                    ScrollView(.vertical, showsIndicators: false) {
                        markdownStack(blocks)
                    }
                }
                .frame(maxHeight: maxH)
            }
        }
    }

    private func markdownStack(_ blocks: [AnswerBlock]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                let isLast = idx == blocks.count - 1
                renderBlock(block, appendCaret: isLast && isStreaming)
            }
            if blocks.isEmpty && isStreaming {
                streamingCaret
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inlineText(_ text: String, appendCaret: Bool) -> Text {
        let base = Text(AnswerCard.attributed(text))
        guard appendCaret else { return base }
        let caret = Text(" ▍")
            .foregroundColor(Theme.Palette.canopy.opacity(model.caretVisible ? 0.95 : 0.18))
        return base + caret
    }

    private var streamingCaret: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(Theme.Palette.canopy)
            .frame(width: 2.5, height: 13)
            .opacity(model.caretVisible ? 0.95 : 0.2)
    }

    @ViewBuilder
    private func renderBlock(_ block: AnswerBlock, appendCaret: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text, appendCaret: appendCaret)
                .font(.system(size: level == 1 ? 14.5 : 13.5, weight: .semibold))
                .foregroundStyle(textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 1)

        case .paragraph(let text):
            inlineText(text, appendCaret: appendCaret)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(textPrimary)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)

        case .bullet(let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle()
                    .fill(Theme.Palette.canopy)
                    .frame(width: 4.5, height: 4.5)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                inlineText(text, appendCaret: appendCaret)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(textPrimary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .numbered(let n, let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(n).")
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.Palette.canopy)
                    .frame(minWidth: 16, alignment: .trailing)
                inlineText(text, appendCaret: appendCaret)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(textPrimary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .code(let text):
            HStack(alignment: .bottom, spacing: 4) {
                Text(text)
                    .font(Theme.Typography.mono)
                    .foregroundStyle(Color.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                if appendCaret {
                    streamingCaret
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(codeSurface))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(codeBorder, lineWidth: 0.6))

        case .rule:
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.8)
                .padding(.vertical, 2)
        }
    }
}

private struct ReplyActionButton: View {
    let symbol: String
    let tint: Color
    let active: Bool
    let help: String
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(hovered ? Color.white.opacity(0.95) : tint)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(Color.white.opacity(hovered ? 0.16 : (active ? 0.11 : 0.0)))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}
