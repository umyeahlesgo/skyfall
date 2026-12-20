import SwiftUI
import FreefallCore

struct NotchHitRectKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

/// Skydive-style obsidian top-bar Notch HUD view.
/// Blends seamlessly with the MacBook Pro hardware notch when `.notched`,
/// or floats as a refined dark pill near the top-center of external monitors.
public struct NotchHUDView: View {
    @ObservedObject public var model: NotchHUDModel

    public init(model: NotchHUDModel) {
        self.model = model
    }

    private var obsidian: Color { Color(nsColor: NSColor(hex: 0x0A0B0F)) }
    private var cardSurface: Color { Color(nsColor: NSColor(hex: 0x13161E)) }
    private var hairline: Color { Color.white.opacity(0.11) }
    private var textPrimary: Color { Color.white.opacity(0.95) }
    private var textSecondary: Color { Color.white.opacity(0.66) }

    public var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            if model.enabled && model.state != .off {
                content
                    .background(GeometryReader { g in
                        Color.clear.preference(key: NotchHitRectKey.self, value: g.frame(in: .named("notchHUD")))
                    })
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(name: "notchHUD")
        .onPreferenceChange(NotchHitRectKey.self) { rect in
            model.hitRectLocal = rect.isNull ? nil : rect
        }
        .animation(Theme.Motion.snappy, value: model.state)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .off:
            EmptyView()
        case .approval:
            if let card = model.approval {
                approvalCard(card)
            }
        case .muted:
            topBarContainer(notchedMinHeight: 30, floatingHeight: 26) {
                mutedBar
            }
        case .localIdle:
            topBarContainer(notchedMinHeight: 30, floatingHeight: 26) {
                localIdleBar
            }
        case .listening:
            topBarContainer(notchedMinHeight: 32, floatingHeight: 30) {
                listeningBar
            }
        case .working:
            topBarContainer(notchedMinHeight: 32, floatingHeight: 30) {
                workingBar
            }
        case .live:
            topBarContainer(notchedMinHeight: 32, floatingHeight: 30) {
                liveBar
            }
        }
    }

    @ViewBuilder
    private func topBarContainer<Content: View>(notchedMinHeight: CGFloat, floatingHeight: CGFloat,
                                                @ViewBuilder _ inner: () -> Content) -> some View {
        let isNotched = model.presentation == .notched
        let height = isNotched ? max(notchedMinHeight, model.notchHeight) : floatingHeight
        let radius = isNotched ? min(15, height / 2) : height / 2
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isNotched ? 0 : radius,
            bottomLeadingRadius: radius,
            bottomTrailingRadius: radius,
            topTrailingRadius: isNotched ? 0 : radius,
            style: .continuous
        )
        inner()
            .frame(height: height)
            .background(shape.fill(obsidian))
            .overlay(shape.stroke(hairline, lineWidth: isNotched ? 0.6 : 0.8))
            .shadow(color: .black.opacity(isNotched ? 0.35 : 0.42), radius: isNotched ? 8 : 12, y: isNotched ? 3 : 6)
    }

    // MARK: - Compact bar states

    private var mutedBar: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color.white.opacity(0.30))
                .frame(width: 6, height: 6)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
                .onTapGesture { model.onOpenPopover?() }
                .padding(.leading, 3)

            notchGap

            Button { model.onToggleMute?() } label: {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.Palette.hold)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 3)
            .accessibilityLabel("Unmute microphone")
        }
    }

    private var localIdleBar: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Theme.Palette.landed)
                .opacity(model.speechSpiking ? 1.0 : 0.72)
                .frame(width: 6, height: 6)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
                .onTapGesture { model.onOpenPopover?() }
                .padding(.leading, 3)

            notchGap

            Button { model.onToggleMute?() } label: {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(textSecondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 3)
            .accessibilityLabel("Mute microphone")
        }
    }

    private var listeningBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Circle()
                    .fill(Theme.Palette.canopy)
                    .frame(width: 6, height: 6)
                    .opacity(0.65 + 0.35 * cos(2 * .pi * model.time / 1.1))
                miniBars(color: Theme.Palette.canopy, level: max(0.24, model.micLevel))
            }
            .padding(.leading, 9)
            .contentShape(Rectangle())
            .onTapGesture { model.onOpenPopover?() }

            notchGap

            HStack(spacing: 5) {
                if model.followupRemaining > 0 {
                    followupArc
                }
                Button { model.onToggleMute?() } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.Palette.canopy)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.Palette.canopy.opacity(0.18)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mute microphone")
            }
            .padding(.trailing, 6)
        }
    }

    private var workingBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Theme.Palette.canopy)
                    .frame(width: 6, height: 6)
                    .opacity(0.6 + 0.4 * sin(2 * .pi * model.time / 1.2))
                Text(workingSummary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 108, alignment: .leading)
            }
            .padding(.leading, 9)
            .contentShape(Rectangle())
            .onTapGesture { model.onOpenPopover?() }

            notchGap

            HStack(spacing: 5) {
                if model.queuedCount > 0 {
                    Text("+\(model.queuedCount)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .lineLimit(1)
                        .fixedSize()
                }
                tierBadge(model.tier)
                Button { model.onStop?() } label: {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Theme.Palette.cutaway)
                        .frame(width: 7, height: 7)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.10)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop task")
            }
            .padding(.trailing, 6)
        }
    }

    private var liveBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Circle()
                    .fill(Theme.Palette.sky)
                    .frame(width: 6, height: 6)
                    .opacity(0.6 + 0.4 * cos(2 * .pi * model.time / 1.0))
                tierBadge(.liveCloud)
            }
            .frame(maxWidth: 108, alignment: .leading)
            .padding(.leading, 9)
            .contentShape(Rectangle())
            .onTapGesture { model.onOpenPopover?() }

            notchGap

            HStack(spacing: 5) {
                miniBars(color: Theme.Palette.sky, level: max(0.2, model.micLevel))
                Button { model.onEndLive?() } label: {
                    Text("End")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(textPrimary)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(Capsule().fill(Theme.Palette.cutaway.opacity(0.85)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("End Live mode")
            }
            .padding(.trailing, 6)
        }
    }

    // MARK: - Persistent Approval Card

    private func approvalCard(_ card: NotchHUDModel.ApprovalCard) -> some View {
        let isNotched = model.presentation == .notched
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isNotched ? 0 : 18,
            bottomLeadingRadius: 20,
            bottomTrailingRadius: 20,
            topTrailingRadius: isNotched ? 0 : 18,
            style: .continuous
        )
        let isSend = card.category?.lowercased() == "send"
        let approveTitle = (isSend || card.summary.lowercased().contains("send")) ? "Approve & Send" : "Approve"
        let voiceHint = isSend
            ? "Say \u{201C}Hey Freefall, send it\u{201D}"
            : "Click-only (voice disabled for safety)"

        return VStack(alignment: .leading, spacing: 10) {
            if isNotched {
                Spacer().frame(height: max(20, model.notchHeight - 6))
            }
            HStack(spacing: 8) {
                Circle().fill(Theme.Palette.hold).frame(width: 8, height: 8)
                Text(card.app ?? "Approval needed")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.hold)
                if let cat = card.category, !cat.isEmpty {
                    Text(cat.uppercased())
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                Spacer()
                if card.persistent {
                    Text("Waiting for you")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(textSecondary)
                } else {
                    let secs = Int(card.remaining(at: model.time).rounded(.up))
                    Text("\(secs)s")
                        .font(Theme.Typography.monoStrong)
                        .foregroundStyle(Theme.Palette.hold)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(card.summary)
                    .font(Theme.Typography.headline)
                    .foregroundStyle(textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let recipient = card.recipient, !recipient.isEmpty {
                    Text("To: \(recipient)")
                        .font(Theme.Typography.callout)
                        .foregroundStyle(textSecondary)
                        .lineLimit(1)
                }
            }

            if let preview = card.previewText, !preview.isEmpty {
                Text("\u{201C}\(preview)\u{201D}")
                    .font(Theme.Typography.callout)
                    .foregroundStyle(textPrimary.opacity(0.9))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardSurface))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(hairline, lineWidth: 0.6))
            }

            HStack(spacing: 8) {
                Text(voiceHint)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button("Reject") { model.answerApproval(false) }
                    .buttonStyle(NotchActionButtonStyle(fill: Color.white.opacity(0.12), foreground: textPrimary))
                    .fixedSize()
                    .accessibilityLabel("Reject action")
                Button(approveTitle) { model.answerApproval(true) }
                    .buttonStyle(NotchActionButtonStyle(fill: Theme.Palette.canopy, foreground: .white))
                    .fixedSize()
                    .accessibilityLabel(approveTitle)
            }
        }
        .padding(.horizontal, 15)
        .padding(.top, isNotched ? 4 : 12)
        .padding(.bottom, 14)
        .frame(width: max(model.notchWidth + 190, 368))
        .background(shape.fill(obsidian))
        .overlay(shape.stroke(Theme.Palette.hold.opacity(0.42), lineWidth: 1))
        .shadow(color: .black.opacity(0.48), radius: 16, y: 8)
    }

    // MARK: - Subcomponents

    @ViewBuilder
    private var notchGap: some View {
        if model.presentation == .notched && model.notchWidth > 0 {
            Spacer().frame(width: model.notchWidth + 6)
        } else {
            Spacer().frame(width: 8)
        }
    }

    private var workingSummary: String {
        if !model.detailText.isEmpty { return model.detailText }
        if let app = model.targetApp, !app.isEmpty { return "\(model.statusText.isEmpty ? "Working" : model.statusText) · \(app)" }
        return model.statusText.isEmpty ? "Working" : model.statusText
    }

    private func tierBadge(_ tier: NotchHUDModel.ModelTier) -> some View {
        let tint: Color = {
            switch tier {
            case .local: return Theme.Palette.landed
            case .flash: return Theme.Palette.canopy
            case .hydrogen: return Theme.Palette.hold
            case .liveCloud: return Theme.Palette.sky
            }
        }()
        return Text(tier.shortLabel)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.16)))
            .lineLimit(1)
            .fixedSize()
    }

    private var followupArc: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.14), lineWidth: 1.8)
            Circle()
                .trim(from: 0, to: model.followupProgress)
                .stroke(Theme.Palette.canopy, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 14, height: 14)
        .accessibilityLabel("Follow-up listening window")
    }

    private func miniBars(color: Color, level: Double) -> some View {
        let lv = min(1, max(0.1, level))
        return HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { idx in
                let phase = sin(model.time * 9.0 + Double(idx) * 1.4)
                let h = max(4, min(14, 4 + 10 * lv * (0.65 + 0.35 * abs(phase))))
                Capsule()
                    .fill(color)
                    .frame(width: 2.4, height: h)
            }
        }
        .frame(height: 14)
    }
}

private struct NotchActionButtonStyle: ButtonStyle {
    let fill: Color
    let foreground: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.label)
            .foregroundStyle(foreground)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(fill.opacity(configuration.isPressed ? 0.78 : 1.0)))
            .contentShape(Capsule())
    }
}
